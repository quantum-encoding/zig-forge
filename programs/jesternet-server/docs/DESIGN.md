# How jesternet-server is built

It is one process with one log. Entries that must not be lost (changes of refs, `commit.pushed` events) are on the disk
before the answer goes out; audit entries and counts are written in groups. Never start a second
process on the same log: nothing stops it, and the two would not know of each other.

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

## The log

`<data-dir>/wal.log`, for one server at a time. What a crash left of an unfinished entry is cut
off at the start. If a durable entry comes after a damaged one, the server does not start
(`WalCorrupt`): it could otherwise forget that a token was revoked. The file is then as it was.

[AUDIT.md](../AUDIT.md) has what was checked, and what wasn't. [MUTATIONS.md](../MUTATIONS.md) has what the tests notice.
