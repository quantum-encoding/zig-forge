# Audit of zig_archive

26 December 2026, by a session that did not write the code, from commit `399884a5`. Zig 0.17.0 with
the forge's patches, x86_64 Linux.

## Read

All of `src/`, asking what somebody can do who writes the archive, and what is in the directory already.

## Found and mended

- **tar archives with two meanings.** The README promises to refuse them; three kinds of sparse files were
  taken. An old GNU header whose map has ended and is said to go on: GNU tar 1.34 lists an entry that
  libarchive, CPython and this did not. Sparse records before a header without pax's magic: GNU tar passes
  over the entries behind it, without an error. Type `S` without GNU's magic: libarchive gives other
  contents. All are `error.Ambiguous`.
- **Deep names.** An entry in another directory than the one before opens each directory on the way: 4,000
  entries 2,030 directories deep, 63 KB compressed, took 8.8 s, and the time grows with their number.
  `max_depth` is 256 unless it is set.
- **`zarchive create` left out a file** without a word if it had the archive's inode number on another disk.
  The size and times are compared as well. Shown by hand with two tmpfs, 2,999 files of 3,000; there is
  no test for it, as that needs two disks.

Nothing was found that leaves the target directory, or reads or writes outside of memory.

## Run

| What | Result |
|---|---|
| `zig build test`, empty cache | 51 of 51 |
| `tools/partners.zig`, ReleaseSafe, against libarchive 3.6.2 | 10,003,904 archives, no crash; the differences are below |
| The first 3,000 of seed 1 that both take and list differently, put to CPython 3.11 and, if tar, to GNU tar 1.34 | GNU tar lists as many entries as this, or ends with an error |
| 7,051 tar archives taken here, put to GNU tar | 6,915 the same names, 134 end with an error there, 2 have line feeds in names and were not compared |
| `tools/fuzz.zig`, 420 s each | 4,782,272 read, 1,712,320 extracted, none out of the directory |
| `tools/mutate.py` | 200 of 201 noticed; the other is explained in `MUTATIONS.md` |
| `zig-lens --strict` | clean |

`tools/partners.zig` puts archives together from entries of the test files, changes fields and records, and
makes the sums right. Where both take one and differ:

- tar: libarchive has 0 bytes or other sizes for some damaged sparse files, takes type `D` for a directory,
  and does not list entries that GNU tar and CPython do.
- ZIP: times (this prefers those of the extra fields), backslashes that libarchive turns to slashes, and
  what is a directory if name and attributes do not agree.
- cpio: names of one file, which the list here shows as links to the first.

## Known, and left

- `zip.Reader.find` goes through all entries.
- The local header of a ZIP entry is compared when it is opened, not when the directory is read.

## Not looked at

macOS, 32-bit and big-endian targets; who changes the directory while files are made, beyond reading the
code for it; decompression, which is `zig_inflate`'s and `zig_zstd`'s, each with its own audit.
