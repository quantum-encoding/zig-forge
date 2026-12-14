# Zigix GCE Acceptance Test Results

Captured by `tools/gce-acceptance-test.sh` against the two running GCE test
VMs, on the final full-parity `main` (MAX_CPUS 80, 32 KiB TCP window, gvnic
multi-queue, bootloader BSS fix, x86 argv fix). Both VMs booted from images
built on the shared Axion build machine; c4a-standard-4 (arm64 Neoverse-V2)
and c3-highcpu-4 (x86_64), both gVNIC, 100 GB hyperdisk.

## How to reproduce

```bash
# VM must be RUNNING and tagged 'zigix-test' (port-80 firewall rule)
tools/gce-acceptance-test.sh zigix-test-arm arm64   test-results/gce
tools/gce-acceptance-test.sh zigix-test-x86 x86_64  test-results/gce
```

Each run saves `<vm>-boot.log` (full serial console) and `<vm>-summary.txt`
(parsed self-tests + HTTP battery + sustained hammer + PASS/FAIL verdict) to
the output dir. Exit code is 0 on PASS.

The battery gates: reached `login:`, sequential ≥ 28/30, post-burst ≥ 8/10,
post-reap(30s) ≥ 8/10, and **zero** kernel faults after load. The concurrent
5×8 phase is not a gate — bursts are shed by the server's accept loop and the
gate is that recovery (post-burst / post-reap) is clean.

## Results summary — both PASS

| | arm64 (c4a) | x86_64 (c3) |
|---|---|---|
| CPUs online | 4 | 4 |
| filesystem tests | 22/22 | 22/22 |
| ext4 tests | 8/8 | 8/8 |
| gvnic queues | TX=4 RX=4 | TX=4 RX=4 |
| loopback TCP (127.0.0.1) | PASS | PASS |
| reached login | yes | yes |
| boot faults | 0 | 0 |
| HTTP sequential | 30/30 | 30/30 |
| HTTP post-burst | 10/10 | 10/10 |
| HTTP post-reap(30s) | 10/10 | 10/10 |
| 90s sustained hammer | 650/1060 | 634/956 |
| faults after load | 0 | 0 |
| **VERDICT** | **PASS** | **PASS** |

Both VMs pass every acceptance gate on real hardware: boot to a login prompt
with all filesystem self-tests green, run gvnic multi-queue, loopback TCP
works, HTTP serves with clean recovery after concurrent bursts, and they
survive 90 s of sustained concurrent load with zero kernel faults.
(Sustained-hammer counts are continuous 4-way load with no pauses — ~60–70%
is the server's accept throughput, not loss; every request either completes
200 or is cleanly shed and the connection reaper keeps the table healthy.)

## Finding caught & fixed by these tests

The first run flagged x86 loopback TCP as FAIL while arm passed. Root cause
was **not** TCP/loopback — the loopback delivery path was fine. `zcurl` on
x86 received no argv: its `_start` ran `and $-16,%rsp` (destroying the entry
RSP that points to argc per the SysV ABI) and then read args from an unset
`RBP` (omitted under ReleaseSmall), so it printed its usage message and never
connected. `zgrep` had the same class of bug. Both were fixed to preserve the
entry RSP in RDI before aligning — identical to the already-working `zsh`
`_start`. x86 loopback now PASSES (this run). The bug was latent because x86
`zcurl`/`zgrep` were never exercised until the GCE loopback test ran.

> **Correction (2026-12-14):** the concurrent and hammer figures above
> under-report. The script counted probes that finished at the same moment as
> failures, so how many of these requests really failed is not known.
> Sequential, post-burst and post-reap figures are unaffected.
