#!/usr/bin/env python3
"""Compare zfsimg with Linux, dosfstools and exfatprogs. Linux only, needs sudo for mount.

    python3 -I tools/anchors.py ZFSIMG WORKDIR fat|exfat read|write|limits|foreign [SEED]
    python3 -I tools/anchors.py ZFSIMG WORKDIR fat|exfat cuts DIR    # disks written by fs-cuts

read:    mkfs.fat or mkfs.exfat makes a volume, Linux fills it; zfsimg must list the same names,
         sizes, times and contents, and find nothing wrong.
write:   zfsimg makes and fills a volume and changes it at random; fsck must find nothing, and
         Linux must see the same tree.
foreign: the same changes to a volume that Linux filled.
limits:  sizes around those where the type or the cluster size changes.
cuts:    disks as a power cut leaves them. `fsck -a` must be able to put each in order, and
         every file that was not being changed must be whole.
"""
import hashlib
import json
import os
import random
import shutil
import subprocess
import sys
import zlib

BIN, WORK, FS, MODE = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2]), sys.argv[3], sys.argv[4]
EX = FS == "exfat"
ENV = dict(os.environ, PATH=os.environ["PATH"] + ":/usr/sbin:/sbin", TZ="UTC", LC_ALL="C.UTF-8")
failed = 0
# FAT counts in two seconds.
STEP = 1 if EX else 2


# exfatprogs 1.2.0 does not get to the end of some directories that later versions read.
FSCK = os.environ.get("FSCK_EXFAT", "fsck.exfat")


def sh(*args, ok=(0,)):
    p = subprocess.run([shutil.which(args[0], path=ENV["PATH"]) or args[0], *args[1:]], capture_output=True, env=ENV)
    if ok is not None and p.returncode not in ok:
        raise SystemExit(f"{args}: {p.returncode}\n{p.stdout.decode(errors='replace')}{p.stderr.decode(errors='replace')}")
    return p


def verdict(name, good, detail=""):
    global failed
    failed += not good
    print(("ok    " if good else "FAIL  ") + name + (": " + detail if detail and not good else ""), flush=True)


class Mount:
    """The kernel's view. tz=UTC because zfsimg takes the times on the disk for UTC."""

    def __init__(self, image, write=False):
        self.image, self.at = image, os.path.join(WORK, "mnt")
        self.opts = f"loop,{'rw' if write else 'ro'},uid={os.getuid()},iocharset=utf8" + ("" if EX else ",tz=UTC,shortname=mixed")

    def __enter__(self):
        os.makedirs(self.at, exist_ok=True)
        sh("sudo", "mount", "-t", "exfat" if EX else "vfat", "-o", self.opts, self.image, self.at)
        return self.at

    def __exit__(self, *_):
        sh("sudo", "umount", self.at)


def digest(path):
    with open(path, "rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def tree(top, times=True):
    out = {}
    for d, dirs, files in os.walk(top):
        for n in dirs + files:
            p = os.path.join(d, n)
            st = os.stat(p)
            rel = os.path.relpath(p, top)
            t = int(st.st_mtime) // STEP * STEP if times else 0
            out[rel] = ("d", 0, t, "-") if n in dirs else ("-", st.st_size, t, digest(p))
    return out


def listed(image, times=True):
    out = {}
    for line in sh(BIN, "ls", "-c", image).stdout.decode().splitlines():
        kind, size, t, sha, path = line.split(" ", 4)
        path = path.encode("latin-1", "backslashreplace").decode("unicode_escape").encode("latin-1", "ignore").decode() if "\\x" in path else path
        out[path] = (kind, int(size), int(t) if times else 0, sha)
    return out


def difference(a, b):
    lines = [f"{k!r}: {a.get(k)} / {b.get(k)}" for k in sorted(set(a) | set(b)) if a.get(k) != b.get(k)]
    return f"{len(lines)} differ: " + "; ".join(lines[:4])


NAMES = ["a", "README.TXT", "readme.md", "Mixed.Case", "lower.TXT", "UPPER.txt", ".hidden", "..dots", "a+b=c;d,e[f]", "Straße.txt",
         "日本語のファイル名.txt", "🙂 smile.png", "NOEXT", "many.dots.in.name", "x" * 255, "ü" * 100, "exactly13char", "exactly26charactersinname1",
         "with  two  spaces", "ends~1", "LONGFI~1.TXT", "Long file name.txt", "Long file name 2.txt", "Long file name 3.txt",
         "Long file name 4.txt", "Long file name 5.txt", "Long file name 6.txt", "Long file name 7.txt", "$%'-_@~`!(){}^#&", "ÀÉÎ.TXT"]


def fill(top, r, count, cluster, host=False):
    dirs = [top]
    for i in range(count):
        d = r.choice(dirs)
        # On the volume these mean files that are there under a long name already.
        n = r.choice([x for x in NAMES if not host or "~" not in x]) if r.random() < 0.6 else f"file {i} {r.randrange(10**6)}.bin"
        p = os.path.join(d, n)
        if os.path.lexists(p) or len(p) > 3000:
            continue
        if r.random() < 0.2:
            os.mkdir(p)
            dirs.append(p)
        else:
            with open(p, "wb") as f:
                f.write(r.randbytes(r.choice([0, 1, cluster - 1, cluster, cluster + 1, r.randrange(cluster * 9)])))
    # Enough entries for several clusters of directory.
    d = os.path.join(top, "many")
    os.mkdir(d)
    for i in range(300):
        with open(os.path.join(d, f"a file with a long enough name {i}"), "wb") as f:
            f.write(b"%d" % i)
    for d, ds, fs in os.walk(top, topdown=False):
        for n in ds + fs:
            t = r.randrange(320000000, 4300000000)
            os.utime(os.path.join(d, n), (t, t))


# size in KiB, arguments of mkfs.fat
KINDS = [
    (720, ["-F12"]), (1440, ["-F12", "-f1"]), (2880, ["-F12", "-s2", "-r224"]), (8000, ["-F12", "-s8"]),
    (8300, ["-F16", "-s1"]), (32000, ["-F16", "-s4"]), (64000, ["-F16", "-S1024"]), (128000, ["-F16", "-S4096"]),
    (34000, ["-F32", "-s1"]), (3000, ["-F32", "-s1"]), (70000, ["-F32", "-s2"]), (100000, ["-F32", "-S4096", "-s1"]), (300000, ["-F32", "-s8", "-f1"]),
]


# size in KiB, arguments of mkfs.exfat
EXKINDS = [(2048, ["-c512", "-b64K"]), (5000, []), (8000, ["-c1K", "-b256K"]), (40000, ["-c4K", "--pack-bitmap"]), (64000, ["-c32K"]), (300000, []), (900000, ["-c1M"]), (100000, ["-L", "Ein Name", "-b64K"])]


def make(image, kib, args):
    with open(image, "wb") as f:
        f.seek(kib * 1024 - 1)
        f.write(b"\0")
    sh("mkfs.exfat" if EX else "mkfs.fat", *args, image)


def cluster_of(args):
    if EX:
        size = next((a[2:] for a in args if a.startswith("-c")), "4K")
        return int(size.rstrip("KM")) * {"K": 1024, "M": 1 << 20}.get(size[-1], 1)
    get = lambda o, d: next((int(a[2:]) for a in args if a.startswith(o)), d)
    return get("-S", 512) * get("-s", 4)


def read(seed):
    for i, (kib, args) in enumerate(EXKINDS if EX else KINDS):
        r = random.Random(seed * 100 + i)
        image = os.path.join(WORK, "r.img")
        make(image, kib, args)
        with Mount(image, True) as m:
            fill(m, r, 40 if kib < 2000 else 100, min(cluster_of(args), 4096))
        with Mount(image) as m:
            want = tree(m)
        have = listed(image)
        verdict(f"read {' '.join(args)} {kib}K, {len(want)} entries", want == have, difference(want, have))
        p = sh(BIN, "check", image, ok=None)
        verdict("  check", p.returncode == 0, p.stdout.decode())


def fsck(image):
    p = sh(FSCK, "-n", image, ok=None) if EX else sh("fsck.fat", "-n", "-V", image, ok=None)
    return p.returncode == 0, p.stdout.decode(errors="replace")


def write(seed, foreign=False):
    makes = [(720, "fat12", []), (1440, "fat12", []), (8000, "fat12", []), (8300, "fat16", []), (64000, "fat16", ["--cluster", "4K"]), (128000, "fat16", ["--sector", "4096"]),
             (3000, "fat32", ["--cluster", "512"]), (34000, "fat32", []), (100000, "fat32", ["--sector", "4096"]), (300000, "fat", [])]
    if EX:
        makes = [(2048, "exfat", ["--cluster", "512"]), (8000, "exfat", []), (40000, "exfat", ["--cluster", "1K"]), (100000, "exfat", ["--cluster", "64K"]), (300000, "exfat", []),
                 (100000, "exfat", ["--sector", "4096"])]
    for i, (kib, kind, args) in enumerate(makes):
        r = random.Random(seed * 100 + i)
        image, host = os.path.join(WORK, "w.img"), os.path.join(WORK, "host")
        if os.path.exists(image):
            os.unlink(image)
        shutil.rmtree(host, ignore_errors=True)
        os.mkdir(host)
        fill(host, r, 40 if kib < 2000 else 100, 4096 if kib > 2000 else 512, True)
        if foreign:
            kib, args = (EXKINDS if EX else KINDS)[i]
            make(image, kib, args)
            with Mount(image, True) as m:
                sh("cp", "-r", "--preserve=timestamps", host + "/.", m)
        else:
            sh(BIN, "mkfs", kind, *args, "--label", "Test Label", "--size", f"{kib}K", image)
            sh(BIN, "put", image, host, "/")
        for step in range(40):
            model = tree(host)
            paths = sorted(model)
            files = [p for p in paths if model[p][0] == "-"]
            dirs = [p for p in paths if model[p][0] == "d"]
            what = r.randrange(5)
            if what == 0:
                p = r.choice(files)
                sh(BIN, "rm", image, p)
                os.unlink(os.path.join(host, p))
            elif what == 1 and r.random() < 0.3 and len(dirs) > 2:
                p = r.choice(dirs)
                sh(BIN, "rm", "-r", image, p)
                shutil.rmtree(os.path.join(host, p))
            elif what == 2:
                p, d = r.choice(paths), os.path.dirname(r.choice(paths))
                q = os.path.join(d, f"moved {step} " + r.choice(["x", "a longer name than before.text"]))
                if (q + "/").startswith(p + "/"):
                    continue
                if sh(BIN, "mv", *(["--unordered"] if r.random() < 0.5 else []), image, p, q, ok=None if model[p][0] == "d" else (0,)).returncode == 0:
                    os.rename(os.path.join(host, p), os.path.join(host, q))
            else:
                p = r.choice(files) if r.random() < 0.5 else f"new {step} " + r.choice(["a", "é", "B.C"])
                f = os.path.join(host, p)
                with open(f, "wb") as x:
                    x.write(r.randbytes(r.randrange(20000)))
                sh(BIN, "put", *(["--unordered"] if foreign else []), image, f, p)
        good, said = fsck(image)
        verdict(f"{MODE} {kind} {' '.join(args)} {kib}K: fsck -n", good, said)
        # Times are compared for files only: Linux changes a directory's when its contents do.
        want = {k: v if v[0] == "-" else ("d", 0, 0, "-") for k, v in tree(host).items()}
        with Mount(image) as m:
            seen = {k: v if v[0] == "-" else ("d", 0, 0, "-") for k, v in tree(m).items()}
        verdict(f"  Linux sees {len(want)} entries", want == seen, difference(want, seen))
        if not foreign:
            label = sh("exfatlabel" if EX else "fatlabel", image).stdout.decode().strip().split("label: ")[-1]
            verdict("  label", label == ("Test Label" if EX else "TEST LABEL"), label)
        p = sh(BIN, "check", image, ok=None)
        verdict("  check", p.returncode == 0, p.stdout.decode())
        got = os.path.join(WORK, "got")
        shutil.rmtree(got, ignore_errors=True)
        sh(BIN, "get", image, "/", got)
        a, b = tree(host, False), tree(got, False)
        verdict("  get", a == b, difference(a, b))


def limits(_):
    image = os.path.join(WORK, "l.img")
    sizes = {"fat": [64, 128, 360, 1440, 4099, 4100, 4101, 8191, 16383, 32768, 33000, 65535, 131072, 262143, 524287, 524288, 530000, 2 << 20, 9 << 20, 17 << 20, 33 << 20],
             "fat12": [20, 2047, 2048, 4096, 32768, 65536, 250000], "fat16": [2100, 2200, 32700, 32768, 32800, 65600, 1 << 20, 4000000], "fat32": [100, 33000, 266239, 266240, 266241, 8388607, 8388609, 100 << 20]}
    if EX:
        sizes = {"exfat": [1024, 1025, 2047, 4096, 32767, 65535, 65536, 65537, 262143, 262144, 262145, 524288, 4 << 20, 32 << 20, (32 << 20) + 1, 100 << 20]}
    for kind, all_sizes in sizes.items():
        for kib in all_sizes:
            if os.path.exists(image):
                os.unlink(image)
            p = sh(BIN, "mkfs", kind, "--size", f"{kib}K", image, ok=None)
            if p.returncode:
                verdict(f"limits {kind} {kib}K", False, p.stderr.decode())
                continue
            good, said = fsck(image)
            with Mount(image, True) as m:
                with open(os.path.join(m, "file"), "wb") as f:
                    f.write(b"x" * 3000 if kib > 20 else b"")
            again, said2 = fsck(image)
            verdict(f"limits {p.stdout.decode().strip().split(': ')[1]}", good and again, said + said2)


def cuts(where):
    bad = done = salvaged = 0
    for name in sorted(os.listdir(where)):
        if not name.endswith(".img"):
            continue
        image = os.path.join(WORK, "c.img")
        shutil.copyfile(os.path.join(where, name), image)
        with open(os.path.join(where, name[:-4] + ".json"), encoding="utf-8", errors="surrogatepass") as f:
            whole = json.load(f)
        p = sh(FSCK if EX else "fsck.fat", "-a", image, ok=(0, 1))
        good, said = fsck(image)
        with Mount(image) as m:
            for path, crc in whole.items():
                try:
                    with open(os.path.join(m, path), "rb") as f:
                        same = zlib.crc32(f.read()) == crc
                except OSError as e:
                    same = False
                    said += str(e)
                if not same:
                    good = False
                    said += f"\nlost or changed: {path}"
            salvaged += any(n.startswith("FSCK") or n.startswith("fsck") for n in os.listdir(m))
        done += 1
        if not good:
            bad += 1
            print(name, p.stdout.decode(errors="replace"), said, flush=True)
    verdict(f"cuts: {done} disks, {salvaged} of them with lost clusters", bad == 0 and done > 0, f"{bad} bad")


os.makedirs(WORK, exist_ok=True)
arg = sys.argv[5] if len(sys.argv) > 5 else "1"
{"read": lambda: read(int(arg)), "write": lambda: write(int(arg)), "foreign": lambda: write(int(arg), True), "limits": lambda: limits(arg), "cuts": lambda: cuts(arg)}[MODE]()
sys.exit(1 if failed else 0)
