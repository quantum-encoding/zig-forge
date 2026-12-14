# Zigix Growth-Limits Audit — 2026-07-18 (multi-core + internet-facing GCE era)

Supersedes the root-level `zigix-limits-audit.md` (self-hosting era; its claims
are re-verified in the table at the bottom). Every value below was read from
current source with file:line citations. Motivating incidents, all hit live on
GCE the same day: TCP table exhaustion (no reaper — since fixed), a 32-slot
gvnic RX ring, a single TX bounce buffer, and MAX_CPUS=4 on machines that
scale to 72+ vCPUs.

## Fixed-address kernel footprint (found + FIXED 2026-07-18 on GCE)

The aarch64 kernel links at a fixed low physical address (0x40080000) with its
image + BSS contiguous. On real GCE, live `EfiBootServicesCode/Data` — including
the UEFI bootloader's own stack — is scattered through 0x44000000–0x48000000,
inside the kernel's physical span. **Root cause:** the bootloader's
`placeSegments` blanket-zeroed `[phys_base, phys_end)` *after* ExitBootServices;
ExitBootServices only *marks* BootServices memory reclaimable (doesn't vacate
it), so the loader was still executing on a stack it then zeroed → fault +
recursive exception during teardown. This only surfaced once BSS grew past
0x44000000 this session (MAX_CPUS→80, 32 KiB TCP window).

**Fix (bootloader/elf_loader.zig):** the loader now copies each PT_LOAD's file
bytes only and does NOT zero BSS — the kernel's `_start` already clears its full
BSS (it must, for the QEMU `-kernel` path), and it runs on its own stack after
the loader has jumped away, so zeroing the reclaimed BootServices region is then
safe. This **removes the footprint ceiling entirely** — MAX_CPUS 80 and the
32 KiB window are retained, `__bss_end` back at 0x48bee540, boots clean on GCE.
(x86's loader keeps its blanket zero: the x86 kernel `_start` does NOT self-zero
— its linker.ld contractually requires the loader to; a durable follow-up is to
make x86 `_start` self-zero and drop the x86 loader's zero for symmetry.)

## Remediation status (2026-07-18 late — "fix everything toward Linux parity")

**Fixed & merged:** MAX_CPUS 4/16→80 unified (P0.1); gvnic 32→512 RX ring +
drop accounting (P0.2); gvnic async per-slot TX ring (P0.3); gvnic
multi-queue, GCE granted 4 TX/4 RX (P0.4); net.poll claim-by-CAS election
(P0.5); TCP reaper + 1024 conns + honored backlog + port-collision (P0.6/7);
x86 execve per-CPU bufs + page-cache lock + tick ARP (P0.8); UEFI-map PMM,
>64 GiB + firmware holes reserved (P0.9); tmpfs 17 MiB + aarch64 port (P0.10);
x86 NVMe depth-256 batching (P0.11); **x86 scheduler vacate protocol port**;
loopback TCP; DNS plumbing; ext4 truncate; x86 .bss linker fix; FDT CPU-count
(QEMU -smp now real); ARP table 64 + LRU aging (P1.8); aarch64 MAX_SIGNALS 64
(P1.11); execve E2BIG at 64 KiB (P1.4); brk 4 GiB (P1.14); and the P1/P2
sizing sweep (VMAs, FDs, processes, mounts, futex, epoll, ext2 caches, klog,
PCI, devfs, bootloader segments, zsh args/kill %N).

**Also fixed:** TCP receive window 4 KiB→32 KiB (8× throughput; 32 KiB is
the u16-safe ceiling without the window-scaling option); PATH_MAX 256→1024
fail-closed with ENAMETOOLONG (P1.5).

**Deferred by design (documented, not forgotten):** TCP window *scaling*
option for >64 KiB windows (32 KiB unscaled ships now); TCP per-bucket
connection locks — the audit itself names "global lock with reduced hold
times" a defensible fallback, and it is the single riskiest net change; the
current global tcp_lock is correct and the reaper/1024-conn work already
bounded its hold times. Peer-MSS parsing (hardcoded 1460 works on standard
Ethernet + GCE). These are refinements on a validated stack, not
correctness gaps.

**Deliberately deferred (genuinely "fine for years" or needs its own design):**
ELF phdr-in-first-4-KiB (P1.6, only exotic linker output); single-DNS retry
(P1.9, one server works); aarch64 read/sendfile 1 MiB clamp (P1.13, legal
short reads — callers loop); PMM buddy allocator + VMA tree (structural
allocator rewrites); u16-per-page refcount at 576 GiB (accounted, works);
riscv64 tree (frozen snapshot).

**Framing fact:** the aarch64 tree is a full copy of the portable layer (own
tcp.zig, vfs.zig, process.zig, syscall.zig…), so nearly every constant exists
two or three times and many have already drifted. The drift table is the
highest-signal artifact — and the checklist for cross-porting fixes.

## Cross-arch drift table (same constant, different values)

| Constant | x86_64 | aarch64 | riscv64 |
|---|---|---|---|
| MAX_CPUS | 16 (`kernel/arch/x86_64/smp.zig:22`) | 4 (`kernel/arch/aarch64/smp.zig:17`) + private duplicate 4 (`gicv3.zig:33`) | 4 |
| MAX_TCP_CONNECTIONS | 64 (`kernel/net/tcp.zig:35`) | 128 (`aarch64/tcp.zig:37`) | 128 |
| TCP OOO buffering | none | 8 segs × 1500 B (`aarch64/tcp.zig:56-57`) | 8 |
| MAX_SOCKETS | 16 (`kernel/net/socket.zig:21`) | 32 | 32 |
| MAX_PROCESSES | 256 (`kernel/proc/process.zig:138`) | 512 (`aarch64/process.zig:159`) | 256 |
| MAX_VMAS | 1024 (`kernel/mm/vma.zig:32`) | 512 (`aarch64/vma.zig:12`) | 512 |
| MAX_FDS (per-proc) | 1024 (`kernel/fs/fd_table.zig:14`) | 256 (`aarch64/fd_table.zig:12`) | 256 |
| Kernel stack | 256 KiB (`kernel/proc/process.zig:21`) | 128 KiB (`aarch64/process.zig:19`) | — |
| NVMe IO queue depth | 16 (`kernel/drivers/nvme.zig:90`) | 256 + batch 32 (`aarch64/nvme.zig:131,158`) | — |
| ext2 block/inode cache | 512 / 256 (`kernel/fs/ext2.zig:108,466`) | 2048 / 2048 | 2048 |
| MAX_PIPES | 32 (`kernel/fs/pipe.zig:15`) | 128 | 128 |
| Futex MAX_WAITERS | 128 (`kernel/proc/futex.zig:16`) | 256 | 256 |
| MAX_SIGNALS | 64 (`kernel/proc/process.zig:74`) | 32 (`aarch64/signal.zig:43`) | 32 |
| execve buffers | single GLOBAL bufs, no lock (`kernel/proc/execve.zig:37,42`) | per-CPU (`aarch64/syscall.zig:4972-4973`) | — |
| Page-cache locking | **no lock** (`kernel/mm/page_cache.zig`) | `cache_lock` (`aarch64/page_cache.zig:54`) | — |
| Per-CPU runqueues | no — global sched_lock (`kernel/proc/scheduler.zig:7-9`) | yes (`aarch64/runqueue.zig:27`) | yes |
| mmap floor check | absent (`kernel/mm/mmap.zig:41-45`) | present (`aarch64/syscall.zig:2710,2719`) | — |
| tmpfs | present, 1 MiB/file cap (`kernel/fs/tmpfs.zig:14`) | absent (ramfs only, 1 MiB/file) | absent |
| swap | 4096 slots (`kernel/mm/swap.zig:22`) | absent | absent |

**Structural theme:** the aarch64 tree has quietly become the better kernel
(per-CPU runqueues + exec buffers, locked page cache, batched NVMe, OOO TCP,
mmap floor checks) while x86 has the better sizing in places (FDs, VMAs,
tmpfs, swap). Every P0 fix must land in shared code or be cross-ported the
same day; the drift table is the checklist.

## P0 — will break in the next sprint's workloads

1. **MAX_CPUS 4/16 vs GCE c4a=72, c4=288 vCPUs.** aarch64 has a second
   private `MAX_CPUS=4` in `gicv3.zig:33` and literal `.{0,0,0,0}` arrays
   (`gicv3.zig:34`, `scheduler.zig:501`). Fix: one arch-neutral constant
   (≥80; 288 for c4), delete duplicates, `** MAX_CPUS` initializers. Watch
   per-CPU emergency-stack cost (`aarch64/smp.zig`).
2. **gvnic 32-slot kernel RX ring, silent overwrite, drained at 100 Hz.**
   `RX_RING_SLOTS=32` both trees (`drivers/gvnic.zig:83`,
   `aarch64/gvnic.zig:82`); producer laps consumer with no drop counter;
   >~3.2k pkt/s guarantees loss. Same 32-slot pattern in virtio_net and
   rtl8126. Fix: ≥512 slots (~760 KiB) + drop accounting + drain from IRQ.
3. **gvnic single TX bounce buffer + sync completion spin under IRQ-off
   lock** (`drivers/gvnic.zig:175,1187-1188`; `aarch64/gvnic.zig:209`).
   Whole-machine TX serialized, CPU burned per packet; TX ring is 256 deep
   but used depth-1. Fix (structural): per-slot bounce buffers + async
   compl_tag reaping; transmit = enqueue-and-return. Biggest single network
   win.
4. **gvnic single queue** despite device offering multi-queue
   (`drivers/gvnic.zig:752-759`; queues=4 reported at init). Fix: per-CPU or
   4–8 queue pairs; admin plumbing already parameterizes queue_id.
5. **net.poll() from EVERY CPU's tick.** aarch64 `timer.zig:117-123`, x86
   `idt.zig:414-423`: at 72 vCPUs that is 7,200 lock-storms/s on tcp_lock.
   The all-CPU choice was deliberate (CPU0 can block in syscalls) — right
   fix is claim-by-CAS housekeeping, not all-CPUs. (Single-flight guard
   added 2026-07-18 stops the corruption but not the contention.)
6. **TCP: small table, one global lock, fixed 4 KiB window, no window
   scaling, no OOO on x86.** 64/128 conns; rx_buf 4096 caps throughput at
   ~4 KiB/RTT/conn. Reaper now exists both trees (syn 5s / time_wait 10s /
   orphan 15s — deliberately sub-2MSL for a small internet-facing table).
   Fix: 1024 conns (~25 MiB aarch64 / ~13 MiB x86), 64 KiB rx_buf or window
   scaling, hash-bucketed lookup with per-bucket locks.
7. **Accept queue fixed at 4; listen() backlog ignored**
   (`net/socket.zig:24`, `socket_syscalls.zig:499`). 5th concurrent connect
   is dropped. Fix: honor backlog ≤128; MAX_SOCKETS ≥512 (~1.3 MiB).
8. **x86 SMP data races:** page cache has NO lock; execve uses global
   arg/hdr buffers (`proc/execve.zig:37,42`) — the exact bug that corrupted
   concurrent exec on aarch64 (fixed there with per-CPU buffers). Port both
   back before x86 runs make -j.
9. **aarch64 boot memory-layout caps:** identity map hard-stops at 64 GiB
   (`mmu.zig:107-115` — c4a-highmem-72 is 576 GiB); `ram_size` spans
   from 0x40000000 to highest-usable-end, so UEFI holes inside the span are
   handed out as RAM (`boot.zig:265-270`, `pmm.zig:108-114`). Fix: build
   PMM + map from the UEFI memory map region list. At 576 GiB the u16
   refcount array (288 MiB) needs a rethink too.
10. **tmpfs 1 MiB/file cap (x86), no tmpfs on aarch64** (`fs/tmpfs.zig:14`,
    EFBIG at :383-387). Old audit claimed this was fixed to 16 MiB — code
    says otherwise (regressed or never landed). Self-host builds die here.
11. **NVMe x86: depth 16, 50M-spin sync polling, one io_lock**
    (`drivers/nvme.zig:89-97,181-205`). aarch64 already has depth 256 +
    batching — port it back.

## P1 — breaks under plausible growth

- MAX_PROCESSES 256 (x86) — make -j72 exceeds it; ~100 KiB/slot with
  embedded VMA array; move VMAs out-of-line, then raise.
- aarch64 per-proc FDs 256 vs x86 1024 — pure drift; the self-host argument
  applies identically. System-wide 2048 descriptions → 8192.
- MAX_VMAS 512 (aarch64) + O(n) scans on every page fault, both arches.
- execve ARG_BUF 32 KiB, 256 args — kernel-build CFLAGS overflow is
  SILENTLY truncated (`execve.zig:136-143`); want 128 KiB + E2BIG.
- Path buffers 256/512 hand-rolled at ~30 sites — consolidate PATH_MAX=1024.
- ELF phdrs must sit in first 4 KiB (~72 phdrs max), else misdiagnosed as
  "not ELF" (`execve.zig:36,200-201`).
- Ephemeral ports: blind `+%= 1` wrap, no in-use check → RST storms after
  16K allocations (`net/tcp.zig:149-151`).
- ARP: 16 entries, no aging; x86 `resolveBlocking` spin-polls virtio
  directly — gvnic-blind (`net/arp.zig:118-133`); aarch64's tick-based
  version is correct — port it.
- DNS: zcurl falls back to 10.0.2.3 (QEMU SLIRP!) on GCE without
  resolv.conf (`userspace/zcurl/main.zig:229-231`); DHCP-provided DNS never
  reaches userspace.
- Futex 128 waiters (x86); musl `make -j` exceeds it → locks spin forever.
- aarch64 MAX_SIGNALS=32: musl needs signals ≥32 (SIGCANCEL) — threaded
  programs will wall. Raise to 64.
- Page cache 64 MiB both (`mm/page_cache.zig:19`) vs 165 MB zig binary —
  make it a boot-time fraction of RAM.
- aarch64 read/sendfile silently clamp at 1 MiB/call (`syscall.zig:6205+`).
- brk heap cap 1 GiB (x86, `proc/memory.zig:17`) — big links exceed it.
- klog: 4096-entry ring drained 8/tick (800/s) with silent overwrite — log
  storms eat their own evidence.
- ext2 x86 caches 512/256 (linear-scan eviction) vs aarch64 2048/2048;
  MAX_EXT2_INODES 32768 vs 100 GB-disk inode counts — verify.
- Mount table 8 entries (root+proc+dev+tmp+boot=5 already). → 32.
- epoll: 32 instances × 256 entries contradicts 1024-FD tables.

## P2 — cosmetic / fine for years

devfs 8 nodes; procfs 24–32; FIFOs 16; record locks 128; xattrs 8×256 B;
ACPI tables 16; PCI devices 64(x86)/32(aarch64) — drift, harmless; bootloader
MAX_SEGMENTS 8; sdhci ~12 silent 100k-spin bailouts (dev-board only); gic/smp
bring-up spins 1M–100M (logged); zsh MAX_ARGS 16 / 4-stage pipelines / 8 jobs;
riscv64 tree = frozen older aarch64 snapshot.

## Recommended order of attack

1. MAX_CPUS unification (mechanical; unblocks >4-vCPU testing).
2. gvnic TX descriptor ring + bigger RX ring with drop accounting (both
   live incidents).
3. Port aarch64's per-CPU execve buffers + page-cache lock to x86
   (silent-corruption class).
4. TCP table 1024 + honor backlog + MAX_SOCKETS 512.
5. aarch64 UEFI-map-driven PMM/identity map (big-RAM correctness bug today).

## Verification of the old `zigix-limits-audit.md`

| Claim | Verdict |
|---|---|
| MAX_VMAS →1024 | FIXED x86; OPEN aarch64/riscv (512) |
| MAX_FDS | PARTIAL: x86 1024/proc, 2048 system; aarch64 256/proc. Exit-close: FIXED both |
| MAX_PROCESSES →512 | OPEN x86 (256); FIXED aarch64 |
| NVMe depth →256 + log timeout | OPEN x86 (16; timeout now logs); FIXED aarch64 |
| Kernel stack 64p | CONFIRMED x86; aarch64 halved to 32p — new drift |
| Page cache →32768 | PARTIAL (16384 both) |
| tmpfs MAX_NODES →4096 | FIXED |
| tmpfs per-file →16 MiB | OPEN/REGRESSED — code says 1 MiB |
| mmap floor check | OPEN x86; FIXED aarch64 |
| ext2 read-ahead | PARTIAL aarch64 (NVMe batching); OPEN x86 |
| Futex →256 | FIXED aarch64; x86 128 |
| RT signal queue | OPEN both; aarch64 also capped at 32 signals |
| Pipe buf →64 KiB | FIXED |
| execve arg buf →128 KiB | OPEN both |
| Per-CPU runqueues | aarch64/riscv only; x86 still global lock. x86 TLB shootdown DONE |
| PMM buddy allocator | OPEN (bitmap both) |
| VMA tree | OPEN (linear array both) |
