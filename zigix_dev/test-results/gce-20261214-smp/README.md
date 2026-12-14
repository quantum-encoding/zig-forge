# Zigix GCE Acceptance Test Results — 2026-12-14, every CPU scheduling on x86_64

Captured by `tools/gce-acceptance-test.sh` against the tree in which x86_64
runs user code on every CPU (one kernel lock, acknowledged TLB flushes,
reschedule IPI), built with Zig 0.16.0 on a workstation.

These are the first results taken with the corrected probe: earlier runs
under-reported the concurrent and hammer phases (see the notes in the other
result directories). Both phases are now pass/fail gates: concurrent >= 36/40
and hammer >= 95%.

| | arm64 | x86_64 |
|---|---|---|
| Machine | c4a-standard-4 (Neoverse-V2, Axion) | c4d-standard-4 (AMD Turin) |
| CPUs online | 4 | 4 |
| user code ran on (`[smp-spread]`) | 4 CPUs | 4 CPUs |
| filesystem tests | 22/22 | 22/22 |
| ext4 tests | 8/8 | 8/8 |
| SIMD state (`[fpu-test]`) | PASS 8/8 | PASS 8/8 |
| loopback TCP (127.0.0.1) | PASS | PASS |
| reached login | yes | yes |
| boot faults | 0 | 0 |
| HTTP sequential | 30/30 | 30/30 |
| HTTP concurrent 5x8 | 40/40 | 40/40 |
| HTTP post-burst | 10/10 | 10/10 |
| HTTP post-reap(30s) | 10/10 | 10/10 |
| 90s sustained hammer | 1020/1020 | 1027/1028 |
| faults after load | 0 | 0 |
| verdict | PASS | PASS |

x86_64 also took a 5 minute, 8-way run of the same probe: 4245/4248, 20/20
sequential afterwards, no fault lines on the serial console.
