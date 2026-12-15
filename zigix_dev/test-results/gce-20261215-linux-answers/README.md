# Zigix GCE Acceptance Test Results — 2026-12-15, the day's kernel work

Captured by `tools/gce-acceptance-test.sh` against commit `f7f0f09`: the
fixes found by comparing system calls with Linux (`userspace/zconform`), the
scheduler and socket wake-up fixes, the console as a terminal, and ext4
checksums kept current on write. Built with Zig 0.16.0 on a workstation;
images carry Mozilla's CA list, http_sentinel's three client binaries and
the self-tests of zig_db and zig_agent.

| | aarch64 (C4A, 4 vCPU) | x86_64 (C4D, 4 vCPU) |
|---|---|---|
| verdict | PASS | PASS |
| console as a tty (`[tty-test]`) | PASS 31/31 | PASS 31/31 |
| ext4 tests | [ext4-test] RESULTS: 8/8 ALL PASS | [ext4-test] RESULTS: 8/8 ALL PASS |
| syscalls as Linux answers (not gated) | 476/497 | 499/520 |
| zig_db / zig_agent self-tests | PASS / PASS | PASS / PASS |
| http_sentinel | PASS | PASS |
| 90 s request hammer | 1095/1096 | 1160/1160 |

The conformance scores are the ones measured under QEMU. What e2fsck says
about a filesystem these kernels wrote to was checked under QEMU only
(`../qemu-20261215-ext4-checksums/`), as was the repeat-boot measurement
of the scheduler fix (`docs/PRODUCTION_ROADMAP.md`, item 10).
