//! Thin wrapper over the DuckDB C API (v2.0.x).
//!
//! `Db` owns the `duckdb_database` handle (hardened with external access
//! disabled and configuration locked) plus a primary `Conn` for startup
//! migrations and single-threaded tests. Call `db.connect()` to open
//! independent `duckdb_connection`s for concurrent reader threads.
//!
//! Uses the materialized value API (`duckdb_value_varchar` & co) which
//! ships in DuckDB 2.0's C API; result sets here are tiny (<= 100 rows)
//! and all DuckDB C calls remain isolated in this file.

const std = @import("std");
const c = @import("duckdb_c");

pub const schema_sql: [:0]const u8 = @embedFile("schema.sql");

pub const DbError = error{DuckDb} || std.mem.Allocator.Error;

pub const Param = union(enum) {
    text: []const u8,
    int: i64,
    float: f64,
    nul,
};

/// A fully materialized result set. All cell values are arena-owned strings
/// (DuckDB stringifies every type, including dates and numbers); SQL NULL is
/// a null cell.
pub const Rows = struct {
    columns: []const []const u8,
    cells: []const ?[]const u8,
    row_count: usize,
    col_count: usize,

    pub const empty: Rows = .{ .columns = &.{}, .cells = &.{}, .row_count = 0, .col_count = 0 };

    pub fn colIndex(self: Rows, name: []const u8) ?usize {
        for (self.columns, 0..) |col_name, i| {
            if (std.mem.eql(u8, col_name, name)) return i;
        }
        return null;
    }

    pub fn get(self: Rows, row: usize, name: []const u8) ?[]const u8 {
        const ci = self.colIndex(name) orelse std.debug.panic("unknown column: {s}", .{name});
        return self.cells[row * self.col_count + ci];
    }

    pub fn getInt(self: Rows, row: usize, name: []const u8) ?i64 {
        const s = self.get(row, name) orelse return null;
        return std.fmt.parseInt(i64, s, 10) catch null;
    }

    pub fn getFloat(self: Rows, row: usize, name: []const u8) ?f64 {
        const s = self.get(row, name) orelse return null;
        return std.fmt.parseFloat(f64, s) catch null;
    }
};

pub fn libraryVersion() []const u8 {
    const v = c.duckdb_library_version();
    return if (v != null) std.mem.span(v) else "unknown";
}

/// An independent DuckDB connection with its own error buffer.
/// Not safe to share concurrently across threads without synchronization;
/// open one per concurrent worker via `Db.connect()`.
pub const Conn = struct {
    conn: c.duckdb_connection,
    err_buf: [1024]u8 = undefined,
    err_len: usize = 0,

    pub fn close(self: *Conn) void {
        c.duckdb_disconnect(&self.conn);
    }

    pub fn lastError(self: *const Conn) []const u8 {
        return self.err_buf[0..self.err_len];
    }

    fn setError(self: *Conn, msg: []const u8) void {
        const n = @min(msg.len, self.err_buf.len);
        @memcpy(self.err_buf[0..n], msg[0..n]);
        self.err_len = n;
    }

    fn setErrorC(self: *Conn, msg: [*c]const u8) void {
        self.setError(if (msg != null) std.mem.span(msg) else "unknown duckdb error");
    }

    /// Execute one or more statements, discarding any result rows.
    pub fn exec(self: *Conn, sql: [:0]const u8) DbError!void {
        var result: c.duckdb_result = undefined;
        if (c.duckdb_query(self.conn, sql.ptr, &result) != c.DuckDBSuccess) {
            self.setErrorC(c.duckdb_result_error(&result));
            c.duckdb_destroy_result(&result);
            return error.DuckDb;
        }
        c.duckdb_destroy_result(&result);
    }

    /// Execute a single (optionally parameterized) statement and materialize
    /// the result into `arena`.
    pub fn query(self: *Conn, arena: std.mem.Allocator, sql: []const u8, params: []const Param) DbError!Rows {
        const sql_z = try arena.dupeSentinel(u8, sql, 0);
        var result: c.duckdb_result = undefined;

        if (params.len == 0) {
            if (c.duckdb_query(self.conn, sql_z.ptr, &result) != c.DuckDBSuccess) {
                self.setErrorC(c.duckdb_result_error(&result));
                c.duckdb_destroy_result(&result);
                return error.DuckDb;
            }
        } else {
            var stmt: c.duckdb_prepared_statement = null;
            if (c.duckdb_prepare(self.conn, sql_z.ptr, &stmt) != c.DuckDBSuccess) {
                self.setErrorC(c.duckdb_prepare_error(stmt));
                c.duckdb_destroy_prepare(&stmt);
                return error.DuckDb;
            }
            defer c.duckdb_destroy_prepare(&stmt);

            for (params, 0..) |p, i| {
                const idx: c.idx_t = @intCast(i + 1);
                const state = switch (p) {
                    .text => |t| c.duckdb_bind_varchar_length(stmt, idx, t.ptr, @intCast(t.len)),
                    .int => |v| c.duckdb_bind_int64(stmt, idx, v),
                    .float => |v| c.duckdb_bind_double(stmt, idx, v),
                    .nul => c.duckdb_bind_null(stmt, idx),
                };
                if (state != c.DuckDBSuccess) {
                    self.setError("failed to bind parameter");
                    return error.DuckDb;
                }
            }

            if (c.duckdb_execute_prepared(stmt, &result) != c.DuckDBSuccess) {
                self.setErrorC(c.duckdb_result_error(&result));
                c.duckdb_destroy_result(&result);
                return error.DuckDb;
            }
        }
        defer c.duckdb_destroy_result(&result);

        const col_count: usize = @intCast(c.duckdb_column_count(&result));
        const row_count: usize = @intCast(c.duckdb_row_count(&result));

        const columns = try arena.alloc([]const u8, col_count);
        for (columns, 0..) |*name, ci| {
            const c_name = c.duckdb_column_name(&result, @intCast(ci));
            name.* = try arena.dupe(u8, if (c_name != null) std.mem.span(c_name) else "");
        }

        const cells = try arena.alloc(?[]const u8, col_count * row_count);
        for (0..row_count) |ri| {
            for (0..col_count) |ci| {
                const cell = &cells[ri * col_count + ci];
                if (c.duckdb_value_is_null(&result, @intCast(ci), @intCast(ri))) {
                    cell.* = null;
                    continue;
                }
                const v = c.duckdb_value_varchar(&result, @intCast(ci), @intCast(ri));
                if (v == null) {
                    cell.* = null;
                    continue;
                }
                cell.* = arena.dupe(u8, std.mem.span(v)) catch |err| {
                    c.duckdb_free(v);
                    return err;
                };
                c.duckdb_free(v);
            }
        }

        return .{ .columns = columns, .cells = cells, .row_count = row_count, .col_count = col_count };
    }
};

pub const Db = struct {
    db: c.duckdb_database,
    conn: Conn,

    pub fn open(path: [:0]const u8) DbError!Db {
        var cfg: c.duckdb_config = null;
        if (c.duckdb_create_config(&cfg) != c.DuckDBSuccess) return error.DuckDb;
        defer c.duckdb_destroy_config(&cfg);

        // Defense-in-depth: prevent SQL queries from reading arbitrary host
        // files, loading unsigned extensions, or relaxing settings at runtime.
        const hardened_opts = [_]struct { [*:0]const u8, [*:0]const u8 }{
            .{ "allow_unsigned_extensions", "false" },
            .{ "enable_external_access", "false" },
            .{ "lock_configuration", "true" },
        };
        for (hardened_opts) |opt| {
            if (c.duckdb_set_config(cfg, opt[0], opt[1]) != c.DuckDBSuccess) {
                std.debug.print("duckdb config failed for {s}\n", .{opt[0]});
                return error.DuckDb;
            }
        }

        var db: c.duckdb_database = null;
        var err_msg: [*c]u8 = null;
        if (c.duckdb_open_ext(path.ptr, &db, cfg, &err_msg) != c.DuckDBSuccess) {
            if (err_msg != null) {
                std.debug.print("duckdb open failed: {s}\n", .{err_msg});
                c.duckdb_free(err_msg);
            }
            return error.DuckDb;
        }
        errdefer c.duckdb_close(&db);

        var conn: c.duckdb_connection = null;
        if (c.duckdb_connect(db, &conn) != c.DuckDBSuccess) return error.DuckDb;
        return .{ .db = db, .conn = .{ .conn = conn } };
    }

    pub fn close(self: *Db) void {
        self.conn.close();
        c.duckdb_close(&self.db);
    }

    /// Open a new independent connection to this database.
    pub fn connect(self: *const Db) DbError!Conn {
        var conn: c.duckdb_connection = null;
        if (c.duckdb_connect(self.db, &conn) != c.DuckDBSuccess) return error.DuckDb;
        return .{ .conn = conn };
    }

    pub fn lastError(self: *const Db) []const u8 {
        return self.conn.lastError();
    }

    pub fn exec(self: *Db, sql: [:0]const u8) DbError!void {
        return self.conn.exec(sql);
    }

    pub fn query(self: *Db, arena: std.mem.Allocator, sql: []const u8, params: []const Param) DbError!Rows {
        return self.conn.query(arena, sql, params);
    }
};

/// Create the schema (idempotent) and load the seed exactly once, inside a
/// transaction, when the grammar table is empty.
pub fn migrate(db: *Db, seed: [:0]const u8) DbError!void {
    try db.exec(schema_sql);

    var buf: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const rows = try db.query(fba.allocator(), "SELECT count(*) AS n FROM grammar_points", &.{});
    const n = rows.getInt(0, "n") orelse 0;
    if (n == 0) {
        try db.exec("BEGIN TRANSACTION");
        errdefer db.exec("ROLLBACK") catch {};
        try db.exec(seed);
        try db.exec("COMMIT");
    }
}

test "schema creates and round-trips data" {
    var db = try Db.open(":memory:");
    defer db.close();
    try db.exec(schema_sql);
    // Idempotency: running the schema twice must not fail.
    try db.exec(schema_sql);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    _ = try db.query(
        arena,
        "INSERT INTO grammar_points (id, pattern, meaning) VALUES (?, ?, ?)",
        &.{ .{ .int = 1 }, .{ .text = "〜んがために" }, .{ .text = "in order to (literary)" } },
    );

    const rows = try db.query(
        arena,
        "SELECT id, pattern, reading FROM grammar_points WHERE meaning ILIKE ?",
        &.{.{ .text = "%order%" }},
    );
    try std.testing.expectEqual(@as(usize, 1), rows.row_count);
    try std.testing.expectEqual(@as(i64, 1), rows.getInt(0, "id").?);
    try std.testing.expectEqualStrings("〜んがために", rows.get(0, "pattern").?);
    try std.testing.expect(rows.get(0, "reading") == null);
}

test "sequence ids start above seed range" {
    var db = try Db.open(":memory:");
    defer db.close();
    try db.exec(schema_sql);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const rows = try db.query(
        arena,
        "INSERT INTO grammar_points (pattern, meaning) VALUES ('x', 'y') RETURNING id",
        &.{},
    );
    try std.testing.expect(rows.getInt(0, "id").? >= 10001);
}

test "sql errors carry a message" {
    var db = try Db.open(":memory:");
    defer db.close();
    try std.testing.expectError(error.DuckDb, db.exec("SELECT nonsense FROM missing_table"));
    try std.testing.expect(db.lastError().len > 0);
}

test "param binding round-trips int, float, text, and null" {
    var db = try Db.open(":memory:");
    defer db.close();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const rows = try db.query(arena, "SELECT ? AS i, ? AS f, ? AS t, ? AS n", &.{
        .{ .int = -42 },
        .{ .float = 2.5 },
        .{ .text = "こんにちは" },
        .nul,
    });
    try std.testing.expectEqual(@as(i64, -42), rows.getInt(0, "i").?);
    try std.testing.expectEqual(@as(f64, 2.5), rows.getFloat(0, "f").?);
    try std.testing.expectEqualStrings("こんにちは", rows.get(0, "t").?);
    try std.testing.expect(rows.get(0, "n") == null);
}

test "hardened config disables external access and locks configuration" {
    var db = try Db.open(":memory:");
    defer db.close();

    // Reading arbitrary host files must be blocked by enable_external_access=false.
    try std.testing.expectError(error.DuckDb, db.exec("SELECT * FROM read_text('/etc/passwd')"));
    // Re-enabling it at runtime must be blocked by lock_configuration=true.
    try std.testing.expectError(error.DuckDb, db.exec("SET enable_external_access = true"));
}

test "duckdb library is v2.0.x and file-backed open works with hardened config" {
    try std.testing.expect(std.mem.startsWith(u8, libraryVersion(), "v2.0."));

    const tmp_path: [:0]const u8 = "/tmp/jlpt-db-hardened-test.duckdb";
    const tmp_wal = "/tmp/jlpt-db-hardened-test.duckdb.wal";
    std.Io.Dir.deleteFileAbsolute(std.testing.io, tmp_path) catch {};
    std.Io.Dir.deleteFileAbsolute(std.testing.io, tmp_wal) catch {};
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, tmp_path) catch {};
    defer std.Io.Dir.deleteFileAbsolute(std.testing.io, tmp_wal) catch {};

    var db = try Db.open(tmp_path);
    defer db.close();
    try db.exec(schema_sql);
}

test "concurrent reader connections query safely in parallel" {
    var db = try Db.open(":memory:");
    defer db.close();
    try db.exec(schema_sql);
    try db.exec("INSERT INTO grammar_points (id, pattern, meaning) VALUES (1, '〜ならでは', 'unique to');");

    const Worker = struct {
        fn run(d: *const Db, ok: *std.atomic.Value(u32)) void {
            var conn = d.connect() catch return;
            defer conn.close();
            var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena_state.deinit();
            for (0..20) |_| {
                const rows = conn.query(
                    arena_state.allocator(),
                    "SELECT pattern FROM grammar_points WHERE id = ?",
                    &.{.{ .int = 1 }},
                ) catch return;
                if (rows.row_count != 1) return;
            }
            _ = ok.fetchAdd(1, .monotonic);
        }
    };

    var ok_count: std.atomic.Value(u32) = .init(0);
    var threads: [6]std.Thread = undefined;
    for (&threads) |*t| {
        t.* = try std.Thread.spawn(.{}, Worker.run, .{ &db, &ok_count });
    }
    for (&threads) |*t| t.join();
    try std.testing.expectEqual(@as(u32, 6), ok_count.load(.monotonic));
}

test "colIndex misses return null; getInt on non-numeric text returns null" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var db = try Db.open(":memory:");
    defer db.close();
    const rows = try db.query(arena, "SELECT 'abc' AS s", &.{});
    try std.testing.expect(rows.colIndex("missing") == null);
    try std.testing.expect(rows.getInt(0, "s") == null);
    try std.testing.expect(rows.getFloat(0, "s") == null);
    try std.testing.expectEqual(@as(usize, 0), Rows.empty.row_count);
}

test "migrate seeds an empty database exactly once" {
    var db = try Db.open(":memory:");
    defer db.close();
    const seed: [:0]const u8 =
        \\INSERT INTO grammar_points (id, pattern, meaning) VALUES (1, 'x', 'y');
    ;
    try migrate(&db, seed);
    // A second migrate must be a no-op: the table is no longer empty.
    try migrate(&db, seed);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const rows = try db.query(arena_state.allocator(), "SELECT count(*) AS n FROM grammar_points", &.{});
    try std.testing.expectEqual(@as(i64, 1), rows.getInt(0, "n").?);
}

test "migrate rolls back a failing seed" {
    var db = try Db.open(":memory:");
    defer db.close();
    const bad_seed: [:0]const u8 =
        \\INSERT INTO grammar_points (id, pattern, meaning) VALUES (1, 'x', 'y');
        \\INSERT INTO no_such_table VALUES (1);
    ;
    try std.testing.expectError(error.DuckDb, migrate(&db, bad_seed));

    // The partial insert must not survive; a later migrate can still seed.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const rows = try db.query(arena_state.allocator(), "SELECT count(*) AS n FROM grammar_points", &.{});
    try std.testing.expectEqual(@as(i64, 0), rows.getInt(0, "n").?);
}
