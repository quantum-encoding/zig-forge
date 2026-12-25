#!/usr/bin/env python3
"""Quota files as Linux writes them. A random workload by many owners, with limits, runs on a
mounted ext4 with quotas. zfsck must find nothing wrong with the result. Then the quota files
are damaged; after `zfsck -y`, e2fsck must find nothing, the usage must be what debugfs reads
from the undamaged image. How many limits survive is counted, next to e2fsck -fy.

    sudo python3 -I tools/quota_kernel.py WORKDIR [COUNT] [SEED]

Mounts images on loop devices, so it belongs on a machine that can be spared. Needs e2fsprogs,
setquota (the quota package), setfattr and zig-out/bin/zfsck."""
import gzip, os, random, shutil, struct, subprocess, sys

BIN = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "zig-out", "bin", "zfsck")
KINDS = [["-O", "quota"], ["-O", "quota,project", "-I", "256", "-E", "quotatype=usrquota:grpquota:prjquota"],
         ["-O", "quota,^64bit,^extent"], ["-O", "quota,ea_inode"], ["-O", "quota,bigalloc", "-C", "16384", "-b", "4096"],
         ["-O", "quota,^metadata_csum", "-b", "4096"], ["-O", "quota,inline_data"], ["-O", "quota", "-E", "quotatype=grpquota"]]
MAGIC = {"user": 0xD9C01F11, "group": 0xD9C01927, "project": 0xD9C03F14}


def sh(*a, ok=(0,)):
    p = subprocess.run(a, capture_output=True, text=True, errors="replace")
    if p.returncode not in ok:
        sys.exit(f"{a}: {p.returncode}\n{p.stdout}{p.stderr}")
    return p.stdout


def someone(r):
    return r.choice([0, 1000, 65534, 0xFFFFFFFE, 256, r.randrange(1 << 31), r.randrange(1000, 1400), r.randrange(1000, 1400)])


def work(r, mnt, kinds):
    seen, files, dirs = set(), [], [mnt]
    for i in range(r.choice([5, 60, 300])):
        what = r.random()
        if what < 0.6 or not files:
            p = f"{r.choice(dirs)}/f{i}"
            with open(p, "wb") as f:
                if r.random() < 0.3:
                    f.seek(r.randrange(1 << 20))
                f.write(b"q" * r.choice([0, 1, 100, 3000, 40000]))
            u, g = someone(r), someone(r)
            os.chown(p, u, g)
            seen |= {("user", u), ("group", g)}
            files.append(p)
        elif what < 0.7:
            p = f"{r.choice(dirs)}/d{i}"
            os.mkdir(p)
            os.chown(p, someone(r), someone(r))
            dirs.append(p)
        elif what < 0.8:
            os.unlink(files.pop(r.randrange(len(files))))
        elif what < 0.9:
            os.truncate(r.choice(files), r.randrange(100000))
        else:
            try:
                os.setxattr(r.choice(files), f"user.x{i}", b"v" * r.choice([5, 300, 900, 9000]))
            except OSError:
                pass
        if what > 0.6 and seen and r.random() < 0.6:
            k, who = r.choice(sorted(seen)) if r.random() < 0.8 else (r.choice(["user", "group"]), r.randrange(1 << 31))
            if k in kinds and who < 1 << 31:
                sh("setquota", "-" + k[0], str(who), *(str(r.choice([0, 1, 50, 100000])) for _ in range(4)), mnt)


def quotas(img, kinds):
    out = {}
    for k in kinds:
        for l in sh("debugfs", "-R", f"list_quota {k}", img).splitlines():
            x = l.split()
            if len(x) == 7 and x[0].isdigit():
                out[k, int(x[0])] = tuple(map(int, x[1:]))
    return out


def damage(r, img, kinds):
    """Bytes of the quota files and nothing else."""
    bs = int([l for l in sh("dumpe2fs", "-h", img).splitlines() if l.startswith("Block size")][0].split()[-1])
    said = []
    for k in kinds:
        ino = [l for l in sh("dumpe2fs", "-h", img).splitlines() if l.startswith(f"{k.capitalize()} quota inode")][0].split()[-1]
        blocks = [int(x) for x in sh("debugfs", "-R", f"blocks <{ino}>", img).split()]  # its extent blocks too
        with open(img, "r+b") as f:
            blocks = [b for b in blocks if b]
            units = [(b * bs + i) for b in blocks for i in range(0, bs, 1024)]
            units = [u for u in units if not blank(f, u)]
            head = [u for u in units if at(f, u, 4) == struct.pack("<I", MAGIC[k])]
            for _ in range(r.randrange(1, 4)):
                u = r.choice(head + units)
                f.seek(u)
                used = [i for i, x in enumerate(f.read(1024)) if x]
                o = r.choice(used) if r.random() < 0.8 else r.randrange(1024)
                f.seek(u + o)
                f.write(bytes([r.randrange(256)]))
                said.append((k, u, o))
    return said


def at(f, u, n):
    f.seek(u)
    return f.read(n)


def blank(f, u):
    return not any(at(f, u, 1024))


def fixture(top):
    """One small image: enough owners for several leaves, some of them gone again, limits, and an
    attribute value in an inode of its own. Beside it, what debugfs reads from its quota files."""
    img, mnt = os.path.join(top, "q.img"), os.path.join(top, "mnt")
    os.makedirs(mnt, exist_ok=True)
    fixed = "7a666673-636b-4661-8371-756f74617321"
    sh("mke2fs", "-q", "-F", "-t", "ext4", "-b", "1024", "-I", "256", "-N", "256", "-O", "quota,project,ea_inode", "-J", "size=1",
       "-E", f"quotatype=usrquota:grpquota:prjquota,hash_seed={fixed}", "-U", fixed, img, "3M")
    sh("mount", "-o", "loop", img, mnt)
    try:
        for i in range(90):
            p = f"{mnt}/f{i}"
            with open(p, "wb") as f:
                f.write(b"q" * (i * 37 % 5 * 700))
            os.chown(p, 1000 + i, 70000 * (i // 9))
        os.setxattr(f"{mnt}/f2", "user.big", bytes(range(1, 251)) * 12)
        sh("setquota", "-u", "1002", "1", "100", "0", "5", mnt)  # over a soft limit: a grace period runs
        sh("setquota", "-u", "1003", "50", "60", "7", "8", mnt)
        sh("setquota", "-u", "77", "0", "9", "0", "0", mnt)  # limits, and nothing in use
        sh("setquota", "-g", "70000", "0", "0", "1", "100", mnt)
        os.sync()
        for i in range(20, 90, 1):
            if i % 5:
                os.unlink(f"{mnt}/f{i}")
    finally:
        sh("umount", mnt)
    data = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "src", "testdata")
    with open(img, "rb") as f, open(os.path.join(data, "quota.img.gz"), "wb") as g:
        g.write(gzip.compress(f.read(), 9, mtime=0))
    with open(os.path.join(data, "quota.list"), "w") as f:
        for (k, i), v in quotas(img, ["user", "group", "project"]).items():
            print(k, i, *v, file=f)
    # The same files as e2fsck writes them, once the usage of id 0 is wrong in each.
    with open(img, "r+b") as f:
        for ino in (3, 4, 12):
            f.seek(int(sh("debugfs", "-R", f"bmap <{ino}> 5", img)) * 1024 + 16 + 48)
            f.write(b"\x01")
    sh("e2fsck", "-fy", img, ok=(1,))
    made = b""
    for ino in (3, 4, 12):
        sh("debugfs", "-R", f"dump <{ino}> {top}/one", img)
        with open(os.path.join(top, "one"), "rb") as f:
            made += f.read()
    with open(os.path.join(data, "quota.made.gz"), "wb") as g:
        g.write(gzip.compress(made, 9, mtime=0))


def main():
    if sys.argv[2:] == ["fixture"]:
        return fixture(os.path.abspath(sys.argv[1]))
    top, count, seed = os.path.abspath(sys.argv[1]), int(sys.argv[2]) if len(sys.argv) > 2 else 40, int(sys.argv[3]) if len(sys.argv) > 3 else 0
    mnt = os.path.join(top, "mnt")
    os.makedirs(mnt, exist_ok=True)
    bad = left = entries = kept = had = theirs = 0
    for s in range(seed, seed + count):
        r = random.Random(s)
        img, z, e2 = (os.path.join(top, f"quota-{x}.img") for x in "aze")
        opts = KINDS[s % len(KINDS)]
        sh("mke2fs", "-q", "-F", "-t", "ext4", *([] if "-b" in opts else ["-b", "1024"]), *opts, img, "64M")
        kinds = ["group"] if "quotatype=grpquota" in opts else ["user", "group"] + (["project"] if "-I" in opts else [])
        sh("mount", "-o", "loop", img, mnt)
        try:
            work(r, mnt, kinds)
        finally:
            sh("umount", mnt)
        why = []
        p = subprocess.run([BIN, "-n", img], capture_output=True, text=True)
        if p.returncode:
            why.append("Linux's own: " + " | ".join(p.stdout.splitlines()[:6]))
        was = quotas(img, kinds)
        entries += len(was)
        shutil.copyfile(img, z)
        done = damage(r, z, kinds)
        shutil.copyfile(z, e2)
        undo = z + ".undo"
        if os.path.exists(undo):
            os.unlink(undo)
        p = subprocess.run([BIN, "-y", z], capture_output=True, text=True)
        if p.returncode not in (0, 1):
            why.append(f"zfsck exits {p.returncode}: " + " | ".join((p.stdout + p.stderr).splitlines()[:8]))
        e = subprocess.run(["e2fsck", "-fn", z], capture_output=True, text=True)
        if e.returncode or "QUOTA" in e.stderr:
            why.append("e2fsck after zfsck: " + " | ".join((e.stderr + e.stdout).splitlines()[1:7]))
        got = quotas(z, kinds)
        limits = lambda q: q[1:3] + q[4:6]
        blank_row = (0,) * 6
        for k in sorted(set(was) | set(got)):
            a, b = was.get(k, blank_row), got.get(k, blank_row)
            if (a[0], a[3]) != (b[0], b[3]):
                why.append(f"{k}: usage {a} is {b}")
            if any(limits(a)):
                had += 1
                kept += limits(a) == limits(b)
        subprocess.run(["e2fsck", "-fy", e2], capture_output=True)
        other = quotas(e2, kinds)
        theirs += sum(any(limits(a)) and limits(a) == limits(other.get(k, blank_row)) for k, a in was.items())
        p = subprocess.run([BIN, "-n", e2], capture_output=True, text=True)
        # A header it cannot read, or a list of free entries it does not look at. (Writing the
        # file anew may free a block, which zfsck then finds in the bitmap.)
        said = p.stdout.splitlines()[:-1]
        if p.returncode and any("quota file is damaged" in x for x in said) and all("quota" in x or "bitmap" in x or "free block count" in x for x in said):
            left += 1
        elif p.returncode:
            why.append("e2fsck's repair: " + " | ".join(p.stdout.splitlines()[:6]))
        sh("mount", "-o", "loop", z, mnt)
        sh("umount", mnt)
        if why:
            bad += 1
            print(f"seed {s} {' '.join(opts)}: damage {done}", *why[:8], sep="\n    ", flush=True)
            shutil.copyfile(img, os.path.join(top, f"bad-{s}.img"))
    print(f"quota_kernel: {count - bad}/{count}, {entries} entries; of {had} limits {kept} survived the damage, {theirs} with e2fsck, which left {left} images with a damaged quota file")
    sys.exit(bad != 0)


main()
