# Audit, 26 December 2026

By a Claude session that did not write the server, against `d7467cf0`, on Debian 12 (x86_64), with Zig 0.17.0 and the forge's patches. No person has reviewed it.

## Read

All of `src/` and `deploy/`.

## Found and mended

| Where | What |
|---|---|
| `main.zig` | The body of a GET, DELETE or OPTIONS was read as the next request, and so was the rest of a body that a handler had read in part. Behind a proxy that keeps its connections, answers then went to the wrong clients. |
| `main.zig` | No time limits: 64 silent connections took all places for good. |
| `main.zig` | SIGTERM was noticed only when the next client came. |
| `main.zig` | A `--host` that is no address meant all addresses. A port that could not be had ended the program with 0, which systemd takes for a wish. A second server could share the port unnoticed. |
| `wal.zig` | Reading stopped at the first damaged entry, and the next append wrote over the rest: a revoked token could be good again. The version was not looked at. Two servers could write to one log. |
| `wal.zig` | A failed append left its bytes, and was followed by others even if the disk had refused to sync. |
| `store.zig` | Rows that could not be read were left out in silence, revocations among them. A token inserted twice lost its revocation. |
| `store.zig` | `upTo` with a large number marked all later events as seen. |
| `pipeline.zig` | With a clock that is not set, any request with a login ended a safe build, and let expired tokens in with others. Now 503. Its test compared a constant with itself. |
| `notifications.zig` | With a login, `Expect: 100-continue` and a chunk of 2^64-1 bytes each ended a safe build. Chunks are refused now with 411: `std` also reads their sizes with digits up to Z. |

Shown by running the old program: the first three, the shared port, the host, the revoked token, the version, and the two that end a safe build in `notifications.zig`. The others were found by reading. Each has a test in `src/` with its mutation, or a line in `tools/live.py`.

## Run

| What | How much | Result |
|---|---|---|
| nginx with one kept connection in front: a request with a body, then a clean one | 150 times | each clean one gets its own answer. Before: 100 did not |
| `tools/live.py`: requests put together from pieces, straight with h11 as the partner, and through nginx with a clean one after each | 284,295 each way | never more requests than h11 sees, and never another's answer |
| `tools/live.py`: held and slow connections, `kill -9`, half an entry, a damaged one, a second server, SIGTERM | | pass |
| A log written in Python, with tokens that are good, revoked and expired, and 70 events | | read as meant |
| `toItem` and `toISOString` of the TypeScript reference | in `zig build test` | pass |
| `tools/mutate.py` | 54 mutations | all red |

`zig-lens --strict` has no gating finding.

## Who uses it

Nobody. `scripts/smoke/jesternet-server.sh` runs it.

## Not looked at

- What isn't there yet: git over HTTP, tokens and their issue, sessions, the stream of events. Bodies of git will need other limits than these.
- Strings longer than their field are cut (`FixedString`). Nothing issues tokens yet. Whoever does has to make a row's fields with `repoPattern`, `userHandle` and `publicId` (`src/auth/tokens.zig`), which refuse what has no room; `insertToken` takes any row. A row without a pattern matches no repository. An event's repository (128 bytes) and title (256) are cut.
- Power cuts, beyond files made to look like them.
- The reference's conformance suite.
- 204 answers carry `content-length: 0`, which RFC 9110 §8.6 forbids. nginx takes it. It comes from `std.http.Server`.
- `deploy/setup.sh` and the unit were read, not run.
