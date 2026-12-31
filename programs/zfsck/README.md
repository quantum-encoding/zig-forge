# zfsck

`zfsck` makes, reads, checks and repairs ext2, ext3 and ext4 filesystem images, with e2fsck's
exit codes and an undo file for every repair, in pure Zig.

It is a library (`@import("zfsck")`) and four programs. The core needs no operating system: the
caller supplies the allocator, the storage (`Device`: read, write, flush at byte offsets) and
the time. It compiles for `x86_64-freestanding` and `aarch64-freestanding`.

```sh
zfsck -n IMAGE            # check; exit 0 clean, 4 errors, 8 cannot check, 16 usage
zfsck -y IMAGE            # replay the journal and repair; exit 1 when errors were corrected
zfsck --undo IMAGE.undo IMAGE   # take the repair back, byte for byte
zfsck -n --replay IMAGE   # judge it as it would be after journal recovery (in memory)
zfsls -c IMAGE            # list the tree with SHA-256 sums; -x adds attributes
zfsls IMAGE /path/file    # copy a file out
zfsck-boot /dev/root      # a system repairs its own root before it is writable (zig build boot)
```

## Repairing

`zfsck -y` never writes a guess. It repairs a copy-on-write overlay in memory, checks the
result again until nothing is left to find, and only then touches the image. If it cannot get
that far it says why, exits 4 or 8, and the image is unchanged.

Then, in this order, each step flushed before the next:

1. the old contents of everything about to change go to an undo file (`IMAGE.undo`, or `-z`),
   which must not exist yet; there is no option to go without;
2. the superblock is marked as having errors;
3. the changes are written;
4. the repaired superblock is written.

Stopped at any point, take the repair back with `--undo` and start again: that loses nothing.
(Repairing the half-written image directly also ends clean, but may keep less.) `--undo`
checks the undo file and that every sector still holds its old or its repaired contents before
it writes anything; `-F` skips the second check.

`zfsck -y` writes to regular files only, never to a block device. An image that a loop device is using
is refused, mounted or not, and the file is locked meanwhile. Other ways of having an image in
use (a virtual machine, fuse2fs) cannot be detected: do not repair an image that is in use.

Files are kept wherever there is a choice. Lost ones go to `/lost+found` as `#<inode>`; blocks
shared by several files are copied for each. Two things are dropped where e2fsck rebuilds
them: a journal whose inode is damaged (`tune2fs -j` adds a new one) and a damaged resize
inode, which is only for growing online.

A quota file that is wrong is written anew. Limits and grace periods are kept wherever they
can still be read.

`zfsck-boot` is a static program for the start of a system. It repairs a block device without
asking if that loses nothing, keeps the old contents in free blocks of the same filesystem, and
takes a repair that was cut short back the next time. [BOOT.md](BOOT.md) has its rules, its exit
codes and what a kernel has to offer it. No system uses it yet.

A regular file with blocks past its end, as a power cut leaves one that was growing, is where the
two differ. `zfsck -y` makes the size cover the blocks, as `e2fsck -p` and `-y` do without asking (in an
extent tree with index blocks e2fsck frees them instead). `zfsck-boot` keeps the size and frees the
blocks: no `fsync` confirmed them, and they may hold what a deleted file had there. If the size
itself may be the damage it asks; BOOT.md says how it tells.

## Making images

```sh
zmkfs root.img 1G                                      # empty ext4
zmkfs -d rootfs --owner 0:0 --spec dev.txt root.img 1G # from a directory, as anyone
zmkfs --time 1700000000 --seed zigix-1 -d rootfs root.img 1G   # reproducible
```

`-d` copies files, directories, symbolic and hard links, fifos, sockets, device nodes, modes,
owners, times (to the nanosecond) and attributes, ACLs included. Runs of zero blocks become
holes. A spec file sets owners and modes and adds directories, fifos and devices, so none of
it needs root:

```
/dev         d 0755 0 0
/dev/console c 0600 0 5 5 1
/etc/shadow  - 0600 0 0
```

With `--time` (or `SOURCE_DATE_EPOCH`) and `--seed` the image depends only on the input: no
file is newer than the given time, and names are ordered by their bytes, not by the host.
Without `--seed` the UUID and hash seed are random.

Defaults: ext4 with extents, 64bit, flex_bg, metadata_csum, a journal, an index for large
directories and room to grow; 4096-byte blocks (1024 below 16 MiB), 256-byte inodes, one inode
per 16 KiB. `zmkfs` only writes regular files, and replaces one only with `-F`.

## What is checked

Superblock, group descriptors, bitmaps and counts; every inode, its flags, size, block count,
extent tree or indirect blocks; attributes; directories, their indexes and name hashes;
connection to the root; link counts; the quota files and what they say is in use; the journal
superblock; the multiple mount protection
block; every metadata checksum
(`metadata_csum` and `uninit_bg`). Every check is a full check; `-f` is accepted and ignored.

Checking works on an in-memory copy-on-write overlay over a file opened read-only. Memory and
time are bounded by the size of the image.

## Tests and details

`zig build test` runs the tests.

- [How it is tested, and against what](docs/TESTING.md)
- [What the audit covered](AUDIT.md)

## Not supported

- zmkfs: bigalloc, inline data, quotas, encryption, casefolding, meta_bg, the orphan file and
  metadata_csum_seed. Attributes over one block. `-d` reads the host through Linux system
  calls; the library's `mkfs.make` takes a tree from anywhere.
- A damaged log is replayed up to the first transaction whose descriptor, revoke or commit
  block is damaged. A data block that fails its own checksum is left out, and what follows it
  is replayed, as e2fsck and the kernel do.
- Fast commits with feature bits not known yet, or in a directory that is encrypted or kept
  inside its inode: refused before anything is written. One that makes no sense for the
  filesystem it is replayed on is left out, and zfsck says so.
- External journals are not read. `-n` ignores the journal unless `--replay` is given, as e2fsck
  does.
- Shared blocks on a full filesystem: e2fsck makes room by deleting a file, zfsck gives up.
- `-p` (preen), interactive questions, and rebuilding or compacting directories and extent
  trees that are not damaged.
- Name hashes of casefolded or encrypted directories are not checked.
- Refused outright: compression, dirdata, a journal on another device, unknown incompatible features.
