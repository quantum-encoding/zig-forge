# Mutations

Each row breaks one check in the source; `red` means that `zig build test` then fails. Made by `tools/mutate.py` from `tools/mutations.json`, whose entries have the exact edits.

| File | Broken | Result |
|---|---|---|
| `src/head.zig` | two hosts | red |
| `src/head.zig` | no host | red |
| `src/head.zig` | two logins | red |
| `src/head.zig` | two lengths, or a length and chunks | red |
| `src/head.zig` | chunks under HTTP/1.0 | red |
| `src/head.zig` | other codings | red |
| `src/head.zig` | lengths that are no number | red |
| `src/head.zig` | lengths of any size | red |
| `src/head.zig` | characters in names | red |
| `src/head.zig` | characters in values | red |
| `src/head.zig` | characters in the target | red |
| `src/head.zig` | words after the version | red |
| `src/head.zig` | targets of another form | red |
| `src/head.zig` | a line without a colon | red |
| `src/server.zig` | the head is not checked | red |
| `src/server.zig` | the connection stays after an unread body | red |
| `src/server.zig` | no length is no body | red |
| `src/server.zig` | any expectation | red |
| `src/server.zig` | the client is asked for a body that nobody reads | red |
| `src/server.zig` | no time limits | red (does not end) |
| `src/server.zig` | no time limit after the head | red |
| `src/server.zig` | stopping waits for the idle | red |
| `src/server.zig` | places are not given back | red |
| `src/server.zig` | any number of requests | red |
| `src/server.zig` | two servers on a port | red |
| `src/store/wal.zig` | two servers on a log | red |
| `src/store/wal.zig` | any version of the file | red |
| `src/store/wal.zig` | entries without data | red |
| `src/store/wal.zig` | payloads of any size | red |
| `src/store/wal.zig` | empty payloads | red |
| `src/store/wal.zig` | damage in the middle | red |
| `src/store/wal.zig` | damage before what may be lost | red |
| `src/store/wal.zig` | the unfinished entry stays | red |
| `src/store/wal.zig` | no checksum | red |
| `src/store/wal.zig` | entries of a later version | red |
| `src/store/wal.zig` | a failed append leaves its bytes | red |
| `src/store/wal.zig` | the log goes on after a failed sync | red |
| `src/store/store.zig` | a token twice | red |
| `src/store/store.zig` | seen before it is there | red |
| `src/store/store.zig` | revoked only once written | red |
| `src/store/store.zig` | a token row that can't be read | red |
| `src/store/store.zig` | a revocation that can't be read | red |
| `src/store/store.zig` | an event that can't be read | red |
| `src/store/store.zig` | a seen mark that can't be read | red |
| `src/auth/pipeline.zig` | any clock | red |
| `src/auth/pipeline.zig` | revoked tokens | red |
| `src/auth/pipeline.zig` | expired tokens | red |
| `src/auth/pipeline.zig` | reading without the scope | red |
| `src/auth/pipeline.zig` | writing without the scope | red |
| `src/server.zig` | the connection stays after part of a body | red |
| `src/head.zig` | chunks | red |
| `src/head.zig` | HTTP/1.0 kept open | red |
| `src/head.zig` | Connection: close among others | red |
| `src/server.zig` | the end of the connection as `std` sees it | red |
| `src/auth/tokens.zig` | a token row's field that has no room | red |
| `src/auth/tokens.zig` | a token row's field one byte too long | red |
| `src/auth/tokens.zig` | a token row's empty field | red |
