# zig_fs_image

Reads, writes, makes and checks FAT12, FAT16 and FAT32 filesystem images with long names, in
pure Zig and without mounting them: a library, and the command line tool `zfsimg`.

The core needs no operating system. The caller supplies storage (`Device`: read, write and
flush at byte offsets), memory and the time. It compiles for x86_64, aarch64 and riscv64
freestanding targets.

```sh
zfsimg mkfs fat32 --size 64M --label BOOT boot.img
zfsimg put boot.img EFI /EFI               # a file or a whole directory
zfsimg ls -c boot.img                      # everything in it, with SHA-256
zfsimg get boot.img /EFI out               # copy out; `out` must not exist
zfsimg mkdir|rm|mv|cat|info ...            # `zfsimg --help`
zfsimg check boot.img                      # 0 clean, 4 problems left
zfsimg check -y boot.img                   # clean up after a power cut
zfsimg ls --offset 1048576 disk.img        # a partition of a disk
```

```zig
const fat = @import("zig_fs_image").fat;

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

FAT has no journal, but the order of the writes decides what a power cut can do. Here nothing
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
  that up.

FAT cannot change two sectors at once, so a directory can only be renamed if the new entry
fits into the sector of the old one, and cannot be moved to another parent. That is
`error.NotAtomic`, unless the caller asks for it with `.unordered = true`.

FAT12 packs an entry into 12 bits, and one in 512 lies in two sectors. Such an entry is never
changed while a file depends on it: the file is copied instead.

## Images from strangers

Every length, count and cluster number is checked before use. Directories end after 65536
entries and 256 levels, chains after as many clusters as there are, and a directory that
contains itself is an error. Names with `/`, control characters, `.` and `..` never come out
of the library: a long name like that gives way to the short one. `zfsimg get` stops when files
that share clusters add up to more than the volume.

Changing a damaged volume never leads out of it, but can make the damage worse. `check` first.

## Not supported

- Volume labels can be set when a volume is made, not changed. No defragmenting, no resizing.
- `check -y` cleans up what is listed above and refuses to touch any other damage.
- Short names are shown in code page 437, and those made here are ASCII. Names are compared by
  the up-case table of exFAT.
- Times are taken for UTC. FAT does not say which time zone they are in.
- Making bootable volumes: the boot sector only stops the processor.
- `zfsimg` writes to regular files, not to block devices, and refuses an image that a loop
  device uses. Links, devices, owners and modes: FAT has none, and `put` stops at them.
- Reading a file of a damaged image that claims 4 GB takes as long as reading 4 GB.

## Tests

`zig build test` runs them all, in ReleaseSafe, and compiles the freestanding core.

- `src/fat_model.zig` makes random changes next to a model in memory. A disk that remembers
  every write then gives back each state that a power cut could have left: after every
  sector, with all, none and random subsets of the unflushed ones lost. Each has to hold the
  tree from before the change or after it, and be clean after `repair`.
- `src/fat_hostile.zig` damages images; `zig build zfsimg-fuzz` runs more of it.
- `MUTATIONS.md`: what turns red when each rule is broken.

`tools/anchors_fat.py` compares with other implementations (Linux, with sudo to mount), measured
25 Dec 2026 on Debian 12 with Linux 6.1, dosfstools 4.2:

| | What | Result |
|---|---|---|
| `read` | 13 volumes by `mkfs.fat`, filled by Linux | `ls -c` gives the names, sizes, times and SHA-256 that Linux gives; `check` finds nothing |
| `write` | 10 volumes made, filled and changed at random by `zfsimg` | `fsck.fat -n` finds nothing; Linux sees the same tree and `fatlabel` the label |
| `limits` | 44 sizes from 20 KiB to 100 GiB, around those where type or cluster size change | `fsck.fat -n` finds nothing, also after Linux wrote a file |
| `cuts` | 69 disks as a power cut left them | `fsck.fat -a` puts each in order; all files that were not being changed are whole |

On macOS 27.3.1, `fsck_msdos -n` finds nothing wrong with one volume of each type that `zfsimg` made
and changed there. The fuzzer ran 108,000 damaged images without a failure.

The up-case table is the one in the exFAT specification, section 7.2.5.1, with the checksum
given there (`tools/upcase.py` has the source and its sha256). FAT is after Microsoft's "FAT32 File
System Specification" 1.03; no code of other implementations was used.
