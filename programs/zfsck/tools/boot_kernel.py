#!/usr/bin/env python3
"""Disks that Linux had mounted when it stopped, and zfsck-boot run on them. The backing file of
a mounted filesystem is copied in the middle of a workload, as a power cut would leave it. Then
zfsck-boot repairs it, killed at a random write up to three times. If it says that the filesystem
may be written to, e2fsck -fn has to find nothing and every file that was synced has to be whole;
if it says that it may not, the image has to be as it was.

    sudo python3 -I tools/boot_kernel.py WORKDIR [COUNT] [SEED]

Mounts images on loop devices, so it belongs on a machine that can be spared. Needs e2fsprogs,
strace and zig-out/bin/zfsck-boot-<this machine>."""
import collections, hashlib, os, platform, random, shutil, subprocess, sys

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BOOT = os.path.join(HERE, "zig-out", "bin", "zfsck-boot-" + platform.machine())
KINDS = [["-t", "ext2", "-b", "1024"], ["-t", "ext2", "-b", "4096"], ["-t", "ext3"], ["-t", "ext4"],
         ["-t", "ext4", "-O", "^has_journal"], ["-t", "ext4", "-b", "4096", "-O", "bigalloc"],
         ["-t", "ext4", "-O", "fast_commit"], ["-t", "ext4", "-O", "quota,^64bit", "-b", "2048"]]


def sh(*a, ok=(0,)):
    p = subprocess.run(a, capture_output=True, text=True, errors="replace")
    if p.returncode not in ok:
        sys.exit(f"{a}: {p.returncode}\n{p.stdout}{p.stderr}")
    return p.stdout


def digest(p):
    with open(p, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def work(r, mnt, tag, count, files):
    """Files made here are never touched again: once synced, they have to stay."""
    dirs = [mnt]
    for i in range(count):
        p = f"{r.choice(dirs)}/{tag}{i}"
        if r.random() < 0.15:
            os.mkdir(p)
            dirs.append(p)
            continue
        with open(p, "wb") as f:
            f.write(r.randbytes(r.choice([0, 10, 900, 5000, 70000])))
        if r.random() < 0.3:
            os.unlink(p)
        else:
            files[os.path.relpath(p, mnt)] = digest(p)


def case(r, d, kind):
    img, copy, mnt = f"{d}/img", f"{d}/copy", f"{d}/mnt"
    os.mkdir(mnt)
    sh("truncate", "-s", "40M", img)
    sh("mke2fs", "-q", "-F", *kind, "-N", "2048", img)
    sh("mount", "-o", "loop", img, mnt)
    try:
        files, later = {}, {}
        work(r, mnt, "a", r.choice([5, 60, 200]), files)
        os.sync()
        work(r, mnt, "b", r.choice([0, 20, 150]), later)
        if (later or files) and r.random() < 0.5:
            # Some of it reaches the disk.
            fd = os.open(f"{mnt}/{r.choice(sorted(later or files))}", os.O_RDONLY)
            os.fsync(fd)
            os.close(fd)
        shutil.copyfile(img, copy)
    finally:
        sh("umount", mnt)
    before, cuts = digest(copy), 0
    while cuts < 3:
        n = r.choice([r.randrange(1, 12), r.randrange(1, 400)])
        p = subprocess.run(["strace", "-qq", "-o", "/dev/null", "-e", "trace=pwrite64", "-e", f"inject=pwrite64:signal=KILL:when={n}", BOOT, copy],
                           capture_output=True, text=True, errors="replace")
        if p.returncode not in (-9, 137):
            break
        cuts += 1
    p = subprocess.run([BOOT, copy], capture_output=True, text=True, errors="replace")
    if p.returncode == 4:
        return cuts, "refused" if cuts or digest(copy) == before else "REFUSED AND CHANGED", p.stdout
    if p.returncode not in (0, 3):
        return cuts, f"EXIT {p.returncode}", p.stdout + p.stderr
    e = subprocess.run(["e2fsck", "-fn", copy], capture_output=True, text=True, errors="replace")
    if e.returncode:
        return cuts, "E2FSCK OBJECTS", p.stdout + e.stdout
    again = subprocess.run([BOOT, "-n", "-f", copy], capture_output=True, text=True, errors="replace")
    if again.returncode:
        return cuts, "NOT CLEAN AFTER", again.stdout
    sh("mount", "-o", "loop,ro,noload" if kind[1] != "ext2" else "loop,ro", copy, mnt)
    try:
        lost = [f for f, want in files.items() if not os.path.exists(f"{mnt}/{f}") or digest(f"{mnt}/{f}") != want]
    finally:
        sh("umount", mnt)
    return cuts, f"LOST {len(lost)} FILES" if lost else "sound", p.stdout


def main():
    root, count, seed = sys.argv[1], int(sys.argv[2]) if len(sys.argv) > 2 else 40, int(sys.argv[3]) if len(sys.argv) > 3 else 1
    tally, cuts, bad = collections.Counter(), 0, 0
    for i in range(seed, seed + count):
        r = random.Random(i)
        d = os.path.join(root, f"boot{i}")
        os.mkdir(d)
        kind = KINDS[i % len(KINDS)]
        n, verdict, out = case(r, d, kind)
        cuts += n
        tally[verdict, " ".join(kind)] += 1
        if verdict != "sound":
            print(f"case {i} {' '.join(kind)}, {n} cuts: {verdict}\n{out[:1500]}", flush=True)
        if verdict not in ("sound", "refused"):
            bad += 1
        else:
            shutil.rmtree(d)
    for (v, k), n in sorted(tally.items()):
        print(f"{n:5} {v:10} {k}")
    print(f"{count} disks, {cuts} kills, {bad} wrong")
    sys.exit(bad != 0)


main()
