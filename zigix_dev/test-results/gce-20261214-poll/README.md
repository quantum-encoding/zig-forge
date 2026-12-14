# Zigix GCE Acceptance Test Results — 2026-12-14, real poll/select readiness

Captured by `tools/gce-acceptance-test.sh` against the tree in which `poll`,
`ppoll`, `select` and `pselect6` report real readiness and honour their
timeouts (x86_64), `ppoll` does so for sockets (aarch64), and aarch64 has
`getsockname`/`getpeername`. Built with Zig 0.16.0 on a workstation.

| | arm64 | x86_64 |
|---|---|---|
| Machine | c4a-standard-4 (Neoverse-V2, Axion) | c4d-standard-4 (AMD Turin) |
| CPUs online / user code ran on | 4 / 4 | 4 / 4 |
| filesystem tests | 22/22 | 22/22 |
| ext4 tests | 8/8 | 8/8 |
| SIMD state (`[fpu-test]`) | PASS 8/8 | PASS 8/8 |
| poll + sockets (`[poll-test]`) | PASS 14/14 | PASS 16/16 |
| loopback TCP (127.0.0.1) | PASS | PASS |
| HTTP sequential | 30/30 | 30/30 |
| HTTP concurrent 5x8 | 40/40 | 40/40 |
| HTTP post-burst / post-reap | 10/10, 10/10 | 10/10, 10/10 |
| 90s sustained hammer | 1038/1040 | 1171/1172 |
| faults after load | 0 | 0 |
| verdict | PASS | PASS |

arm64 runs two fewer poll checks: it has no `pselect6`.

The previous x86_64 kernel (8441fa6) scores 8/16 on `[poll-test]`: an empty
pipe and an idle listening socket were reported readable, timeouts were not
honoured, `pselect6` was missing and `nanosleep` returned an error after
sleeping.
