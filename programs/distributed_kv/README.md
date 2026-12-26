# distributed_kv

**Unfinished and not for use: it does not keep what it is given.** Parts of a key-value store on Raft, in Zig,
which is being rebuilt.

## Status

- A single node accepts a `set` and never carries it out: nothing is ever committed.
- Several nodes do not work together: log entries are not sent, answers are not used, clients are not answered.
- The log is not written to the disk before an answer, and a log with a damaged end is not read.
- Nobody is asked who they are. `kv-server` therefore listens on 127.0.0.1 only.

## Platform

The `DistributedNode` runtime (tick loop, sleep) calls Linux syscalls directly via
`std.os.linux`, so running the server node is **Linux-only**. The library modules and
their unit tests build on other platforms, but the running server targets Linux.

## Build

Requires Zig 0.16.0.

```
zig build          # build the static library, kv-server, and kv-client
zig build test     # run the unit tests
zig build run      # run the KV server
zig build client   # run the KV client CLI
```

`zig build` produces:

- `distributed_kv` — a static library exposing the `raft`, `wal`, `kv`, `rpc`, and
  `client` modules plus the `DistributedNode` node wrapper (see `src/lib.zig`).
- `kv-server` — the server executable (`src/server.zig`).
- `kv-client` — the client CLI (`src/client_cli.zig`).

## Layout

| File | Purpose |
|---|---|
| `src/lib.zig` | Library root; re-exports modules and defines `DistributedNode`. |
| `src/raft.zig` | Raft consensus: leader election, log replication, terms. |
| `src/wal.zig` | Write-ahead log: segmented persistence and recovery. |
| `src/kv.zig` | Key-value state machine: set/delete/CAS, TTL expiry. |
| `src/rpc.zig` | RPC server/client and transport for cluster communication. |
| `src/client.zig` | Client library with connection pooling and failover. |
| `src/server.zig` | `kv-server` entry point. |
| `src/client_cli.zig` | `kv-client` CLI entry point. |
