# What e2fsck says after Zigix has written: QEMU runs, 2026-12-15

Each file is `e2fsck -fn` (1.47.0) on the root partition of an image that
Zigix booted from with its writes kept (`SNAP=off tools/qemu-uefi-*.sh`, 4
CPUs, stopped by the time limit after zinit's tests had run: they create,
append to, truncate, rename and remove files and directories on the root
filesystem). The image as built passes the same check.

| file | kernel | exit status |
|---|---|---|
| `before-*.txt` | main before the change | 4: stale superblock checksum (the backup is used), an inode bitmap checksum, free counts, every inode the kernel wrote, 8 directory blocks |
| `after-superblock-bitmaps-*.txt` | superblock, bitmap and group-descriptor checksums written | 4: the inodes and the directory blocks |
| `after-inodes-*.txt` | and inode records declare their extra size, have times and a deletion time | 4: the 8 directory blocks |
| `after-*.txt` | and directory blocks get a checksum tail | 0 |

Not covered by these runs: htree directories that split (interior nodes have
a checksum of their own, which the kernel does not write), extent-tree
blocks outside the inode, extended-attribute blocks, a journal replay.
