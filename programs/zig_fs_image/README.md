# zig_fs_image

Reads, writes, makes and checks FAT12, FAT16, FAT32 (with long names) and exFAT filesystem
images, and makes, reads and checks SquashFS 4.0 and ISO 9660 images (with Rock Ridge, Joliet and
El Torito), in pure Zig and without mounting them: a library, and the command line tool `zfsimg`.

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
zfsimg ls -l root.sqfs                     # SquashFS: with modes, owners, links and attributes
zfsimg get root.sqfs /etc out
zfsimg pack rootfs root.sqfs               # a new image of a directory
zfsimg pack --type iso --boot isolinux/isolinux.bin --boot-info --efi efi.img tree cd.iso
zfsimg ls --names joliet cd.iso            # as Windows sees it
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

## SquashFS

`squashfs.Volume` has `open`, `iterate`, `find`, `lookup`, `read`, `target` (of a symbolic link) and
`xattrs`; `Walker(squashfs)` and `Listing(squashfs)` go through all of it. Blocks may be packed with
gzip, xz (with its filters) or zstd. A block, a fragment and 128 KiB of metadata are kept in memory.

`squashfs.Builder` makes images:

```zig
var b: squashfs.Builder = try .init(gpa, device, .{ .mode = 0o755 }, .{ .compression = .zstd });
defer b.deinit();
const etc = try b.addDir(.root, "etc", .{ .mode = 0o755, .mtime = 1_700_000_000 });
const file = try b.addFile(etc, "hosts", .{ .mode = 0o644, .uid = 5 }, &reader);
try b.addLink(.root, "hosts", file);                   // also addSymlink, addSpecial
const size = try b.finish();                           // padded to 4 KiB on the device
```

Files go to the device as they come, one after the other in one thread; names, inodes and the sizes of blocks
stay in memory until `finish`. Holes are kept, equal files stored once, files of less than a block share
blocks, and large directories have an index. An older image on the device is made invalid
first, and the superblock is written last, after a flush: a power cut leaves the old image, the new one or none.

`pack` takes over modes, owners, times, hard links, devices, pipes and sockets, on Linux extended attributes too, and leaves
no file behind if it fails. The same directory gives the same image if `--time` is given.

`check` unpacks everything once. It finds blocks that do not unpack, overlap or have another length than
their file needs, inodes that no directory or two of them lead to, wrong link counts, parents, exports and
attributes, and names in an order in which Linux would not find them.

`get` writes files with their permissions, directories and symbolic links. It never follows a link of the
image, as it only goes into directories that it has just made. Owners, times, attributes and set-ID
bits are left out, hard links become files of their own, and devices, pipes and sockets are named on
standard error and leave exit status 1. It stops at 64 GiB (`--max-size`): a few hundred bytes can
claim any amount of zeros.

## ISO 9660

`iso.Volume` has the same functions as `squashfs.Volume`, without `xattrs`, and `boots` for what a machine can
start from. An image can hold up to three trees of names. The best one is taken: Rock Ridge (names,
modes, owners, links, devices), then Joliet, then the names of ISO 9660 itself, which are shown as Linux
shows them, in lower case and without `;1`. `--names` or `Options.tree` chooses another. Files of several parts
(from 4 GiB on) are read as one.

`iso.Builder` works like `squashfs.Builder`, and `addBoot` names the files that a BIOS or EFI starts
(El Torito without emulation). With `.info_table` such a file gets the table that ISOLINUX and GRUB look
for, in the image only. Every image has Rock Ridge, and Joliet unless `.joliet = false`.

- Directories have to come before the contents of files, because libarchive (`bsdtar`, and `tar` on
  macOS) reads no other order. `pack` finds out first how much room they need. A program can do the same
  with `initDry`, `addSized`, `measure` and `Options.reserve`; if it does not, `finish` moves the contents.
- Equal files are stored twice, because libarchive takes files in the same place for hard links.
- Names for Joliet are cut to 103 characters, and those for ISO 9660 to 30 of A to Z, 0 to 9 and `_`; names that
  become the same get numbers.
- The first sector of the first descriptor is written last, after a flush, so that a power cut leaves
  the old image, the new one or none.

`check` goes through each of the trees. It finds numbers whose two forms differ, directories in two places or in
themselves, wrong `.` and `..`, records out of order, two files with one name, path tables that do not fit the
directories, files outside the image or of a kind that cannot be read, and boot catalogs and images that
are not what they should be. Files may lie over each other: other programs do that on purpose.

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

- SquashFS: LZMA, LZO and LZ4, and versions before 4.0, are refused. Images are made with zstd or gzip, not
  xz, and cannot be changed or added to. ACLs (`system.*` attributes) have no place in them: `pack` says which it
  leaves out.
- ISO 9660: files that are interleaved, sparse or compressed (zisofs) are listed, not
  read, and `check` names them. Of several sessions the first is read. ACLs and attributes (AAIP) are ignored. Images
  are made without padding, checksums, or a partition table for USB sticks (isohybrid), and
  cannot be changed. Emulated floppies and disks are shown by `info`, not made. Directories
  deeper than eight levels stay where they are, which the first edition of the standard does not allow.
- Some programs cannot read all that Rock Ridge can say. genisoimage writes link targets with a step
  of about 250 bytes or more wrongly, and Linux and this library refuse them. Of images made
  here, xorriso 1.5.4 refuses those with a link of more than 1024 bytes; libarchive 3.6.2 loses a `/`
  in links of more than about 250, and cannot make devices with a minor number above 255.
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
  device uses. Links, devices, owners and modes: FAT and exFAT have none, and `put` stops at them.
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

SquashFS, with Linux 6.1, squashfs-tools 4.5.1 and squashfs-tools-ng 1.2.0
(`sudo python3 -I tools/anchors_squashfs.py zig-out/bin/zfsimg WORKDIR read SEED`): trees with every kind of file,
odd names, holes, hard links and attributes, packed in 23 ways, with blocks of 4 KiB to 1 MiB. `ls -l -c`
gives what the mounted image gives, `get` brings it back, and `check` finds nothing. The fuzzer ran 120,000 damaged
images without a failure; what `check` calls clean could always be read. The images in `src/vectors` come from the same script
(`vectors`), with the listing that Linux made of them.

The other way (`write SEED`), `zfsimg pack` made images of such trees in 10 ways and two block sizes each: the mounted image and what
`unsquashfs` unpacks are the same as the directory in every name, mode, owner, time, link count, attribute and
byte, and `rdsquashfs` unpacks them without complaint. A file of 4,400,000,000 bytes came back the same through Linux.

ISO 9660, with Linux 6.1, xorriso 1.5.4, genisoimage 1.1.11 and bsdtar 3.6.2
(`sudo python3 -I tools/anchors_iso.py zig-out/bin/zfsimg WORKDIR read SEED`): trees with every kind of file and odd names, packed in 16 ways by genisoimage,
xorriso and bsdtar. In each tree of names `ls -l -c` gives what the image mounted by Linux gives, `get` brings it back, and
`check` finds nothing; boot catalogs are as xorriso reports them. The fuzzer ran 120,000 damaged images without a failure.

The other way (`write SEED`), `zfsimg pack` made images of such trees in 5 ways: the mounted image is the same as the
directory in every name, mode, owner, time, link count and byte, and so is what bsdtar and xorriso unpack, apart from what they
also get wrong with images made by xorriso (`write_case` lists it). In QEMU a boot sector of its own and ISOLINUX start from
such images. On macOS 27.3.1 the system's driver (`hdiutil attach`) and `tar` give back the same tree from an image that was packed there.


A file that was grown by another driver without writing the new part reads as zeros there. Linux 6.1
takes such a file for shorter than it is, so this library always writes the zeros.

The up-case table is the one in the exFAT specification, section 7.2.5.1, with the checksum
given there (`tools/upcase.py` has the source and its sha256). FAT is after Microsoft's "FAT32 File
System Specification" 1.03, exFAT after the "exFAT file system specification" 1.00; no code of other implementations was used.
