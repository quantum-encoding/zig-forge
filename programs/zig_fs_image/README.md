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

## More

- [SquashFS and ISO 9660](docs/FORMATS.md): the library's functions, and what `pack`, `get` and `check` do
- [After a power cut](docs/POWER_CUTS.md): what can be lost, and what `check -y` cleans up
- [How it is tested](docs/TESTING.md)

`zig build` makes `zfsimg`; `zig build test` runs the tests.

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
- `check -y` cleans up what [a power cut leaves](docs/POWER_CUTS.md) and refuses to touch any other damage.
- Short names are shown in code page 437, and those made here are ASCII. Names are compared by
  the up-case table of exFAT.
- FAT does not say which time zone its times are in: they are taken for UTC. exFAT does, and what is
  written is in UTC.
- Making bootable volumes: the boot sector only stops the processor.
- `zfsimg` writes to regular files, not to block devices, and refuses an image that a loop
  device uses. Links, devices, owners and modes: FAT and exFAT have none, and `put` stops at them.
- Reading a file of a damaged image that claims 4 GB takes as long as reading 4 GB.
