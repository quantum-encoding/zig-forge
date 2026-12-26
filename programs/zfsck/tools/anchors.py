#!/usr/bin/env python3
"""Compare zfsck with e2fsprogs.

    python3 -I tools/anchors.py matrix  WORKDIR
    python3 -I tools/anchors.py corpus  WORKDIR E2FSPROGS_SOURCE
    python3 -I tools/anchors.py corrupt WORKDIR [COUNT] [SEED]
    python3 -I tools/anchors.py mkfs    WORKDIR
    python3 -I tools/anchors.py repair  WORKDIR E2FSPROGS_SOURCE [TEST ...]
    python3 -I tools/anchors.py mend    WORKDIR [COUNT] [SEED]
    python3 -I tools/anchors.py journal WORKDIR [COUNT] [SEED]
    python3 -I tools/anchors.py crash   WORKDIR E2FSPROGS_SOURCE [SEED]
    python3 -I tools/anchors.py mmp     WORKDIR

Run from programs/zfsck after `zig build`. WORKDIR holds scratch images (a few hundred MB
at most) and must be outside the repository. Needs mke2fs, e2fsck and debugfs.

matrix   mke2fs images over many feature sets: exit status, and every file's metadata and
         contents as debugfs sees them.
corpus   the damaged images of e2fsprogs' own test suite (tests/*/image.gz, not shipped
         here): the exit status of a read-only check.
corrupt  random damage to sound images: the exit status of a read-only check.
mkfs     zmkfs images: e2fsck's verdict, dumpe2fs's view of the superblock, groups and a
         backup, debugfs against lstat of the source, contents and
         attributes, the same bytes from a copy of the source, and e2fsck again after
         resize2fs doubled them.
repair   zfsck -y on the corpus: e2fsck -fn must find the result clean, --undo must restore the
         image byte for byte, and the files left are compared with those e2fsck -fy leaves.
mend     random damage to sound images, repaired by zfsck -y and judged by e2fsck -fn.
journal  random journals written by debugfs (7 formats, revokes, unfinished transactions, some
         with a damaged log): the blocks they name must end up as e2fsck leaves them.
crash    the same images with only a random part of the repair's sectors written: repairing
         again must satisfy e2fsck, and --undo must restore the original. A third of the
         corpus per seed; seeds 0, 1 and 2 cover it.

mmp      multiple mount protection set by debugfs: who refuses to repair, and what is left.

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
import threading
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
    "f_ext_journal": "its journal is on another device: neither goes on, but e2fsck also says that there are errors",
}

# Images zfsck -y leaves alone or incomplete, with the reason.
_FULL = "no free blocks; e2fsck makes room by deleting a file, zfsck changes nothing and says so"
REPAIR_KNOWN = {
    "f_cloneblock_alloc_error": _FULL, "f_jnl_etb_alloc_fail": _FULL,
    "f_ext_journal": "external journal, which e2fsck insists on seeing",
    "f_inlinedata_repair": "an attribute block has two users; e2fsck overlooks the one that is an inline symlink",
}

# The machine is shared, so no more than this many checks at once.
WORKERS = 2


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
    ("quota", "-t ext4 -O quota"), ("quota-1k", "-t ext4 -b 1024 -O quota,^extent,^64bit"),
    ("project", "-t ext4 -I 256 -O quota,project"), ("quota-values", "-t ext4 -O quota,ea_inode"),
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


def debugfs_tree(image, src, extra=()):
    """Every path with what debugfs reports: type, mode, uid, gid, links, size, mtime, ino."""
    paths = ["/"]
    for base, dirs, files in os.walk(src):
        rel = os.path.relpath(base, src)
        for n in dirs + files:
            paths.append("/" + os.path.normpath(os.path.join(rel, n)))
    paths += ["/lost+found", *extra]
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


CORRUPT_BASES = [
    ("c-ext2", "-t ext2 -b 1024 -N 512"), ("c-ext3", "-t ext3 -b 1024 -N 512 -J size=1"),
    ("c-ext4-plain", "-t ext4 -b 1024 -N 512 -O ^metadata_csum,^has_journal"),
    ("c-ext4-4k", "-t ext4 -b 4096 -N 512 -O ^metadata_csum,^has_journal"),
    ("c-ext4", "-t ext4 -b 1024 -N 512 -J size=1"),
]


def corrupt_tree(path):
    if os.path.exists(path):
        return
    r = random.Random(2)
    os.makedirs(path + "/dir/sub")
    os.makedirs(path + "/names")
    for i in range(120):
        with open(f"{path}/names/entry-{i:04d}-{'n' * 30}", "w") as f:
            f.write("x" if i % 40 == 0 else "")
    with open(path + "/frag", "wb") as f:
        for k in range(40):
            f.seek(k * 9000)
            f.write(b"\1")  # not zero, or mke2fs would leave a hole
    os.symlink("t" * 100, path + "/slow")
    os.symlink("quick", path + "/fast")
    os.link(path + "/frag", path + "/dir/hard")
    os.setxattr(path + "/frag", "user.a", b"v" * 300)


def damage(data, r):
    """Change one to three places, mostly structure: bytes, words, or whole small runs."""
    blocks = [b for b in range(0, len(data), 1024) if any(data[b:b + 1024])]
    notes = []
    for _ in range(r.choice((1, 1, 2, 3))):
        at = r.choice(blocks) + r.randrange(0, 1024, 4)
        # Prefer places that hold something: zero words are rarely looked at.
        for _ in range(20):
            if any(data[at:at + 4]):
                break
            at = r.choice(blocks) + r.randrange(0, 1024, 4)
        how = r.randrange(5)
        if how == 0:
            data[at + r.randrange(4)] ^= 1 << r.randrange(8)
        elif how == 1:
            data[at:at + 4] = r.randrange(1 << 32).to_bytes(4, "little")
        elif how == 2:
            data[at:at + 4] = r.randrange(4096).to_bytes(4, "little")
        elif how == 3:
            data[at:at + 2] = r.choice((0, 1, 0xffff, 12, 1024)).to_bytes(2, "little")
        else:
            data[at:at + 4] = data[(o := r.choice(blocks) + r.randrange(0, 1024, 4)):o + 4]
        notes.append(f"{at:#x}/{how}")
    return ",".join(notes)


def mend_one(work, undo_dir, bases, seed):
    r = random.Random(seed)
    name = r.choice(sorted(bases))
    data = bytearray(bases[name])
    notes = damage(data, r)
    image = os.path.join(work, f"mend-{threading.current_thread().name.rsplit('_')[-1]}.img")
    with open(image, "wb") as f:
        f.write(data)
    undo = os.path.join(undo_dir, str(seed))
    z = run(os.path.join(BIN, "zfsck"), "-y", "-z", undo, image)
    e, text, _ = e2fsck_check(image)
    problems = []
    if z.returncode in (0, 1):
        if e or any("? no" in l and "Optimize?" not in l for l in text.splitlines()):
            problems.append(f"e2fsck={e} after the repair: " + " | ".join(l for l in text.splitlines()[1:] if l and not l.startswith("Pass"))[:300])
    if os.path.exists(undo):
        if os.path.getsize(undo):
            run(os.path.join(BIN, "zfsck"), "--undo", undo, image)
        os.truncate(undo, 0)
    with open(image, "rb") as f:
        if f.read() != data:
            problems.append("undo did not restore the damaged image")
    return seed, name, notes, z.returncode, z.stdout.decode(errors="replace"), problems


def mend(work, count, first):
    src = os.path.join(work, "csrc2")
    corrupt_tree(src)
    undo_dir = os.path.join(work, f"undo-{int(time.time())}-{os.getpid()}")
    os.makedirs(undo_dir)
    bases = {}
    for name, opts in CORRUPT_BASES:
        with open(make(work, name, opts, src, "4M"), "rb") as f:
            bases[name] = f.read()
    statuses, bad = {}, 0
    with ThreadPoolExecutor(WORKERS) as pool:
        for seed, name, notes, z, text, problems in pool.map(lambda s: mend_one(work, undo_dir, bases, s), range(first, first + count)):
            statuses[z] = statuses.get(z, 0) + 1
            if z not in (0, 1):
                print(f"left alone: seed {seed} {name} at {notes}: exit {z}: {text.strip().splitlines()[-1][-160:]}")
            if problems:
                bad += 1
                print(f"FAIL seed {seed} {name} at {notes}: " + "; ".join(problems), flush=True)
    print(f"mend: {count - bad}/{count} randomly damaged images are clean for e2fsck after zfsck -y, or left alone, and undone exactly; "
          "exit statuses " + ", ".join(f"{k}: {v}" for k, v in sorted(statuses.items())))
    return bad == 0


def explained(e, etext, ztext):
    """Whether a verdict stricter than e2fsck's is one of the documented kinds."""
    if e == 0:
        found = [l for l in ztext.splitlines() if l.startswith(("inode", "group", "super"))]
        stray = all("no attribute uses it" in l for l in found)  # the kernel refuses such a file
        return "? no" in etext or stray
    # With no backup to turn to, e2fsck gives up; zfsck goes on with the primary.
    return e == 8 and "Superblock checksum does not match" in etext


def corrupt_one(work, bases, seed):
    r = random.Random(seed)
    name = r.choice(sorted(bases))
    data = bytearray(bases[name])
    notes = damage(data, r)
    # One file per worker, rewritten each time; a case is reproduced from its seed.
    image = os.path.join(work, f"case-{threading.current_thread().name.rsplit('_')[-1]}.img")
    with open(image, "wb") as f:
        f.write(data)
    e, etext, hung = e2fsck_check(image)
    p = run(os.path.join(BIN, "zfsck"), "-n", image)
    z, ztext = p.returncode, p.stdout.decode(errors="replace")
    same = klass(e) == klass(z)
    silent = z == 4 and not same and explained(e, etext, ztext)
    return seed, name, notes, e, z, etext, ztext, hung, same, silent


def corrupt(work, count, first):
    src = os.path.join(work, "csrc2")
    corrupt_tree(src)
    bases = {}
    for name, opts in CORRUPT_BASES:
        with open(make(work, name, opts, src, "4M"), "rb") as f:
            bases[name] = f.read()
    same = silent = other = hangs = 0
    statuses = {}
    with ThreadPoolExecutor(WORKERS) as pool:
        for seed, name, notes, e, z, etext, ztext, hung, ok, quiet in pool.map(
                lambda s: corrupt_one(work, bases, s), range(first, first + count)):
            same += ok
            silent += quiet
            hangs += hung
            statuses[(e, z)] = statuses.get((e, z), 0) + 1
            if ok or quiet:
                continue
            other += 1
            print(f"DIFF seed {seed} {name} at {notes}: e2fsck={e} zfsck={z}")
            print("      e2fsck: " + " | ".join(l for l in etext.splitlines()[1:] if l and not l.startswith("Pass"))[:260])
            print("      zfsck:  " + " | ".join(ztext.splitlines()[:4])[:260], flush=True)
    print(f"corrupt: {same}/{count} verdicts agree ({hangs} by -fy after a hang), "
          f"{silent} documented stricter verdicts, {other} others")
    print("  (e2fsck, zfsck) statuses: " + ", ".join(f"{k}: {v}" for k, v in sorted(statuses.items())))
    return other == 0


MKFS = [
    ("ext2 1k", "-t ext2 -b 1024", "24M"), ("ext2 2k", "-t ext2 -b 2048", "24M"), ("ext2 4k", "-t ext2 -b 4096", "24M"),
    ("ext3 1k", "-t ext3 -b 1024", "24M"), ("ext3 4k", "-t ext3 -b 4096", "24M"),
    ("ext4 1k", "-t ext4 -b 1024", "24M"), ("ext4 2k", "-t ext4 -b 2048", "24M"), ("ext4 4k", "-t ext4 -b 4096", "24M"),
    ("ext4 plain", "-O ^metadata_csum,^64bit,^resize_inode,^has_journal", "24M"),
    ("ext4 inode 128", "-O ^metadata_csum -I 128", "24M"), ("ext4 inode 1024", "-I 1024", "24M"),
    ("ext4 many inodes", "-N 20000 -b 1024", "24M"), ("ext4 journal", "-J 2048 -b 1024", "24M"),
    ("ext4 300M", "", "300M"), ("ext4 3G", "", "3G"), ("ext2 1k 100M", "-t ext2 -b 1024", "100M"),
    ("ext4 odd size", "-b 1024", "24999K"), ("ext4 short last group", "-b 1024", "24630K"),
]
EPOCH = 1700000000
SPEC = """/dev d 0755 0 0
/dev/null c 0666 0 0 1 3
/dev/wide b 0660 70000 6 300 70000
/dev/fifo p 0600 0 0
/big - 04755 3 4
"""


def mkfs_expected(src):
    """The tree zmkfs was asked for, from lstat and SPEC. Inode numbers are not specified."""
    names, inodes, out = {}, {}, {}
    for base, dirs, files in os.walk(src):
        rel = os.path.relpath(base, src)
        for n in dirs + files + ([""] if base == src else []):
            path = "/" + os.path.normpath(os.path.join(rel, n)) if n else "/"
            st = os.lstat(os.path.join(base, n) if n else base)
            names[path] = st
            inodes.setdefault(st.st_ino, []).append(path)
    for path, st in names.items():
        kind = {0o100000: "-", 0o040000: "d", 0o120000: "l", 0o010000: "p"}[st.st_mode & 0o170000]
        links = len(inodes[st.st_ino])
        if kind == "d":
            links = 2 + sum(1 for q, s in names.items() if q != "/" and os.path.dirname(q) == path and s.st_mode & 0o170000 == 0o040000)
        out[path] = [kind, st.st_mode & 0o7777, 0, 0, links, st.st_size if kind != "d" else None, min(int(st.st_mtime), EPOCH)]
    out["/"][4] += 2  # /dev and /lost+found
    for q in inodes[names["/big"].st_ino]:
        out[q][1:4] = [0o4755, 3, 4]
    root_time = out["/"][6]
    out["/dev"] = ["d", 0o755, 0, 0, 2, None, root_time]
    out["/dev/null"] = ["c", 0o666, 0, 0, 1, 0, root_time]
    out["/dev/wide"] = ["b", 0o660, 70000, 6, 1, 0, root_time]
    out["/dev/fifo"] = ["p", 0o600, 0, 0, 1, 0, root_time]
    out["/lost+found"] = ["d", 0o700, 0, 0, 2, None, EPOCH]
    return out


def debugfs(image, *commands):
    text = "".join(c + "\n" for c in commands)
    return subprocess.run(["debugfs", "-f", "-", image], input=text.encode(), stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, env=ENV).stdout


def debugfs_cat(image, path):
    return subprocess.run(["debugfs", "-R", f"cat {path}", image], stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, env=ENV).stdout


def dumpe2fs_view(image, opts, size):
    """What dumpe2fs reads in a zmkfs image against what was asked for."""
    text = run("dumpe2fs", image).stdout.decode(errors="replace")
    head = dict(re.findall(r"^([A-Z][^:\n]+):\s+(.*?)\s*$", text.split("\n\n\n")[0], re.M))
    kind = opts.split()[1] if opts.startswith("-t") else "ext4"
    h = bytearray(hashlib.sha256(b"anchor").digest())
    h[6], h[8] = h[6] & 0x0f | 0x40, h[8] & 0x3f | 0x80
    uuid = "-".join(h[a:b].hex() for a, b in ((0, 4), (4, 6), (6, 8), (8, 10), (10, 16)))
    seed = "-".join(h[16 + a:16 + b].hex() for a, b in ((0, 4), (4, 6), (6, 8), (8, 10), (10, 16)))
    features = {"ext_attr", "dir_index", "filetype", "sparse_super", "large_file", "resize_inode"}
    if kind != "ext2":
        features.add("has_journal")
    if kind == "ext4":
        features |= {"extent", "64bit", "flex_bg", "huge_file", "dir_nlink", "extra_isize", "metadata_csum"}
    if "-I 128" in opts:
        features.discard("extra_isize")
    features -= set(re.findall(r"\^(\w+)", opts))
    want = {"Filesystem volume name": "anchor", "Filesystem UUID": uuid, "Directory Hash Seed": seed, "Filesystem state": "clean",
            "Filesystem created": time.asctime(time.gmtime(EPOCH)), "Default directory hash": "half_md4"}
    problems = [f"dumpe2fs: {k} is {head.get(k)!r}, not {v!r}" for k, v in want.items() if head.get(k) != v]
    if set(head.get("Filesystem features", "").split()) != features:
        problems.append("dumpe2fs: features differ: " + " ".join(sorted(features ^ set(head.get("Filesystem features", "").split()))))
    groups = re.findall(r"^  (\d+) free blocks, (\d+) free inodes, (\d+) directories", text, re.M)
    if sum(int(g[0]) for g in groups) != int(head["Free blocks"]) or sum(int(g[1]) for g in groups) != int(head["Free inodes"]):
        problems.append("dumpe2fs: the groups' free counts do not add up to the superblock's")
    # The lists come from the bitmaps, the counts from the descriptors.
    for number, listed in zip(groups, re.findall(r"^  Free blocks: ?(.*)$", text, re.M)):
        n = 0
        for part in filter(None, listed.split(", ")):
            a, _, b = part.partition("-")
            n += int(b or a) - int(a) + 1
        if n != int(number[0]):
            problems.append(f"dumpe2fs: a group lists {n} free blocks and counts {number[0]}")
            break
    backup = re.search(r"Backup superblock at (\d+)", text)
    if backup:
        p = run("dumpe2fs", "-h", "-o", f"superblock={backup[1]}", "-o", f"blocksize={head['Block size']}", image)
        if p.returncode or uuid not in p.stdout.decode(errors="replace"):
            problems.append("dumpe2fs cannot use the backup superblock")
    return problems


def mkfs_one(work, src, spec, name, opts, size):
    slug = name.replace(" ", "-")
    image, again = os.path.join(work, slug + ".img"), os.path.join(work, slug + ".2.img")
    problems = []
    for path, tree in ((image, src), (again, src + "-copy")):
        p = run(os.path.join(BIN, "zmkfs"), "-q", "-F", *opts.split(), "-d", tree, "--spec", spec, "--owner", "0:0",
                "--seed", "anchor", "--time", str(EPOCH), "-L", "anchor", path, size)
        if p.returncode:
            return [p.stdout.decode().strip()]
    if run("cmp", image, again).returncode:
        problems.append("the same input gave two different images")
    e, text, _ = e2fsck_check(image)
    if e or "? no" in text:
        problems.append(f"e2fsck={e}: " + " | ".join(text.splitlines()[1:6]))
    problems += dumpe2fs_view(image, opts, size)
    want = mkfs_expected(src)
    got = {k: list(v[:7]) for k, v in debugfs_tree(image, src, ["/dev", "/dev/null", "/dev/wide", "/dev/fifo"]).items()}
    for v in got.values():
        if v[0] == "d":
            v[5] = None  # a directory's size is the formatter's business
    diff = [k for k in sorted(set(want) | set(got)) if want.get(k) != got.get(k)]
    if diff:
        problems.append(f"{len(diff)} entries differ, e.g. {diff[0]}: want {want.get(diff[0])}, debugfs says {got.get(diff[0])}")
    for path in ("/big", "/sparse", "/a/b/c/small", "/many/file-00007-xxxxxxx"):
        with open(src + path, "rb") as f:
            if debugfs_cat(image, path) != f.read():
                problems.append(f"contents of {path} differ")
    ea = debugfs(image, "ea_get /big user.note", "ea_get /a user.big", "stat /dev/wide").decode(errors="replace")
    ea += debugfs_cat(image, "/slow").decode(errors="replace")
    for piece in ("x" * 50, "z" * 900, "y" * 200, "300:70000"):
        if piece not in ea:
            problems.append(f"debugfs does not show {piece[:12]}")
    if "resize_inode" not in opts:
        # Growing uses the resize inode's reserved blocks, so a wrong one cannot survive this.
        grown = str(int(size[:-1]) * 2) + size[-1]
        r = run("resize2fs", image, grown)
        e, text, _ = e2fsck_check(image)
        if r.returncode or e:
            problems.append(f"after resize2fs to {grown} ({r.returncode}): e2fsck={e} " + " | ".join(text.splitlines()[1:4]))
    for path in (image, again):
        os.truncate(path, 0)
    return problems


def mkfs(work):
    src = os.path.join(work, "src")
    source_tree(src)
    if not os.path.exists(src + "-copy"):
        run("cp", "-a", src, src + "-copy")
    spec = os.path.join(work, "spec")
    with open(spec, "w") as f:
        f.write(SPEC)
    bad = 0
    with ThreadPoolExecutor(WORKERS) as pool:
        for (name, _, _), problems in zip(MKFS, pool.map(lambda m: mkfs_one(work, src, spec, *m), MKFS)):
            print(f"{'ok  ' if not problems else 'FAIL'} {name}" + "".join("\n     " + p[:400] for p in problems), flush=True)
            bad += bool(problems)
    print(f"mkfs: {len(MKFS) - bad}/{len(MKFS)} images are what was asked for, reproducible, and grow")
    return bad == 0


def sha(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while chunk := f.read(1 << 20):
            h.update(chunk)
    return h.hexdigest()


def survivors(image):
    """What a user would find: path to type, mode, owner, size and contents."""
    p = run(os.path.join(BIN, "zfsls"), "-c", image)
    if p.returncode:
        return None
    out = {}
    for line in p.stdout.decode().splitlines():
        t = line.split(" ", 7)
        size = t[4] if t[0][0] != "d" else "-"
        out[t[7].split(" sha256=")[0]] = (t[0], t[1], t[2], size, t[7].partition(" sha256=")[2])
    return out


def repair_one(work, undo_dir, tests, name):
    slot = threading.current_thread().name.rsplit("_")[-1]
    mine, theirs = os.path.join(work, f"mine-{slot}.img"), os.path.join(work, f"theirs-{slot}.img")
    for path in (mine, theirs):
        with gzip.open(os.path.join(tests, name, "image.gz")) as i, open(path, "wb") as o:
            copy_sparse(i, o)
    before = sha(mine)
    undo = os.path.join(undo_dir, name)
    z = run(os.path.join(BIN, "zfsck"), "-y", "-z", undo, mine)
    text = z.stdout.decode(errors="replace")
    if z.returncode not in (0, 1):
        same = sha(mine) == before
        if z.returncode == 8 and same and run("e2fsck", "-fy", theirs, timeout=20).returncode & 8:
            return "neither", "", None, z.returncode
        return "refused", f"exit {z.returncode}: {text.strip().splitlines()[-1][:200]}" + ("" if same else " AND THE IMAGE CHANGED"), None, z.returncode
    problems = []
    e, etext, _ = e2fsck_check(mine)
    # Suggestions to store an extent tree more compactly are not damage.
    if e or any("? no" in l and "Optimize?" not in l for l in etext.splitlines()):
        lines = [l for l in etext.splitlines()[1:] if l and not l.startswith("Pass")]
        problems.append(f"e2fsck={e} after the repair: " + " | ".join(lines)[:300])
    if run(os.path.join(BIN, "zfsck"), "-n", mine).returncode:
        problems.append("zfsck -n finds more")
    tree = survivors(mine)
    try:
        run("e2fsck", "-fy", theirs, timeout=20)
        other = survivors(theirs)
    except subprocess.TimeoutExpired:
        other = None
    trees = None
    if tree is None:
        problems.append("zfsls cannot read the result")
    elif other is not None:
        drop = {"/", "/lost+found"}
        trees = {k: v for k, v in tree.items() if k not in drop} == {k: v for k, v in other.items() if k not in drop}
    if os.path.exists(undo):
        run(os.path.join(BIN, "zfsck"), "--undo", undo, mine)
        os.truncate(undo, 0)
    if sha(mine) != before:
        problems.append("undo did not restore the image")
    return ("FAIL" if problems else "ok"), "; ".join(problems), trees, z.returncode


JOURNALS = [
    # name, mke2fs options, "jo" options
    ("plain", "-O ^metadata_csum,^64bit", ""), ("64bit", "-O ^metadata_csum,64bit", ""),
    ("csum v1", "-O ^metadata_csum,^64bit", "-c -v 1"),
    ("csum v2", "-O ^metadata_csum,^64bit", "-c -v 2"), ("csum v2 64bit", "-O ^metadata_csum,64bit", "-c -v 2"),
    ("csum v3", "-O ^metadata_csum,^64bit", "-c -v 3"), ("csum v3 64bit", "-O metadata_csum,64bit", "-c -v 3"),
]


def journal_script(work, slot, r, revokes):
    """Transactions for debugfs: writes, rewrites, revokes, data that looks like a journal
    block, and sometimes a last transaction without its commit."""
    lines = []
    free = r.sample(range(9000, 16000), 60)
    for t in range(r.randrange(1, 9)):
        blocks = sorted(r.sample(free, r.randrange(1, 40)))
        data = os.path.join(work, f"jdata-{slot}-{t}")
        with open(data, "wb") as f:
            for _ in blocks:
                f.write((b"\xc0\x3b\x39\x98" if r.random() < 0.3 else r.randbytes(4)) + r.randbytes(1020))
        lines.append(("-b " + ",".join(map(str, blocks)), data))
        # debugfs writes valid revokes only in transactions of their own, and not with
        # checksums v1 or v2 (e2fsck calls those corrupt).
        if revokes and r.random() < 0.6:
            lines.append(("-r " + ",".join(map(str, r.sample(free, 25))), ""))
    unfinished = r.random() < 0.3
    return "".join(f"jw {'-c ' if unfinished and i == len(lines) - 1 else ''}{o} {d}\n" for i, (o, d) in enumerate(lines)), free


def journal_one(work, name, opts, jopts, seed):
    slot = threading.current_thread().name.rsplit("_")[-1]
    r = random.Random(f"{name}{seed}")
    mine, theirs = os.path.join(work, f"j-mine-{slot}.img"), os.path.join(work, f"j-theirs-{slot}.img")
    open(mine, "wb").close()
    run("mke2fs", "-q", "-F", "-t", "ext4", "-b", "1024", "-J", "size=2", *opts.split(), mine, "16M")
    script, blocks = journal_script(work, slot, r, "-v 1" not in jopts and "-v 2" not in jopts)
    subprocess.run(["debugfs", "-w", "-f", "-", mine], input=f"jo {jopts}\n{script}jc\n".encode(),
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=ENV)
    damaged = r.random() < 0.3
    if damaged:
        # Flip a bit somewhere in the log proper.
        text = debugfs(mine, "blocks <8>").decode()
        log = [int(x) for x in re.findall(r"\b\d+\b", text)]
        with open(mine, "r+b") as f:
            at = r.choice(log[1:60]) * 1024 + r.randrange(1024)
            f.seek(at)
            b = f.read(1)
            f.seek(at)
            f.write(bytes([b[0] ^ 1 << r.randrange(8)]))
    shutil.copyfile(mine, theirs)
    text = debugfs(mine, "stats").decode()
    dirty = "needs_recovery" in text
    said = run("e2fsck", "-fy", theirs).stdout
    commits = len(re.findall(r"type 2 \(commit", debugfs(mine, "logdump -a").decode()))
    undo = os.path.join(work, f"undo-j-{int(time.time() * 1000)}-{slot}-{seed}")
    z = run(os.path.join(BIN, "zfsck"), "-y", "-z", undo, mine)
    if os.path.exists(undo):
        os.truncate(undo, 0)
    with open(mine, "rb") as a, open(theirs, "rb") as b:
        x, y = a.read(), b.read()
    wrong = [n for n in blocks if x[n * 1024:n * 1024 + 1024] != y[n * 1024:n * 1024 + 1024]]
    touched = sum(1 for n in blocks if any(y[n * 1024:n * 1024 + 1024]))
    e, _, _ = e2fsck_check(mine)
    problems = []
    # On some damage e2fsck throws the whole log away; zfsck replays what precedes the damage.
    given_up = damaged and touched == 0 and b"Journal checksum error" in said and b"replay stopped there" in z.stdout
    if wrong and not given_up:
        problems.append(f"{len(wrong)} of {len(blocks)} blocks differ from e2fsck's, e.g. {wrong[0]}")
    if e or z.returncode not in (0, 1):
        problems.append(f"zfsck={z.returncode} then e2fsck={e}: {z.stdout.decode(errors='replace')[-200:]}")
    return problems, dirty, damaged, touched, commits, given_up


def journal(work, count, first):
    jobs = [(j, s) for s in range(first, first + count) for j in JOURNALS]
    good = dirty = damaged = blocks = commits = kept = 0
    with ThreadPoolExecutor(WORKERS) as pool:
        for ((name, _, _), seed), (problems, d, x, t, k, g) in zip(jobs, pool.map(lambda a: journal_one(work, *a[0], a[1]), jobs)):
            good += not problems
            dirty += d
            damaged += x
            blocks += t
            commits += k
            kept += g
            if problems:
                print(f"FAIL {name} seed {seed}{' (damaged log)' if x else ''}: " + "; ".join(problems), flush=True)
    print(f"journal: {good - kept}/{len(jobs)} journals written by debugfs replay to the same blocks as with e2fsck, {len(jobs) - good} fail "
          f"({dirty} needed recovery, {damaged} with a damaged log, {commits} committed transactions, {blocks} blocks written by replay; "
          f"{kept} where e2fsck gives up a damaged log whole and zfsck replays the transactions before the damage)")
    return good == len(jobs)


def crash_one(work, undo_dir, tests, name, seed):
    """Repair, then fake a power cut: only some of the changed sectors reached the disk."""
    slot = threading.current_thread().name.rsplit("_")[-1]
    image = os.path.join(work, f"cut-{slot}.img")
    with gzip.open(os.path.join(tests, name, "image.gz")) as i:
        old = i.read()
    with open(image, "wb") as f:
        f.write(old)
    undo = os.path.join(undo_dir, f"{name}-{seed}")
    if run(os.path.join(BIN, "zfsck"), "-y", "-z", undo, image).returncode != 1:
        return None
    with open(image, "rb") as f:
        new = f.read()
    r = random.Random(f"{name}{seed}")
    cut = bytearray(old)
    share = r.random()
    kept = 0
    for at in range(0, len(old), 512):
        if old[at:at + 512] != new[at:at + 512] and r.random() < share:
            cut[at:at + 512] = new[at:at + 512]
            kept += 1
    with open(image, "wb") as f:
        f.write(cut)
    problems = []
    again = undo + "-again"
    z = run(os.path.join(BIN, "zfsck"), "-y", "-z", again, image)
    e, _, _ = e2fsck_check(image)
    if z.returncode not in (0, 1) or e:
        problems.append(f"second repair: zfsck={z.returncode} e2fsck={e}")
    with open(image, "wb") as f:
        f.write(cut)
    run(os.path.join(BIN, "zfsck"), "--undo", undo, image)
    with open(image, "rb") as f:
        if f.read() != old:
            problems.append("undo did not restore the original")
    for path in (undo, again):
        if os.path.exists(path):
            os.truncate(path, 0)
    return problems, kept


def crash(work, source, seed):
    """Every third image of the corpus that is small and repairable, one cut each."""
    tests = os.path.join(source, "tests")
    undo_dir = os.path.join(work, f"undo-{int(time.time())}-{os.getpid()}")
    os.makedirs(undo_dir)
    names = [n for n in sorted(os.listdir(tests)) if n[0] in "fj" and os.path.exists(os.path.join(tests, n, "image.gz"))]
    names = [n for n in names[seed % 3::3] if n not in REPAIR_KNOWN]
    cuts = bad = 0
    with ThreadPoolExecutor(WORKERS) as pool:
        for name, got in zip(names, pool.map(lambda n: crash_one(work, undo_dir, tests, n, seed), names)):
            if got is None:
                continue
            cuts += 1
            if got[0]:
                bad += 1
                print(f"FAIL {name} ({got[1]} sectors kept): " + "; ".join(got[0]), flush=True)
    print(f"crash: {cuts - bad}/{cuts} cut repairs end clean for e2fsck when repeated, and are restored by --undo (seed {seed})")
    return bad == 0


def crc32c(crc, data):
    for b in data:
        crc ^= b
        for _ in range(8):
            crc = crc >> 1 ^ (0x82F63B78 if crc & 1 else 0)
    return crc


# What debugfs sets, or the sequence number (debugfs itself sets that to "clean" when it
# closes), and whether a repair goes ahead.
MMP = [
    ("clean", [], True), ("mounted once", 0x1234, True),
    ("being checked", 0xe24d4d50, False), ("unknown", 0xe24d4d51, False),
    ("bad magic", ["set_mmp_value magic 0x12345678"], True), ("bad checksum", ["set_mmp_value checksum 0x1"], True),
]


def mmp_one(work, i, opts, name, cmds, goes):
    a, b = (os.path.join(work, f"mmp-{i}-{x}.img") for x in "ze")
    undo = a + ".undo"
    for p in (a, b, undo):
        if os.path.exists(p):
            os.replace(p, p + ".old")
    run("mke2fs", "-q", "-F", "-t", "ext4", "-O", "mmp" + opts, "-E", "mmp_update_interval=1", a, "8M")
    for c in ["set_super_value free_blocks_count 1"] + (cmds if isinstance(cmds, list) else []):
        run("debugfs", "-w", "-R", c, a)
    if isinstance(cmds, int):
        with open(a, "r+b") as f:
            sb = f.seek(1024) and f.read(1024)
            at = int.from_bytes(sb[0x168:0x170], "little") * 1024
            f.seek(at)
            block = bytearray(f.read(1024))
            block[4:8] = cmds.to_bytes(4, "little")
            if not opts:
                seed = crc32c(0xFFFFFFFF, sb[0x68:0x78])
                block[1020:] = crc32c(seed, block[:1020]).to_bytes(4, "little")
            f.seek(at)
            f.write(block)
    shutil.copyfile(a, b)
    z = run(os.path.join(BIN, "zfsck"), "-y", "-z", undo, a)
    e = run("e2fsck", "-fy", b)
    after, text, _ = e2fsck_check(a)
    problems = []
    if (z.returncode < 8) != goes or (e.returncode < 8) != goes:
        problems.append(f"zfsck={z.returncode} e2fsck={e.returncode}, expected {'a repair' if goes else 'a refusal'}")
    if goes and (after or "MMP" in text and "? no" in text):
        problems.append(f"e2fsck={after} after the repair: {text[-300:]}")
    return name + opts, problems


def mmp(work):
    todo = [(work, i, o, *m) for i, (o, m) in enumerate((o, m) for o in ("", ",^metadata_csum") for m in MMP)]
    bad = 0
    with ThreadPoolExecutor(12) as pool:  # they mostly wait
        for name, problems in pool.map(lambda t: mmp_one(*t), todo):
            for p in problems:
                print(f"{name}: {p}")
            bad += bool(problems)
    print(f"mmp: {len(todo) - bad}/{len(todo)} as with e2fsck")
    return not bad


def repair(work, source, only=()):
    tests = os.path.join(source, "tests")
    undo_dir = os.path.join(work, f"undo-{int(time.time())}-{os.getpid()}")
    os.makedirs(undo_dir)
    names = [n for n in sorted(os.listdir(tests)) if n[0] in "fj" and os.path.exists(os.path.join(tests, n, "image.gz"))]
    names = [n for n in names if not only or n in only]
    count = {"ok": 0, "FAIL": 0, "refused": 0, "neither": 0}
    unexpected = same = compared = 0
    differ, exits = [], {}
    with ThreadPoolExecutor(WORKERS) as pool:
        for name, (result, why, trees, status) in zip(names, pool.map(lambda n: repair_one(work, undo_dir, tests, n), names)):
            count[result] += 1
            exits[name] = status
            if trees is not None:
                compared += 1
                same += trees
                if not trees:
                    differ.append(name)
            if result not in ("ok", "neither"):
                known = REPAIR_KNOWN.get(name)
                unexpected += known is None
                print(f"{result} {name}: {why}" + (f" [known: {known}]" if known else ""), flush=True)
    print("same files as after e2fsck -fy: no for " + ", ".join(differ))
    print(f"repair: {count['ok']}/{len(names)} repaired, clean for e2fsck, and restored exactly by --undo; "
          f"{count['neither']} that e2fsck -fy cannot use either, {count['refused']} left alone, {count['FAIL']} failed")
    # The suite's own expectation, where a test is just "repair this image".
    plain = [n for n in names if not os.path.exists(os.path.join(tests, n, "script")) and os.path.exists(os.path.join(tests, n, "expect.1"))]
    met = 0
    for n in plain:
        with open(os.path.join(tests, n, "expect.1"), errors="replace") as f:
            expected = int(re.search(r"Exit status is (\d+)", f.read())[1])
        if exits[n] == expected:
            met += 1
        else:
            print(f"expect.1 of {n} says exit {expected}, zfsck -y {exits[n]}")
    print(f"        {met}/{len(plain)} exit with the status the test suite's expect.1 records")
    print(f"        {same}/{compared} leave the same names, modes, owners, sizes and contents as e2fsck -fy")
    return unexpected == 0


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
    up = work
    while up != "/":
        if os.path.exists(os.path.join(up, ".git")):
            sys.exit("WORKDIR must be outside any repository")
        up = os.path.dirname(up)
    os.makedirs(work, exist_ok=True)
    if what == "matrix":
        ok = matrix(work)
    elif what == "corpus":
        ok = corpus(work, sys.argv[3])
    elif what == "journal":
        ok = journal(work, int(sys.argv[3]) if len(sys.argv) > 3 else 12, int(sys.argv[4]) if len(sys.argv) > 4 else 0)
    elif what == "mend":
        ok = mend(work, int(sys.argv[3]) if len(sys.argv) > 3 else 400, int(sys.argv[4]) if len(sys.argv) > 4 else 1)
    elif what == "crash":
        ok = crash(work, sys.argv[3], int(sys.argv[4]) if len(sys.argv) > 4 else 0)
    elif what == "repair":
        ok = repair(work, sys.argv[3], sys.argv[4:])
    elif what == "mmp":
        ok = mmp(work)
    elif what == "mkfs":
        ok = mkfs(work)
    elif what == "corrupt":
        ok = corrupt(work, int(sys.argv[3]) if len(sys.argv) > 3 else 400, int(sys.argv[4]) if len(sys.argv) > 4 else 1)
    else:
        sys.exit(__doc__)
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
