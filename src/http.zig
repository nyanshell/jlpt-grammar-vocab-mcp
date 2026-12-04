//! HTTP front end: bounded thread-per-connection accept loop, poll-enforced
//! socket deadlines, strict framing checks, length-hiding secret verification,
//! and RwLock-coordinated DuckDB concurrency.

const std = @import("std");
const mcp = @import("mcp.zig");
const db_mod = @import("db.zig");

pub const Config = struct {
    bind: []const u8,
    port: u16,
    secret: []const u8,
};

const max_body_bytes = 1024 * 1024;
const max_connections: u32 = 64;
const idle_timeout_ms: u32 = 15_000;
const request_deadline_ms: u32 = 30_000;
const write_timeout_ms: u32 = 30_000;
const accept_error_backoff_ms: i64 = 50;

const security_headers = [_]std.http.Header{
    .{ .name = "cache-control", .value = "no-store" },
    .{ .name = "x-content-type-options", .value = "nosniff" },
    .{ .name = "referrer-policy", .value = "no-referrer" },
};

const json_security_headers = security_headers ++ [_]std.http.Header{
    .{ .name = "content-type", .value = "application/json" },
};

const allow_post_headers = security_headers ++ [_]std.http.Header{
    .{ .name = "allow", .value = "POST" },
};

const allow_get_head_headers = security_headers ++ [_]std.http.Header{
    .{ .name = "allow", .value = "GET, HEAD" },
};

/// Constant-time secret verifier that compares HMAC-SHA256 digests under a
/// per-process random key, hiding both the secret's bytes and its length.
pub const SecretVerifier = struct {
    const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;

    key: [32]u8,
    expected: [Hmac.mac_length]u8,

    pub fn init(io: std.Io, secret: []const u8) SecretVerifier {
        var key: [32]u8 = undefined;
        io.random(&key);
        var expected: [Hmac.mac_length]u8 = undefined;
        Hmac.create(&expected, secret, &key);
        return .{ .key = key, .expected = expected };
    }

    pub fn matches(self: *const SecretVerifier, provided: []const u8) bool {
        var actual: [Hmac.mac_length]u8 = undefined;
        Hmac.create(&actual, provided, &self.key);
        return std.crypto.timing_safe.eql([Hmac.mac_length]u8, actual, self.expected);
    }
};

const Shared = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    db: *db_mod.Db,
    verifier: SecretVerifier,
    db_lock: std.Io.RwLock = .init,
    active_connections: std.atomic.Value(u32) = .init(0),
};

pub fn serve(io: std.Io, gpa: std.mem.Allocator, db: *db_mod.Db, config: Config) !void {
    const addr = try std.Io.net.IpAddress.parse(config.bind, config.port);
    var tcp = try addr.listen(io, .{ .reuse_address = true });
    defer tcp.deinit(io);
    std.debug.print("listening on {s}:{d}\n", .{ config.bind, config.port });

    var shared: Shared = .{
        .io = io,
        .gpa = gpa,
        .db = db,
        .verifier = .init(io, config.secret),
    };

    while (true) {
        const stream = tcp.accept(io) catch |err| {
            std.debug.print("accept failed: {t}\n", .{err});
            io.sleep(.fromMilliseconds(accept_error_backoff_ms), .awake) catch {};
            continue;
        };

        if (!tryAcquireSlot(&shared.active_connections)) {
            rejectBusy(io, stream);
            stream.close(io);
            continue;
        }

        const thread = std.Thread.spawn(.{}, handleConnection, .{ &shared, stream }) catch |err| {
            std.debug.print("thread spawn failed: {t}\n", .{err});
            _ = shared.active_connections.fetchSub(1, .acq_rel);
            stream.close(io);
            continue;
        };
        thread.detach();
    }
}

fn tryAcquireSlot(active: *std.atomic.Value(u32)) bool {
    var cur = active.load(.monotonic);
    while (cur < max_connections) {
        cur = active.cmpxchgWeak(cur, cur + 1, .acq_rel, .monotonic) orelse return true;
    }
    return false;
}

fn rejectBusy(io: std.Io, stream: std.Io.net.Stream) void {
    waitFd(stream.socket.handle, std.posix.POLL.OUT, 100) catch return;
    const msg =
        "HTTP/1.1 503 Service Unavailable\r\n" ++
        "connection: close\r\n" ++
        "cache-control: no-store\r\n" ++
        "x-content-type-options: nosniff\r\n" ++
        "referrer-policy: no-referrer\r\n" ++
        "content-length: 0\r\n\r\n";
    var data: [1][]const u8 = .{msg};
    _ = io.operate(.{ .net_write = .{
        .socket_handle = stream.socket.handle,
        .header = &.{},
        .data = &data,
        .splat = 1,
        .control = &.{},
    } }) catch {};
}

fn waitFd(fd: std.posix.fd_t, events: i16, timeout_ms: i32) error{ Timeout, PollFailed }!void {
    var pfds = [_]std.posix.pollfd{.{
        .fd = fd,
        .events = events,
        .revents = 0,
    }};
    const ready = std.posix.poll(&pfds, timeout_ms) catch return error.PollFailed;
    if (ready == 0) return error.Timeout;
}

/// `std.Io.Reader` over a TCP stream with `poll()`-enforced idle and total
/// per-request deadlines. Uses `poll` rather than `SO_RCVTIMEO` because
/// `std.Io.Threaded.netReadPosix` treats `EAGAIN` as a programmer bug in Debug.
const TimedReader = struct {
    const max_iovecs_len = 8;

    io: std.Io,
    stream: std.Io.net.Stream,
    interface: std.Io.Reader,
    idle_ms: u32 = idle_timeout_ms,
    request_ms: u32 = request_deadline_ms,
    deadline_ns: ?i96 = null,

    fn init(stream: std.Io.net.Stream, io: std.Io, buffer: []u8) TimedReader {
        return .{
            .io = io,
            .stream = stream,
            .interface = .{
                .vtable = &.{
                    .stream = streamImpl,
                    .readVec = readVec,
                },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn beginIdle(r: *TimedReader) void {
        r.deadline_ns = null;
    }

    fn ensureRequestDeadline(r: *TimedReader) void {
        if (r.deadline_ns == null) {
            const now_ns = std.Io.Clock.awake.now(r.io).nanoseconds;
            r.deadline_ns = now_ns + @as(i96, r.request_ms) * std.time.ns_per_ms;
        }
    }

    fn streamImpl(io_r: *std.Io.Reader, io_w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const dest = limit.slice(try io_w.writableSliceGreedy(1));
        var data: [1][]u8 = .{dest};
        const n = try readVec(io_r, &data);
        io_w.advance(n);
        return n;
    }

    fn readVec(io_r: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
        const r: *TimedReader = @alignCast(@fieldParentPtr("interface", io_r));
        const timeout_ms: i32 = blk: {
            if (r.deadline_ns) |deadline| {
                const rem_ns = deadline - std.Io.Clock.awake.now(r.io).nanoseconds;
                if (rem_ns <= 0) return error.ReadFailed;
                const rem_ms = @divTrunc(rem_ns + std.time.ns_per_ms - 1, std.time.ns_per_ms);
                break :blk @intCast(@min(rem_ms, std.math.maxInt(i32)));
            }
            break :blk @intCast(r.idle_ms);
        };

        waitFd(r.stream.socket.handle, std.posix.POLL.IN, timeout_ms) catch return error.ReadFailed;
        r.ensureRequestDeadline();

        var iovecs_buffer: [max_iovecs_len][]u8 = undefined;
        const dest_n, const data_size = try io_r.writableVector(&iovecs_buffer, data);
        const dest = iovecs_buffer[0..dest_n];
        std.debug.assert(dest[0].len > 0);
        const n = r.stream.read(r.io, dest) catch return error.ReadFailed;
        if (n == 0) return error.EndOfStream;
        if (n > data_size) {
            r.interface.end += n - data_size;
            return data_size;
        }
        return n;
    }
};

/// `std.Io.Writer` over a TCP stream with `poll()`-enforced write timeouts.
const TimedWriter = struct {
    io: std.Io,
    stream: std.Io.net.Stream,
    interface: std.Io.Writer,
    write_ms: u32 = write_timeout_ms,

    fn init(stream: std.Io.net.Stream, io: std.Io, buffer: []u8) TimedWriter {
        return .{
            .io = io,
            .stream = stream,
            .interface = .{
                .vtable = &.{
                    .drain = drain,
                },
                .buffer = buffer,
            },
        };
    }

    fn drain(io_w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const w: *TimedWriter = @alignCast(@fieldParentPtr("interface", io_w));
        waitFd(w.stream.socket.handle, std.posix.POLL.OUT, @intCast(w.write_ms)) catch return error.WriteFailed;
        const result = w.io.operate(.{ .net_write = .{
            .socket_handle = w.stream.socket.handle,
            .header = io_w.buffered(),
            .data = data,
            .splat = splat,
            .control = &.{},
        } }) catch return error.WriteFailed;
        const n = result.net_write catch return error.WriteFailed;
        return io_w.consume(n);
    }
};

fn handleConnection(shared: *Shared, stream: std.Io.net.Stream) void {
    const io = shared.io;
    defer _ = shared.active_connections.fetchSub(1, .acq_rel);
    defer stream.close(io);

    var recv_buf: [16 * 1024]u8 = undefined;
    var send_buf: [16 * 1024]u8 = undefined;
    var sr = TimedReader.init(stream, io, &recv_buf);
    var sw = TimedWriter.init(stream, io, &send_buf);
    var server = std.http.Server.init(&sr.interface, &sw.interface);

    while (server.reader.state == .ready) {
        sr.beginIdle();
        var req = server.receiveHead() catch return;
        sr.ensureRequestDeadline();
        const keep_alive = handleRequest(shared, &req) catch return;
        // Explicitly exit when keep-alive is disabled: std.http.Server's
        // discardBody() leaves reader.state == .ready after a consumed POST
        // body even when sending `connection: close`, which otherwise hangs
        // HTTP/1.0 and Connection: close clients until timeout.
        if (!keep_alive) return;
    }
}

/// Pure routing decision: what to do with a request, given its method,
/// raw target (query string still attached), and secret verifier.
const Route = enum {
    healthz,
    mcp,
    method_not_allowed_healthz,
    method_not_allowed_mcp,
    not_found,
};

fn route(method: std.http.Method, target: []const u8, verifier: *const SecretVerifier) Route {
    const path = target[0 .. std.mem.findScalar(u8, target, '?') orelse target.len];
    if (std.mem.eql(u8, path, "/healthz")) {
        return switch (method) {
            .GET, .HEAD => .healthz,
            else => .method_not_allowed_healthz,
        };
    }
    if (std.mem.startsWith(u8, path, "/mcp/")) {
        // A wrong secret is a 404, not a 403: no oracle for path probing.
        if (!verifier.matches(path["/mcp/".len..])) return .not_found;
        if (method != .POST) return .method_not_allowed_mcp;
        return .mcp;
    }
    return .not_found;
}

/// MCP Streamable HTTP requires `Content-Type: application/json` (optional
/// parameters such as `; charset=utf-8` are permitted per RFC 9110).
fn isJsonContentType(raw: ?[]const u8) bool {
    const ct = raw orelse return false;
    const semi = std.mem.findScalar(u8, ct, ';') orelse ct.len;
    const media = std.mem.trim(u8, ct[0..semi], " \t");
    return std.ascii.eqlIgnoreCase(media, "application/json");
}

fn respondClose(
    req: *std.http.Server.Request,
    status: std.http.Status,
    headers: []const std.http.Header,
) !bool {
    // Suppress automatic `100 Continue` (or Expect validation failure) on
    // immediate error/rejection responses.
    req.head.expect = null;
    try req.respond("", .{
        .status = status,
        .keep_alive = false,
        .extra_headers = headers,
    });
    return false;
}

/// Handle a single request; returns whether the connection should stay open.
fn handleRequest(shared: *Shared, req: *std.http.Server.Request) !bool {
    const client_keep_alive = req.head.keep_alive;

    switch (route(req.head.method, req.head.target, &shared.verifier)) {
        .healthz => {
            try req.respond("ok\n", .{
                .keep_alive = client_keep_alive,
                .extra_headers = &security_headers,
            });
            return client_keep_alive;
        },
        .not_found => return respondClose(req, .not_found, &security_headers),
        .method_not_allowed_healthz => return respondClose(req, .method_not_allowed, &allow_get_head_headers),
        .method_not_allowed_mcp => return respondClose(req, .method_not_allowed, &allow_post_headers),
        .mcp => {},
    }

    // Reject unsupported encodings, non-JSON Content-Type, unframed bodies,
    // and oversized Content-Length BEFORE sending 100-continue or allocating.
    if (req.head.transfer_compression != .identity) {
        return respondClose(req, .unsupported_media_type, &security_headers);
    }
    if (!isJsonContentType(req.head.content_type)) {
        return respondClose(req, .unsupported_media_type, &security_headers);
    }
    if (req.head.transfer_encoding == .none and req.head.content_length == null) {
        return respondClose(req, .length_required, &security_headers);
    }
    if (req.head.content_length) |len| {
        if (len > max_body_bytes) {
            return respondClose(req, .payload_too_large, &security_headers);
        }
    }

    var arena_state = std.heap.ArenaAllocator.init(shared.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var transfer_buf: [8 * 1024]u8 = undefined;
    const body_reader = try req.readerExpectContinue(&transfer_buf);
    const body = body_reader.allocRemaining(arena, .limited(max_body_bytes)) catch |err| switch (err) {
        error.StreamTooLong => return respondClose(req, .payload_too_large, &security_headers),
        error.OutOfMemory => return respondClose(req, .internal_server_error, &security_headers),
        error.ReadFailed => return err,
    };

    const result = mcp.handle(arena, shared.io, shared.db, &shared.db_lock, body) catch {
        return respondClose(req, .internal_server_error, &security_headers);
    };

    const resp_headers: []const std.http.Header = if (result.body.len > 0)
        &json_security_headers
    else
        &security_headers;

    try req.respond(result.body, .{
        .status = result.status,
        .keep_alive = client_keep_alive,
        .extra_headers = resp_headers,
    });
    return client_keep_alive;
}

// --- tests --------------------------------------------------------------

test "SecretVerifier constant-time matches exact secret" {
    const v = SecretVerifier.init(std.testing.io, "sixteen-byte-key");
    try std.testing.expect(v.matches("sixteen-byte-key"));
    try std.testing.expect(!v.matches("sixteen-byte-kez"));
    try std.testing.expect(!v.matches("sixteen-byte-ke"));
    try std.testing.expect(!v.matches("sixteen-byte-key-extra"));
    try std.testing.expect(!v.matches(""));
}

test "isJsonContentType matches RFC 9110 application/json media types" {
    try std.testing.expect(isJsonContentType("application/json"));
    try std.testing.expect(isJsonContentType("Application/JSON"));
    try std.testing.expect(isJsonContentType("application/json; charset=utf-8"));
    try std.testing.expect(isJsonContentType(" application/json ; charset=utf-8 "));
    try std.testing.expect(!isJsonContentType(null));
    try std.testing.expect(!isJsonContentType(""));
    try std.testing.expect(!isJsonContentType("text/plain"));
    try std.testing.expect(!isJsonContentType("application/x-www-form-urlencoded"));
    try std.testing.expect(!isJsonContentType("application/json-patch+json"));
}

test "route dispatch table" {
    const v = SecretVerifier.init(std.testing.io, "sixteen-byte-key");
    const cases = [_]struct { method: std.http.Method, target: []const u8, want: Route }{
        .{ .method = .GET, .target = "/healthz", .want = .healthz },
        .{ .method = .HEAD, .target = "/healthz", .want = .healthz },
        .{ .method = .POST, .target = "/healthz", .want = .method_not_allowed_healthz },
        // Query strings are stripped before matching.
        .{ .method = .GET, .target = "/healthz?probe=1", .want = .healthz },
        .{ .method = .POST, .target = "/mcp/sixteen-byte-key", .want = .mcp },
        .{ .method = .POST, .target = "/mcp/sixteen-byte-key?x=1", .want = .mcp },
        // Wrong or missing secret is indistinguishable from a missing route.
        .{ .method = .POST, .target = "/mcp/wrong-secret-here", .want = .not_found },
        .{ .method = .POST, .target = "/mcp/", .want = .not_found },
        .{ .method = .POST, .target = "/mcp", .want = .not_found },
        // Extra path segments must not match: the compare is exact.
        .{ .method = .POST, .target = "/mcp/sixteen-byte-key/extra", .want = .not_found },
        // Right secret, wrong method.
        .{ .method = .GET, .target = "/mcp/sixteen-byte-key", .want = .method_not_allowed_mcp },
        .{ .method = .DELETE, .target = "/mcp/sixteen-byte-key", .want = .method_not_allowed_mcp },
        .{ .method = .GET, .target = "/", .want = .not_found },
        .{ .method = .POST, .target = "/", .want = .not_found },
        .{ .method = .GET, .target = "/favicon.ico", .want = .not_found },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.want, route(case.method, case.target, &v));
    }
}

test "tryAcquireSlot respects max_connections cap" {
    var active: std.atomic.Value(u32) = .init(0);
    for (0..max_connections) |_| {
        try std.testing.expect(tryAcquireSlot(&active));
    }
    try std.testing.expect(!tryAcquireSlot(&active));
    try std.testing.expectEqual(max_connections, active.load(.monotonic));
}
