# Mutation tests

Each mutation breaks one rule in a copy of the source and runs `zig build quick` (golden
images and injuries; the random part is left out, so a catch is never luck). Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig WORKDIR      # from programs/zfsck
```

Recorded 25 Dec 2026 with Zig 0.17.0 (patched forge toolchain), in batches: 85 mutations,
85 red.

Nine survived at first, and each showed a weak test, not a wrong checker:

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
| `mkfs-hosts`: mkfs marks a group with others' tables unwritten | `src/mkfs.zig` | red | 1: test.tables of many groups: 3 GB, ext4 and ext3 |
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
| `undo-late`: the image is written before the undo store is flushed | `src/repair.zig` | red | 1: test.power cuts anywhere in a repair: undo restores the original, or a new repair succeeds |
| `undo-header-first`: the undo header is not held back until its records are safe | `src/repair.zig` | red | 1: test.power cuts anywhere in a repair: undo restores the original, or a new repair succeeds |
| `undo-stale`: an old undo header is not wiped first | `src/repair.zig` | red | 1: test.a power cut at every single write, with an undo store left over from another repair |
| `undo-super`: the superblock is changed but not saved | `src/repair.zig` | red | 1: test.a power cut at every single write, with an undo store left over from another repair |
| `undo-changed`: undo does not notice later writes | `src/repair.zig` | red | 1: test.undo refuses what it does not match |
| `undo-crc`: damaged undo records are accepted | `src/repair.zig` | red | 1: test.undo refuses what it does not match |
| `replay-revoke-len`: a revoke block of impossible length is trimmed | `src/journal.zig` | red | 1: a transaction with a damaged revoke block ends the replay |
