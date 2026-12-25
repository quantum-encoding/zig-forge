# zfsck

`zfsck` reads ext2, ext3 and ext4 filesystem images and checks them read-only, with
e2fsck's exit codes, in pure Zig.

It is a library (`@import("zfsck")`) and two programs. The core needs no operating system: the
caller supplies the allocator, the storage (`Device`: read, write, flush at byte offsets) and
the time. It compiles for `x86_64-freestanding` and `aarch64-freestanding`.

```sh
zfsck -n IMAGE            # check; exit 0 clean, 4 errors, 8 cannot check, 16 usage
zfsck -n --replay IMAGE   # judge it as it would be after journal recovery (in memory)
zfsls -c IMAGE            # list the tree with SHA-256 sums; -x adds attributes
zfsls IMAGE /path/file    # copy a file out
```

**It cannot repair or create filesystems yet.** The checker already computes repairs, but
only in memory, and nothing writes them to an image.

## What is checked

Superblock, group descriptors, bitmaps and counts; every inode, its flags, size, block count,
extent tree or indirect blocks; attributes; directories, their indexes and name hashes;
connection to the root; link counts; the journal superblock; every metadata checksum
(`metadata_csum` and `uninit_bg`). Every check is a full check; `-f` is accepted and ignored.

Checking works on an in-memory copy-on-write overlay over a file opened read-only. Memory and
time are bounded by the size of the image.

## Not supported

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
python3 -I tools/anchors.py matrix|corrupt WORKDIR
python3 -I tools/anchors.py corpus WORKDIR E2FSPROGS_SOURCE
```

- `src/testdata`: images made by mke2fs, trees read by debugfs and hashes computed by debugfs
  (`tools/gen_fixtures.py`; versions and sums in `SOURCES`). CRC values are from RFC 3720 and
  the CRC RevEng catalogue.
- `src/injuries.zig`: one precise injury per rule, which must be named and, in memory, repaired.
- Hostile input: seeds 1000-1199 and 1400-1599 over four images gave 1600 cases with no crash,
  no change to the image, and every repair in memory ending clean.
- `MUTATIONS.md`: what breaks when each rule is broken.
