# Mutation tests

Each mutation breaks one rule in a copy of the source and runs the unit tests (`src/root.zig`,
ReleaseSafe). Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig WORKDIR [N/3] [id ...]     # from programs/zig_fs_image
```

Recorded 25 Dec 2026 on Linux with Zig 0.17.0 (patched forge toolchain), in batches: 72 mutations,
72 red.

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

The fuzzer found what no test had: a directory's "." with the attributes of a long name was a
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
