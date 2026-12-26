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

## Compared with e2fsprogs 1.47.4

Measured 25 Dec 2026. `tools/anchors.py` reruns all of it; it needs mke2fs, e2fsck,
debugfs, dumpe2fs and resize2fs.

| comparison | result |
|---|---|
| `matrix`: mke2fs images over 33 feature sets: verdict, and every file's type, mode, owner, links, size, mtime, inode (debugfs) and contents (SHA-256) | 33/33 agree |
| `corpus`: the 209 images of e2fsprogs' own test suite that ship as `f_*`/`j_*` `image.gz`: verdict of a read-only check | 196/209 agree, 13 documented differences |
| `corrupt`: random damage to sound images, seeds 5000-5399 | 397/400 verdicts agree, 3 documented stricter ones |
| `mkfs`: zmkfs images over 18 option sets, 24 MB to 3 GB: clean for `e2fsck -fn`; dumpe2fs reads the label, UUID, features and hash seed asked for, group counts that match the bitmaps, and a backup superblock; type, mode, owner, links, size and mtime of every file as debugfs reads them equal lstat of the source; four files' contents, two attributes, a long link and a wide device number; the same bytes from a copy of the source; clean again after `resize2fs` doubles it | 18/18 |
| `repair`: `zfsck -y` on the same 209 images: afterwards `e2fsck -fn` finds nothing and `--undo` restores the image byte for byte | 202/209; 3 more that `e2fsck -fy` cannot use either; 4 documented |
| exit status against the suite's own `expect.1`, for the 158 of them that are a plain repair | 148/158; the others are listed by the runner |
| the files left: names, modes, owners, sizes, contents | 186/203 as after `e2fsck -fy` |
| `mend`: random damage to sound images, seeds 1000-1299: clean for `e2fsck -fn` after `zfsck -y`, or left alone (2 of them) | 300/300 |
| `tools/survive.py`: one field of the format given a wrong value, seeds 6001000-6004999: clean for `e2fsck -fn` afterwards, and no file lost that `e2fsck -fy` saves | 4000/4000; in 145 zfsck saved contents that e2fsck did not |
| `tools/sweep.py`: odd values in every field that debugfs can set, on eight kinds of filesystem, 29821 changes: damage that `e2fsck -fn` reports and zfsck does not, or that `e2fsck -fn` finds after `zfsck -y` | 0; in 1019 zfsck is stricter or refuses |
| `crash`: a random part of a repair's sectors written, over the whole corpus: a second repair is clean for e2fsck, and `--undo` restores the original | 171/171 (seeds 0-2) |
| `journal`: random journals written by debugfs in 7 formats, some with a damaged log: the blocks they name are what `e2fsck -fy` leaves | 140/140 (812 transactions, 42 damaged logs). With other seeds e2fsck now and then discards a damaged log whole, where zfsck replays the transactions before the damage |
| `tools/fast_kernel.py`: a random workload on ext4 with fast commits, mounted by Linux 6.1; the image copied while in use: names, inode numbers, modes and links after `zfsck -y` are those the mounted filesystem had | 120/120 (seeds 1000-1059 and 2000-2059, 2106 fast commits) |
| `tools/quota_kernel.py`: quota files that Linux 6.1 kept during a random workload by many owners, with limits: right as they are; then, with random bytes in them changed, after `zfsck -y`: nothing for `e2fsck -fn` to find, and the usage that was there | 200/200 (seeds 0-39, 1000-1039, 2000-2039, 3000-3039 and 4000-4039, 14453 entries); 4537 of 4566 limits survived, 4229 with `e2fsck -fy` |
| `tools/past_end.py`: files in nine kinds of filesystem given a smaller size with debugfs; after `zfsck-boot`, `e2fsck -fn` finds nothing, the files are their first bytes and have the blocks they have after `debugfs punch`, or up to three empty map blocks more; with a wrong checksum or the full block count it refuses and writes nothing | 540/540 (378 repaired, 162 refused; 90 seeds each from 10000, 11000, 12000, 13000, 14000 and 15000) |
| `tools/boot_kernel.py`: filesystems that Linux 6.1 had mounted, copied in the middle of a workload; `zfsck-boot` on the copy, killed at a random write up to three times: `e2fsck -fn` finds nothing and every synced file is whole, or the copy is refused | 400 disks (seeds 3001-3200 and 4001-4200), 360 kills: 348 sound, 52 refused, 0 wrong |

In 10 of those 120 the kernel's own replay lost names or could not mount the copy, so what was
mounted is the reference, not that replay.

`e2fsck -fn` also calls empty images of 64 KB, 100 KB, 200 KB, 1, 2, 4 and 8 MB and 1 TB clean.

A verdict is clean, damaged or cannot check. The differences are listed with their reasons in
`KNOWN` in `tools/anchors.py`: eight images where e2fsck reports damage, answers "no" and still
exits 0; two where it gives up and zfsck finishes; one where it uses a backup superblock and
exits 0; an extent tree deeper than the kernel accepts, which it calls an optimisation; and an
external journal. On
four more images `e2fsck -fn` deadlocks after failing to write to its read-only file, and `e2fsck -fy` on
a copy stands in for it. Which problems are reported is not compared, only the verdict.

The corpus is e2fsprogs' (GPL-2) and is not copied here:
<https://mirrors.edge.kernel.org/pub/linux/kernel/people/tytso/e2fsprogs/v1.47.4/e2fsprogs-1.47.4.tar.xz>,
SHA-256 `fd5bf388cbdbe006a3d3b318d983b2948382440acc85a87f1e7d108653e8db0b`.

## Tests

```sh
zig build test            # unit, golden images, injuries, a few hostile seeds, freestanding
zig build fuzz && zig-out/bin/zfsck-fuzz FIRST COUNT [boot]
python3 -I tools/anchors.py matrix|corrupt|mkfs|mend|journal|mmp WORKDIR
python3 -I tools/anchors.py corpus|repair|crash WORKDIR E2FSPROGS_SOURCE
python3 -I tools/sweep.py WORKDIR [PART OF]          # one odd value in every field, next to e2fsck
python3 -I tools/survive.py WORKDIR [COUNT] [SEED]   # names and contents left, next to e2fsck -fy
sudo python3 -I tools/fast_kernel.py WORKDIR [COUNT] [SEED]   # mounts images: use a spare machine
sudo python3 -I tools/quota_kernel.py WORKDIR [COUNT] [SEED]  # the same; needs setquota
sudo python3 -I tools/boot_kernel.py WORKDIR [COUNT] [SEED]   # the same; needs strace
```

- `src/testdata`: images made by mke2fs, trees read by debugfs and hashes computed by debugfs
  (`tools/gen_fixtures.py`; versions and sums in `SOURCES`). CRC values are from RFC 3720 and
  the CRC RevEng catalogue.
- `src/injuries.zig`: one precise injury per rule, which must be named and, in memory, repaired.
- `src/testdata/journal_*`: journals written by debugfs with the blocks e2fsck leaves.
- `src/sweep_test.zig`: every field that debugfs can set, given odd values one at a time in five
  images; 1386 changes on which e2fsck's recorded verdict has to be zfsck's (`tools/sweep.py`).
- `src/rules_test.zig`: rules that a whole repair does not show when they break: the protection
  block's states, what an undo file must look like, the order of writing back, and where superblock
  copies and descriptors lie according to dumpe2fs (`tools/gen_layout.py`).
- `src/fast_test.zig`: `journal_fast` was written by Linux and copied while mounted; its tree is
  what Linux makes of it. The other fast commits there are built by hand.
- `src/quota_test.zig`: quota files that Linux kept, what debugfs reads from them, and what
  e2fsck makes of them, byte for byte.
- `src/repair_test.zig`: power cuts during repair, where any subset of the sectors written since
  the last flush may have reached the image and the undo file; at every single write of a small
  repair, and at random ones over damaged images.
- `src/boot_test.zig`: the same for a repair at boot, whose undo store is on the device itself, and
  for the repair after a cut being cut short in turn.
- `src/past_end_test.zig`: blocks past the end of a file, what is freed and what is not, and a cut
  at every write of that repair.
- `src/mkfs_test.zig`: mkfs in memory over versions, sizes and random options, checked and read
  back by zfsck itself; a regression guard, not an anchor.
- Hostile input, in ReleaseSafe: 801,000 cases over ten images, some with journals to replay, and
  83,000 repairs at boot (90,000 and 12,000 of them on the final code). No crash, no change to the image, every repair in memory clean or refused.
- `MUTATIONS.md`: what breaks when each rule is broken. `AUDIT.md`: what was audited, and what not.
