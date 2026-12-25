# zig_fs_image

Reads, writes, makes and checks FAT12, FAT16, FAT32 (with long names) and exFAT filesystem
images, in pure Zig and without mounting them: a library, and the command line tool `zfsimg`.

The core needs no operating system. The caller supplies storage (`Device`: read, write and
flush at byte offsets), memory and the time. It compiles for x86_64, aarch64 and riscv64
freestanding targets.

```sh
zfsimg mkfs fat32 --size 64M --label BOOT boot.img
zfsimg mkfs exfat --size 4G --label CARD card.img
zfsimg put boot.img EFI /EFI               # a file or a whole directory
zfsimg ls -c boot.img                      # everything in it, with SHA-256
zfsimg get boot.img /EFI out               # copy out; `out` must not exist
zfsimg mkdir|rm|mv|cat|info ...            # `zfsimg --help`
zfsimg check boot.img                      # 0 clean, 4 problems left
zfsimg check -y boot.img                   # clean up after a power cut
zfsimg ls --offset 1048576 disk.img        # a partition of a disk
```

```zig
const fat = @import("zig_fs_image").fat; // or .exfat, which has the same functions

var v: fat.Volume = try .open(gpa, device, .{ .write = true, .now = seconds_since_1970 });
const dir = try (try v.makeDir(v.root(), "logs")).asDir();
var file = try v.writeFile(dir, "first.txt", &reader); // whole file, from a std.Io.Reader
try v.write(&file, 100, "in place");
try v.resize(&file, 50);
const n = try v.read(&file, 0, &buffer);
_ = try v.rename(&file, v.root(), "second.txt", .{});
try v.close();                                         // or `sync`, or `deinit` without writing
```

## After a power cut

Neither FAT nor exFAT has a journal, but the order of the writes decides what a power cut can do. Here nothing
on the disk ever refers to a cluster that is not written and allocated, and no cluster is let
go before what referred to it is gone; the device is flushed between those steps. This takes for
granted that the device writes a sector of 512 bytes whole or not at all, and that a flush
means what it says. Everything else may be lost or reordered.

After a power cut at any moment:

- Files and directories that were not being changed are whole.
- `writeFile` leaves the old contents or the new ones, so there has to be room for both.
  `makeDir` and `remove` happen or do not. `rename` too, except that a file that had to be copied can
  be there under both names, each with all its contents.
- `write` and `resize` work in place: the file itself may be a mixture of old and new.
- What can be left over is clusters that belong to nothing, a chain longer than its file,
  parts of a long name without a file, a wrong count of free clusters, copies of the FAT that
  differ, and the mark "not cleanly unmounted". `fsck.fat -a` and `zfsimg check -y` clean
  that up. With exFAT it is clusters that belong to nothing, a chain longer than its file, entries
  of a set whose first one is gone, and the mark. `zfsimg check -y` cleans that up; `fsck.exfat`
  accepts it, but does not give the clusters back.

FAT cannot change two sectors at once, so a directory can only be renamed if the new entry
fits into the sector of the old one, and cannot be moved to another parent. That is
`error.NotAtomic`, unless the caller asks for it with `.unordered = true`. exFAT is the same.

FAT12 packs an entry into 12 bits, and one in 512 lies in two sectors. Such an entry is never
changed while a file depends on it: the file is copied instead.

An exFAT file is a set of 3 to 19 entries under one checksum. This library puts each set where one
sector has all of it, or for names of more than 210 characters at least the first two entries, so
that one write changes it. Other drivers put them anywhere. If the first two entries lie in
two sectors, a change is made by giving both states the same checksum, with reserved bytes.
For about two changes in nine that is impossible: `error.NotAtomic`, and nothing is
changed. `Options.unordered` (`--unordered`) makes them anyway.

## Images from strangers

Every length, count and cluster number is checked before use. Directories end after 65536
entries (exFAT: 256 MiB) and 256 levels, chains after as many clusters as there are, and a directory that
contains itself is an error. Names with `/`, control characters, `.` and `..` never come out
of the library: a long name like that gives way to the short one, and exFAT names get `_` for
such characters. `zfsimg get` stops when files
that share clusters add up to more than the volume.

Changing a damaged volume never leads out of it, but can make the damage worse. `check` first.

## Not supported

- Volume labels can be set when a volume is made, not changed. No defragmenting, no resizing.
- exFAT volumes with two FATs (TexFAT) are read, not changed. If the main boot region is damaged,
  the volume is refused; the backup is not used.
- exFAT files with entries of a vendor's own can be read and removed, not renamed, and `check` calls
  the volume damaged if it does not know what an entry is for.
- `check -y` cleans up what is listed above and refuses to touch any other damage.
- Short names are shown in code page 437, and those made here are ASCII. Names are compared by
  the up-case table of exFAT.
- FAT does not say which time zone its times are in: they are taken for UTC. exFAT does, and what is
  written is in UTC.
- Making bootable volumes: the boot sector only stops the processor.
- `zfsimg` writes to regular files, not to block devices, and refuses an image that a loop
  device uses. Links, devices, owners and modes: neither has any, and `put` stops at them.
- Reading a file of a damaged image that claims 4 GB takes as long as reading 4 GB.

## Tests

`zig build test` runs them all, in ReleaseSafe, and compiles the freestanding core.

- `src/model.zig` makes random changes next to a model in memory. A disk that remembers
  every write then gives back each state that a power cut could have left: after every
  sector, with all, none and random subsets of the unflushed ones lost. Each has to hold the
  tree from before the change or after it, and be clean after `repair`.
- `src/hostile.zig` damages images, with right checksums where there are any; `zig build fs-fuzz`
  installs a program that runs more of it.
- `MUTATIONS.md`: what turns red when each rule is broken.

`tools/anchors.py` compares with other implementations (Linux, with sudo to mount), measured
25 Dec 2026 on Debian 12 with Linux 6.1, dosfstools 4.2 and exfatprogs 1.4.5:

| | What | Result |
|---|---|---|
| `read` | 13 volumes by `mkfs.fat` and 8 by `mkfs.exfat`, filled by Linux | `ls -c` gives the names, sizes, times and SHA-256 that Linux gives; `check` finds nothing |
| `write` | 10 FAT and 6 exFAT volumes made, filled and changed at random by `zfsimg` | fsck finds nothing; Linux sees the same tree, and `fatlabel` and `exfatlabel` the label |
| `foreign` | 10 FAT and 6 exFAT volumes that Linux filled, changed at random by `zfsimg` | the same |
| `limits` | 44 FAT sizes from 20 KiB to 100 GiB and 16 exFAT sizes from 1 MiB to 100 GiB, around those where type or cluster size change | fsck finds nothing, also after Linux wrote a file |
| `cuts` | 67 FAT and 47 exFAT disks as a power cut left them | `fsck -a` puts each in order; all files that were not being changed are whole |

The `fsck.exfat` 1.2.0 of Debian 12 does not get to the end of some directories, whose entries it
asks to delete again and again; 1.4.5 finds nothing wrong with the same volumes. On macOS 27.3.1
Apple's `fsck_exfat`, which compares the allocation bitmap too, finds nothing wrong with four volumes that `zfsimg` made and changed there (attached as devices, as
it does not work on files), nor `fsck_msdos -n` with one of each FAT type. The fuzzer ran 108,000
damaged FAT and 60,000 damaged exFAT volumes without a failure.

A file that was grown by another driver without writing the new part reads as zeros there. Linux 6.1
takes such a file for shorter than it is, so this library always writes the zeros.

The up-case table is the one in the exFAT specification, section 7.2.5.1, with the checksum
given there (`tools/upcase.py` has the source and its sha256). FAT is after Microsoft's "FAT32 File
System Specification" 1.03, exFAT after the "exFAT file system specification" 1.00; no code of other implementations was used.
