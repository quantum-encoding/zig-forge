#!/usr/bin/env python3
"""Compare zfsck with e2fsprogs.

    python3 -I tools/anchors.py matrix  WORKDIR
    python3 -I tools/anchors.py corpus  WORKDIR E2FSPROGS_SOURCE
    python3 -I tools/anchors.py corrupt WORKDIR [COUNT] [SEED]

Run from programs/zfsck after `zig build`. WORKDIR holds scratch images (a few hundred MB
at most) and must be outside the repository. Needs mke2fs, e2fsck and debugfs.

matrix   mke2fs images over many feature sets: exit status, and every file's metadata and
         contents as debugfs sees them.
corpus   the damaged images of e2fsprogs' own test suite (tests/*/image.gz, not shipped
         here): the exit status of a read-only check.
corrupt  random damage to sound images: the exit status of a read-only check.

Prints one line per disagreement and a total; exits 1 if anything disagrees that is not in
the documented list (KNOWN below).
"""
import gzip
import hashlib
import os
import random
import re
import shutil
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = os.path.join(HERE, "zig-out", "bin")
ENV = dict(os.environ, LC_ALL="C", TZ="UTC", E2FSCK_CONFIG="/dev/null", MKE2FS_SKIP_PROGRESS="1")

# Verdicts that differ from e2fsck's on purpose, with the reason. See README.md.
_SILENT = "e2fsck reports damage and answers 'no', yet exits 0"
_GIVES_UP = "e2fsck gives up; zfsck finishes and reports the damage"
KNOWN = {
    "f_bad_gdt_csum": _SILENT, "f_extra_journal": _SILENT, "f_jnl_32bit": _SILENT, "f_readonly_fsck": _SILENT,
    "f_sb_extra_isize": _SILENT, "f_uninit_disable": _SILENT, "f_uninit_enable": _SILENT,
    "f_first_meta_bg_too_big": _SILENT,
    "f_extent_too_deep": "the tree is deeper than the kernel accepts; e2fsck calls that an optimisation",
    "f_zero_inode_size": "the primary superblock is unusable; e2fsck uses a backup and exits 0",
    "f_h_badroot": _GIVES_UP, "f_illitable": _GIVES_UP,
    "f_ext_journal": "external journal: not checked, and nothing here needs it",
    "f_quota": "quota usage is not checked",
}

# The machine is shared, so no more than this many checks at once.
WORKERS = 4


def run(*args, timeout=60):
    return subprocess.run(args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          env=ENV, timeout=timeout)


def e2fsck_check(image):
    """(status, output, hung) of `e2fsck -fn`.

    e2fsck 1.47.4 can deadlock under -n, after it fails to write to the image it opened
    read-only. It is then asked again with -fy on a copy: having repaired something, or
    failed to, means damaged (4).
    """
    try:
        p = run("e2fsck", "-fn", image, timeout=5)
        return p.returncode, p.stdout.decode(errors="replace"), False
    except subprocess.TimeoutExpired:
        copy = image + ".fy"
        run("cp", "--sparse=always", image, copy)
        try:
            p = run("e2fsck", "-fy", copy, timeout=20)
        finally:
            os.truncate(copy, 0)
        return (4 if p.returncode & 7 else p.returncode), p.stdout.decode(errors="replace"), True


def verdicts(image):
    status, text, _ = e2fsck_check(image)
    z = run(os.path.join(BIN, "zfsck"), "-n", image)
    return status, z.returncode, text, z.stdout.decode(errors="replace")


def source_tree(path):
    """A tree with the shapes that matter: many names, holes, links, attributes."""
    if os.path.exists(path):
        return
    r = random.Random(1)
    for d in ("many", "a/b/c", "empty"):
        os.makedirs(os.path.join(path, d))
    for i in range(900):
        with open(f"{path}/many/file-{i:05d}-{'x' * (i % 40)}", "w") as f:
            f.write(f"hi {i}\n" if i % 7 == 0 else "")
    with open(f"{path}/big", "wb") as f:
        f.write(r.randbytes(700001))
    with open(f"{path}/sparse", "wb") as f:
        for k in range(12):
            f.seek(k * 200000)
            f.write(b"data%d" % k)
    with open(f"{path}/a/b/c/small", "w") as f:
        f.write("hello")
    os.symlink("short/target", f"{path}/fast")
    os.symlink("y" * 200, f"{path}/slow")
    os.link(f"{path}/big", f"{path}/a/hard")
    os.mkfifo(f"{path}/fifo")
    os.setxattr(f"{path}/big", "user.note", b"x" * 50)
    os.setxattr(f"{path}/a", "user.big", b"z" * 900)


MATRIX = [
    ("ext2-4k", "-t ext2 -b 4096"), ("ext2-1k", "-t ext2 -b 1024"), ("ext2-2k", "-t ext2 -b 2048"),
    ("ext3-4k", "-t ext3 -b 4096"), ("ext3-1k", "-t ext3 -b 1024"),
    ("ext4-4k", "-t ext4 -b 4096"), ("ext4-1k", "-t ext4 -b 1024"), ("ext4-2k", "-t ext4 -b 2048"),
    ("ext4-64k", "-t ext4 -b 65536 -N 2048"),
    ("no-csum", "-t ext4 -O ^metadata_csum"), ("uninit-bg", "-t ext4 -O ^metadata_csum,uninit_bg"),
    ("no-64bit", "-t ext4 -O ^64bit"), ("meta-bg", "-t ext4 -b 1024 -O meta_bg,^resize_inode"),
    ("no-flex-bg", "-t ext4 -b 1024 -O ^flex_bg"), ("inline-data", "-t ext4 -b 4096 -O inline_data"),
    ("bigalloc", "-t ext4 -O bigalloc -b 4096 -C 16384 -N 2048"),
    ("csum-seed", "-t ext4 -O metadata_csum_seed"), ("sparse-super2", "-t ext4 -b 1024 -O sparse_super2"),
    ("inode-128", "-t ext4 -I 128"), ("inode-1024", "-t ext4 -b 4096 -I 1024"),
    ("ea-inode", "-t ext4 -O ea_inode"), ("no-journal", "-t ext4 -O ^has_journal"),
    ("orphan-file", "-t ext4 -b 4096 -O orphan_file"), ("mmp", "-t ext4 -O mmp"),
    ("group-256", "-t ext4 -b 1024 -g 256 -O ^resize_inode"), ("no-filetype", "-t ext4 -O ^filetype"),
    ("no-dir-index", "-t ext4 -O ^dir_index"), ("tea", "-t ext4 -b 1024"), ("legacy", "-t ext4 -b 1024"),
]


def make(work, name, opts, src, size="64M"):
    image = os.path.join(work, name + ".img")
    open(image, "wb").close()
    p = run("mke2fs", "-q", "-F", "-d", src, *opts.split(), image, size)
    if p.returncode:
        sys.exit(f"mke2fs {name}: {p.stdout.decode()}")
    if name in ("tea", "legacy"):
        run("tune2fs", "-E", f"hash_alg={name}", image)
    # Index the directories, which mke2fs -d leaves plain.
    run("e2fsck", "-fyD", image)
    return image


def debugfs_tree(image, src):
    """Every path with what debugfs reports: type, mode, uid, gid, links, size, mtime, ino."""
    paths = ["/"]
    for base, dirs, files in os.walk(src):
        rel = os.path.relpath(base, src)
        for n in dirs + files:
            paths.append("/" + os.path.normpath(os.path.join(rel, n)))
    paths.append("/lost+found")
    script = "".join(f'stat "{p}"\n' for p in paths)
    text = subprocess.run(["debugfs", "-f", "-", image], input=script.encode(), stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, env=ENV).stdout.decode(errors="replace")
    out = {}
    for path, part in zip(paths, text.split("debugfs: stat ")[1:]):
        m = re.search(r"Inode: (\d+)\s+Type: (\S+(?: special)?)\s+Mode:\s+(\d+).*?User:\s+(\d+)\s+Group:\s+(\d+).*?"
                      r"Size: (\d+).*?Links: (\d+).*?\smtime: 0x([0-9a-f]+)", part, re.S)
        if not m:
            sys.exit(f"cannot parse debugfs output for {path}: {part[:300]}")
        kind = {"regular": "-", "directory": "d", "symlink": "l", "FIFO": "p", "character special": "c",
                "block special": "b", "socket": "s"}[m[2]]
        out[path] = (kind, int(m[3], 8), int(m[4]), int(m[5]), int(m[7]), int(m[6]), int(m[8], 16), int(m[1]))
    return out


def zfs_tree(image):
    p = run(os.path.join(BIN, "zfsls"), "-c", image)
    if p.returncode:
        return None, p.stdout.decode()
    out, sums = {}, {}
    for line in p.stdout.decode().splitlines():
        t = line.split(" ")
        path = re.sub(r"\\x([0-9a-f]{2})", lambda m: chr(int(m[1], 16)), t[7])
        out[path] = (t[0][0], int(t[0][1:], 8), int(t[1]), int(t[2]), int(t[3]), int(t[4]), int(t[5]), int(t[6]))
        if t[-1].startswith("sha256="):
            sums[path] = t[-1][7:]
    return out, sums


def matrix_one(work, src, name, opts):
    image = make(work, name, opts, src)
    e, z, _, ztext = verdicts(image)
    problems = [] if e == z == 0 else [f"e2fsck={e} zfsck={z} {ztext.splitlines()[:1]}"]
    mine, sums = zfs_tree(image)
    if mine is None:
        problems.append("zfsls: " + sums.strip())
    else:
        theirs = debugfs_tree(image, src)
        if mine != theirs:
            diff = [p for p in set(mine) | set(theirs) if mine.get(p) != theirs.get(p)]
            problems.append(f"{len(diff)} entries differ, e.g. {diff[0]}: {mine.get(diff[0])} / {theirs.get(diff[0])}")
        for p, s in sums.items():
            with open(src + p, "rb") as f:
                if hashlib.sha256(f.read()).hexdigest() != s:
                    problems.append(f"contents differ: {p}")
    os.truncate(image, 0)
    return problems


def matrix(work):
    src = os.path.join(work, "src")
    source_tree(src)
    bad = 0
    with ThreadPoolExecutor(WORKERS) as pool:
        for (name, _), problems in zip(MATRIX, pool.map(lambda m: matrix_one(work, src, *m), MATRIX)):
            print(f"{'ok  ' if not problems else 'FAIL'} {name}" + "".join("\n     " + p for p in problems), flush=True)
            bad += bool(problems)
    print(f"matrix: {len(MATRIX) - bad}/{len(MATRIX)} feature sets agree")
    return bad == 0


def corpus_one(work, tests, name):
    image = os.path.join(work, f"corpus-{name}.img")
    with gzip.open(os.path.join(tests, name, "image.gz")) as i, open(image, "wb") as o:
        copy_sparse(i, o)
    begin = time.monotonic()
    status, text, hung = e2fsck_check(image)
    middle = time.monotonic()
    z = run(os.path.join(BIN, "zfsck"), "-n", image)
    end = time.monotonic()
    os.truncate(image, 0)
    return status, z.returncode, text, z.stdout.decode(errors="replace"), hung, middle - begin, end - middle


def corpus(work, source):
    tests = os.path.join(source, "tests")
    names = [n for n in sorted(os.listdir(tests)) if n[0] in "fj" and os.path.exists(os.path.join(tests, n, "image.gz"))]
    agree = known = 0
    slow, hangs = [], []
    with ThreadPoolExecutor(WORKERS) as pool:
        for name, (e, z, etext, ztext, hung, et, zt) in zip(names, pool.map(lambda n: corpus_one(work, tests, n), names)):
            if hung:
                hangs.append(name)
            elif max(et, zt) > 3:
                slow.append(f"{name} (e2fsck {et:.0f}s, zfsck {zt:.0f}s)")
            # 12 is errors left (4) by a run that gave up early (8): damaged.
            if klass(e) == klass(z):
                agree += 1
            elif name in KNOWN:
                known += 1
                print(f"known {name}: e2fsck={e} zfsck={z}: {KNOWN[name]}")
            else:
                print(f"DIFF  {name}: e2fsck={e} zfsck={z}")
                print("      e2fsck: " + " | ".join(etext.splitlines()[1:6])[:300])
                print("      zfsck:  " + " | ".join(ztext.splitlines()[:4])[:300], flush=True)
    if hangs:
        print("e2fsck -fn hung, judged by -fy: " + ", ".join(hangs))
    if slow:
        print("slow: " + ", ".join(slow))
    total = len(names)
    print(f"corpus: {agree}/{total} verdicts agree, {known} known differences, {total - agree - known} others")
    return total == agree + known


def klass(status):
    return "damaged" if status & 4 else "unusable" if status & 8 else "clean" if status == 0 else f"status {status}"


def copy_sparse(i, o):
    size = 0
    while True:
        chunk = i.read(1 << 16)
        if not chunk:
            break
        if chunk.count(0) == len(chunk):
            o.seek(len(chunk), 1)
        else:
            o.write(chunk)
        size += len(chunk)
    o.truncate(size)


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    what, work = sys.argv[1], os.path.abspath(sys.argv[2])
    if work.startswith(os.path.dirname(os.path.dirname(HERE))):
        sys.exit("WORKDIR must be outside the repository")
    os.makedirs(work, exist_ok=True)
    if what == "matrix":
        ok = matrix(work)
    elif what == "corpus":
        ok = corpus(work, sys.argv[3])
    else:
        sys.exit(__doc__)
    sys.exit(0 if ok else 1)


main()
