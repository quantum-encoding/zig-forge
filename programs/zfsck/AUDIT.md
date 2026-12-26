# Audit of zfsck

25 and 26 Dec 2026, starting from commit `57171ce9`, on the code of `705ea841`; only tools,
documents and the part for `zfsck-boot` named under "Changed" came after it.

The auditor did not write the checker, the repair, the journal replay or `zmkfs`. The auditor did
write what was added since: fast commits, quota files, the repair at boot, `locate.zig` and `mmp.zig`,
and the changes below. A second reader has read those parts, apart from the last changes, and found
no fault by reading; their tests with random damage found four things, all corrected.

**Verdict: promote, for exactly this scope:** ext2, ext3 and ext4 **image files**: reading, listing,
checking, repairing with an undo file, and making them, through `@import("zfsck")`, `zfsck`, `zfsls`
and `zmkfs`. **Not yet: `zfsck-boot`** on a real root. It has only met disks that Linux left behind,
and no system has started with it.

## Checked

- The README's first sentence and every command in it, run as written. The numbers in its table
  come from runs on this code, except the large ones of `fast_kernel`, `quota_kernel` and
  `boot_kernel`, from earlier commits of the same day. Shorter ones on this code: 60 of 60, 40 of 40,
  and 120 disks with 121 kills: 114 sound,
  6 refused, 0 wrong. All refused ones were ext2 or ext4 without a journal, where directories or inodes had not
  reached the disk: there a power cut can leave what `zfsck-boot` does not repair without asking.
- Anchors. The fixtures are made by mke2fs, debugfs, e2fsck and Linux. `tools/gen_fixtures.py`, run
  again with e2fsprogs 1.47.4, gives the same name hashes and the same replayed journal blocks; the
  file listings differ only in what comes from the machine (times, inode order, the group's
  number). All sums in `SOURCES` match. There are no tests here that only compare the code with
  itself, except those in `src/mkfs_test.zig`, whose images `anchors.py mkfs` gives to e2fsck.
- Every damaged image of e2fsprogs' test suite, and random damage judged by `e2fsck -fn`
  afterwards: the table in the README.
- `tools/sweep.py`, new: every field that debugfs can set, ten values each, on eight kinds of
  filesystem. 29,821 changes: no damage that `e2fsck -fn` reports was
  missed, and wherever `zfsck -y` repaired, `e2fsck -fn` found nothing. In 1,019 the verdicts differ:
  zfsck was stricter or refused.
- `tools/survive.py`: 4000 cases on this code, seeds 6001000-6004999. Nothing for `e2fsck -fn` to
  find afterwards, no file lost that e2fsck saves.
- The second reader's own script, random damage to six kinds of filesystem with a tree of 420 files:
  8,200 images on this code, 9 refused, nothing for `e2fsck -fn` to find in the others.
- Fuzzing in ReleaseSafe: 90,000 damaged images checked and repaired in memory, and 12,000
  repairs at boot with power cuts, on this code; 711,000 and 71,000 on `12354789`. No failure.
- `zig build test` with a fresh cache on x86_64 Linux in Debug: 124 of 124 (135 of 135
  with the part for `zfsck-boot`). The programs compile
  with Zig 0.16 and 0.17, and `zig-lens --strict` finds nothing that gates.
- Time and memory: an image of 20 GiB with 300,000 files takes 0.9 s to check. An empty one of 8 TiB
  takes 1.5 s and 106 MiB, where e2fsck takes 1.2 s and 8 MiB.

## Mutations

143 named ones (`MUTATIONS.md`), all caught, 12 only after a test was made better.

Besides, on `12354789`, every condition was switched off in turn, mechanically, in ten source
files. 573 of those changes to `if` conditions passed the tests. Of these, 266 change what the program does to
at least one of 465 images (209 from e2fsprogs, the rest damaged at random), so the comparison with
e2fsck sees them. Of the 307 others, 35 are caught by tests written for this audit. That leaves
about 275 that no test or image tells apart. They were read in a list, not proven harmless one by
one. Most are second lines of defence behind another check, shortcuts, or choices between two
candidates for a table; `locate.zig`, `check_dirs.zig` and `check_inodes.zig` have the most. Survivors
of the other kinds of mechanical change (limits off by one, `and` for `or`) were not sorted.

## Changed

- A block that is written because the journal's inode, the protection block's number or an orphan file
  without checksums names it is written only if no other file has it. If one has, the journal, the
  protection or the orphan file goes instead.
- A size that no file kept in its inode can have is corrected to what is there.
- A filesystem whose journal is on another device is refused, as e2fsck does without that device.
  A device number without a UUID, and a UUID next to a journal that is here, are cleared.
- After the audit, in `zfsck-boot` only: blocks past the end of a regular file are freed and the size
  stays (`src/past_end_test.zig`, `tools/past_end.py`). The second reader has not read this part.
- A deletion time that could be an inode number is corrected without exception.
- Before a repair is written, the protection block is asked again with the superblock that the
  check settled on.
- The resize inode's flags and attributes, the size of unused reserved inodes, quota numbers
  without the feature, the flex group size, the name encoding, and reserved descriptor blocks in
  revision 0 are judged as e2fsck judges them.
- Earlier the same day: blocks that files share, tables and superblocks that contradict each other,
  many lost files at once, and a file whose mapping is nonsense. The commits of
  `src/check*.zig` and `src/locate.zig` say what the code does.

## Where it differs from e2fsck

Stricter: counts in the superblock, quota and orphan numbers without their feature, journal fields that
contradict the flags, and the extra inode size are reported where `e2fsck -fn` says nothing.
Refused, with the image left alone: features it does not know, and a geometry that contradicts
itself when no backup superblock helps; e2fsck repairs a few of those. Without free blocks to
separate shared ones it gives up, where e2fsck deletes a file.

## Not checked

- Block devices with `zfsck -y`: it refuses them. Real hardware, for any of the programs.
- Images with more than 2^32 blocks, beyond their superblock and descriptors.
- Encrypted and casefolded directories, except that their names are left alone.
- Journals with 64-bit block numbers above 2^32, and journals on another device.
- Big-endian machines, and Zigix.
- Kernels other than Linux 6.1 for fast commits and quota files.
