# Audit of zig_archive

26 December 2026, by two sessions that did not write the code and worked apart, from commits `d7467cf0`
and `399884a5`. Zig 0.17.0 with the forge's patches, x86_64 Linux. All numbers under "Run" are of the
code with what both of them mended.

## Read

All of `src/` and the tools, asking what somebody can do who writes the archive, and what is in the
directory already.

## Found and mended

Shown with the other programs, each with a test that fails without the change:

- **tar archives with two meanings.** The README promises to refuse them; these were taken.
  - An old GNU map that has ended and is said to go on: GNU tar 1.34 lists an entry that libarchive,
    CPython and this did not.
  - Sparse records before a header without pax's magic: GNU tar passes over the entries behind it,
    without an error. Sparse records that are not all there, or do not agree.
  - Type `S` without GNU's magic: libarchive gives other contents.
  - A prefix in GNU's header or in one without a magic, which some programs put before the name.
  - `path`, `linkpath` and `size` as empty records, and more records in the padding behind them, which
    CPython reads.
- **cpio archives with two meanings.** GNU cpio goes by the first header and passes over entries of the
  other kind (070701 and 070702), which were listed here.
- **ZIP names.** Info-ZIP's second name could be any other than the first. Now it can only say how
  bytes outside of ASCII are to be read.
- **Deep names.** An entry in another directory than the one before opens each directory on the way:
  20,000 entries that take turns between two directories 2,040 deep, 45 KiB compressed, took 61 s. Now
  `max_depth` is 256 unless it is set.
- **Sparse files with many parts.** 2^20 single bytes between holes, 1.9 MB, took 4 GiB on the disk and
  counted as 1 MiB. Each part behind a hole counts as a block.
- **Zstandard in ZIP, time.** Each of 200,000 entries of a few bytes could ask for a window of 128 MiB:
  not finished after 100 s. Memory for the window is bounded by the size of the contents (`content_max`
  in `zig_zstd`): 40 s and 39 MB.
- **`zarchive create` left out a file** without a word if it had the archive's inode number on another
  file system. `tools/extract.sh` has a test with two of them.

Nothing was found that leaves the target directory, or reads or writes outside of memory.

## Run

| What | Result |
|---|---|
| `zig build test`, empty cache | 54 of 54 |
| `tools/partners.zig`, ReleaseSafe, three times 500 s, against libarchive 3.6.2 | no crash; the differences are below |
| Archives of a generator written for this audit, 48,000 each of tar, ZIP and cpio, against libarchive, Go 1.25.5, CPython 3.11, GNU tar 1.34, GNU cpio | what is taken here has the same files there, but for what is below; of cpio 19,290 are taken and all are the same in both. Without 8,000 ZIP archives for libarchive, as the program around it did not end |
| `tools/fuzz.zig`, 400 s each | 1,544,960 and 1,474,176 read, 486,336 extracted; none out of the directory |
| 154,000 hostile archives extracted next to files that must not change, some while links were put in the way; before the two sessions' work was joined | nothing outside was touched |
| `tools/interop.sh`, `tools/extract.sh` | 283 comparisons and all of `extract.sh`, the same |
| `tools/mutate.py` | 218 of 219 noticed; the other is explained in `MUTATIONS.md` |
| `zig-lens --strict` | clean |

`tools/partners.zig` puts archives together from entries of the test files, changes fields and records, and
makes the sums right. Where both take one and differ:

- tar: libarchive has 0 bytes or other sizes for some damaged sparse files, takes type `D` for a directory
  as GNU tar does, and does not list entries that GNU tar and CPython do. GNU tar shows a
  `GNU.volume.label` as one more line. Go refuses or renames what has a type it does not know.
- ZIP: times (this prefers those of the extra fields), backslashes that libarchive turns to slashes, and
  what is a directory if name and attributes do not agree: a name without a slash is a file here, whatever
  its attributes say.
- cpio: names of one file, which the list here shows as links to the first.

## Known, and left

- `zip.Reader.find` goes through all entries.
- The local header of a ZIP entry is compared when it is opened, not when the directory is read.
- A hole of 1 TiB is made as asked: it takes no space, and `max_file` bounds it.

## Not looked at

macOS, 32-bit and big-endian targets; decompression, which is `zig_inflate`'s and `zig_zstd`'s, each with
its own audit.
