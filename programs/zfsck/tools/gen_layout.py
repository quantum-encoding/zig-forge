#!/usr/bin/env python3
"""Write src/testdata/layout.gz: where mke2fs puts superblock copies, descriptors and reserved
blocks, as dumpe2fs lists them, for the ways a filesystem can spread them.

    python3 -I tools/gen_layout.py WORKDIR      # from programs/zfsck

For each filesystem a line `sb` with the superblock in hex, then `GROUP SUPER DESC RESERVED` for
every group that has any of them, blocks as FIRST-LAST or `-`."""
import gzip, os, re, subprocess, sys

OUT = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "src", "testdata", "layout.gz")
KINDS = [
    "-t ext4 -O ^has_journal",
    "-t ext2 -O ^sparse_super,^resize_inode",
    "-t ext4 -O ^has_journal,^sparse_super,sparse_super2,^resize_inode",
    "-t ext4 -O ^has_journal,sparse_super2,^resize_inode -E num_backup_sb=1",
    "-t ext4 -O ^has_journal,meta_bg,^resize_inode",
    "-t ext4 -O ^has_journal,meta_bg,^resize_inode FIRST_META_BG",
    "-t ext4 -O ^has_journal,^64bit,meta_bg,^resize_inode FIRST_META_BG",
]


def main():
    img = os.path.join(sys.argv[1], "layout.img")
    out = []
    for kind in KINDS:
        opts = kind.replace(" FIRST_META_BG", "").split()
        with open(img, "wb") as f:
            f.truncate(700 << 20)
        subprocess.run(["mke2fs", "-q", "-F", "-b", "1024", "-N", "256", *opts, img], check=True)
        if "FIRST" in kind:
            subprocess.run(["debugfs", "-w", "-R", "ssv first_meta_bg 2", img], capture_output=True)
        with open(img, "rb") as f:
            f.seek(1024)
            out.append("sb " + f.read(1024).hex())
        rows, g = {}, None
        for l in subprocess.run(["dumpe2fs", img], capture_output=True, text=True).stdout.splitlines():
            if m := re.match(r"Group (\d+):", l):
                g = int(m[1])
            for i, p in enumerate([r"superblock at (\d+)", r"Group descriptors? at ([\d-]+)", r"Reserved GDT blocks at ([\d-]+)"]):
                if g is not None and (m := re.search(p, l)):
                    a = m[1].split("-")
                    rows.setdefault(g, ["-"] * 3)[i] = f"{a[0]}-{a[-1]}"
        out += [f"{g} {' '.join(r)}" for g, r in sorted(rows.items())]
        print(kind, len(rows))
    with open(OUT, "wb") as f:
        f.write(gzip.compress(("\n".join(out) + "\n").encode(), 9, mtime=0))


main()
