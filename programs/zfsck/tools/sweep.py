#!/usr/bin/env python3
"""Every field that debugfs can set, given odd values one at a time: superblock, group descriptors
and inodes of each type, on several kinds of filesystem. debugfs makes the checksums right again,
so it is the value that has to be judged. Compared with e2fsck: the verdict of -n; and after
`zfsck -y`, e2fsck -fn must find nothing.

    python3 -I tools/sweep.py WORKDIR [PART OF]      # one of OF equal parts, to run side by side
    python3 -I tools/sweep.py record WORKDIR         # writes src/testdata/sweep.gz

Prints one line for each difference. `record` does the same to the images in src/testdata and
keeps, of the changes that both programs judge alike, one for each field and complaint: the bytes
that changed and e2fsck's verdict. Needs mke2fs, debugfs, e2fsck and zig-out/bin/zfsck."""
import gzip, multiprocessing, os, re, resource, shutil, subprocess, sys

ZFSCK = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "zig-out", "bin", "zfsck")
KINDS = {
    "ext2": ["-t", "ext2", "-b", "1024", "-N", "128"],
    "rev0": ["-t", "ext2", "-b", "1024", "-N", "128", "-E", "revision=0"],
    "ext3": ["-t", "ext3", "-b", "1024", "-N", "128"],
    "ext4": ["-t", "ext4", "-b", "1024", "-N", "128", "-O", "orphan_file,quota,project,ea_inode"],
    "uninit": ["-t", "ext4", "-b", "1024", "-N", "128", "-O", "^metadata_csum,uninit_bg,^64bit"],
    "meta_bg": ["-t", "ext4", "-b", "1024", "-N", "128", "-O", "meta_bg,^resize_inode"],
    "bigalloc": ["-t", "ext4", "-b", "1024", "-N", "128", "-O", "bigalloc"],
    "inline": ["-t", "ext4", "-b", "1024", "-N", "128", "-O", "inline_data"],
}
VALUES = ["0", "1", "2", "3", "7", "129", "4000", "0xffff", "0x80000000", "0xffffffff"]
# Sizes that need the upper half.
LONG = ["154618822656", "160528697655306", "9367487224930631680"]
FEATURES = ["dir_prealloc", "has_journal", "ext_attr", "resize_inode", "dir_index", "orphan_file", "sparse_super", "large_file",
            "huge_file", "uninit_bg", "dir_nlink", "extra_isize", "quota", "bigalloc", "metadata_csum", "project", "orphan_present",
            "filetype", "extent", "64bit", "flex_bg", "mmp", "ea_inode", "metadata_csum_seed", "large_dir", "inline_data",
            "needs_recovery", "meta_bg", "sparse_super2", "stable_inodes", "verity", "casefold", "encrypt", "read-only"]
FILES = ["<2>", "/lost+found", "/dir", "/file", "/holes", "/fast", "/slow", "/dev", "/pipe", "/empty"]


def run(*a):
    """e2fsck -fn deadlocks when it wants to write; -9 then."""
    try:
        return subprocess.run(a, stdin=subprocess.DEVNULL, capture_output=True, text=True, errors="replace", timeout=20)
    except subprocess.TimeoutExpired:
        return subprocess.CompletedProcess(a, -9, "", "timeout\n")


def fields(cmd, img):
    out = []
    for l in run("debugfs", "-R", cmd + " -l", img).stdout.splitlines():
        m = re.match(r"\s*(\S+?)\s+\w", l)
        if m and "Fields" not in l and "supported" not in l:
            out.append(m[1])
    return out


def make(work, kind):
    root, img = f"{work}/root", f"{work}/{kind}"
    if not os.path.isdir(root):
        os.makedirs(root + "/dir/sub")
        open(root + "/file", "wb").write(bytes(range(256)) * 200)
        with open(root + "/holes", "wb") as f:
            for at in (0, 30000, 400000):
                f.seek(at)
                f.write(b"part" * 300)
        os.symlink("dir/sub", root + "/fast")
        os.symlink("x" * 90, root + "/slow")
        os.mkfifo(root + "/pipe")
        open(root + "/empty", "wb")
        for i in range(40):
            open(f"{root}/dir/name-{i:03}-{'n' * 30}", "wb").write(b"i" * i)
    p = run("mke2fs", "-q", "-F", *KINDS[kind], "-d", root, img, "20M")
    if p.returncode:
        sys.exit(p.stderr)
    run("debugfs", "-w", "-R", "mknod dev c 4 5", img)
    run("e2fsck", "-fy", img)  # debugfs leaves the quota files as they were
    if run("e2fsck", "-fn", img).returncode or run(ZFSCK, "-n", img).returncode:
        sys.exit(f"{kind}: not clean to start with\n" + run(ZFSCK, "-n", img).stdout)
    return img


def cases(img, files=FILES):
    for x in fields("ssv", img):
        name = x.split("[")[0]
        for v in ["11111111-2222-3333-4444-555555555555", "clear"] if "uuid" in name else VALUES:
            yield f"ssv {name}{'[1]' if '[' in x else ''} {v}"
    for x in FEATURES:
        yield f"feature {x}"
        yield f"feature ^{x}"
    for x in fields("set_bg", img):
        for g in ("0", "1", "2"):
            for v in VALUES[:9]:
                yield f"set_bg {g} {x} {v}"
    for x in fields("sif", img):
        name = re.sub(r"\[.*", "", x)
        for idx in (["[0]", "[1]", "[12]", "[IND]", "[DIND]"] if name in ("block", "bmap") else [""]):
            for file in files:
                for v in VALUES[:3] + VALUES[6:] + (LONG if name == "size" else []):
                    yield f"sif {file} {name}{idx} {v}"


def record_one(job):
    work, name = job
    work += "/" + name
    os.makedirs(work)
    data = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "src", "testdata")
    t, u, seen, out = f"{work}/t", f"{work}/u", set(), []
    clean = gzip.open(f"{data}/{name}.img.gz").read()
    img = f"{work}/{name}"
    open(img, "wb").write(clean)
    for cmd in cases(img, ["<2>", "<5>", "<7>", "<8>", "<11>", "<12>", "<13>", "<14>", "<15>", "<16>", "<17>", "<18>"]):
        if cmd.split()[-1] in ("2", "3", "0x80000000"):
            continue
        shutil.copyfile(img, t)
        run("debugfs", "-w", "-R", cmd, t)
        if os.path.getsize(t) != len(clean):
            os.truncate(t, len(clean))
        now = open(t, "rb").read()
        if now == clean:
            continue
        z = run(ZFSCK, "-n", t)
        what = " ".join(cmd.split()[:-1]) if cmd.startswith("ssv") else " ".join(cmd.split()[2:-1]) or cmd
        key = (name, what, re.sub(r"[0-9]+", "", (z.stdout.splitlines() or [z.stderr])[0]).replace(name, ""))
        if key in seen:
            continue
        e = run("e2fsck", "-fn", t)
        if e.returncode < 0 or (e.returncode == 0) != (z.returncode == 0):
            continue
        if os.path.exists(u):
            os.unlink(u)
        y = run(ZFSCK, "-y", "-z", u, t).returncode
        if y in (0, 1) and run("e2fsck", "-fn", t).returncode:
            continue
        seen.add(key)
        patch, at = [], 0
        while at < len(clean):
            if now[at:at + 4096] != clean[at:at + 4096]:
                for i in range(at, min(at + 4096, len(clean)), 4):
                    if now[i:i + 4] != clean[i:i + 4]:
                        patch.append(f"{i:x}:{now[i:i + 4].hex()}")
            at += 4096
        if len(patch) > 200:
            continue
        verdict = "clean" if e.returncode == 0 else "damaged" if y in (0, 1) else "refused"
        out.append(f"{name}\t{cmd}\t{verdict}\t{' '.join(patch)}\n")
    print(name, len(out), flush=True)
    return "".join(out)


def record(work):
    data = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "src", "testdata")
    with multiprocessing.Pool(5) as p:
        parts = p.map(record_one, [(work, n) for n in ("ext2", "ext3", "ext4", "ext4_plain", "quota")], 1)
    with open(f"{data}/sweep.gz", "wb") as f:
        f.write(gzip.compress("".join(parts).encode(), 9, mtime=0))


def main():
    if sys.argv[1] == "record":
        return record(sys.argv[2])
    work = sys.argv[1]
    part, of = (int(sys.argv[2]), int(sys.argv[3])) if len(sys.argv) > 3 else (0, 1)
    keep = sys.argv[4] if len(sys.argv) > 4 else None
    work = f"{work}/sweep{part}"
    os.makedirs(work)
    # A filesystem that claims to be huge makes e2fsck ask for as much memory.
    resource.setrlimit(resource.RLIMIT_AS, (3 << 30, 3 << 30))
    n = done = bad = 0
    t, u = f"{work}/t", f"{work}/u"
    for kind in os.environ.get("KINDS", " ".join(KINDS)).split():
        img = make(work, kind)
        clean = open(img, "rb").read()
        for cmd in cases(img):
            n += 1
            if n % of != part:
                continue
            shutil.copyfile(img, t)
            run("debugfs", "-w", "-R", cmd, t)
            # debugfs may make the file as long as the filesystem claims to be.
            if os.path.getsize(t) != len(clean):
                os.truncate(t, len(clean))
            if open(t, "rb").read() == clean:
                continue
            done += 1
            if keep:
                shutil.copyfile(t, os.path.join(keep, f"{kind} {cmd}".replace("/", "_")))
            e, z = run("e2fsck", "-fn", t), run(ZFSCK, "-n", t)
            if e.returncode < 0:
                print(f"{kind}: {cmd}: e2fsck hangs, zfsck {z.returncode}", flush=True)
            elif (e.returncode == 0) != (z.returncode == 0):
                line = [l for l in e.stdout.splitlines() if l and not l.startswith(("Pass", t))][:1] if e.returncode else z.stdout.splitlines()[:1]
                print(f"{kind}: {cmd}: e2fsck {e.returncode}, zfsck {z.returncode}: {line}", flush=True)
                bad += 1
            if os.path.exists(u):
                os.unlink(u)
            y = run(ZFSCK, "-y", "-z", u, t)
            if y.returncode in (0, 1):
                e = run("e2fsck", "-fn", t)
                if e.returncode:
                    line = [l for l in e.stdout.splitlines() if l and not l.startswith(("Pass", t))][:1]
                    print(f"{kind}: {cmd}: AFTER REPAIR e2fsck {e.returncode}: {line}", flush=True)
                    bad += 1
            else:
                print(f"{kind}: {cmd}: NOT REPAIRED {y.returncode}: {(y.stdout + y.stderr).splitlines()[-1:]}; e2fsck -fy {run('e2fsck', '-fy', t).returncode}", flush=True)
                bad += 1
    print(f"{done} changes, {bad} differences")


main()
