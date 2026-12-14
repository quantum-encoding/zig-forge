# Zigix — Path to a Real Kernel

Assessment of both targets (x86_64 reference + aarch64/Axion) against what it
takes to run production workloads, and a prioritized roadmap. Ratings:
**PRODUCTION / PARTIAL / PROTOTYPE / ABSENT**.

## Verdict

Both arches are **late-stage prototypes with real foundations** — genuine MMU,
CoW, preemptive scheduler, ext2/3/4 with journaling, a Reno TCP stack, UEFI/ACPI
boot. Neither is production. The gap is dominated by four themes, not missing
foundations:

1. **Kernel work is still serial on x86.** Both arches now run user code on
   every core (aarch64 since 2026-07-18, x86 since 2026-12-14), but x86 does
   it under one kernel lock.
2. **Security hardening is half-applied.** Key CPU protections are detected but
   not enforced; no ASLR/KASLR.
3. **Correctness holes** in `poll`/readiness, a few syscalls, and kernel-fault
   handling (any kernel fault is fatal).
4. **No CI / regression safety net.**

**Strategic note:** despite x86_64 being the nominal "reference," the
**aarch64/Axion port is the more mature line for the real target** — it boots and
self-tests on real hardware, has per-CPU runqueues + work-stealing, free
inner-shareable TLB shootdown, and PAN+BTI enabled. Recommend driving aarch64 to
"real kernel" first (fast GCE test loop already established), fixing x86's
concrete bugs in parallel, then bringing x86 to parity.

## Side-by-side maturity

| Dimension | x86_64 | aarch64 | Notes |
|---|---|---|---|
| SMP / multi-core | PARTIAL | PARTIAL | Both run user code on all cores (validated on 4). aarch64 has per-CPU runqueues + work-stealing; x86 serialises the kernel under one lock. |
| Memory management | PARTIAL | PARTIAL | CoW+demand paging both; no swap/OOM/KASLR either. x86 flushes other CPUs' TLBs by acknowledged IPI; aarch64's broadcast `tlbi` is architecturally cleaner. |
| Process / scheduler | PARTIAL | PARTIAL | Preemptive round-robin, no priorities/fairness on either. |
| Syscall ABI | PARTIAL | PARTIAL | Broad Linux ABI; both have stubs. `poll`/`select` readiness is real on both; aarch64 lacks `pselect6`. |
| Filesystem | PARTIAL | PARTIAL | Shared code; ext3 journal replay real; no fsck; crash-consistency unproven. |
| Networking | PARTIAL | PARTIAL | Shared TCP; no window scaling/SACK (64 KB ceiling); small buffers. |
| Security hardening | PARTIAL | PARTIAL | x86: no SMEP/SMAP/ASLR. aarch64: PAN+BTI on (ahead), but PAuth not enforced, weak ASLR, no KASLR, W+X allowed. |
| Interrupts & timers | PARTIAL | PARTIAL→PROD | aarch64 GICv3 per-CPU redistributor solid; x86 LAPIC per-CPU timers, clock from the TSC. |
| Drivers | PARTIAL | PARTIAL | Broad cloud coverage; thin error/recovery paths. |
| Stability / fault handling | PARTIAL | PARTIAL | Userspace faults isolated; **any kernel fault halts the CPU** on both. |
| Boot / platform | PARTIAL | PARTIAL→PROD | aarch64 boots on real Axion (best-validated); x86 boots on C4D (AMD Turin) and C3. |
| Testing / CI | PROTOTYPE | PARTIAL | Rich boot self-tests, but no regression CI on either. |

## Where each arch leads

**aarch64 ahead of x86_64:** free TLB shootdown (inner-shareable `tlbi ...is`,
no IPI); real per-CPU runqueues + work-stealing; PAN + BTI enabled by default;
RNDR entropy; UEFI + ACPI-above-4GB bring-up that works on Axion.

**x86_64 ahead of aarch64:** its AP-boot path (INIT/SIPI) is exercised more
broadly when MADT reports >1 CPU; shared fs/net code has had more runtime on
x86's stronger (TSO) memory model, so latent weak-ordering bugs are likelier to
bite aarch64 first.

## Concrete bugs found (fix first — small, high-leverage)

> **Status update (2026-07-18):** all three original Tier-0 items are resolved
> or were stale; the real Tier-0 bugs found (and fixed) by live SMP testing are
> listed below them.

- **[FIXED] x86_64 LAPIC MMIO not mapped → boot fault.** `lapic.init` now reads
  the base from `IA32_APIC_BASE` and maps it strong-uncacheable via the new
  `vmm.mapMmio` (nvme/gvnic BARs converted too). Verified: local QEMU x86 boot
  now reaches userspace (was: page fault at `CR2=...fee000f0`). No IOAPIC/HPET
  drivers exist yet — they must use `mapMmio` when added.
- **[STALE] aarch64 AP redistributor never woken.** Already implemented:
  `secondary_main` → `gic.initCpuInterface()` → `gicv3.initRedistributor()`
  (gic.zig:176). Verified on QEMU `-smp 2`: `[gicv3] CPU 1 redistributor at
  0x80c0000`, CPU 1 takes timer IRQs and steals work.
- **[STALE] aarch64 no interactive getty.** Already works: zinit spawns zlogin,
  blocking UART reads wake via RX IRQ/poll. Verified interactively on QEMU:
  login → zsh → commands run. (What WAS missing: Ctrl-C — see below.)

**Real Tier-0 bugs found by live 2-CPU testing (all fixed 2026-07-18):**

- **[FIXED] Concurrent execve corrupted process images.** `elf_hdr_buf` /
  `arg_buf` / `env_buf` were single file-scope globals; two CPUs exec'ing
  simultaneously interleaved them (observed: `/bin/zhttpd` loaded with
  zlogin's `e_entry`/phdrs → SIGILL EC=0 every boot). Now per-CPU
  (kernel is per-CPU non-preemptive, so no lock needed).
- **[FIXED] Cross-CPU steal of a parked process → two CPUs on one kernel
  stack.** `blockAndSchedule` parks the CPU on the blocked process's kernel
  stack; work-stealing could resume that process on another CPU (observed:
  EL1 EC=0 jump-to-garbage after stealing wait4-blocked zinit). Fixed with a
  kernel-stack parking claim (`Process.kstack_parked_cpu`): trySteal skips
  claimed processes, only the parking CPU may resume them, the reaper defers
  (leaks + logs) a claimed stack. Long-term fix: dedicated per-CPU idle
  stacks so blocked processes' stacks are never parked on at all.
- **[FIXED] trySteal starvation.** Required victim queue len >= 2, but len
  excludes the running process — a lone ready process starved whenever its
  home CPU was busy or wedged. Now steals at len >= 1.
- **[FIXED] Silent wedge on kernel sync-fault recursion.** If the vector's
  TrapFrame save faulted (bad SP), the CPU spun in the vector forever, DAIF
  masked, zero output. Now: `sync_depth` guard in the EL1 sync vector +
  per-CPU emergency stack + lock-free dump of the first fault's
  ELR/ESR/FAR (`emergencySyncHandler`).
- **[FIXED] No Ctrl-C/Ctrl-Z on aarch64 console.** x86 serial.zig intercepted
  0x03/0x1A → SIGINT/SIGTSTP to `fg_pgid`; the aarch64 UART port buffered
  them as data, so any blocking foreground command bricked the console.
  Ported the interception to `uart.rxInterrupt`.

## Goal-cycle results (2026-07-18 evening): all identified P0s fixed, validated on GCE

Final HTTP batteries on real hardware, everything merged (through the
net-phase-gate fix + zhttpd backlog 64):

| | sequential | concurrent 5×8 | post-burst | post-reap | serial panics |
|---|---|---|---|---|---|
| ARM (c4a-standard-4) | 30/30 | 14/40 | 10/10 | 10/10 | 0 |
| x86 (c3-standard-4) | 30/30 | 26/40 | 10/10 | 10/10 | 0 |

Sustained hammers: ARM 2139/2140 (3 min, 4-way) and 1209/1212 (2 min)
— 99.8-99.95%, instant recovery, zero faults. The concurrent-burst
shortfall in this table is not evidence of lost requests: until
2026-12-14 the battery script miscounted probes that completed at the
same moment (each wrote its status and its newline separately into one
pipe), so the concurrent column under-reports. Fixed this cycle: scheduler zombie stack/address-space
reuse (vacate protocol + idle stacks), execve per-CPU buffers (both
arches), page-cache lock + pin leak, gvnic async TX ring + 512-slot RX
with drop accounting, net phase gate on x86 (dual-consumer ring
corruption), TCP 1024 conns + reaper + honored backlog + port collision
checks, loopback TCP, tmpfs 17 MiB + aarch64 port, NVMe x86 batching,
DNS plumbing, MAX_CPUS 80, ext4 truncate, x86 linker .bss
materialization (116→12 MB kernel), and the sizing parity sweep
(mounts/futex/epoll/caches/processes/VMAs/FDs/signals-pending).

Remaining (next cycle, tracked in LIMITS_AUDIT): TCP window scaling +
per-bucket locks, gvnic multi-queue, net.poll claim-by-CAS
housekeeping, UEFI-map-driven PMM (>64 GiB RAM), x86 scheduler vacate
port (same defect class as aarch64, no claim mechanism at all), aarch64
execve 128 KiB args, PATH_MAX consolidation, aarch64 MAX_SIGNALS 64,
FDT CPU-count parsing (local QEMU boots 2 of -smp 4).

## Roadmap (ranked)

### Tier 0 — concrete bugs (days)
1. ~~x86: map LAPIC MMIO UC~~ **done** (see above).
2. ~~aarch64: `initRedistributor()` in `secondary_main`~~ — was already done.
3. ~~aarch64: interactive getty~~ — was already working; Ctrl-C added.

### Tier 1 — make SMP real (the biggest gap)
4. ~~aarch64: boot a multi-vCPU `c4a`, load-test until work-stealing
   demonstrably schedules userspace on all cores.~~ **DONE 2026-07-18** on a
   real 4-vCPU c4a-standard-4 (Neoverse-V2): all 4 redistributors woken,
   16-worker fork+exec stress passes with out-of-order (parallel) execs,
   `[rq] CPU1/2/3 stole P24/25/26 from CPU0` under interactive load,
   Ctrl-C kills CPU-bound and net-blocked foreground jobs, and zhttpd
   served HTTP 200 over the public internet (gvnic + Reno TCP + ext4).
   New follow-ups found: loopback TCP unimplemented (`zcurl 127.0.0.1`
   hangs at connect) and zsh `kill %N` job-spec parsing missing.
   **x86_64 on GCE also validated same day** (c3-standard-4: UEFI BOOTX64
   boot, 4 CPUs via INIT/SIPI, NVMe root, gVNIC up, login prompt) — but
   external HTTP is **intermittent** on x86 (~2/3 of connects get 200,
   rest time out; aarch64 was 8/8): suspect gvnic RX or TCP accept path
   under the x86 configuration — first x86 network follow-up.
5. ~~x86: let every CPU schedule.~~ **DONE 2026-12-14**, by a shorter route
   than the one planned below. Outside the scheduler and the page allocator
   the x86 tree has no locks, so one kernel lock (`arch/x86_64/klock.zig`)
   serialises kernel code: held from kernel entry to exit, dropped on the way
   to ring 3 and around halts. TLB flushes are acknowledged
   (`vmm.tlbShootdown`), go only to CPUs that have the address space loaded,
   and are served from the lock's spin loop. A reschedule IPI wakes a halted
   CPU when a process it can run becomes ready. On c4d-standard-4 the boot
   test reports user code on all 4 CPUs (`[smp-spread]`).
   Two defects found on the way were fixed first: SSE state was saved per CPU
   instead of per process, and the tick clock ran N times fast with N CPUs.
   **Still open for x86 SMP:** finer locking so kernel work runs in parallel
   too (per-CPU runqueues, then per-subsystem locks); XSAVE, so AVX can be
   switched back on; a real CPU count from `sched_getaffinity` once the
   thread-pool futex deadlock noted in the aarch64 kernel is understood.
   The original plan, for reference:
   x86: synchronous, **acked** TLB shootdown on every CoW resolve and unmap
   (remove the "no shootdown needed" shortcut; make `vmm.tlbShootdown` wait on
   `shootdown_ack`), add per-CPU runqueues, then delete the BSP-only guard
   (`scheduler.zig` `if (cpu.cpu_id != 0) return;`).
   **Also required before x86 SMP:** `kernel/proc/execve.zig` has the same
   shared `elf_hdr_buf`/`arg_buf`/`env_buf` globals that corrupted concurrent
   execve on aarch64 (fixed there with per-CPU buffers) — latent on x86 only
   because userspace is BSP-only today. Port the per-CPU buffers and the
   kernel-stack parking claim (`kstack_parked_cpu`) along with the runqueues.

### Tier 2 — security hardening
6. x86: enable CR4.SMEP|SMAP + STAC/CLAC around user-copy helpers.
7. aarch64: enforce PAuth (program `APIAKey_EL1`, set SCTLR `EnIA`, emit PAC/AUT
   on kernel returns); reject `W|X` in `mprotect`.
8. Both: real ASLR from `hwrng` (RNDR/RDRAND, not the timer counter) for mmap +
   stack; add a kernel load-slide (KASLR).

### Tier 3 — correctness & robustness
9. ~~Real `poll`/`select`/`ppoll` readiness.~~ **DONE 2026-12-14.** x86_64:
   `poll`, `ppoll`, `select` and `pselect6` (`proc/poll.zig`) use the checks
   epoll already had for pipes and sockets, plus the serial console; aarch64:
   `ppoll` does the same for sockets. A call with nothing ready blocks and
   replays when an event or the next timer tick wakes it, with its deadline
   kept in the process, so timeouts expire. zinit's `[poll-test]` covers it
   (the previous x86 kernel scores 8/16). Fixed on the way: x86 `nanosleep`
   and timed `epoll_wait` replayed their syscall with the number overwritten
   and returned an error after waiting; x86 `getsockname` reported a
   hard-coded 10.0.2.15.
   **Still open:** signals do not interrupt a waiting poll with EINTR, and
   the ppoll/pselect6 signal mask is ignored; aarch64 has no `pselect6`;
   aarch64 `nanosleep` busy-waits for its whole duration.
10. Fill syscall holes: ~~`getsockname`/`getpeername` (aarch64)~~ **done
    2026-12-14**; make silent-success stubs (`prctl`, `setitimer`,
    `sigaltstack`, ...) either correct or honestly ENOSYS so libc fallbacks
    trigger. `setsockopt`/`getsockopt` still accept options they do not apply.
11. Kernel-fault recovery: exception-table fixups for user-copy faults; contain a
    kernel fault to one CPU + watchdog reset instead of wedging the box.
12. Swap + OOM killer on `pmm` exhaustion (currently only page-cache shrink).

### Tier 4 — networking throughput
13. TCP window scaling + timestamps (RFC 7323) + SACK; widen the `u16` window;
    growable socket buffers; implement `SO_RCVBUF`/`SO_SNDBUF`.

### Tier 5 — process & quality
14. **CI**: headless QEMU (x86) + GCE-boot (aarch64) matrix running the boot
    self-tests, journal power-cut, and fault injection; gate merges.
15. `fsck` + crash-consistency harness proving ext3 replay leaves a mountable FS.
16. Scheduler priorities/fairness (vruntime/CFS-lite; honor `nice`).

## Fast test loop (established this sprint)

- Since 2026-12-14 the loop runs from the workstation with no build machine
  (`tools/gce-image-test.sh --local`, see BUILD_TEST_RUNBOOK.md). Before that:
- Build machine: `zigix-axion` (c4a-standard-4, europe-west4-a), Zig 0.16.0,
  builds both arches natively.
- aarch64: `deploy_gce_image.sh build` → tar.gz (~3.5 MB) → GCE image
  (`--guest-os-features=UEFI_COMPATIBLE,GVNIC --architecture=ARM64`) → boot a
  `c4a-standard-1` (`nic-type=GVNIC`, boot disk ≥4 GB) → read serial console.
- x86_64: the same loop with `ARCH=x86_64`, on a c4d-standard-4 (AMD Turin).
