# Mutation tests

Each mutation breaks one rule in a copy of the source and runs `zig build quick` (golden
images and injuries; the random part is left out, so a catch is never luck). Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig WORKDIR      # from programs/zfsck
```

Recorded 25 Dec 2026 with Zig 0.17.0 (patched forge toolchain), in batches: 143 mutations,
143 red. `mkfs-in-use` took the place of `mkfs-hosts` on 30 Dec 2026.

Twelve survived at first, and each showed a weak test, not a wrong checker:

- `block-range`: the injury used a block number far outside the filesystem. It now uses the
  first one outside.
- `dir-record`: a record of 13 bytes also derails the next record, which another rule
  reported. The injury now shifts a record so that alignment is the only thing wrong.
- `htree-twice`: naming one leaf twice left another unnamed, which the count check reported.
  The injury now adds an entry; `htree-missing` was added for the count check itself.
- `uninit-hosts`: only e2fsck had caught this fault, in a 3 GB zmkfs image; the suite had no
  such image. It has one now.
- `undo-stale` and `undo-super`: the power cuts never met an undo store left over from another
  repair, nor a repair that leaves the superblock as it was. The test that cuts at every single
  write has both.
- `fast-torn`: the test counted the commits that were replayed, not what they left behind. It
  now compares the tree with that of a log that ends there.
- `quota-path`: no test led an id to a leaf that had been read before and does not hold it. One
  does now.
- `journal-table`: the empty table block in the test did not look like a journal's anyway. The
  journal now starts with two of them in a row.
- `boot-before`: the undo store of a repair at boot happened to lie elsewhere. The test now leaves
  it only the last blocks.
- `boot-log`: the test looked at the disk after the next repair, not at the moment of the cut, and
  no disk had the mark of an earlier repair.
- `undo-crc`: a checksum per record repeated what the checksum over all records says. The
  redundant one was removed from the code.

One batch was thrown away: two tests were already failing for another reason, so every mutation
looked caught. The runner now refuses to start unless the unmutated copy is green.

| mutation | file | result | tests red |
|---|---|---|---|
| `crc-seed`: crc32c ignores its seed | `src/crc.zig` | red | 2: images e2fsck calls clean are clean; injuries to groups, the superblock and the journal are named and repaired (bitmap_padding, block_bitmap, block_bitmap_checksum, group_free_blocks, group_free_inodes, group_used_dirs, inode_bitmap, super_free_blocks) |
| `hash-signed`: names are always hashed as unsigned bytes | `src/hash.zig` | red | 1: directory hashes match debugfs dx_hash |
| `hash-round`: a half-MD4 rotation is wrong | `src/hash.zig` | red | 2: directory hashes match debugfs dx_hash; images e2fsck calls clean are clean |
| `overlay-leak`: overlay reads ignore what was written | `src/device.zig` | red | 5: injuries to directories are named and repaired; injuries to extent trees are named and repaired; injuries to groups, the superblock and the journal are named and repaired; injuries to inodes and attributes are named and repaired; overlay: reads see writes, the base does not (bitmap_padding, block_bitmap, block_bitmap_checksum, block_illegal, block_shared, desc_checksum, desc_inode_bitmap, dir_checksum, dir_corrupt, dir_dot_inode, dir_entry_inode, dir_entry_name, dir_entry_second_link, dir_entry_type, dir_entry_uninit, dir_entry_unused, dir_parent, dir_unconnected, extent_checksum, extent_index_start, extent_node, extent_order, extent_range, group_free_blocks, group_free_inodes, group_used_dirs, htree_checksum, htree_node, htree_range, htree_root, inode_bitmap, inode_blocks, inode_checksum, inode_dtime, inode_extra_isize, inode_mode, inode_size, inode_symlink, inode_unattached, journal_flag_clear, journal_inode, journal_super, link_count, super_checksum, super_free_blocks, xattr_block, xattr_block_checksum, xattr_inode, xattr_refcount) |
| `super-csum`: a wrong superblock checksum is accepted | `src/check.zig` | red | 1: injuries to groups, the superblock and the journal are named and repaired (super_checksum) |
| `desc-csum`: a wrong descriptor checksum is accepted | `src/check.zig` | red | 1: injuries to groups, the superblock and the journal are named and repaired (desc_checksum) |
| `table-range`: tables may lie outside the filesystem | `src/check.zig` | red | 1: injuries to groups, the superblock and the journal are named and repaired |
| `bitmap-bits`: bitmap contents are not compared | `src/check.zig` | red | 1: injuries to groups, the superblock and the journal are named and repaired (block_bitmap, inode_bitmap) |
| `bitmap-csum`: bitmap checksums are not compared | `src/check.zig` | red | 1: injuries to groups, the superblock and the journal are named and repaired (block_bitmap_checksum) |
| `bitmap-tail`: bitmap padding is not compared | `src/check.zig` | red | 1: injuries to groups, the superblock and the journal are named and repaired (bitmap_padding) |
| `group-free`: group free block counts are not compared | `src/check.zig` | red | 1: injuries to groups, the superblock and the journal are named and repaired (group_free_blocks) |
| `group-dirs`: group directory counts are not compared | `src/check.zig` | red | 1: injuries to groups, the superblock and the journal are named and repaired (group_used_dirs) |
| `inode-csum`: a wrong inode checksum is accepted | `src/check_inodes.zig` | red | 1: injuries to inodes and attributes are named and repaired (inode_checksum) |
| `inode-dtime`: a deletion time on a live inode is accepted | `src/check_inodes.zig` | red | 1: injuries to inodes and attributes are named and repaired (inode_dtime) |
| `inode-blocks`: block counts are not compared | `src/check_inodes.zig` | red | 1: injuries to inodes and attributes are named and repaired (inode_blocks) |
| `inode-size`: sizes are not judged | `src/check_inodes.zig` | red | 1: injuries to inodes and attributes are named and repaired (inode_size) |
| `link-text`: a symlink's length is not compared with its text | `src/check_inodes.zig` | red | 1: injuries to inodes and attributes are named and repaired (inode_symlink) |
| `block-range`: indirect pointers may leave the filesystem by one | `src/check.zig` | red | 1: injuries to inodes and attributes are named and repaired (block_illegal) |
| `shared`: blocks claimed twice are not noticed | `src/check.zig` | red | 1: injuries to inodes and attributes are named and repaired (block_shared) |
| `extent-csum`: extent block checksums are not compared | `src/check_inodes.zig` | red | 1: injuries to extent trees are named and repaired (extent_checksum) |
| `extent-order`: overlapping extents are accepted | `src/check_inodes.zig` | red | 1: injuries to extent trees are named and repaired (extent_order) |
| `extent-start`: an index may disagree with its node | `src/check_inodes.zig` | red | 1: injuries to extent trees are named and repaired (extent_index_start) |
| `extent-entries`: an extent node may claim more entries than fit | `src/format.zig` | red | 1: injuries to extent trees are named and repaired |
| `xattr-hash`: attribute hashes are not compared | `src/xattr.zig` | red | 1: injuries to inodes and attributes are named and repaired (xattr_block) |
| `xattr-refs`: attribute block reference counts are not compared | `src/check_inodes.zig` | red | 1: injuries to inodes and attributes are named and repaired (xattr_refcount) |
| `dir-csum`: directory block checksums are not compared | `src/check_dirs.zig` | red | 1: injuries to directories are named and repaired (dir_checksum) |
| `dir-record`: record lengths need not be multiples of 4 | `src/check_dirs.zig` | red | 1: injuries to directories are named and repaired (dir_corrupt) |
| `dir-unused`: entries may name unused inodes | `src/check_dirs.zig` | red | 1: injuries to directories are named and repaired (dir_entry_unused) |
| `dir-uninit`: an inode hidden by its descriptor is dropped, not found | `src/check_dirs.zig` | red | 1: injuries to groups, the superblock and the journal are named and repaired (dir_entry_uninit) |
| `dir-twice`: a directory may have two parents | `src/check_dirs.zig` | red | 1: injuries to directories are named and repaired (dir_entry_second_link) |
| `dir-parent`: '..' is not compared with the parent | `src/check_dirs.zig` | red | 1: injuries to directories are named and repaired (dir_parent) |
| `links`: link counts are not compared | `src/check_dirs.zig` | red | 1: injuries to inodes and attributes are named and repaired (link_count) |
| `htree-range`: names may lie outside their index range | `src/check_dirs.zig` | red | 1: injuries to directories are named and repaired (htree_range) |
| `htree-twice`: an index may name a block twice | `src/check_dirs.zig` | red | 1: injuries to directories are named and repaired (htree_node) |
| `htree-missing`: a block may be missing from the index | `src/check_dirs.zig` | red | 1: injuries to directories are named and repaired (htree_node) |
| `htree-csum`: index checksums are not compared | `src/check_dirs.zig` | red | 1: injuries to directories are named and repaired (htree_checksum) |
| `journal-flag`: a dirty journal without the flag is accepted | `src/journal.zig` | red | 1: injuries to groups, the superblock and the journal are named and repaired (journal_flag_clear) |
| `mkfs-in-use`: mkfs marks groups with superblock copies or tables unwritten | `src/mkfs.zig` | red | 4: test.a group that hosts other groups' tables must have a real bitmap; test.every version, block size and feature choice is clean and reads back; test.only an empty group's block bitmap is marked unwritten, as mke2fs does; test.tables of many groups: 3 GB, ext4 and ext3 |
| `mkfs-links`: mkfs does not count second names | `src/mkfs.zig` | red | 2: test.a device full of old data; test.every version, block size and feature choice is clean and reads back |
| `mkfs-holes`: mkfs stores zeros instead of leaving holes | `src/mkfs.zig` | red | 1: test.every version, block size and feature choice is clean and reads back |
| `mkfs-order`: mkfs accepts unsorted or repeated names | `src/mkfs.zig` | red | 1: test.bad trees are refused |
| `mkfs-garbage`: mkfs leaves old data in the inode tables | `src/mkfs.zig` | red | 1: test.a device full of old data |
| `mkfs-leaf-tail`: directory blocks are sealed with a wrong seed | `src/edit.zig` | red | 4: test.a device full of old data; test.any size and options: refused or clean; test.every version, block size and feature choice is clean and reads back; test.tables of many groups: 3 GB, ext4 and ext3 |
| `mkfs-index-cut`: an index leaf's lower bound is one step off | `src/edit.zig` | red | 3: injuries to directories are named and repaired; test.a device full of old data; test.every version, block size and feature choice is clean and reads back (htree_checksum, htree_node, htree_range, htree_root) |
| `mkfs-indirect`: indirect blocks are opened one entry late | `src/edit.zig` | red | 3: test.any size and options: refused or clean; test.every version, block size and feature choice is clean and reads back; test.tables of many groups: 3 GB, ext4 and ext3 |
| `uninit-hosts`: a group with others' tables may be marked unwritten, and passes | `src/check.zig` | red | 1: test.a group that hosts other groups' tables must have a real bitmap |
| `replay-fast`: fast commits are dropped without a word | `src/journal.zig` | red | 10: nine tests of `fast_test.zig`; a power cut while fast commits are written: taken back and repaired again, all is there |
| `quota-space`: wrong space in a quota file is accepted | `src/quota.zig` | red | 3: a grace period starts and ends with what it is about; a quota file is written as e2fsck writes it; wrong usage is corrected; limits and running grace periods stay |
| `quota-inodes`: wrong inode counts in a quota file are accepted | `src/quota.zig` | red | 1: wrong usage is corrected; limits and running grace periods stay |
| `quota-missing`: an owner without an entry is not missed | `src/quota.zig` | red | 2: a missing quota file is made from the inodes; damage to the structure is found, and costs no limit that can still be read |
| `quota-limits`: limits are lost when a quota file is written | `src/quota.zig` | red | 5: a grace period starts and ends with what it is about; a quota file is written as e2fsck writes it; a quota file with a name goes to its reserved inode; damage to the structure is found, and costs no limit that can still be read; wrong usage is corrected; limits and running grace periods stay |
| `quota-grace`: running grace periods start again | `src/quota.zig` | red | 1: wrong usage is corrected; limits and running grace periods stay |
| `quota-grace-end`: a grace period outlives its cause | `src/quota.zig` | red | 2: a grace period starts and ends with what it is about; a quota file is written as e2fsck writes it |
| `quota-path`: an entry may be where its id does not lead | `src/quota.zig` | red | 1: damage to the structure is found, and costs no limit that can still be read |
| `quota-lost`: an entry nothing leads to is accepted | `src/quota.zig` | red | 1: damage to the structure is found, and costs no limit that can still be read |
| `quota-circle`: a branch may be used twice | `src/quota.zig` | red | 1: damage to the structure is found, and costs no limit that can still be read |
| `quota-free`: a leaf in use may be listed as free | `src/quota.zig` | red | 1: damage to the structure is found, and costs no limit that can still be read |
| `quota-stranger`: any inode is believed to be a quota file | `src/quota.zig` | red | 1: a number that is no quota file's leaves the file alone |
| `quota-values`: attribute values in inodes of their own are not counted | `src/quota.zig` | red | 5: a missing quota file is made from the inodes; a quota file is written as e2fsck writes it; damage to the structure is found, and costs no limit that can still be read; quota files kept by Linux are right, and hold what debugfs reads; wrong usage is corrected; limits and running grace periods stay |
| `quota-self`: the project quota file is counted | `src/quota.zig` | red | 5: a missing quota file is made from the inodes; a quota file is written as e2fsck writes it; damage to the structure is found, and costs no limit that can still be read; quota files kept by Linux are right, and hold what debugfs reads; wrong usage is corrected; limits and running grace periods stay |
| `fast-tid`: fast commits of another transaction are replayed | `src/fast_commit.zig` | red | 1: only whole commits of the next transaction count, and only of a kind that is known |
| `fast-crc`: a damaged fast commit is replayed | `src/fast_commit.zig` | red | 1: only whole commits of the next transaction count, and only of a kind that is known |
| `fast-torn`: a fast commit without its end is replayed | `src/journal.zig` | red | 1: only whole commits of the next transaction count, and only of a kind that is known |
| `fast-features`: fast commits of an unknown kind are replayed | `src/fast_commit.zig` | red | 1: only whole commits of the next transaction count, and only of a kind that is known |
| `fast-gone`: a file that lost its last name stays | `src/fast_commit.zig` | red | 2: fast commits written by Linux replay to what Linux makes of them; the last name lost is the end of a file, a rename is not |
| `fast-reuse`: a number used again keeps the old file's blocks | `src/fast_commit.zig` | red | 1: a number used again is another file |
| `fast-newdir`: a new directory's first block is read, though never recorded | `src/fast_commit.zig` | red | 1: fast commits written by Linux replay to what Linux makes of them |
| `fast-table`: the unwritten part of an inode table is trusted | `src/fast_commit.zig` | red | 1: an inode table never written holds nothing |
| `fast-room`: blocks of later operations are handed out | `src/fast_commit.zig` | red | 1: fast commits written by Linux replay to what Linux makes of them |
| `fast-root`: an index root that ends like a leaf is damage | `src/fast_commit.zig` | red | 1: an index root that still ends like a leaf is no damage |
| `fast-range`: a range may lie past the end of the filesystem | `src/fast_commit.zig` | red | 1: operations that make no sense are left out, and that is said |
| `link-acl`: a link is judged after its attribute block is dropped | `src/check_inodes.zig` | red | 1: a repair keeps what can be kept |
| `extent-deep`: a tree too deep is discarded | `src/check_inodes.zig` | red | 1: a repair keeps what can be kept |
| `extent-max`: an implausible node size is accepted | `src/format.zig` | red | 1: injuries to extent trees are named and repaired (extent_node) |
| `replay-revoke`: revoked blocks are replayed | `src/journal.zig` | red | 1: journals written by debugfs replay to the blocks e2fsck leaves |
| `replay-escape`: the escaped magic number is not restored | `src/journal.zig` | red | 1: journals written by debugfs replay to the blocks e2fsck leaves |
| `replay-uncommitted`: a transaction without a commit is replayed | `src/journal.zig` | red | 1: journals written by debugfs replay to the blocks e2fsck leaves |
| `replay-data-csum`: a damaged data block is replayed | `src/journal.zig` | red | 1: a journal damaged by one bit is noticed when it has checksums |
| `boot-mark`: a repair at boot starts without saying so | `src/boot.zig` | red | 3: test.a log that holds the first block does not carry the first sector away; test.marked half repaired, it is not taken for clean because its superblock says so; test.the power fails during the repair, and during the one after it |
| `boot-after`: the undo store may use blocks that are in use after the repair | `src/boot.zig` | red | 2: test.after a stop it repairs what loses nothing, keeps every file, and is then clean; test.the power fails during the repair, and during the one after it |
| `boot-clean`: taken back, but believed to be unmounted | `src/boot.zig` | red | 1: test.cut short, then repaired by somebody who does not know the mark |
| `sectors-part`: the rest of a sector is lost | `src/device.zig` | red | 1: test.a device of whole sectors takes any read and write, and sees only whole ones |
| `boot-again`: the same repair is made for ever | `src/boot.zig` | red | 1: test.a disk that keeps needing the same repair is given up, for a while |
| `boot-mmp`: another machine's mark is not looked at | `src/boot.zig` | red | 1: test.marked by another machine, it is not touched |
| `boot-half`: a repair cut short is not taken back | `src/boot.zig` | red | 4: test.a log that holds the first block does not carry the first sector away; test.cut short, then repaired by somebody who does not know the mark; test.marked half repaired, it is not taken for clean because its superblock says so; test.the power fails during the repair, and during the one after it |
| `boot-ask`: what loses something is done without asking | `src/boot.zig` | red | 1: test.what would lose something waits for a yes |
| `boot-cut`: a repair cut short counts as one that did not last | `src/boot.zig` | red | 1: test.the power fails during the repair, and during the one after it |
| `cache-write`: the cache keeps what was written over | `src/device.zig` | red | 1: test.a cached device answers like the device |
| `boot-sector`: a first sector in use is written over | `src/boot.zig` | red | 2: test.a first sector that somebody else uses is left alone; test.a mark with a wrong checksum is somebody else's sector |
| `boot-room`: a store too small is used | `src/boot.zig` | red | 1: test.no room for the undo store: left as it is |
| `cache-bad`: a sector that cannot be read spoils its neighbours | `src/device.zig` | red | 1: test.a cached device answers like the device |
| `boot-before`: the undo store may use blocks that were in use | `src/boot.zig` | red | 1: test.the undo store keeps away from what was in use before the repair |
| `boot-stale`: what an earlier undo store says is not wiped first | `src/boot.zig` | red | 1: test.a store left over from the last repair does not speak for this one |
| `inline-tail`: a file in its inode ends with what was in the buffer | `src/fs.zig` | red | 1: test.a file kept in its inode reads as zeros where its size goes past that |
| `boot-log`: a log's copy of the first block replaces the first sector | `src/boot.zig` | red | 1: test.a log that holds the first block does not carry the first sector away |
| `undo-late`: the image is written before the undo store is flushed | `src/repair.zig` | red | 1: test.power cuts anywhere in a repair: undo restores the original, or a new repair succeeds |
| `undo-header-first`: the undo header is not held back until its records are safe | `src/repair.zig` | red | 1: test.power cuts anywhere in a repair: undo restores the original, or a new repair succeeds |
| `undo-stale`: an old undo header is not wiped first | `src/repair.zig` | red | 1: test.a power cut at every single write, with an undo store left over from another repair |
| `undo-super`: the superblock is changed but not saved | `src/repair.zig` | red | 1: test.a power cut at every single write, with an undo store left over from another repair |
| `undo-changed`: undo does not notice later writes | `src/repair.zig` | red | 1: test.undo refuses what it does not match |
| `undo-crc`: damaged undo records are accepted | `src/repair.zig` | red | 1: test.undo refuses what it does not match |
| `replay-revoke-len`: a revoke block of impossible length is trimmed | `src/journal.zig` | red | 1: a transaction with a damaged revoke block ends the replay |
| `resize-acl`: the resize inode may point at attributes | `src/check_inodes.zig` | red | 1: test.reserved inodes: what e2fsck finds wrong with them, and what is left of them |
| `flex-size`: a flex group may be of any size | `src/check.zig` | red | 1: test.superblock numbers that e2fsprogs refuses are put right |
| `resize-flags`: the resize inode may claim to be a tree or inline | `src/check_inodes.zig` | red | 1: test.reserved inodes: what e2fsck finds wrong with them, and what is left of them |
| `quota-number`: quota numbers do not matter without the feature | `src/quota.zig` | red | 1: test.superblock numbers that e2fsprogs refuses are put right |
| `reserved-size`: an unused reserved inode may have any size | `src/check_inodes.zig` | red | 1: test.reserved inodes: what e2fsck finds wrong with them, and what is left of them |
| `encoding`: names may be in an encoding this code does not know | `src/fsck.zig` | red | 1: test.features this library does not know are left to a program that does |
| `journal-foreign`: a new journal superblock goes wherever the inode points | `src/journal.zig` | red | 2: test.a field with an odd value is judged as e2fsck judges it; test.a journal that points at something else's block does not write there |
| `journal-table`: a new journal superblock may go into a table | `src/journal.zig` | red | 1: test.a journal that points at something else's block does not write there |
| `unwritten-cap`: copying a mapping makes unwritten extents too long | `src/check_inodes.zig` | red | 1: test.a file with a shared block keeps its preallocated extents, however long |
| `jnl-fc`: fast commits may take the whole log | `src/journal.zig` | red | 1: test.journal superblock: what is damage, what is a later version, and what is sound |
| `undo-version`: an undo file of another version is used | `src/repair.zig` | red | 1: test.what is written back is all of the repair, a replayed journal included |
| `late-super`: the replayed journal's superblock is not written back | `src/repair.zig` | red | 3: test.after a stop it repairs what loses nothing, keeps every file, and is then clean; test.the power fails during the repair, and
| `mmp-fsck`: a running check does not hold the filesystem | `src/mmp.zig` | red | 1: test.protection block: who holds the filesystem |
| `geo-ipg`: a group may have more inodes than its bitmap has bits | `src/format.zig` | red | 1: test.geometry: what cannot be a filesystem is refused, at the first value that is too much |
| `mmp-backup`: with a damaged first superblock nobody asks who is using it | `src/boot.zig` | red | 1: test.in use by another machine, whatever the first superblock says |
| `open-sum`: a superblock with a wrong checksum opens | `src/fs.zig` | red | 1: test.opening and reading: a wrong sum, an image cut short, a block that is not there |
| `huge-file`: large files' block counts are in sectors | `src/format.zig` | red | 1: test.numbers in two halves, and block counts in filesystem blocks |
| `metabg-first`: meta block groups start at the first group | `src/format.zig` | red | 1: test.superblock copies and descriptors are where dumpe2fs finds them |
| `journal-owner`: a journal's first block of zeros may be another file's | `src/journal.zig` | red | 1: test.zeros in another file are not a journal that was never written |
| `journal-owner-signs`: a journal's damaged first block may be another file's | `src/journal.zig` | red | 1: test.zeros in another file are not a journal that was never written |
| `inline-limit`: a file kept in its inode has any size | `src/check_inodes.zig` | red | 1: test.a size that no file kept in its inode could have |
| `mmp-owner`: the protection block may be a file's | `src/check.zig` | red | 1: test.a protection block that is a file's is not written |
| `orphan-owner`: an orphan file's block may be another file's | `src/check.zig` | red | 1: test.an orphan file without checksums that has another file's block does not write there |
| `owner-attributes`: attribute blocks have no owner | `src/check_inodes.zig` | red | 1: test.zeros in another file are not a journal that was never written |
| `journal-elsewhere`: a journal on another device does not matter | `src/journal.zig` | red | 1: test.a journal on another device is not judged here |
| `dtime-one`: a deletion time of 1 is right | `src/check_inodes.zig` | red | 1: test.a deletion time is no inode number, with a clock and without |
| `dtime-clock`: without a clock the deletion time is 1 | `src/check.zig` | red | 1: test.a deletion time is no inode number, with a clock and without |
| `end-csum`: past the end: a wrong inode checksum is no reason to ask | `src/check_inodes.zig` | red | 1: test.a size that may be the damage is left to somebody who can say |
| `end-ahead`: past the end: what is allocated ahead does not count | `src/check_inodes.zig` | red | 1: test.what was allocated ahead stays, in front of blocks that go and without them |
| `end-verity`: past the end: a verity tree is taken for it | `src/check_inodes.zig` | red | 1: test.a verity file's tree is past its end on purpose |
| `end-asks`: past the end: freeing needs a yes | `src/problem.zig` | red | 4: test.blocks past the end are freed, and the size stays; test.the last block of an encrypted file is not touched; test.the power fails at every write of this repair; test.what was allocated ahead stays, in front of blocks that go and without them |
| `end-count`: past the end: the block count is not asked | `src/check_inodes.zig` | red | 2: test.a size that may be the damage is left to somebody who can say; test.one block more in the count than the size leaves is one too many |
| `end-unwritten`: past the end: what is allocated ahead goes too | `src/check_inodes.zig` | red | 1: test.what was allocated ahead stays, in front of blocks that go and without them |
| `end-one`: past the end: a single block is left | `src/check_inodes.zig` | red | 1: test.blocks past the end are freed, and the size stays |
| `end-off`: past the end: the size grows at boot | `src/boot.zig` | red | 4: test.blocks past the end are freed, and the size stays; test.the last block of an encrypted file is not touched; test.the power fails at every write of this repair; test.what was allocated ahead stays, in front of blocks that go and without them |
| `end-count-one`: past the end: a count one block too large is good enough | `src/check_inodes.zig` | red | 1: test.one block more in the count than the size leaves is one too many |
| `end-tail`: past the end: the last block keeps its end | `src/check_inodes.zig` | red | 1: test.blocks past the end are freed, and the size stays |
| `end-tree`: past the end: map blocks past the end count too | `src/check_inodes.zig` | red | 1: test.one block more in the count than the size leaves is one too many |
| `end-encrypted`: past the end: an encrypted last block is cleared too | `src/check_inodes.zig` | red | 1: test.the last block of an encrypted file is not touched |
| `end-dir`: past the end: directories too | `src/check_inodes.zig` | red | 1: test.a directory that is larger than it says is not a file that grew |
| `end-journal`: past the end: reserved inodes too | `src/check_inodes.zig` | red | 1: test.the journal is not a file that grew |
