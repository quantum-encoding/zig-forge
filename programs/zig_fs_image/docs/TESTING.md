# How zig_fs_image is tested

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
