#!/usr/bin/env python3
"""Write src/testdata from e2fsprogs: images by mke2fs, what debugfs reads in them, and
directory hashes by debugfs. zfsck has no part in producing any of it.

    python3 -I tools/gen_fixtures.py WORKDIR      # from programs/zfsck
"""
import gzip
import hashlib
import importlib.util
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
spec = importlib.util.spec_from_file_location("anchors", os.path.join(HERE, "tools", "anchors.py"))
anchors = importlib.util.module_from_spec(spec)
spec.loader.exec_module(anchors)
OUT = os.path.join(HERE, "src", "testdata")

UUID = "-U 6f5c1e6e-2f0b-4c39-9d5e-0123456789ab -E hash_seed=01020304-0506-0708-090a-0b0c0d0e0f10,root_owner=0:0"
FIXTURES = [
    ("ext2", "-t ext2 -b 1024 -N 256", "2M"),
    ("ext3", "-t ext3 -b 1024 -N 256 -J size=1", "3M"),
    ("ext4", "-t ext4 -b 1024 -N 256 -J size=1", "3M"),
    ("ext4_plain", "-t ext4 -b 4096 -N 256 -O ^metadata_csum,^has_journal,inline_data", "2M"),
]


JOURNALS = [("journal_plain", "-O ^metadata_csum,^64bit", ""), ("journal_v1", "-O ^metadata_csum,^64bit", "-c -v 1"),
            ("journal_v2", "-O ^metadata_csum,^64bit", "-c -v 2"), ("journal_v3", "-O metadata_csum,64bit", "-c -v 3")]


def journals(work):
    """Images with a journal to replay, written by debugfs, and the SHA-256 of each block it
    names after e2fsck replayed it."""
    def data(name, first, count):
        path = os.path.join(work, name)
        with open(path, "wb") as f:
            for i in range(count):
                f.write(first + bytes([i + 1]) * (1024 - len(first)))
        return path
    a, b = data("ja", b"one", 6), data("jb", b"two", 3)
    m, u = data("jm", bytes.fromhex("c03b3998"), 2), data("ju", b"never", 1)
    # 3000-3005 are written; then 3000, 3001 and 3004 revoked; 3001 and 3002 rewritten; then
    # data that begins with the journal's magic number; then a transaction with no commit.
    # debugfs only writes valid revoke transactions on their own, and not with checksums v1/v2.
    script = (f"jw -b 3000,3001,3002,3003,3004,3005 {a}\n" "REVOKE" f"jw -b 3001,3002,3006 {b}\n"
              f"jw -b 3007,3008 {m}\n" f"jw -c -b 3003 {u}\n")
    for name, opts, jopts in JOURNALS:
        image = os.path.join(work, name + ".img")
        open(image, "wb").close()
        anchors.run("mke2fs", "-q", "-F", "-t", "ext4", "-b", "1024", "-N", "64", "-J", "size=1", *(opts + " " + UUID).split(), image, "4M")
        subprocess.run(["debugfs", "-w", "-f", "-", image], input=f"jo {jopts}\n{script}jc\n".replace("REVOKE", "" if "v 1" in jopts or "v 2" in jopts else "jw -r 3000,3001,3004\n").encode(),
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=anchors.ENV)
        with open(image, "rb") as f, open(os.path.join(OUT, name + ".img.gz"), "wb") as g:
            g.write(gzip.compress(f.read(), 9, mtime=0))
        said = anchors.run("e2fsck", "-fy", image).stdout
        if b"recovering journal" not in said or b"was corrupt" in said:
            sys.exit(f"{name}: e2fsck did not replay it")
        with open(image, "rb") as f, open(os.path.join(OUT, name + ".blocks"), "w") as g:
            for blk in range(3000, 3010):
                f.seek(blk * 1024)
                g.write(f"{blk} {hashlib.sha256(f.read(1024)).hexdigest()}\n")


def main():
    work = os.path.abspath(sys.argv[1])
    os.makedirs(work, exist_ok=True)
    os.makedirs(OUT, exist_ok=True)
    src = os.path.join(work, "csrc2")
    anchors.corrupt_tree(src)
    for name, opts, size in FIXTURES:
        image = anchors.make(work, "fixture-" + name, opts + " " + UUID, src, size)
        if subprocess.run(["e2fsck", "-fn", image], capture_output=True).returncode:
            sys.exit(f"{name} is not clean")
        with open(image, "rb") as f:
            data = f.read()
        with open(os.path.join(OUT, name + ".img.gz"), "wb") as f:
            f.write(gzip.compress(data, 9, mtime=0))
        lines = []
        for path, t in sorted(anchors.debugfs_tree(image, src).items(), key=lambda x: x[0].encode()):
            lines.append(f"{t[0]}{t[1]:04o} {t[2]} {t[3]} {t[4]} {t[5]} {t[6]} {t[7]} {path}\n")
        with open(os.path.join(OUT, name + ".tree"), "w") as f:
            f.writelines(lines)
    names = ["a", "hello", "lost+found", "exactly-sixteen!", "exactly-thirty-two-characters-ok",
             "0123456789abcdef0123456789abcdef0123456789", "x" * 255, "caf\u00e9", "\u65e5\u672c\u8a9e"]
    with open(os.path.join(OUT, "dx_hash.txt"), "w") as f:
        for h in ("legacy", "half_md4", "tea"):
            for seed in ("", "01020304-0506-0708-090a-0b0c0d0e0f10"):
                for n in names:
                    cmd = f"dx_hash -h {h} " + (f"-s {seed} " if seed else "") + n
                    text = subprocess.run(["debugfs", "-R", cmd], capture_output=True, text=True).stdout
                    major, minor = text.split(" is ")[1].replace("(minor ", "").replace(")", "").split()
                    f.write(f"{h} {seed or '-'} {n} {major} {minor}\n")
    journals(work)
    version = subprocess.run(["mke2fs", "-V"], capture_output=True, text=True).stderr.splitlines()[0]
    with open(os.path.join(OUT, "SOURCES"), "w") as f:
        f.write(f"Generated by tools/gen_fixtures.py with {version}.\nSHA-256:\n")
        for n in sorted(os.listdir(OUT)):
            if n != "SOURCES":
                with open(os.path.join(OUT, n), "rb") as g:
                    f.write(f"{hashlib.sha256(g.read()).hexdigest()}  {n}\n")


main()
