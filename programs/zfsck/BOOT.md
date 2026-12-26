# Repairing the root at boot

How a system repairs the filesystem it starts from, before anything writes to it, and what
Zigix needs for that. `zfsck-boot` is ready; nothing in zigix-os uses it yet.

```sh
zig build boot        # zig-out/bin/zfsck-boot-x86_64 and zfsck-boot-aarch64
```

Both are static, use Linux system calls only and need no libc, no `/proc` and no second
filesystem. `src/boot.zig` is the same thing as a library, for a kernel that wants to call it.

## In short

1. The kernel finds that the root was not unmounted and mounts it **read-only**.
2. `zinit` runs `/bin/zfsck-boot /dev/root`.
3. Exit 3, repaired: `zinit` restarts the machine. The kernel now finds a root that was
   unmounted, and mounts it writable.
4. Exit 4 or 8, or a program that died: the root stays read-only, and the console says why.

Restarting instead of making the mounted root writable means that no kernel cache, open file or
running program has to be brought in line with a disk that changed underneath it. A repaired
root is always read by a kernel that never saw the old one.

## The program

    zfsck-boot [-n] [-y] [-f] DEVICE

| exit | meaning | what to do |
|---|---|---|
| 0 | it was unmounted, or a full check found nothing | go on |
| 3 | repaired | restart |
| 4 | must not be written to; the reason is printed | stay read-only, maintenance prompt |
| 8 | could not be read or written, or no memory | stay read-only, maintenance prompt |
| 16 | wrong arguments | |
| killed | it stopped itself (safety checks are compiled in) | as 8 |

`-n` writes nothing, `-f` checks even what was unmounted, `-y` also repairs what costs
something. `-y` is for a person who has read the list, not for a boot script.

**What it repairs without asking** is what loses nothing that could still be had: free counts,
bitmaps, link counts, checksums of bitmaps, a log to replay, files that were deleted while
open, blocks past the end of a file (see below), names of files that no longer exist, files
without a name (they go to `/lost+found`), quota usage. `Kind.routine`
in `src/problem.zig` is the list. One problem outside it and nothing at all is written: exit 4.

**Blocks past the end of a regular file** are freed and the size stays: the file was growing, and
nobody was told that this part of it is safe. What is behind the end in the last block is
cleared, so that it does not show when the file grows; whether the kernel does that too makes
no difference then. The size itself must not be what is damaged, or the file would go with it:

- with `metadata_csum` the inode's checksum has to be right;
- without it, the inode's block count may not be larger than what the file has up to its end,
  with its map blocks. A kernel that writes size and count together, after the new blocks are in
  the map, leaves both as they were. If only the size is damaged, the count still speaks for
  all the blocks. A kernel that writes the count ahead of the size is refused here.

If not, it is damage like any other: exit 4, and with `-y` the size grows to cover the blocks. The same
goes for a block that another file has too. Blocks allocated ahead (unwritten extents) stay, and
the files that keep something past their end on purpose, those with fs-verity, are left alone.
Directories and other types are never shortened. One block past the end is freed as well, where
e2fsck finds nothing wrong. The tail of a last block is only cleared in files that had blocks past the
end.

**A power cut during the repair** is taken back at the next start. There is no other disk for an
undo file, so the old contents go to blocks that are free before and after the repair, and the
first sector of the filesystem, which ext2, ext3 and ext4 leave to boot loaders, says where.
Order, each step flushed before the next: wipe the store's header; write the mark; fill the
store; write its header; change the filesystem; mark the repair as done. If the first sector
holds anything else, nothing is written: exit 4.

The mark, little-endian, 512 bytes at offset 0 of the partition:

| offset | size | |
|---|---|---|
| 0 | 8 | `ZFSCKBT1` |
| 8 | 4 | 1: a repair has begun; 2: none is under way |
| 12 | 4 | runs of the undo store, at most 39 |
| 16 | 8 | seconds since 1970, 0 without a clock |
| 24 | 8 | size of the partition in bytes |
| 32 | 4 | finished repairs in a row, each within 10 minutes of the last |
| 40 | 12 each | runs: first KiB (8), length in KiB (4) |
| 508 | 4 | CRC-32C of the 508 bytes before |

After three finished repairs within minutes of each other the fourth is refused, so that a disk
that does not keep what it is told ends at a prompt and not in a loop. That needs a clock;
without one there is no such limit.

Multiple mount protection needs waiting, which this program does not do: a root that has it, and
is not marked free, is refused.

## What zigix-os needs

Read in zigix-os on 25 Dec 2026; line numbers will move.

| file | change |
|---|---|
| `kernel/fs/ext2.zig`, `kernel/arch/aarch64/ext2.zig` | `init` reads sector 0 as well. If it is a mark in state 1 (magic, CRC and state as above), the root counts as not unmounted **whatever `s_state` says**: the power may have failed between the last write of the repair and the mark. |
| the same, `afterStop` | If the root was not unmounted and has `/bin/zfsck-boot`, set `damaged` (better called `read_only` then) and return. The quick check in `extcheck` stays for a root without the program. |
| the same | `pub fn awaitsRepair() bool`, for the next two. |
| `kernel/core/rootdev.zig` (new) | The rules of `/dev/root`, shared by both architectures: whole 512-byte sectors at a multiple of 512, never past the end of the partition; opened for writing by one process at a time, uid 0, and only while `awaitsRepair()`. |
| `kernel/fs/devfs.zig`, `kernel/arch/aarch64/devfs.zig` | Register `root`, a block device, mode 0600, on top of `block_io.readSectors`, `writeSectors` and `flush`, which already add the partition's offset. Operations: `pread64`, `pwrite64`, `lseek` (`SEEK_END` answers the size in bytes), `fsync`. A failed write or flush is EIO. |
| `kernel/main.zig`, `kernel/arch/aarch64/boot.zig` | Keep the partition's length from `gpt.findLinuxRootPartition` (`end_lba - start_lba + 1`; without GPT the disk's size). Leave out `swap.init()`, `testExt2()` and `createResolvConf()` while `awaitsRepair()`. |
| `userspace/zinit/main.zig` | First thing: if `/dev/root` can be opened for writing, close it, run `/bin/zfsck-boot /dev/root` with the console as its output and wait. 3: `reboot(RESTART)`. Anything else: `spawnLogin(true)`, the maintenance prompt, and none of the start-up tests. |
| `mkimage.sh` | Build it at the pinned zig-forge commit (`zig build boot`, which sets its own optimize mode), copy the one for the architecture to `/bin/zfsck-boot`, list it in `/MANIFEST`. |
| `tools/cut-test.py` | The acceptance test: in every state between two flushes the machine has to reach a writable root by itself or say why not, and `e2fsck -fn` has to agree afterwards. Then the same with the power cut during the repair. |

System calls used: `open` (`openat` on aarch64), `lseek`, `pread64`, `pwrite64`, `fsync`, `brk`,
`clock_gettime`, `write`, `exit`; and by Zig's start code `prlimit64`, `rt_sigaction` and
`sigaltstack`. Both Zigix kernels have all of them.

The kernel must not write to the root in any way while it is mounted read-only: no superblock,
no access times, no swap. The mark in `s_state` (`markInUse`) is already left out then.

## Decisions

- **A process, not a part of the kernel.** The checker reads hostile bytes. If it is wrong or
  runs out of memory, a process dies and the root stays read-only.
- **From the root itself.** If the damage is such that `/bin/zfsck-boot` cannot be read, it is
  not one to repair unattended. Keeping the program inside the kernel image would cover that
  case too, at 0.7 MB; it can be added later without changing anything here.
- **Its own sector for the mark, not a file.** A file would need the filesystem to be right.
- **Reading only is the safe side.** Every way of failing ends there.

A system that has another disk, or Linux, can always repair the partition with `zfsck -y` on an
image of it; that takes a repair that was cut short back first. e2fsck does not know the mark:
after it has repaired such a root, `zfsck-boot` finds that somebody wrote to it, says so, and
`zfsck-boot -y` checks it as it is and clears the mark.
