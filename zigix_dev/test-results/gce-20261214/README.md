# Zigix GCE Acceptance Test Results — 2026-12-14

Captured by `tools/gce-acceptance-test.sh` against `main` at `2cf1dd8` (the
2026-07-18 tree), rebuilt from scratch on a workstation with
`tools/gce-image-test.sh --local` and Zig 0.16.0. No build machine was used.

| | arm64 | x86_64 |
|---|---|---|
| Machine | c4a-standard-4 (Neoverse-V2, Axion) | c4d-standard-4 (AMD Turin) |
| Image | zigix-arm64-20261214-194407 | zigix-x86-20261214-194631 |
| CPUs online | 4 | 4 |
| filesystem tests | 22/22 | 22/22 |
| ext4 tests | 8/8 | 8/8 |
| gvnic queues | TX=4 RX=4 | TX=4 RX=4 |
| loopback TCP (127.0.0.1) | PASS | PASS |
| reached login | yes | yes |
| boot faults | 0 | 0 |
| HTTP sequential | 30/30 | 29/30 |
| HTTP concurrent 5x8 | 21/40 | 26/40 |
| HTTP post-burst | 10/10 | 10/10 |
| HTTP post-reap(30s) | 9/10 | 10/10 |
| 90s sustained hammer | 632/1128 | 574/932 |
| faults after load | 0 | 0 |
| verdict | PASS | PASS |

Both VMs in europe-west4-a, gVNIC, 100 GB hyperdisk-balanced. The 2026-07-18
results in `../gce/` used the same arm64 shape and a c3-highcpu-4 for x86_64.

The arm64 image has no `zsshd`: it does not compile at this commit and the
image script skipped it without reporting.

> **Correction (2026-12-14):** the concurrent and hammer figures above
> under-report. The script counted probes that finished at the same moment as
> failures, so how many of these requests really failed is not known.
> Sequential, post-burst and post-reap figures are unaffected.
