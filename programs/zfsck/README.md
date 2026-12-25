# zfsck

`zfsck` makes ext2, ext3 and ext4 filesystem images, reads them, and checks them read-only
with e2fsck's exit codes, in pure Zig.

It is a library (`@import("zfsck")`) and three programs. The core needs no operating system: the
caller supplies the allocator, the storage (`Device`: read, write, flush at byte offsets) and
the time. It compiles for `x86_64-freestanding` and `aarch64-freestanding`.

```sh
zfsck -n IMAGE            # check; exit 0 clean, 4 errors, 8 cannot check, 16 usage
zfsck -n --replay IMAGE   # judge it as it would be after journal recovery (in memory)
zfsls -c IMAGE            # list the tree with SHA-256 sums; -x adds attributes
zfsls IMAGE /path/file    # copy a file out
```

**It cannot repair a filesystem yet.** The checker already computes repairs, but only in
memory, and nothing writes them to an image.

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
connection to the root; link counts; the journal superblock; every metadata checksum
(`metadata_csum` and `uninit_bg`). Every check is a full check; `-f` is accepted and ignored.

Checking works on an in-memory copy-on-write overlay over a file opened read-only. Memory and
time are bounded by the size of the image.

## Not supported

- zmkfs: bigalloc, inline data, quotas, encryption, casefolding, meta_bg, the orphan file and
  metadata_csum_seed. Attributes over one block. `-d` reads the host through Linux system
  calls; the library's `mkfs.make` takes a tree from anywhere.
- Quota usage is not compared with the quota files.
- Journals: fast commits are not replayed (refused if present); external journals are not read.
- Replay is covered by no external comparison yet. Without `--replay` the journal is not used,
  as with `e2fsck -n`.
- Name hashes of casefolded or encrypted directories are not checked.
- Refused outright: compression, dirdata, external journal devices, unknown incompatible features.
- Images only. Block devices have not been tried.

## Compared with e2fsprogs 1.47.4

Measured 25 Dec 2026. `tools/anchors.py` reruns all of it; it needs mke2fs, e2fsck and debugfs.

| comparison | result |
|---|---|
| `matrix`: mke2fs images over 29 feature sets: verdict, and every file's type, mode, owner, links, size, mtime, inode (debugfs) and contents (SHA-256) | 29/29 agree |
| `corpus`: the 209 images of e2fsprogs' own test suite that ship as `f_*`/`j_*` `image.gz`: verdict of a read-only check | 195/209 agree, 14 documented differences |
| `corrupt`: random damage to sound images, seeds 5000-5399 | 397/400 verdicts agree, 3 documented stricter ones |

| `mkfs`: zmkfs images over 18 option sets, 24 MB to 3 GB: clean for `e2fsck -fn`; type, mode, owner, links, size and mtime of every file as debugfs reads them equal lstat of the source; four files' contents, two attributes, a long link and a wide device number; the same bytes from a copy of the source; clean again after `resize2fs` doubles it | 18/18 |

`e2fsck -fn` also calls empty images of 64 KB, 100 KB, 200 KB, 1, 2, 4 and 8 MB and 1 TB clean.
No kernel has mounted a zmkfs image in these tests: that needs root.

A verdict is clean, damaged or cannot check. The differences are listed with their reasons in
`KNOWN` in `tools/anchors.py`: eight images where e2fsck reports damage, answers "no" and still
exits 0; two where it gives up and zfsck finishes; one where it uses a backup superblock and
exits 0; an extent tree deeper than the kernel accepts, which it calls an optimisation; an
external journal; and quota usage, the one kind of damage in the corpus that zfsck misses. On four more
images `e2fsck -fn` deadlocks after failing to write to its read-only file, and `e2fsck -fy` on
a copy stands in for it. Which problems are reported is not compared, only the verdict.

The corpus is e2fsprogs' (GPL-2) and is not copied here:
<https://mirrors.edge.kernel.org/pub/linux/kernel/people/tytso/e2fsprogs/v1.47.4/e2fsprogs-1.47.4.tar.xz>,
SHA-256 `fd5bf388cbdbe006a3d3b318d983b2948382440acc85a87f1e7d108653e8db0b`.

## Tests

```sh
zig build test            # unit, golden images, injuries, a few hostile seeds, freestanding
zig build fuzz && zig-out/bin/zfsck-fuzz FIRST COUNT
python3 -I tools/anchors.py matrix|corrupt|mkfs WORKDIR
python3 -I tools/anchors.py corpus WORKDIR E2FSPROGS_SOURCE
```

- `src/testdata`: images made by mke2fs, trees read by debugfs and hashes computed by debugfs
  (`tools/gen_fixtures.py`; versions and sums in `SOURCES`). CRC values are from RFC 3720 and
  the CRC RevEng catalogue.
- `src/injuries.zig`: one precise injury per rule, which must be named and, in memory, repaired.
- `src/mkfs_test.zig`: mkfs in memory over versions, sizes and random options, checked and read
  back by zfsck itself; a regression guard, not an anchor.
- Hostile input: seeds 1000-1199 and 1400-1599 over four images gave 1600 cases with no crash,
  no change to the image, and every repair in memory ending clean.
- `MUTATIONS.md`: what breaks when each rule is broken.
