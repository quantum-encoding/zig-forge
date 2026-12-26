#!/usr/bin/env python3
"""Fast commits written by the Linux kernel, replayed by the kernel and by zfsck.

    python3 -I tools/fast_kernel.py WORKDIR [COUNT] [SEED]     # needs root through sudo
    python3 -I tools/fast_kernel.py WORKDIR fixture            # writes src/testdata/journal_fast.*

Each case mounts a small ext4 with fast commits, does random things to files with fsyncs in
between, and copies the image while it is still mounted: what a power cut leaves. The kernel
then mounts one copy, which replays it, and zfsck -y repairs another. zfsck must find no damage
and leave every name, inode number, mode and link count the mounted filesystem had after its
last fsync; `e2fsck -fn` must call the outcome clean; and all must be as the kernel leaves it,
with owners, sizes, times and contents. Where the kernel's own replay loses names or fails, only
the first two count, and it is said. Exits 1 on any difference.

Run it alone: a sync by any other program makes the kernel commit in the ordinary way.
"""
import gzip
import os
import random
import shutil
import subprocess
import sys

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = os.path.join(HERE, "zig-out", "bin")
KINDS = [[], ["-b", "4096"], ["-O", "^metadata_csum"], ["-O", "^metadata_csum,uninit_bg"], ["-I", "128", "-O", "^metadata_csum"],
         ["-O", "^64bit"], ["-O", "^dir_index"], ["-O", "bigalloc", "-C", "8192"], ["-N", "8192"]]


def sh(*a, ok=(0,)):
    p = subprocess.run(a, capture_output=True, text=True, errors="replace")
    if p.returncode not in ok:
        sys.exit(f"{a}: {p.returncode}\n{p.stdout}{p.stderr}")
    return p.stdout


def sync(path):
    fd = os.open(path, os.O_RDONLY)
    os.fsync(fd)
    os.close(fd)


def work(r, top):
    files, dirs, n = [], [top], 0
    for i in range(40):  # some of it is there before the first fast commit
        p = f"{top}/old-{i}"
        with open(p, "wb") as f:
            f.write(r.randbytes(r.choice([0, 100, 5000, 70000])))
        files.append(p)
    os.sync()
    for _ in range(r.randrange(5, 120)):
        what = r.random()
        n += 1
        new = f"{r.choice(dirs)}/{n}" + "x" * r.choice([0, 0, 20, 200])
        if what < 0.3 or not files:
            with open(new, "wb") as f:
                f.write(r.randbytes(r.choice([0, 10, 3000, 40000])))
            files.append(new)
        elif what < 0.4:
            os.mkdir(new)
            dirs.append(new)
        elif what < 0.5:
            p = files.pop(r.randrange(len(files)))
            os.unlink(p)
        elif what < 0.6:
            i = r.randrange(len(files))
            os.rename(files[i], new)
            files[i] = new
        elif what < 0.65 and len(files) > 1:  # over another
            a, b = r.sample(files, 2)
            if os.stat(a).st_ino != os.stat(b).st_ino:
                os.rename(a, b)
                files.remove(a)
        elif what < 0.7:
            os.link(r.choice(files), new)
            files.append(new)
        elif what < 0.75:
            p = r.choice(files)
            os.truncate(p, r.choice([0, 1000, 20000, 1 << 20]))
        elif what < 0.78:
            os.chmod(r.choice(files), r.choice([0o600, 0o755, 0o640]))
        elif what < 0.8 and len(dirs) > 1:
            p = r.choice(dirs[1:])
            if not os.listdir(p):
                os.rmdir(p)
                dirs.remove(p)
        else:  # scattered writes make many extents
            p = r.choice(files)
            with open(p, "r+b") as f:
                for _ in range(r.randrange(1, 9)):
                    f.seek(r.randrange(200) * 4096)
                    f.write(r.randbytes(r.choice([10, 4096, 9000])))
        if files and r.random() < 0.6:
            p = r.choice(files)
            sync(p)
    sync(files[-1] if files else top)


def live(top):
    out = set()
    for d, ds, fs in os.walk(top):
        for x in ds + fs:
            p = os.path.join(d, x)
            s = os.lstat(p)
            links = "-" if x in ds else str(s.st_nlink)
            out.add(f"{s.st_mode & 0o7777:04o} {links} {s.st_ino} {p[len(top):]}")
    return out


def names(lines):
    out = set()
    for l in lines:
        mode, _, _, links, _, _, ino, path = l[1:].split(" ")[:8]
        if path not in ("/", "/lost+found"):
            out.add(f"{mode} {links} {ino} {path}")
    return out


def listing(img):
    # A directory's own link count, size and time are not compared: Linux 6.1 leaves the count
    # wrong after a replay, and stamps the time of the replay. e2fsck judges the count.
    out = []
    for l in sh(os.path.join(BIN, "zfsls"), "-c", img, ok=(0, 8)).splitlines():
        w = l.split(" ")
        if l.startswith("d"):
            w[3] = w[4] = w[5] = "-"
        out.append(" ".join(w))
    return out


def fixture(top):
    """One small image with every operation in its fast commits. (Links and pipes have none:
    they make the kernel commit the ordinary way.)"""
    img, k, mnt = os.path.join(top, "f.img"), os.path.join(top, "k.img"), os.path.join(top, "mnt")
    os.makedirs(mnt, exist_ok=True)
    sh("mke2fs", "-q", "-F", "-t", "ext4", "-b", "1024", "-N", "512", "-g", "2048", "-G", "1", "-O", "fast_commit", "-J", "size=2,fast_commit_size=128",
       "-U", "7a666673-636b-4661-8374-636f6d6d6974", "-E", "hash_seed=7a666673-636b-4661-8374-636f6d6d6974", img, "6M")
    sh("sudo", "mount", "-o", "loop,commit=300", img, mnt)

    def put(name, text, at=None):
        with open(f"{mnt}/{name}", "wb" if at is None else "r+b") as f:
            f.seek(at or 0)
            f.write(text)
        sync(f"{mnt}/{name}")
    try:
        sh("sudo", "chown", str(os.getuid()), mnt)
        os.mkdir(f"{mnt}/d")
        for n in ("keep", "gone", "moved", "over", "under", "d/linked", "short"):
            with open(f"{mnt}/{n}", "wb") as f:
                f.write(n.encode() * 900)
        os.sync()
        put("new", b"new\n")
        os.unlink(f"{mnt}/gone")
        os.rename(f"{mnt}/moved", f"{mnt}/d/moved")
        os.rename(f"{mnt}/over", f"{mnt}/under")
        os.link(f"{mnt}/d/linked", f"{mnt}/link")
        put("new", b"new again\n")
        os.mkdir(f"{mnt}/dir")
        os.mkdir(f"{mnt}/dir/sub")
        os.mkdir(f"{mnt}/was")
        put("dir/sub/deep", b"deep" * 700)
        os.rmdir(f"{mnt}/was")
        for i in range(9):  # more extents than an inode holds
            put("keep", b"hole" * 256, (20 + 3 * i) * 1024)
        os.truncate(f"{mnt}/short", 1500)
        for i in range(30):  # past the first block of the directory
            open(f"{mnt}/dir/{i:02}" + "n" * 60, "w").close()
            put("new", b"%d" % i)
        shutil.copyfile(img, k)
        dev = os.path.basename(sh("findmnt", "-n", "-o", "SOURCE", mnt).strip())
        info = sh("sudo", "cat", f"/proc/fs/ext4/{dev}/fc_info")
        if "\n0 ineligible" not in info:
            sys.exit("the kernel fell back to an ordinary commit:" + info)
    finally:
        sh("sudo", "umount", mnt)
    data = os.path.join(HERE, "src", "testdata")
    with open(k, "rb") as f, open(os.path.join(data, "journal_fast.img.gz"), "wb") as g:
        g.write(gzip.compress(f.read(), 9, mtime=0))
    sh("sudo", "mount", "-o", "loop", k, mnt)
    sh("sudo", "umount", mnt)
    with open(os.path.join(data, "journal_fast.tree"), "w") as f:
        f.write("\n".join(listing(k)) + "\n")


def main():
    if sys.argv[2:] == ["fixture"]:
        return fixture(os.path.abspath(sys.argv[1]))
    top, count, seed = os.path.abspath(sys.argv[1]), int(sys.argv[2]) if len(sys.argv) > 2 else 40, int(sys.argv[3]) if len(sys.argv) > 3 else 0
    mnt = os.path.join(top, "mnt")
    os.makedirs(mnt, exist_ok=True)
    bad = commits = used = worse = 0
    for s in range(seed, seed + count):
        r = random.Random(s)
        img, k, z = (os.path.join(top, f"fast-{x}.img") for x in "akz")
        kind = KINDS[s % len(KINDS)]
        opts = ["-b", "1024"] if "-b" not in kind and "bigalloc" not in kind else []
        base = kind[1] if kind[:1] == ["-O"] else kind[-1] if "-O" in kind else ""
        rest = [x for x in kind if x != "-O" and x != base]
        sh("mke2fs", "-q", "-F", "-t", "ext4", *opts, *rest, "-O", ",".join(x for x in (base, "fast_commit") if x), "-J", "size=8", img, "48M")
        sh("sudo", "mount", "-o", "loop,commit=300", img, mnt)
        try:
            sh("sudo", "chown", str(os.getuid()), mnt)
            work(r, mnt)
            was = {x for x in live(mnt) if not x.endswith("/lost+found")}
            shutil.copyfile(img, k)
        finally:
            sh("sudo", "umount", mnt)
        shutil.copyfile(k, z)
        undo = z + ".undo"
        if os.path.exists(undo):
            os.unlink(undo)
        p = subprocess.run([os.path.join(BIN, "zfsck"), "-y", z], capture_output=True, text=True)
        n = int(p.stdout.split(" fast commits")[0].split()[-1]) if " fast commits" in p.stdout else 0
        commits += n
        used += n != 0
        why = []
        mounted = subprocess.run(["sudo", "mount", "-o", "loop", k, mnt], capture_output=True).returncode == 0
        if mounted:
            sh("sudo", "umount", mnt)
        if p.returncode != 0:
            why.append(f"zfsck exits {p.returncode}: " + " | ".join((p.stdout + p.stderr).splitlines()[:8]))
        e = subprocess.run(["e2fsck", "-fn", z], capture_output=True, text=True)
        if e.returncode:
            why.append("e2fsck after zfsck: " + " | ".join(e.stdout.splitlines()[1:7]))
        b = listing(z)
        got = names(b)
        why += ["missing " + x[:150] for x in was - got][:4] + ["extra   " + x[:150] for x in got - was][:4]
        a = listing(k) if mounted else []
        if names(a) != was:
            worse += 1
        else:
            why += ["kernel " + x[:150] for x in a if x not in b][:4] + ["zfsck  " + x[:150] for x in b if x not in a][:4]
        if why:
            bad += 1
            print(f"seed {s} {' '.join(kind)}: {n} fast commits", *why, sep="\n    ", flush=True)
            for x in (k, z, undo):
                if os.path.exists(x):
                    os.replace(x, x.replace("fast-", f"bad-{s}-"))
    print(f"fast_kernel: {count - bad}/{count} hold what was there, {commits} fast commits in {used} images; {worse} that the kernel's own replay does not get back whole")
    sys.exit(bad != 0)


main()
