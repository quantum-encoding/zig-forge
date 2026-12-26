# Audit, 26 December 2026

By a Claude session that did not write the library, against `d7467cf0`, on Debian 12 (x86_64), with Zig 0.17.0 and the forge's patches. No person has reviewed it.

## Read

All of `src/`. What was found went through every file, so most of it is written anew.

## Found and mended

| Where | What |
|---|---|
| `lib.zig` | One client at a time and no time limits: one that sent nothing held up all others. |
| `parser.zig` | After each piece of a header the whole was searched again: 15 MB of header took 8 s of processor. |
| `parser.zig` | Requests that two readers can read differently went on: chunks under HTTP/1.0, blanks before the colon, two hosts, words after the version. No server of the seven below was led astray by them. |
| `router.zig` | `/x/../admin`, `/%61dmin` and `//admin` did not match a route for `/admin`, but a backend may take them for it. |
| `lib.zig` | `X-Forwarded-For` of the client's own, and headers that `Connection` names, reached the backend. |
| `lib.zig` | `Expect: 100-continue` was never answered. Unknown methods were sent on as `UNKNOWN`. A 101 was passed through and left the connection to the client. |
| `backend.zig` | A backend that had failed got no requests ever again. Weights were read and not used. |
| `middleware/`, `wasm/`, `loadbalancer.zig` | Removed. The rate limit let everything pass, WebAssembly modules were not run but answered for with 200, and none of it was in the path of a request. So were the settings for TLS, which did nothing. |

Each is shown by a test in `src/` with its mutation, or by `tools/live.py`.

## Run

| What | How much | Result |
|---|---|---|
| `tools/smuggle.py`: broken and odd requests to nginx, Apache, Node, Go, gunicorn and uvicorn (h11, httptools) through the proxy, each followed by a clean one on the same connection | at least 1,468,615 requests, 543,455 reached a server | each clean one got its own answer |
| The same with a planted fault, a chunked body sent on without its length | | seen at once |
| `tools/h11_partner.py`: the same kinds of requests, read by h11 before and after the proxy | 138,939 requests, 60,176 went on | the same reading, but for the headers that the proxy sets; nothing went on that h11 refuses |
| `proxy-fuzz`: heads and paths from pieces, read again by a more lenient reader | 4,252,200,000 | no other framing, no `..` that comes out of a path decoded up to four times |
| `tools/live.py`: held and slow clients, slow and endless backends, 90 answers of 15 MiB at once, SIGTERM | | pass; 358 MiB at most |
| `tools/mutate.py` | 53 mutations | all red |

The fuzzer found, before the last version, that a path with a broken escape in its second decoding was not looked at again. `zig-lens --strict` has no gating finding.

The proxy refuses more than h11: 10 of 100 of these requests, for a method it doesn't pass on, a version other than 1.0 and 1.1, or a header with two readings.

## Who uses it

Nobody in this repository. `scripts/smoke/zig_reverse_proxy.sh` runs the program.

## Not looked at

- Speed. Each client has a thread and a connection for one request.
- The backends' own faults: what a request asks of them is theirs to refuse.
- macOS beyond a build, big-endian and 32-bit systems.
- A client that spreads over many addresses fills the 512 places. That is for a firewall.
