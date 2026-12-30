# SquashFS and ISO 9660 in zig_fs_image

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
