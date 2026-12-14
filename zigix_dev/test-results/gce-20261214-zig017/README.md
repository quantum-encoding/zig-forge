# Zigix GCE Acceptance Test Results — 2026-12-14, Zig 0.17 build

Captured by `tools/gce-acceptance-test.sh` against the tree ported to build on
both Zig 0.16 and 0.17, built with Zig 0.17.0 on a workstation
(`tools/gce-image-test.sh --local`). Compare with `../gce-20261214/`, the same
day's run of the unported tree built with Zig 0.16.0 on the same machine shapes.

| | arm64 | x86_64 |
|---|---|---|
| Machine | c4a-standard-4 (Neoverse-V2, Axion) | c4d-standard-4 (AMD Turin) |
| Image | zigix-arm64-20261214-194941 | zigix-x86-20261214-195135 |
| CPUs online | 4 | 4 |
| filesystem tests | 22/22 | 22/22 |
| ext4 tests | 8/8 | 8/8 |
| gvnic queues | TX=4 RX=4 | TX=4 RX=4 |
| loopback TCP (127.0.0.1) | PASS | PASS |
| reached login | yes | yes |
| boot faults | 0 | 0 |
| HTTP sequential | 30/30 | 30/30 |
| HTTP concurrent 5x8 | 23/40 | 29/40 |
| HTTP post-burst | 10/10 | 10/10 |
| HTTP post-reap(30s) | 10/10 | 10/10 |
| 90s sustained hammer | 604/1152 | 760/1128 |
| faults after load | 0 | 0 |
| verdict | PASS | PASS |

The arm64 image includes `zsshd`, which compiles again. Nothing here exercises it.

> **Correction (2026-12-14):** the concurrent and hammer figures above
> under-report. The script counted probes that finished at the same moment as
> failures, so how many of these requests really failed is not known.
> Sequential, post-burst and post-reap figures are unaffected.
