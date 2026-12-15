# Zigix GCE Acceptance Test Results — 2026-12-15, aarch64 kernel in the upper address half

Captured by `tools/gce-acceptance-test.sh` against the tree in which the
aarch64 kernel runs in the upper half of the address space (TTBR1_EL1) and a
process's page table (TTBR0_EL1) holds only that process's pages. x86_64
already had this layout; its column is the same tree, for the changes the two
share (zinit, the image builder, the memory-call and `getcwd` fixes below).
Built with Zig 0.16.0 on a workstation; images carry Mozilla's CA list,
http_sentinel's three client binaries, and the self-tests of two programs
from the zig-forge repository, `zig-db-selftest` and `zig-agent-selftest`
(static Linux binaries, no libc), which zinit runs at boot.

| | arm64 | x86_64 |
|---|---|---|
| Machine | c4a-standard-4 (Neoverse-V2, Axion) | c4d-standard-4 (AMD Turin) |
| CPUs online / user code ran on | 4 / 4 | 4 / 4 |
| filesystem tests | 24/24 | 24/24 |
| ext4 tests | 8/8 | 8/8 |
| SIMD state (`[fpu-test]`) | PASS 8/8 | PASS 8/8 |
| poll + sockets (`[poll-test]`) | PASS 20/20 | PASS 22/22 |
| memory after fork (`[cow-test]`) | PASS 6/6 | PASS 6/6 |
| refused pointers (`[uaccess-test]`) | PASS 9/9 | PASS 8/8 |
| `O_NONBLOCK` (`[nonblock-test]`) | PASS 6/6 | PASS 6/6 |
| `O_EXCL` (`[excl-test]`) | PASS 6/6 | PASS 6/6 |
| SIGKILL of a waiting process (`[sigkill-test]`) | PASS 5/5 | PASS 5/5 |
| kernel address half (`[kspace-test]`) | PASS 6/6 | n/a (always upper half) |
| `zig-db-selftest` (`[zigdb-test]`, not gated) | PASS | PASS |
| `zig-agent-selftest` (`[zigagent-test]`, not gated) | PASS, 6/6 scenarios | PASS, 6/6 scenarios |
| loopback TCP / http_sentinel client | PASS / PASS | PASS / PASS |
| internet, not gated | http by name PASS, https PASS | http by name PASS, https PASS |
| HTTP sequential | 30/30 | 30/30 |
| HTTP concurrent 5x8 | 40/40 | 40/40 |
| HTTP post-burst / post-reap | 10/10, 10/10 | 10/10, 10/10 |
| 90s sustained hammer | 1226/1228 | 1252/1252 |
| boot faults / faults after load | 0 / 0 | 0 / 0 |
| verdict | PASS | PASS |

A hammer count short of its total is a request or two, of a batch of four in
flight together, that did not return 200; the script passes at 95%. It shows
up on both architectures, tonight and in earlier result folders (the runs of
this tree before these two had 997/1000 and 1155/1156), and is not
investigated.

The aarch64 column is the run before the last change of the night, which was
to x86_64 kernel code only (the dispatcher's register restore); the aarch64
kernel and all of userspace are the same in both runs.

`e2fsck -fn` exits 0 on the root partition of both architectures' images as
built from this tree.

## What the previous kernel did

`unfixed-kernel.txt`: the kernel before the move, with the two layout checks
added, scores 0/6 on `[kspace-test]` and fails the new `[uaccess-test]`
check ("memory at the kernel's load address is the process's own": the
kernel lived at that address in every process, so `mmap` there was refused).
That boot is under QEMU, as is every intermediate step of the move
(`tools/qemu-uefi-arm64.sh`); the table above is the cloud run.

## Found on the way

- A user page table walked with an upper-half address has the same indices
  as the low address under it. Without a check, "is `0xFFFF_0000_4xxx_xxxx`
  mapped in this process?" is answered from the process's own mapping at
  `0x4xxx_xxxx`, and the kernel would then follow the pointer into its own
  memory. Every table walk refuses an address from the wrong half
  (`[uaccess-test]`, "a pointer beyond the user address range is refused").
- TLB invalidation by address passed the whole shifted address as the
  operand. For an upper-half address that sets the bits above the address
  field: the ASID, and on CPUs with the level hint (the cloud machine has
  it) a hint naming a different granule. The operand is masked now.
- The kernel-mode data abort handler treated a fault on any address below
  1 GiB as a device probe and skipped the instruction. With the kernel's
  devices in the upper half, only that window is treated so; a stray access
  to a low address is a fault, not a skipped load.
- `dc cvac`/`dc civac` in the interrupt-controller and virtio code took
  physical addresses; they take the kernel's address of the page now.
- The image builder put `/bin/zsh` on the image twice (see
  `../gce-20261215-nonblock`).

## Found by the two self-tests

`zig-agent-selftest` replays six recorded agent turns against a scripted
provider on 127.0.0.1, starting its own command-line program for each. Its
first run on Zigix ended in a kernel panic (`agent-selftest-first-run.txt`):

- `getcwd` returned the buffer address on aarch64. Linux returns the number
  of bytes written, terminator included; x86_64 returned the length without
  the terminator and did not write one. The program took the address for a
  length and asked `mmap` for 630 TiB with a hint.
- aarch64 `mmap` added that hint and length, the sum wrapped, and the
  kernel's overflow check fired: a panic from user space, with the process's
  VMA lock held, so its parent waited for good. `mmap`, `munmap`, `mprotect`,
  `mremap` and `brk` on both architectures did arithmetic on the caller's
  numbers before bounding them. They refuse numbers no process can have
  first now; x86's mmap region has a floor.

`[fs-test]` 23 and a new `[uaccess-test]` check cover the two. With them
fixed both self-tests pass on aarch64.

On x86_64 they then failed for two other reasons (`selftests-x86-first-run.txt`):

- The system call table had `unlinkat` at 261 and `renameat` at 263 (Linux:
  263 and 264), `renameat2` at 264 (316) and `clock_getres` at 227 (229).
  The in-tree library used the same wrong `renameat`, so nothing built in
  the tree noticed. `zig-db-selftest` did all its database work correctly and
  then could not delete its file: `unlinkat` reached `renameat`, EBADF.
- `statx` with a directory descriptor and a relative name looked the name up
  from the working directory. The agent's `read_file` tool got ENOENT for a
  file that was there.

`[fs-test]` 24 covers both, and writing it found a third x86_64 defect: a
system call returned with the caller's argument registers changed (handlers
shift their arguments inside the saved frame to share code with an older
call; Linux changes only `rax`, `rcx` and `r11`). Two `*at` calls in a row
failed with EBADF because the compiler kept `AT_FDCWD` in `rdi` across the
first. The dispatcher restores the argument registers on a plain return.

With these fixed both self-tests pass on both architectures (the table).

## Not covered

- `written-by-zigix-e2fsck.txt`: after Zigix has written to the filesystem,
  Linux's checker reports stale checksums (superblock, the inodes the kernel
  wrote, directory blocks it created, bitmaps). The kernel does not keep the
  metadata checksums the way Linux computes them; the roadmap has it as open.
- Boot paths other than UEFI: QEMU `-kernel` with no device tree boots this
  kernel to user space (`[kspace-test]` 6/6, 2 CPUs); a device-tree boot and
  the Raspberry Pi flat image are not tested. Nor is a machine with RAM
  above 64 GiB, where the entry stub's map ends before the kernel's own
  tables take over.
- With no network card at all (QEMU without `-device virtio-net-device`),
  loopback TCP does not deliver on aarch64 and `[poll-test]` fails.
