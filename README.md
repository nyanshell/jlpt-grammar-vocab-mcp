# jlpt-grammar-mcp

A remote [MCP](https://modelcontextprotocol.io/) server for JLPT **N1** study, written in
[Zig](https://ziglang.org/) with [DuckDB](https://duckdb.org/) storage. Connect it to
Claude as a [custom connector](https://support.claude.com/en/articles/11175166-get-started-with-custom-connectors-using-remote-mcp)
and Claude can look up N1 grammar and vocabulary, quiz you, and track your progress
with SM-2 spaced repetition — all persisted in a single-user DuckDB file.

Ships seeded with 92 canonical N1 grammar points (formation, nuance, register, and
example sentences with kana readings) and 50 N1 vocabulary entries. Claude can grow
the database over time through the `add_*` / `update_*` tools.

## Tools

| Tool | Purpose |
|---|---|
| `search_grammar` / `get_grammar` / `list_grammar` | Find and read grammar points (with examples and SRS state) |
| `search_vocab` / `list_vocab` | Find and browse vocabulary |
| `add_grammar` / `update_grammar` / `add_example` | Grow and refine grammar content |
| `add_vocab` / `update_vocab` | Grow vocabulary content |
| `get_due_reviews` | Items due for review today, plus a few never-studied items; filterable to grammar or vocab only |
| `record_review` | Record a review result (quality 0–5) and reschedule with SM-2 |
| `get_review_history` | Past quiz/flashcard results, newest first; filter by type, item, lookback window, or failures only |
| `get_study_summary` | Progress counts, reviews today / this week, due counts |

## Protocol

Stateless MCP over the Streamable HTTP transport: `POST /mcp/<MCP_SECRET>` with
`Content-Type: application/json` and JSON-RPC 2.0 (`initialize`, `ping`,
`tools/list`, `tools/call`; notifications get `202 Accepted` with no body).
Supports protocol versions `2024-11-05`, `2025-03-26`, `2025-06-18`, and
`2025-11-25`. Responses are plain `application/json`; there are no SSE streams
and no sessions. `GET`/`HEAD /healthz` is the health check (`405` on other
methods). Wrong secrets or unknown paths return `404`; wrong methods on the
valid MCP path return `405`; missing/non-JSON `Content-Type` returns `415`;
unframed `POST` requests return `411`.

Authentication is the secret URL path: no OAuth. Secret verification uses a
per-process random HMAC-SHA256 key with constant-time digest comparison (hiding
both value and length). Origin checks are deliberately omitted; the secret path
is the access control, responses carry `Cache-Control: no-store`,
`X-Content-Type-Options: nosniff`, and `Referrer-Policy: no-referrer`, and TLS
is expected to be terminated by the reverse proxy in front of the server.

## Configuration

| Env var | Default | |
|---|---|---|
| `MCP_SECRET` | — | **Required**, ≥ 16 URL-safe printable ASCII chars (no `/`, `?`, `#`, `\`, or whitespace). Path segment of the MCP endpoint. |
| `PORT` | `8080` | Listen port. |
| `BIND_ADDR` | `0.0.0.0` | Listen address. |
| `DB_PATH` | `./data/jlpt.duckdb` | DuckDB database file (parent dir is created). |

Generate a secret with e.g. `openssl rand -hex 24`.

## Develop and test in Docker (recommended)

Targets Zig `0.18.0-dev.1385+f20d3fbca` and DuckDB `v2.0.1` (`duckdb-shared-libs-linux-amd64.tar.gz`,
fetched automatically via `build.zig.zon`). Use the isolated Docker dev
environment (`docker-compose.dev.yml`) so nothing is installed in `~/` and an
existing production container (`jlpt-mcp` on port `8109` / volume `jlpt-data`)
is never affected:

```sh
docker compose -f docker-compose.dev.yml build
docker compose -f docker-compose.dev.yml run --rm dev zig fmt --check build.zig src
docker compose -f docker-compose.dev.yml run --rm dev zig build
docker compose -f docker-compose.dev.yml run --rm dev zig build test
```

Run an isolated dev server on `127.0.0.1:18080` with an ephemeral tmpfs DB:

```sh
docker compose -f docker-compose.dev.yml run --rm --service-ports dev zig build run
```

Smoke test against the dev container:

```sh
curl http://127.0.0.1:18080/healthz
curl -X POST http://127.0.0.1:18080/mcp/dev-secret-not-for-production-012345 \
  -H 'content-type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'
```

If you have DuckDB installed system-wide, `-Dduckdb-lib-dir=/path/to/lib` overrides
the bundled dependency.

## Docker (production)

CI publishes the image to GHCR on every push to master (`latest` + `sha-*` tags)
and on `v*` git tags (semver tags):

```sh
docker pull ghcr.io/nyanshell/jlpt-grammar-vocab-mcp:latest
```

If the GHCR package is private, `docker login ghcr.io` with a token that has
`read:packages` first — or flip the package to public in its GitHub settings.

Or build locally and run with hardened container flags (bind to your WireGuard
IP rather than `0.0.0.0` so the plaintext port is not exposed to the LAN):

```sh
docker build -t jlpt-mcp-server .
docker run -d --name jlpt-mcp --restart unless-stopped \
  -p 10.6.0.7:8109:8080 \
  --read-only --tmpfs /tmp --cap-drop=ALL --security-opt=no-new-privileges:true \
  --log-opt max-size=10m --log-opt max-file=3 \
  -e MCP_SECRET=your-long-random-secret \
  -v jlpt-data:/data \
  jlpt-mcp-server
```

The image is multi-stage (verified Zig toolchain + build → slim Debian runtime
with `libduckdb.so`), runs as a non-root user (`uid 10001`), and stores the
database in the `/data` volume. Dev-build tarballs are eventually pruned from
`ziglang.org/builds`; if the download 404s, pass `--build-arg ZIG_URL=...` and
matching `--build-arg ZIG_SHA256=...` pointing at a community mirror such as
`https://pkg.hexops.org/zig/`.

## Upgrading DuckDB 1.5 → 2.0 (Backup & Migration)

DuckDB 2.0 introduces storage format v69 (it can read/write v1.5 files, but
once a file is created or migrated to v69, DuckDB 1.5 cannot open it). Always
back up before migrating:

```sh
# 1. Stop the running container so DuckDB flushes its WAL cleanly
docker stop jlpt-mcp

# 2. Back up and migrate jlpt-data/jlpt.duckdb to DuckDB v2.0.1 storage
#    (creates a verified timestamped archive in ./backups/ first, exports/re-imports
#    on an isolated copy, verifies all 6 table row counts + sequences, then swaps)
./deploy/backup-and-migrate-duckdb.sh migrate

# 3. Start the new container image (or roll back if needed):
#    ./deploy/backup-and-migrate-duckdb.sh restore ./backups/jlpt-data-<timestamp>.tar.gz
```

## Connecting Claude

1. Deploy the container behind HTTPS (a reverse proxy, Fly.io, Cloud Run, etc. —
   Claude requires TLS). An nginx vhost for a Cloudflare → VPS → WireGuard
   setup is provided in `deploy/jlpt-mcp.nginx.conf`.
2. In Claude: **Settings → Connectors → Add custom connector**, with URL
   `https://your-host/mcp/<MCP_SECRET>`. No OAuth configuration is needed.
3. Ask Claude to quiz you: it will call `get_due_reviews`, present items, and
   `record_review` your answers.

## Database schema

DuckDB file with idempotent DDL applied at startup (`src/schema.sql`); the seed
(`src/seed.sql`) loads in one transaction only when `grammar_points` is empty.
Seed rows use explicit ids 1..N while sequences start at 10001, so tool-inserted
rows never collide.

- `grammar_points` — pattern, reading, meaning, formation, nuance, register, level
- `grammar_examples` — Japanese / kana reading / English, FK to grammar
- `vocab` — word, reading, meaning, part of speech, level
- `learning_status` — per `(item_type, item_id)`: SM-2 ease factor, interval,
  repetitions, due date, derived status (`learning` / `review` / `mastered`)
- `review_history` — every review with quality and post-review state

Single user by design: no users table, no sessions.

## Engineering notes

- **Tests.** Following Zig convention there is no separate `tests/` directory:
  `test { ... }` blocks live next to the code they cover in each `src/*.zig`
  file, and `src/main.zig` imports every module so `zig build test` runs them
  all. Pure logic (SM-2, routing, JSON-RPC envelopes) is unit-tested directly;
  the DB layer, tool handlers, and MCP dispatch are integration-tested against
  an in-memory DuckDB (`:memory:`).
- **Concurrency & timeouts.** Each accepted connection runs on a bounded
  thread pool cap (`max_connections = 64`; excess connections get `503`), with
  `poll()`-enforced idle (15s), per-request read deadline (30s, defeating
  slowloris), and write (30s) timeouts. Non-DB MCP RPCs (`initialize`, `ping`,
  `tools/list`, notifications) run lock-free. Read tools acquire `std.Io.RwLock`
  shared with an independent per-request `duckdb_connection`, enabling true
  parallel reads; write tools acquire the lock exclusively to avoid MVCC
  conflicts.
- **Zig version pinning.** Targets Zig `0.18.0-dev.1385+f20d3fbca` (post-
  “Writergate” `std.Io` API: `main(init: std.process.Init)`, `std.Io.net`,
  `std.Io.RwLock`, `std.json.Stringify`, `addTranslateC` for `duckdb.h`). CI
  and the Dockerfile pin the exact same build with SHA-256 verification.
- **DuckDB 2.0 hardening.** `src/db.zig` opens DuckDB `v2.0.1` with
  `enable_external_access=false`, `allow_unsigned_extensions=false`, and
  `lock_configuration=true`, binds strings with `duckdb_bind_varchar_length`,
  and uses `contains(lower(...), lower(?))` in search handlers to avoid SQL
  `LIKE` wildcard abuse. It uses `duckdb_value_varchar` for materialized small
  result sets (`<= 100` rows), isolated to that one file.
- **Memory.** One arena per HTTP request; DuckDB C strings are duped into the
  arena and freed immediately. SM-2 math is pure Zig (`src/srs.zig`); all
  date/time arithmetic happens in SQL (`CURRENT_DATE + interval`), so the Zig
  code never touches a clock.
