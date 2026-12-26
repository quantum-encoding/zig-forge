# jesternet-server

The Zig backend for jesternet, unfinished: of the contract that the TypeScript reference
(jesternet-astro) implements, it answers `GET /api/notifications/recent` and
`POST /api/notifications/seen`, and `501` for most of the rest.

## Status

**There:** connections with limits (`src/server.zig`), checked request heads
(`src/head.zig`), the router, authentication by token, the log and the store on it, and the
log of events with replay from `Last-Event-ID`.

Nothing in the program issues tokens yet. Without one in the log, every request that needs a
login gets 401.

**Not yet landed:** Layer A (source-adapter shim), Layer B (git
smart-HTTP), PRs, the SSE *stream* endpoint, and the commit-diff
endpoint all return `501` stubs. The git-correctness wrappers over
`zigit` (the `src/git/` tree below) and the `source`/`smart_http`/`prs`
handlers are **planned, not present** — no source file imports `zigit`
yet. These are marked *(planned)* in the Layout tree.

See `CONTRACT.md` and `CONFORMANCE.md` in the jesternet-astro repo
for the contract this server implements.

## Build

```
zig build         # exe at zig-out/bin/jesternet-server
zig build run     # build + run with current scaffold output
zig build test    # run module tests
```

## Layout

```
src/
├── main.zig          command line, store, way down
├── server.zig        connections, their limits and time limits
├── head.zig          what std.http.Server takes and a proxy may read differently
├── router.zig        path-dispatch, Response struct, SSE handled flag.
├── stream.zig        SSE chunked-response writer (lifted as-is).
├── auth/
│   ├── pipeline.zig  Bearer-PAT-or-session fail-closed gate.
│   └── tokens.zig    jnpat_<id>_<hex> + per-repo (owner,name) scope.
├── store/
│   ├── store.zig     mutex + in-memory + WAL pattern from AI server.
│   │                 Rows: refs, pull_requests, repos, sessions, events.
│   ├── wal.zig       Two append paths: durable-before-ack for ref
│   │                 updates + commit.pushed events; batched fsync
│   │                 for audit logs + metrics. See audit caveat-2.
│   └── types.zig     Row types matching scripts/schema.sql.
├── events.zig        Events table mounted on WAL primitive.
│                       insertEvent → durable seq;
│                       replayFrom(since) → SSE handler input.
├── git/              (planned) Thin wrappers over zigit — NOT PRESENT YET:
│   ├── objects.zig     byte-exact encoder (anchored to git mktree)
│   ├── pack.zig        parser + writer, OFS_DELTA, deltify cache
│   ├── refs.zig        decideRefUpdate state machine
│   ├── merge.zig       3-way merge with fabrication-refusal
│   ├── blame.zig
│   └── diff.zig
└── handlers/
    ├── source.zig         (planned) Layer A — POST /api/source/{method}
    ├── smart_http.zig     (planned) Layer B — info/refs, upload/receive-pack
    ├── prs.zig            (planned) Layer C — PRs (open/close/reopen/comment/merge)
    ├── notifications.zig  Layer C — recent + seen live; stream (SSE) is a 501 stub
    ├── settings.zig       Layer C — PATCH /api/repos/.../settings (401: session-only)
    ├── tokens.zig         Layer C — token CRUD (401: session-only)
    └── iso_timestamp.zig  toISOString() clone for event `at` fields
```

## Limits

| | |
|---|---|
| Connections at once | 64 (`--workers`), further ones are closed |
| For a request head | 10 s, 8 KiB |
| From there to the end of the answer | 30 s. `std` has no time limits, so `src/server.zig` ends what is late |
| Requests on a connection | 100. After a body that no handler read, and with HTTP/1.0, it is closed |
| Bodies | With `Content-Length` only. Chunks get 411: the parser for them in `std` is not strict enough. Pushes with git will need another |

No limit by address: behind a proxy all clients have one.

## The log

`<data-dir>/wal.log`, for one server at a time. What a crash left of an unfinished entry is cut
off at the start. If a durable entry comes after a damaged one, the server does not start
(`WalCorrupt`): it could otherwise forget that a token was revoked. The file is then as it was.

`AUDIT.md` has what was checked, and what wasn't. `MUTATIONS.md` has what the tests notice.

## Audit caveats (from ZIG_PORT_AUDIT.md)

1. **Single-process atomicity.** The mutex+WAL pattern gives
   serializability *within one process*. v1 is single-process; adding
   workers later is a correctness review, not a `--workers=N` flag.

2. **fsync-before-ack on ref updates and commit.pushed events.** Ack-
   before-fsync would lose acknowledged pushes on crash AND break
   the SSE durable-replay canary under crash. Two WAL paths:
   `appendDurable` (fsync before return) for the hot durable paths,
   `appendBatched` (background fsync) for audit logs + metrics.

3. **The shell carries the AI server's contract, not jesternet's.**
   Lift main.zig / router.zig / auth_pipeline.zig structure;
   re-examine every header, default, error shape against
   `CONTRACT.md`. CORS, JSON content-type, the `{error, message}`
   body shape (vs the AI server's `{error, kind}`) — all checked
   at graft time, not inherited.
