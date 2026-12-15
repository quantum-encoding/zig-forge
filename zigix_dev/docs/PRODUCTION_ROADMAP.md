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
| Filesystem | PARTIAL | PARTIAL | Shared code; ext3 journal replay real; images as built pass Linux `e2fsck -fn`; no fsck of its own; crash-consistency unproven. |
| Networking | PARTIAL | PARTIAL | Shared TCP; no window scaling/SACK (64 KB ceiling); small buffers. DNS over UDP and HTTPS work from a stock client; no IPv6. |
| Security hardening | PARTIAL | PARTIAL | x86: no SMEP/SMAP/ASLR. aarch64: PAN+BTI on, kernel in the upper address half with nothing of it in a process's half (TTBR1/TTBR0), PAuth not enforced, weak ASLR, no KASLR, W+X allowed. |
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
- ~~x86: kernel writes to user memory bypass page protection.~~ **DONE
  2026-12-15.** The x86 kernel writes to user buffers through its direct map
  of physical memory, which is always writable, so nothing the CPU enforces
  applied: after `fork`, a `read()`, `clock_gettime()` or `uname()` in the
  child wrote into the page still shared with the parent, and a write into a
  read-only mapping went through. Every such write (`read`, `readv`, `pread`,
  `copyToUser` and its 45 callers, signal frames, `clone` tid, `getsockopt`,
  xattr, `fcntl` lock) now gets its page from `syscall.userPageForWrite`:
  user-accessible and writable, copy-on-write resolved first, EFAULT where the
  process itself could not write. zinit's `[cow-test]` covers it (the previous
  kernel scores 1/4 on its first four checks).
- ~~aarch64: syscalls follow pointers into kernel memory.~~ **DONE
  2026-12-15.** 64 pointer checks in 41 syscalls used `vmm.translate`, which
  also finds the kernel's own identity mapping, so `faccessat` or `chdir` with
  a path inside the kernel image read it, and write-type calls (`getcwd`,
  `clock_gettime`, `set_tid_address` at exit, ...) could write it. They use
  `userAddrOk` now (user-accessible page, faulted in if needed; this also
  ends the false EFAULT for memory not touched yet, e.g. `prlimit64`), and
  addresses past 48 bits are refused before the table walk. `mmap(MAP_FIXED)`,
  the ELF loader and `brk` refuse ranges that touch RAM or the shared second
  512 GiB (`vmm.userRangeAllowed`): a user page mapped there replaced the
  kernel's own view of that address in that process. zinit's `[uaccess-test]`
  covers these (the previous kernel fails four of its checks and takes a
  kernel data abort on a fifth).
- ~~aarch64: kernel-mode faults on user memory mishandled.~~ **DONE
  2026-12-15.** Two bugs in the kernel-mode data abort path. A fault on any
  address below 1 GiB was taken for a device probe and the faulting
  instruction skipped, so a kernel write to a copy-on-write page of a
  program's own data or heap was dropped without error (`[cow-test]`, static
  page check). And a process killed from inside that handler left the CPU's
  re-entrancy guard set for good, after which every recoverable fault on that
  CPU killed its process (`[uaccess-test]`, last check; the previous kernel
  does not reach login once it has run the read-only-write probe).
- ~~aarch64: a `read()` into memory the caller may not write wedges every
  pipe.~~ **DONE 2026-12-15.** File read functions write straight into the
  user buffer, and the pipe one does it holding the one lock all pipes share.
  A buffer in a read-only mapping faulted there, the process was ended, and
  the lock was never released: the next pipe call on any CPU spun with
  interrupts off. `read`, `readv`, `preadv` and `pread64` now make the buffer
  writable first (`ensureUserWritable`: mapped, user, copy-on-write resolved)
  and return EFAULT if they cannot.
- ~~aarch64 address-space layout: the kernel shared the lower half with user
  code.~~ **DONE 2026-12-15.** The kernel is linked and runs in the upper
  half (`0xFFFF_0000_0000_0000` + physical address, TTBR1_EL1) and a
  process's table (TTBR0_EL1) holds only that process's pages: a new address
  space starts empty, and a CPU running no process has an empty lower half.
  What a process can name is its own memory or a fault; a kernel address is
  outside anything its table translates.
  How: the image is linked high and loaded low (`linker-aarch64.ld`; the ELF
  entry and `p_paddr` are physical, the UEFI loader places segments by
  `p_paddr`). A position-independent entry stub maps 0..64 GiB in both
  halves, turns the MMU on and jumps to the link address; secondaries do the
  same from the kernel's table and then drop the lower half. The allocator
  hands the kernel upper-half addresses and page-table code converts at the
  hardware boundary (`mmu.physToVirt`/`virtToPhys`); drivers allocate by
  physical address and reach device registers and firmware tables through
  the upper half. Every table walk refuses an address from the wrong half
  (a user table walked with `0xFFFF…0040_0000` has the same indices as
  `0x40_0000`). TLB invalidation by address masks its operand to the address
  field (an upper-half address would otherwise set the TTL and ASID fields).
  Removed with it: the refusal of user mappings that overlap RAM
  (`vmm.userRangeAllowed` is now a range check), the copy of kernel block
  descriptors into every process, and the kernel-mode data abort's treatment
  of any fault below 1 GiB as a device probe (only the kernel's own device
  window qualifies).
  Checks: the kernel's `[kspace-test]` (6: code, stack and allocations in
  the upper half, both halves on, empty lower half with no process, empty
  new address space, a process table translates neither address of the
  kernel image); zinit's `[uaccess-test]` gained "memory at the kernel's load
  address is the process's own" (`mmap(MAP_FIXED)` at `0x4008_0000`, written,
  read back, filled by `read()`). The previous kernel scores 0/6 and fails
  the new check.
  **Still open:** pointer checks cover the first byte's page of a buffer, not
  its length (the rest is now the process's own half or a fault, never kernel
  memory); outside the four read calls a kernel write to a page the process
  may not write (a result struct into a read-only mapping) ends the process
  (exit 139) where Linux returns EFAULT, and a process ended that way while
  its syscall holds a kernel lock leaves the lock held (the read paths were
  the known case, the others are not audited); the fork and teardown code
  still treats the first 512 GiB separately from the rest (no VMA check, 2 MiB
  entries copied as-is); kernel memory is mapped in 1 GiB blocks, all
  writable and executable at EL1 (no read-only text, no W^X for the kernel).
- **Still open, x86.** `readv`/`pread` report a short count, not EFAULT, when
  the buffer becomes unwritable part-way; the checked write path is not yet
  backed by SMAP (item 6), so a new direct-map write that skips it would not
  fault.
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
   **Still open:** the ppoll/pselect6 signal mask is ignored; aarch64 has
   no `pselect6`. A signal now ends a waiting call with EINTR (item 10,
   2026-12-15: checked for `read` and `nanosleep`, not for poll itself).
   aarch64 `nanosleep` no longer busy-waits (2026-12-15): the process blocks
   until the timer tick that reaches its deadline and spins only the last
   fraction of a tick, so the CPU is free meanwhile and SIGKILL ends a
   sleeping process (`[sigkill-test]`; the previous kernel left it running).
10. Fill syscall holes: ~~`getsockname`/`getpeername` (aarch64)~~ **done
    2026-12-14**; make silent-success stubs (`prctl`, `setitimer`,
    `sigaltstack`, ...) either correct or honestly ENOSYS so libc fallbacks
    trigger. `setsockopt`/`getsockopt` still accept options they do not apply.
    **Network client path, 2026-12-15.** A stock `std.http.Client` (no libc)
    now resolves a hostname and fetches over HTTP and HTTPS on both arches.
    What it took: UDP sockets queue whole datagrams with their sender
    (`recvfrom`/`recvmsg` fill in the address, one datagram per call,
    `MSG_TRUNC`), get a local port at `bind(port 0)` or first send so replies
    reach them, and honour `MSG_DONTWAIT`; `sendmmsg`; a 32-bit `AT_FDCWD` is
    sign-extended; clock ids 4 to 7 are accepted; x86 SIGKILL wakes a blocked
    process. zinit's `[poll-test]` gained six UDP checks. TLS needs trust
    anchors on the image (`ZIGIX_CA_BUNDLE`, see the runbook).
    **Still open:** no IPv6 (`socket(AF_INET6)` is EAFNOSUPPORT); no
    `/etc/hosts`; a UDP socket holds at most 8 datagrams (64 system-wide) and
    drops the rest; a connected UDP socket does not filter by peer.
    **Non-blocking reads and `O_EXCL`, 2026-12-15.** `O_NONBLOCK` makes a
    read with nothing there return EAGAIN on both arches: set at `pipe2`, at
    `socket` and `accept4` (`SOCK_NONBLOCK`), or later with
    `fcntl(F_SETFL)`, and honoured by `read`, `recvfrom`, `recvmsg` and
    `accept` (aarch64 also `readv`). `F_SETFL` keeps the access mode it used
    to overwrite (x86).
    `open`/`openat` with `O_CREAT|O_EXCL` return EEXIST for a name that
    exists. TCP `bind` to port 0 assigns a port, so `listen` works on it.
    SIGKILL ends a process waiting in `accept` (and, on aarch64, in
    `nanosleep`). zinit's `[nonblock-test]` (6), `[excl-test]` (6) and
    `[sigkill-test]` (5) cover these; the previous kernels score 1/6, 4/6,
    4/5 (x86) and 3/6, 4/6, 3/5 (aarch64).
    **Still open:** `connect` and writes ignore `O_NONBLOCK` (a `connect`
    waits for the handshake, a write for buffer space); x86 `readv` does not
    go through the checked read path.
    **Found by running other programs' self-tests on Zigix, 2026-12-15**
    (zig_db's and zig_agent's, static Linux binaries with no libc; zinit
    runs `/bin/zig-db-selftest` and `/bin/zig-agent-selftest` when the image
    carries them). Both pass on both arches, on the cloud VMs, after these fixes:
    - The memory calls did arithmetic on the caller's numbers before bounding
      them, and the kernel is built with overflow checks: an aarch64 `mmap`
      with a hint and a length whose sum wraps was a kernel panic from user
      space, taken with the process's VMA lock held. `mmap`, `munmap`,
      `mprotect`, `mremap` and `brk` on both arches now refuse a length or
      address no process can have before computing with it; `mmap` bounds
      its file offset; x86's top-down mmap region stops at a floor instead of
      running down into the program and underflowing. `[uaccess-test]`: "the
      memory calls refuse numbers no process can have".
    - `getcwd` returned the buffer address (aarch64), or the length without
      the terminator, which it did not write (x86_64). Linux returns the
      number of bytes written, terminator included; the program took the
      address for a length and asked `mmap` for 630 TiB, which is how the
      first bug was reached. `[fs-test]` 23.
    - x86_64 only: the system call table had `unlinkat` at 261 and
      `renameat` at 263 (Linux: 263 and 264), `renameat2` at 264 (316) and
      `clock_getres` at 227 (229), and the in-tree library called `renameat`
      by the same wrong number, so only programs built for Linux noticed: a
      stock binary's `unlinkat` reached `renameat` and got EBADF. And `statx`
      looked a relative name up from the working directory whatever
      directory descriptor it was given. `[fs-test]` 24.
    - x86_64 only, found by that check: a system call returned with the
      caller's argument registers changed. Handlers that share code with an
      older call shift their arguments inside the saved frame (`unlinkat` to
      `unlink`, `openat` to `open`, `newfstatat` to `stat`), and the frame is
      what the caller gets back. Linux changes `rax`, `rcx` and `r11` only,
      and compiled code relies on it: the check's second call reused `rdi`,
      which it believed still held `AT_FDCWD`, and got EBADF. The dispatcher
      now restores the six argument registers on a plain return.
      Still open, read from the code and not tested: a call that is rewound
      for a replay is replayed with the shifted arguments (a blocking `open`
      reached through `openat`); on aarch64 a failing `execveat` returns
      with `x1` and `x2` shifted.
    Other arithmetic on caller-supplied numbers in the kernel has not been
    audited, and the rest of the x86_64 table has only been read against the
    Linux numbers, not tested entry by entry.
    aarch64 with no network card at all (seen under QEMU, never on a cloud
    VM): loopback TCP does not deliver, `[poll-test]` fails at "listener
    readable once a connection is queued", and the kernel before the
    upper-half move took a kernel-mode instruction abort at `0x9000018`
    there. Not investigated.
    **System calls compared with Linux (2026-12-15).** `/bin/zconform`
    (`userspace/zconform/`) makes about 500 calls and compares each answer
    with what a real Linux kernel gave; it runs at boot as `[conform-test]`.
    First run: aarch64 353/497, x86_64 328/520. After two batches of
    fixes and the terminal work (measured under QEMU): aarch64 476/497,
    x86_64 499/520, plus one
    difference kept on
    purpose (memory writable and executable at once is refused). Beyond
    error numbers, the list turned up and fixed:
    - `lseek` added a caller's offset to the position unchecked: one call
      panicked the kernel, on both architectures.
    - A process killed by a signal was reported to its parent as having
      exited with 128+n; aarch64 also left its descriptors open, so a pipe's
      reader never saw end-of-file.
    - A signal never interrupted a sleeping call. A call woken by a signal
      now runs once more, and if it would sleep again returns EINTR when a
      handler without SA_RESTART is about to run (always, for the sleeps and
      timed waits). `nanosleep` reports the time left; `clock_nanosleep`
      honours TIMER_ABSTIME; x86 `clock_nanosleep` no longer hands the
      caller back shifted registers.
    - `setitimer` was a stub that reported success on aarch64 and was
      missing on x86: ITIMER_REAL now sends SIGALRM (`getitimer`, x86
      `alarm` too). aarch64 gained `rt_sigpending`, `getsid`/`setsid`,
      `truncate`, `fchdir`, `clock_getres`, `gettimeofday`; x86 gained
      `gettimeofday`, `time`, `sysinfo`, `epoll_create`, `epoll_pwait`.
    - x86 had `getsid` at 147 and `utimensat` at 320 (124 and 280).
    - x86 never recorded close-on-exec: every descriptor crossed `execve`.
      `dup2(fd, fd)` freed the open file. `fchdir` reported success and
      changed nothing; a directory now remembers the path it was opened by
      (a later rename of it is not followed).
    - aarch64 used x86's values for `O_DIRECTORY` and `O_NOFOLLOW`, and
      x86's packed 12-byte `epoll_event` (aarch64's is 16, data at 8).
    - `.` and `..` in a path were looked up as names; `chdir` did not take a
      relative path; tmpfs listed neither. aarch64 `execve`, `readlinkat`,
      `symlinkat` did not take relative paths.
    - `rename` put a file over a directory and a directory inside itself.
    - x86: a write to memory mapped read-only succeeded after the first
      fault; `mprotect(PROT_NONE)` left pages readable; `MAP_FIXED` over an
      existing mapping kept the old pages; `write` with an unreadable buffer
      and a write error with nothing written both returned 0; a
      non-blocking write to a full pipe slept; `umask` was stored and never
      applied; `ftruncate` on tmpfs changed only the reported size; a child
      did not inherit its parent's umask, session or program path.
    - aarch64 children did not inherit their process group.
    - Arguments Linux refuses were accepted: flags to `pipe2`, `dup3`,
      `epoll_create1`, `getrandom`, `mmap` (no sharing type, unaligned
      offset or fixed address, shared-writable over a read-only file),
      `munmap` of length 0, `mprotect` of unmapped memory, a bad `prlimit64`
      resource, `nanosleep` nanoseconds, the `clock_nanosleep` clock.
    - Second batch: x86 *at calls given a real directory handle resolve
      against it (`renameat`, `unlinkat`, `fchmodat`, `fchownat`,
      `utimensat`); a symbolic link with a relative target is followed (x86),
      `open` follows a link named by a relative path (aarch64), `statx`
      honours AT_SYMLINK_NOFOLLOW; `getsockopt` reports SO_TYPE and SO_ERROR
      and refuses options it does not keep.
    - `getsockopt` and `setsockopt` used the caller's pointers unchecked on
      aarch64 (a write of the option value to any address, kernel memory
      included); both architectures now copy through checked helpers, and
      `[uaccess-test]` holds them to it.
    **The scheduler, found on the way (aarch64).** With a signal now sent
    to the parent on every child's exit, repeat boots showed about one in
    eight ending in a hang or a kernel data abort. Cause: a waker could make
    a process ready, and queue it, between the process marking itself
    blocked and its declining to sleep because a signal was pending; the
    process then ran on while sitting on a run queue, where another CPU
    could steal it. The hole predates the signal work. Now: leaving a
    blocked state is one atomic step that only one party wins
    (`process.leaveBlocked`); a process is linked into at most one run
    queue; an entry whose process is not ready is dropped when met; a
    process still on another CPU is never taken. x86 picks by state, with
    no queues: its `pickNext` gained the same "not while on another CPU"
    rule.
    **A lost wake-up in the socket calls (both).** `read`, `recvfrom`,
    `recvmsg`, `accept` and `connect` looked, found nothing, and only then
    registered themselves to be woken: data arriving in between woke nobody,
    and the call slept until something else happened (seen as an HTTP
    request never answered; this is a cause of the "occasional failed HTTP
    request" noted under load). They now look once more after marking
    themselves asleep.
    Measured by repeat boots under QEMU with 4 CPUs (2026-12-15): before
    the scheduler change 2 of 16 aarch64 boots failed (one hang in
    `[smp-test]`, one kernel data abort); with it and before the socket
    change 2 of 11 stalled on a loopback request; with both, 16 of 16
    aarch64 and 4 of 4 x86_64 boots ran every self-test clean. On the cloud
    machines the tree with all of this passes acceptance on C4A and C4D
    (`test-results/gce-20261215-linux-answers/`): request hammer 1095 of
    1096 and 1160 of 1160.
    **Still different** (aarch64 list; x86 has these and: the old
    `getdents`, a pipe's capacity (65535, not 65536), a shared file
    mapping's writes reaching the file): the
    socket group (a second `bind`, EADDRINUSE, the address `getsockname`
    reports, half-close with `shutdown`, UDP source addresses and
    unconnected sends, `socketpair`, IPv6, SOCK_CLOEXEC on aarch64);
    `eventfd`; the CPU-time clocks (2, 3); file contents through `mmap` of a
    tmpfs file (aarch64); a read at end-of-file with a bad pointer (Linux
    returns 0).
    `utimensat` reports success without storing the times.
    `statfs` reports invented block counts. Signal masks passed to
    `ppoll`/`pselect6`/`epoll_pwait` are still ignored.
    **The console is a terminal (2026-12-15, `docs/TTY.md`).** One line
    discipline for both kernels (`kernel/tty/ldisc.zig`): termios, canonical
    and raw input, echo and line editing, signals from the keyboard, window
    size, and `TIOCSPGRP` limited to groups the caller may signal. zinit's
    `[tty-test]` holds it (31 checks; the kernel before scored 2 of 30), and
    `tools/tty-drive.py` types into `zig-tui --demo` over the serial console
    and compares every screen with Linux running the same binary: 11 of 11
    identical on both architectures, built with Zig 0.16 and 0.17
    (`test-results/qemu-20261215-tty/`). Not provided: pseudo-terminals (so
    no terminal for an SSH session), sessions and controlling terminals;
    kernel diagnostics still print on the console at run time.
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
    **Image builder, 2026-12-15.** `make_ext4_img.py` writes metadata
    checksums the way Linux computes them (superblock, inodes, group
    descriptors, bitmaps, directory-block tails), backup superblocks, and one
    `/bin/zsh` instead of two: `e2fsck -fn` exits 0 on both architectures'
    images as built (it exited 8 at the superblock before).
    **The kernel keeps them current (2026-12-15).** After Zigix has written
    to the filesystem (zinit's tests create, append to, truncate, rename and
    remove files and directories), `e2fsck -fn` exits 0 on both
    architectures; before, it exited 4 with a stale superblock checksum, a
    bitmap checksum, wrong free counts (read from the backup superblock) and
    a complaint for every inode and directory block the kernel had written
    (`test-results/qemu-20261215-ext4-checksums/`, QEMU). On every write the
    kernel now recomputes the superblock checksum, both bitmap checksums and
    the group descriptor's own (x86_64 wrote none of these); an inode record
    it writes declares its extra size (`i_extra_isize`, without which Linux
    looks for the checksum elsewhere), has times, and a deletion time once
    its last link is gone; a directory leaf block gets a checksum tail when
    it has room for one, refreshed on every change, and inserting a name
    never reuses the tail. Not done: the checksum of an htree directory's
    interior nodes (a directory large enough to split), of extent-tree
    blocks outside the inode and of extended-attribute blocks; Zigix still
    verifies only inode and group-descriptor checksums when it reads.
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
