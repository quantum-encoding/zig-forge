# zfsck

`zfsck` reads and checks (read-only) ext2, ext3 and ext4 filesystem images, in pure Zig.

**Work in progress.** There is no mkfs and no repair yet, the comparison with e2fsprogs is
not finished, and there are no mutation or fuzz tests yet. Do not rely on it.

```sh
zig build                                            # zfsck, zfsls
zig-out/bin/zfsck -n IMAGE                           # exit 0 clean, 4 damaged, 8 unusable, 16 usage
zig-out/bin/zfsls -c IMAGE                           # list the tree with SHA-256 sums
python3 -I tools/anchors.py matrix WORKDIR           # compare with mke2fs, e2fsck, debugfs
python3 -I tools/anchors.py corpus WORKDIR E2FSPROGS_SOURCE
```

Not supported: quota usage (not checked), replaying fast commits, external journals,
hashes of casefolded or encrypted names.
