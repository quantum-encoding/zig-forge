# Mutation tests

Each mutation breaks one rule in a copy of the source and runs the unit tests (`src/root.zig`,
ReleaseSafe). Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig WORKDIR [PART/PARTS] [id ...]     # from programs/zig_fs_image
```

Recorded 25 Dec 2026 on Linux with Zig 0.17.0 (patched forge toolchain), over the final sources: 158 mutations, all
red ("hung": the tests did not end). In the run over all of them five survived and five
did not compile; those were run again after the tests, or the mutations, were changed.

Some survived at first, and each showed something:

- `grow-link`, a flush between a directory's new cluster and the link to it, survived because it
  is not needed: names in a cluster that the directory does not have yet do no harm. The flush is
  gone, and so is the mutation.
- `past-end`, `cut-order`, `halves`: the model never had anything behind the end of a directory,
  nor chains whose links lie in two sectors. It makes both on purpose.
- `behind`, `long-sum`, `long-order`, `dirty-mark`, `stale`, `upcase`, `few-entries`: too rare for
  random changes to meet, or not visible to them. Each has a test of its own.
- `dotdot`: the model did not move directories to another parent where no power cut is looked at.

With exFAT (`ex-`):

- `ex-cut-order`, `ex-extend-order`, `ex-grow-link`, `ex-split`: random changes seldom make chains that
  do not lie in a row, or sets in two sectors. There are tests that do nothing else. A chain that
  leads into free clusters was a leftover to the checker, which hid the first of them; it has a name
  of its own, and no power cut may leave one.
- `ex-write-order`: a file that is being written may have old and new contents after a power cut, but
  the model did not look whether there was anything else in it.
- `ex-split-order`: if one checksum is right with the old and the new second entry, it is nearly always
  right in the other order too. It takes many changes to meet one where it is not.
- Zeros behind the valid length, written once more with the sector that a write ends in, were not
  needed: nobody sees what lies there, and whoever makes the file longer writes them. They are gone.

With SquashFS (`sq-` for reading, `sw-` for writing):

- `sq-raw`: the inode table was too small for the damage, and another check answered first.
- `sq-short`, `sq-cached`, `sq-tail`: nothing tested these directly. Each has a test.
- `sq-rest`: the check was made twice, so taking one away changed nothing. One is gone.
- `sw-rewind`: no file that was there twice was larger than the buffer for output.
- `sw-sector`: the test of power cuts looked whether an image was sound, not whether files had their contents.
  With contents it found that making the old image invalid took more than one sector.

With ISO 9660 (`is-` for reading, `iw-` for writing), other programs found more than mutations: the place of
directories, device numbers, equal files in one place, and links that end an entry with a root.
`is-boot`, `is-area`, `is-table`, `is-child`, `is-both` and `iw-pad` survived at first: another check answered
first, or random damage does not meet them. Each has a test.

The fuzzer found what no test had: packed SquashFS metadata larger than a block, a cache entry of a failed read
that never went away, that the checker did not compare the kinds of inodes with their entries, and an image
without a table of owners (`sq-absent`). In FAT, a directory's "." with the attributes of a long name was a
leftover to the checker, and cleaning up erased it (`dot-kind`).

| Mutation | File | Result | Tests that turn red |
|---|---|---|---|
| `new-chain`: a file's entry may arrive before its clusters | `src/fat.zig` | red | random changes, and every power cut in them |
| `old-chain`: old clusters are let go before the entry has new ones | `src/fat.zig` | red | random changes, and every power cut in them |
| `grow-zero`: a directory gets a cluster before that is empty | `src/fat.zig` | red | a FAT12 directory whose link lies in two sectors grows, and every power cut in that; random changes, and every power cut in them |
| `set-order`: the long name and its file are written at once | `src/fat.zig` | red | random changes, and every power cut in them |
| `drop-order`: clusters are let go before the entry is gone | `src/fat.zig` | red | random changes, and every power cut in them |
| `past-end`: what lies behind the end of a directory is not cleared | `src/fat.zig` | red | many random changes without power cuts; random changes, and every power cut in them |
| `extend-order`: a file grows into clusters that are not written | `src/fat.zig` | red | random changes, and every power cut in them |
| `shrink-order`: a chain is cut before the size says so | `src/fat.zig` | red | random changes, and every power cut in them |
| `cut-order`: the rest of a chain is let go before it is cut off | `src/fat.zig` | red | random changes, and every power cut in them |
| `move-order`: a moved file's name goes before its copy has one | `src/fat.zig` | red | random changes, and every power cut in them |
| `halves`: a live FAT12 entry in two sectors is changed in place | `src/fat.zig` | red | a FAT12 directory whose link lies in two sectors grows, and every power cut in that; random changes, and every power cut in them |
| `mirror`: only the first copy of the FAT is written | `src/fat.zig` | red | damaged images; many random changes without power cuts; random changes, and every power cut in them |
| `dirty-mark`: the volume is not marked while it is changed | `src/fat.zig` | red | a volume is marked while it is changed, in both places; random changes, and every power cut in them |
| `clean-mark`: the volume stays marked | `src/fat.zig` | red | a volume is marked while it is changed, in both places; damaged images; many random changes without power cuts; random changes, and every power cut in them |
| `slack`: old memory gets into the rest of a file's last cluster | `src/fat.zig` | red | nothing of what was on the disk before gets into a file or a directory; random changes, and every power cut in them |
| `gap`: a gap in a file is not filled with zeros | `src/fat.zig` | red | many random changes without power cuts; random changes, and every power cut in them |
| `stale`: an entry that has changed since may be used | `src/fat.zig` | red | an entry that has changed since it was looked up is refused |
| `inside`: a directory may be moved into itself | `src/fat.zig` | red | a directory in itself has an end, and a chain in a circle is damage; many random changes without power cuts; random changes, and every power cut in them |
| `circle`: a size with more clusters than there are is believed | `src/fat.zig` | red | a directory in itself has an end, and a chain in a circle is damage |
| `taken`: two files may have the same short name | `src/fat.zig` | red | damaged images; many names with the same beginning get short names that differ; many random changes without power cuts; no memory: an error, and the volume is as sound as after a power cut; random changes, and every power cut in them |
| `dotdot`: a moved directory keeps its old parent | `src/fat.zig` | red | many random changes without power cuts |
| `dot-kind`: what stands for a directory in itself may be anything | `src/fat_check.zig` | red | a directory's own entry that calls itself a long name is damage, not a leftover |
| `behind`: a FAT12 directory grows by a number that can be read half written | `src/fat.zig` | red | a FAT12 directory whose link lies in two sectors grows, and every power cut in that |
| `long-sum`: a long name may belong to another file | `src/fat_format.zig` | red | a long name whose file was renamed by a driver without long names is dropped |
| `long-order`: the parts of a long name may come in any order | `src/fat_format.zig` | red | names in other letters, and long names with their parts in the wrong order |
| `unsafe-name`: a long name may lead out of its directory | `src/fat_format.zig` | red | names from the image are one step of a path, and nothing else |
| `unsafe-short`: a short name may lead out of its directory | `src/names.zig` | red | names from the image are one step of a path, and nothing else |
| `short-device`: a volume may be larger than its device | `src/fat_format.zig` | red | a volume larger than its device is refused; damaged images |
| `few-entries`: clusters without an entry in the FAT are used | `src/fat_format.zig` | red | clusters without an entry in the FAT do not exist |
| `walk-circle`: a directory in itself is walked for ever | `src/walk.zig` | red | a directory in itself has an end, and a chain in a circle is damage |
| `shared`: clusters that two files have are not noticed | `src/fat_check.zig` | red | a directory in itself has an end, and a chain in a circle is damage; damaged images |
| `too-short`: a chain shorter than its file is not noticed | `src/fat_check.zig` | red | damaged images |
| `lost`: clusters that belong to nothing are not noticed | `src/fat_check.zig` | red | damaged images; random changes, and every power cut in them |
| `upcase`: letters outside ASCII differ in case | `src/names.zig` | red | names in other letters, and long names with their parts in the wrong order |
| `budget`: sizes that an image claims are added up | `src/budget.zig` | red | sizes that an image claims are not added up |
| `ex-new-chain`: a file's entry may arrive before its clusters | `src/exfat.zig` | red | exFAT: random changes, and every power cut in them |
| `ex-old-chain`: old clusters are let go before the entry has new ones | `src/exfat.zig` | red | exFAT: random changes, and every power cut in them |
| `ex-grow-zero`: a directory gets a cluster before that is empty | `src/exfat.zig` | red | exFAT: every power cut while a chain gets longer or shorter; exFAT: random changes, and every power cut in them |
| `ex-grow-link`: a directory's size may arrive before the link to its new cluster | `src/exfat.zig` | red | exFAT: every power cut while a chain gets longer or shorter |
| `ex-set-order`: an entry may arrive before the end of its long name | `src/exfat.zig` | red | exFAT: random changes, and every power cut in them |
| `ex-tidy`: sets lie anywhere | `src/exfat.zig` | red | exFAT: a set in two sectors changes in one step, or not at all; exFAT: every power cut while a set in two sectors changes |
| `ex-drop-order`: an entry goes after the end of its name | `src/exfat.zig` | red | exFAT: random changes, and every power cut in them |
| `ex-past-end`: what lies behind the end of a directory is not cleared | `src/exfat.zig` | red | exFAT: random changes, and every power cut in them |
| `ex-end`: nothing marks slots left out before a new entry | `src/exfat.zig` | red | exFAT: damaged images; exFAT: directories with many clusters, in a row and not; exFAT: many random changes without power cuts; exFAT: random changes, and every power cut in them |
| `ex-extend-order`: a file's size may arrive before the links to its new clusters | `src/exfat.zig` | red | exFAT: every power cut while a chain gets longer or shorter |
| `ex-write-order`: a file's size may arrive before its contents | `src/exfat.zig` | red | exFAT: random changes, and every power cut in them |
| `ex-shrink-order`: a chain is cut before the size says so | `src/exfat.zig` | red | exFAT: every power cut while a chain gets longer or shorter; exFAT: random changes, and every power cut in them |
| `ex-cut-order`: the rest of a chain is let go before it is cut off | `src/exfat.zig` | red | exFAT: every power cut while a chain gets longer or shorter; exFAT: random changes, and every power cut in them |
| `ex-move-order`: a moved file's name goes before its copy has one | `src/exfat.zig` | red | exFAT: random changes, and every power cut in them |
| `ex-split-order`: the second entry of a set may arrive before the first | `src/exfat.zig` | red | exFAT: every power cut while a set in two sectors changes |
| `ex-split`: a set in two sectors is changed without a checksum for both | `src/exfat.zig` | red | exFAT: every power cut while a set in two sectors changes |
| `ex-feasible`: a change that cannot be made is noticed too late | `src/exfat.zig` | red | exFAT: a set in two sectors changes in one step, or not at all; exFAT: many random changes without power cuts |
| `ex-dirty-mark`: the volume is not marked while it is changed | `src/exfat.zig` | red | exFAT: a volume is marked while it is changed |
| `ex-clean-mark`: the volume stays marked | `src/exfat.zig` | red | exFAT: a volume is marked while it is changed; exFAT: damaged images; exFAT: many random changes without power cuts; exFAT: random changes, and every power cut in them; exFAT: what the checker finds |
| `ex-slack`: old memory gets into the rest of a file's last cluster | `src/exfat.zig` | red | exFAT: nothing of what was on the disk before gets into a file or a directory |
| `ex-valid`: old contents of the disk show behind the valid length | `src/exfat.zig` | red | exFAT: many random changes without power cuts; exFAT: random changes, and every power cut in them; exFAT: what lies after the valid length is zeros, whatever the disk says |
| `ex-gap`: a gap behind the valid length is not filled with zeros | `src/exfat.zig` | red | exFAT: many random changes without power cuts; exFAT: nothing of what was on the disk before gets into a file or a directory; exFAT: random changes, and every power cut in them; exFAT: what lies after the valid length is zeros, whatever the disk says |
| `ex-links`: a file whose clusters no longer lie in a row has no links | `src/exfat.zig` | red | exFAT: many random changes without power cuts; exFAT: random changes, and every power cut in them |
| `ex-stale`: an entry that has changed since may be used | `src/exfat.zig` | red | exFAT: an entry that has changed since it was looked up is refused |
| `ex-inside`: a directory may be moved into itself | `src/exfat.zig` | red | exFAT: a directory in itself has an end, and a chain in a circle is damage; exFAT: many random changes without power cuts; exFAT: random changes, and every power cut in them |
| `ex-below`: a directory may be moved to one below it | `src/exfat.zig` | red | exFAT: a directory in itself has an end, and a chain in a circle is damage; exFAT: many random changes without power cuts; exFAT: random changes, and every power cut in them |
| `ex-circle`: a size with more clusters than there are is believed | `src/exfat.zig` | red | exFAT: a directory in itself has an end, and a chain in a circle is damage |
| `ex-upcase`: the volume's up-case table may be damaged | `src/exfat.zig` | red | exFAT: volumes that are not what they say are refused |
| `ex-boot`: the checksum of the boot region is not looked at | `src/exfat_format.zig` | red | exFAT: volumes that are not what they say are refused |
| `ex-short`: a volume may be larger than its device | `src/exfat_format.zig` | red | exFAT: volumes that are not what they say are refused |
| `ex-sum`: a set with a wrong checksum is a file | `src/exfat_format.zig` | red | exFAT: what the checker finds |
| `ex-unsafe-name`: a name may lead out of its directory | `src/exfat_format.zig` | red | exFAT: names from the image are one step of a path, and nothing else |
| `ex-slash`: a name may be a path | `src/exfat_format.zig` | red | exFAT: names from the image are one step of a path, and nothing else |
| `ex-lost`: clusters that belong to nothing are not noticed | `src/exfat_check.zig` | red | exFAT: what the checker finds |
| `ex-shared`: clusters that two files have are not noticed | `src/exfat_check.zig` | red | exFAT: a directory in itself has an end, and a chain in a circle is damage |
| `ex-unmarked`: clusters in use that are marked free are not noticed | `src/exfat_check.zig` | red | exFAT: what the checker finds |
| `ex-unknown`: a volume with entries nobody knows is cleaned up | `src/exfat_check.zig` | red | exFAT: what the checker finds |
| `sq-used`: an image may be larger than its device | `src/squashfs_format.zig` | red | SquashFS: damaged images; SquashFS: images that are not what they say are refused |
| `sq-tables`: a table may lie behind the end | `src/squashfs_format.zig` | red | SquashFS: damaged images; SquashFS: images that are not what they say are refused |
| `sq-slash`: a name may be a path | `src/squashfs_format.zig` | red | SquashFS: what cannot be in an image; SquashFS: what the checker finds |
| `sq-raw`: a packed block of metadata has no more room than one of data | `src/squashfs.zig` | red | SquashFS: a packed block of metadata may be larger than a block of data |
| `sq-slot`: a block that could not be read is taken for another | `src/squashfs.zig` | hung |  |
| `sq-kind`: a file may be of another kind than its directory says | `src/squashfs.zig` | red | SquashFS: a directory that calls a file something else is damaged |
| `sq-hole`: a hole has old memory in it | `src/squashfs.zig` | red | SquashFS: any part of a file, in any order; SquashFS: images of two other programs hold what Linux finds in them; SquashFS: random trees are in the image as they went in |
| `sq-back`: blocks are only found forwards | `src/squashfs.zig` | red | SquashFS: any part of a file, in any order; SquashFS: damaged images |
| `sq-tail`: a tail may lie behind its fragment | `src/squashfs.zig` | red | SquashFS: a tail that begins in its fragment has to end there |
| `sq-short`: a block may be shorter than its file needs | `src/squashfs.zig` | red | SquashFS: a block with less in it than the file needs is no part of it |
| `sq-cached`: a block is taken for one of another size | `src/squashfs.zig` | red | SquashFS: a block with less in it than the file needs is no part of it |
| `sq-value`: a value that many attributes have is read in place | `src/squashfs.zig` | red | SquashFS: images of two other programs hold what Linux finds in them |
| `sq-rest`: what follows a packed block is ignored | `src/codec.zig` | red | SquashFS: a packed block is all there is, and fits |
| `sq-count`: fewer inodes than the superblock says are not noticed | `src/squashfs_check.zig` | red | SquashFS: what the checker finds |
| `sq-links`: wrong link counts are not noticed | `src/squashfs_check.zig` | red | SquashFS: what the checker finds |
| `sq-lost`: inodes in no directory are not noticed | `src/squashfs_check.zig` | red | SquashFS: what the checker finds |
| `sq-order`: names in the wrong order are not noticed | `src/squashfs_check.zig` | red | SquashFS: what the checker finds |
| `sq-twice`: a directory in two places is not noticed | `src/squashfs_check.zig` | red | SquashFS: what the checker finds |
| `sq-overlap`: blocks that overlap are not noticed | `src/squashfs_check.zig` | red | SquashFS: what the checker finds |
| `sq-want`: the length of a block is not compared | `src/squashfs_check.zig` | red | SquashFS: what the checker finds |
| `sq-need`: a tail behind its fragment is not noticed | `src/squashfs_check.zig` | red | SquashFS: what the checker finds |
| `sq-same`: two inodes with one number are not noticed | `src/squashfs_check.zig` | red | SquashFS: what the checker finds |
| `sq-export`: wrong exports are not noticed | `src/squashfs_check.zig` | red | SquashFS: what the checker finds |
| `sq-parent`: a wrong parent is not noticed | `src/squashfs_check.zig` | red | SquashFS: what the checker finds |
| `sq-absent`: the table of owners need not be there | `src/squashfs_format.zig` | red | SquashFS: images that are not what they say are refused |
| `sw-last`: the superblock may arrive before the rest | `src/output.zig` | red | ISO 9660: a power cut leaves the old image, the new one or none; SquashFS: a power cut leaves the old image, the new one or none |
| `sw-old`: an older image is written over before it is none | `src/squashfs_write.zig` | red | SquashFS: a power cut leaves the old image, the new one or none |
| `sw-sector`: an older image loses its first blocks before its superblock | `src/squashfs_write.zig` | red | SquashFS: a power cut leaves the old image, the new one or none |
| `sw-rewind`: what comes before a second copy is lost | `src/output.zig` | red | SquashFS: the same contents are stored once; output for SquashFS and ISO 9660: read and taken back, wherever it is |
| `sw-twice`: the same contents are stored twice | `src/squashfs_write.zig` | red | SquashFS: the same contents are stored once |
| `sw-order`: names are not put in order | `src/squashfs_write.zig` | red | SquashFS: a large directory is found through its index; SquashFS: no more owners than there are numbers for; SquashFS: random trees are in the image as they went in |
| `sw-same`: two files may have one name | `src/squashfs_write.zig` | red | SquashFS: random trees are in the image as they went in; SquashFS: what cannot be in an image |
| `sw-block`: entries under one header have inodes in several blocks | `src/squashfs_write.zig` | red | SquashFS: a large directory is found through its index; SquashFS: no more owners than there are numbers for; SquashFS: random trees are in the image as they went in |
| `sw-index`: the index says where the wrong name is | `src/squashfs_write.zig` | red | SquashFS: a large directory is found through its index |
| `sw-header`: a block may begin in the middle of a list | `src/squashfs_write.zig` | red | SquashFS: a large directory is found through its index |
| `sw-count`: more entries than one header can have | `src/squashfs_write.zig` | red | SquashFS: no more owners than there are numbers for |
| `sw-links`: hard links are not counted | `src/squashfs_write.zig` | red | SquashFS: random trees are in the image as they went in |
| `sw-fragment`: a fragment gets more than a block | `src/squashfs_write.zig` | red | SquashFS: random trees are in the image as they went in |
| `sw-owners`: more owners than there are numbers | `src/squashfs_write.zig` | red | SquashFS: no more owners than there are numbers for |
| `sw-name`: a name may lead out of the image | `src/squashfs_write.zig` | red | SquashFS: what cannot be in an image |
| `sw-full`: a pack that did not fit is taken for one | `src/codec.zig` | red | SquashFS: random trees are in the image as they went in |
| `wk-room`: directories may share what they hold | `src/walk.zig` | red | ISO 9660: directories that go in circles, or share what they hold |
| `is-both`: the two forms of a number are not compared | `src/iso_format.zig` | red | ISO 9660: a path table says whose directory each one is, and numbers are there twice |
| `is-name`: a name longer than its record | `src/iso_format.zig` | red | ISO 9660: damaged images |
| `is-zone`: times are not taken to Greenwich | `src/iso_format.zig` | red | ISO 9660: times |
| `is-boot`: any catalog is one | `src/iso_format.zig` | red | ISO 9660: a boot catalog has the right sum |
| `is-dir`: a directory may be outside of the image | `src/iso.zig` | red | ISO 9660: damaged images; ISO 9660: every place where an image can be cut short |
| `is-extent`: contents may be outside of the image | `src/iso_check.zig` | red | ISO 9660: contents that cannot be where they are said to be |
| `is-hops`: an area may go on in itself | `src/iso.zig` | hung |  |
| `is-area`: an area may be longer than its sector | `src/iso.zig` | red | Rock Ridge: what it cannot say |
| `is-entry`: an entry may be longer than its area | `src/iso.zig` | red | Rock Ridge: what it cannot say |
| `is-short`: an entry may be shorter than what it says | `src/iso.zig` | red | Rock Ridge: what it cannot say |
| `is-skip`: bytes of others are taken for Rock Ridge | `src/iso.zig` | red | Rock Ridge: names, attributes and device numbers |
| `is-xa`: Rock Ridge behind CD-ROM XA is not found | `src/iso.zig` | red | Rock Ridge: names, attributes and device numbers |
| `is-er`: Rock Ridge that does not say which it is comes first | `src/iso.zig` | red | Rock Ridge: Joliet is taken if nothing says which Rock Ridge it is |
| `is-relocated`: a moved directory is in two places | `src/iso.zig` | red | ISO 9660: images of three programs hold what Linux finds in them |
| `is-child`: a moved directory need not be one | `src/iso.zig` | red | Rock Ridge: what it cannot say |
| `is-associated`: what belongs to another file is one | `src/iso.zig` | red | ISO 9660: a file in several parts, read in any order |
| `is-safe`: a name may lead somewhere else | `src/iso.zig` | red | Rock Ridge: what it cannot say |
| `is-kind`: a file may be a directory as well | `src/iso.zig` | red | Rock Ridge: what it cannot say |
| `is-parts`: only the first part of a file is read | `src/iso.zig` | red | ISO 9660: a file in several parts, read in any order; ISO 9660: a file whose last part is missing; ISO 9660: a file with more bytes than a record can count |
| `is-back`: reading does not go back | `src/iso.zig` | red | ISO 9660: a file in several parts, read in any order |
| `is-gap`: a file with gaps is read as if it had none | `src/iso.zig` | red | ISO 9660: contents that cannot be where they are said to be |
| `is-device`: a device number in one half is taken for a minor one | `src/iso.zig` | red | ISO 9660: equal files are not hard links, and devices are written as libarchive reads them; ISO 9660: images of three programs hold what Linux finds in them; Rock Ridge: names, attributes and device numbers |
| `is-step`: a link has no slash between two entries | `src/iso.zig` | red | ISO 9660: random trees are in the image as they went in; Rock Ridge: symbolic links |
| `is-large`: a path table is as large as it says | `src/iso_check.zig` | red | ISO 9660: a path table that says it is large |
| `is-table`: a path table in another order | `src/iso_check.zig` | red | ISO 9660: a path table says whose directory each one is |
| `iw-last`: the descriptor may arrive before the rest | `src/iso_write.zig` | red | ISO 9660: a power cut leaves the old image, the new one or none |
| `iw-old`: an older image is written over before it is none | `src/iso_write.zig` | red | ISO 9660: a power cut leaves the old image, the new one or none |
| `iw-pad`: what was sent is not read back right | `src/output.zig` | red | output for SquashFS and ISO 9660: read and taken back, wherever it is |
| `iw-area`: an area goes on in the next sector | `src/iso_write.zig` | red | ISO 9660: many names that become the same; ISO 9660: random trees are in the image as they went in |
| `iw-cross`: a record goes on in the next sector | `src/iso_write.zig` | red | ISO 9660: many names that become the same; ISO 9660: random trees are in the image as they went in |
| `iw-key`: names may differ only in their letters | `src/iso_write.zig` | red | ISO 9660: names for Joliet and for ISO 9660 itself |
| `iw-half`: half a character may be left | `src/iso_write.zig` | red | ISO 9660: names for Joliet and for ISO 9660 itself |
| `iw-order`: records are not in the order of names | `src/iso_write.zig` | red | ISO 9660: equal files are not hard links, and devices are written as libarchive reads them; ISO 9660: many names that become the same; ISO 9660: names for Joliet and for ISO 9660 itself; ISO 9660: random trees are in the image as they went in; ISO 9660: what a machine starts from is written |
| `iw-part`: the parts of a file overlap | `src/iso_write.zig` | red | ISO 9660: a file with more bytes than a record can count |
| `iw-table`: what was in the table's place stays | `src/iso_write.zig` | red | ISO 9660: what a machine starts from is written |
| `iw-dev`: device numbers are in halves | `src/iso_write.zig` | red | ISO 9660: equal files are not hard links, and devices are written as libarchive reads them |
| `iw-dev-large`: large device numbers are in one half | `src/iso_write.zig` | red | ISO 9660: equal files are not hard links, and devices are written as libarchive reads them |
| `iw-shift`: contents are moved from the front | `src/iso_write.zig` | red | ISO 9660: a file with more bytes than a record can count; ISO 9660: random trees are in the image as they went in |
| `iw-reserve`: what was reserved for directories is not looked at | `src/iso_write.zig` | red | ISO 9660: random trees are in the image as they went in |
| `iw-left`: bytes from before stay in what was reserved | `src/iso_write.zig` | red | ISO 9660: random trees are in the image as they went in |
| `iw-sum`: the sum of the boot loader leaves out its end | `src/iso_write.zig` | red | ISO 9660: what a machine starts from is written |
| `iw-links`: hard links are not counted | `src/iso_write.zig` | red | ISO 9660: random trees are in the image as they went in |
| `iw-same`: two files may have one name | `src/iso_write.zig` | red | ISO 9660: what cannot be in an image |
| `iw-name`: a name may lead out of the image | `src/iso_write.zig` | red | ISO 9660: what cannot be in an image |
