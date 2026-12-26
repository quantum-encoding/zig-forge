"""Compares zfsimg with squashfs-tools, squashfs-tools-ng and the Linux kernel. As root:

    python3 -I tools/anchors_squashfs.py ZFSIMG WORKDIR read SEED

`read`: trees with files of every kind, packed by mksquashfs, sqfstar and gensquashfs in many ways.
`zfsimg ls -l -c` has to say what the mounted image says, `get` has to give it all back, and
`check` must find nothing.

    python3 -I tools/anchors_squashfs.py ZFSIMG WORKDIR write SEED

`write`: such trees, packed by zfsimg. The mounted image, and what unsquashfs and rdsquashfs unpack,
have to be what the directory is.

    python3 -I tools/anchors_squashfs.py ZFSIMG WORKDIR vectors 0

makes the images in src/vectors, all with one tree, and the listing that Linux gives for them. Nothing of either project is in this repository.
"""

import concurrent.futures
import hashlib
import os
import random
import socket
import stat
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from trees import Mounted, differ, linux, run, tree  # noqa: E402

ZFSIMG, WORK, WHAT, SEED = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2]), sys.argv[3], int(sys.argv[4])
os.umask(0)


def ours(image):
    lines = run(ZFSIMG, "ls", "-l", "-c", image).stdout.decode().split("\n")[:-1]
    out = []
    for x in lines:
        if x.startswith("  "):
            out[-1].append(x)
        else:
            out.append([x])
    return sorted("\n".join([x[0]] + sorted(x[1:])) for x in out)


def verify(image, work):
    bad = []
    with Mounted(image, os.path.join(work, "mnt")) as at:
        bad += differ(linux(at), ours(image), "ls")
        p = run(ZFSIMG, "check", image, ok=(0, 1, 4))
        if p.returncode:
            bad.append(f"check: {p.stdout.decode()[:600]} {p.stderr.decode()[:300]}")
        back = os.path.join(work, "back")
        run(ZFSIMG, "get", image, "/", back, ok=(0, 1))
        left_out = {"b", "c", "p", "s"}

        def plain(lines):
            # Owners, times, attributes, links and set-ID bits do not come along.
            out = []
            for x in lines:
                w = x.split("\n")[0].split(" ", 8)
                if w[0] in left_out:
                    continue
                out.append(" ".join([w[0], "0777" if w[0] == "l" else f"{int(w[1], 8) & 0o777:04o}", w[5], w[7], w[8]]))
            return sorted(out)
        bad += differ(plain(linux(at)), plain(linux(back)), "get")
    return bad


def read_case(i, name, pack):
    r = random.Random(SEED * 1000 + i)
    work = os.path.join(WORK, f"r{SEED}-{i}")
    os.makedirs(work)
    # With options for xz, Linux mounts nothing whose dictionary has less than 8 KiB.
    bs = r.choice([4096, 16384, 131072, 1 << 20][name in ("mk xz x86", "mk xz dict"):])
    src, image = os.path.join(work, "src"), os.path.join(work, "i.sqfs")
    if name.startswith("empty"):
        os.makedirs(src)
    else:
        tree(src, r, bs, r.choice([10, 60, 300]))
    pack(src, image, str(bs))
    bad = verify(image, work)
    return f"{name} {bs}", bad


def mk(*options):
    return lambda src, image, bs: run("mksquashfs", src, image, "-b", bs, "-noappend", "-no-progress", "-processors", "2", *options)


def ng(*options):
    return lambda src, image, bs: run("gensquashfs", "-q", "-x", "-o", "-k", "--pack-dir", src, "-b", bs, "-j", "2", *options, image)


def tar(*options):
    def pack(src, image, bs):
        t = image + ".tar"
        names = b"".join(os.fsencode(x) + b"\0" for x in sorted(os.listdir(src)))
        run("tar", "--xattrs", "--xattrs-include=*", "-C", src, "-cf", t, "--null", "--verbatim-files-from", "-T", "-", input=names)
        with open(t, "rb") as f:
            run("sqfstar", "-b", bs, *options, image, stdin=f)
    return pack


READ = {
    "mk gzip": mk(),
    "mk gzip levels": mk("-Xcompression-level", "1", "-Xwindow-size", "8", "-Xstrategy", "filtered,huffman_only,fixed"),
    "mk xz": mk("-comp", "xz"),
    "mk xz x86": mk("-comp", "xz", "-Xbcj", "x86"),
    "mk xz dict": mk("-comp", "xz", "-Xdict-size", "50%"),
    "mk zstd": mk("-comp", "zstd"),
    "mk zstd 22": mk("-comp", "zstd", "-Xcompression-level", "22"),
    "mk plain": mk("-noI", "-noD", "-noF", "-noX", "-noId"),
    "mk plain data": mk("-noD", "-comp", "zstd"),
    "mk no fragments": mk("-no-fragments", "-comp", "zstd"),
    "mk all fragments": mk("-always-use-fragments"),
    "mk no exports": mk("-no-exports", "-no-duplicates", "-comp", "xz"),
    "mk no xattrs": mk("-no-xattrs", "-no-sparse"),
    "mk owners": mk("-all-root", "-all-time", "5"),
    "tar gzip": tar(),
    "tar zstd": tar("-comp", "zstd"),
    "empty mk": mk(),
    "empty mk plain": mk("-noI", "-no-exports"),
    "empty ng": ng("-c", "gzip"),
    "ng gzip": ng("-c", "gzip"),
    "ng xz": ng("-c", "xz"),
    "ng zstd": ng("-c", "zstd"),
    "ng exports": ng("-c", "zstd", "-e"),
}


WRITE = {
    "zstd": [],
    "zstd 1": ["--level", "1"],
    "zstd 22": ["--level", "22"],
    "gzip": ["--compress", "gzip"],
    "gzip 1": ["--compress", "gzip", "--level", "1"],
    "gzip 6": ["--compress", "gzip", "--level", "6"],
    "none": ["--compress", "none"],
    "empty": [],
    "empty none": ["--compress", "none"],
    "all root": ["--all-root", "--no-xattrs", "--time", "77"],
}


def write_case(i, name, bs, options):
    r = random.Random(SEED * 1000 + i)
    work = os.path.join(WORK, f"w{SEED}-{i}")
    os.makedirs(work)
    src, image = os.path.join(work, "src"), os.path.join(work, "i.sqfs")
    if name.startswith("empty"):
        os.makedirs(src)
    else:
        tree(src, r, bs, r.choice([10, 60, 300]))
    run(ZFSIMG, "pack", "--block", str(bs), *options, src, image)
    want = linux(src)
    if name == "all root":
        # Kind, mode, owner, group, links, size, time, ...
        rows = [x.split("\n")[0].split(" ", 7) for x in want]
        want = sorted(" ".join(w[:2] + ["0", "0"] + w[4:6] + ["77", w[7]]) for w in rows)
    bad = []
    with Mounted(image, os.path.join(work, "mnt")) as at:
        bad += differ(want, linux(at), "mounted")
    bad += differ(want, ours(image), "ls")
    p = run(ZFSIMG, "check", image, ok=(0, 1, 4))
    if p.returncode:
        bad.append(f"check: {p.stdout.decode()[:600]} {p.stderr.decode()[:300]}")
    un = os.path.join(work, "un")
    p = run("unsquashfs", "-no-progress", "-processors", "2", "-d", un, image, ok=(0, 1, 2))
    if p.returncode or b"rror" in p.stderr:
        bad.append(f"unsquashfs: {p.returncode} {p.stderr.decode(errors='replace')[:500]}")
    bad += differ(want, linux(un), "unsquashfs")
    # rdsquashfs checks every table on its way; its own idea of links differs.
    rd = os.path.join(work, "rd")
    os.makedirs(rd)
    p = run("rdsquashfs", "-q", "-p", rd, "-u", "/", image, ok=None)
    if p.returncode:
        bad.append(f"rdsquashfs: {p.returncode} {p.stderr.decode(errors='replace')[:500]}")
    return f"{name} {bs}", bad


def refused(i, comp):
    work = os.path.join(WORK, f"x{SEED}-{i}")
    os.makedirs(os.path.join(work, "src"))
    image = os.path.join(work, "i.sqfs")
    run("mksquashfs", os.path.join(work, "src"), image, "-comp", comp, "-noappend", "-no-progress")
    p = run(ZFSIMG, "ls", image, ok=(1,))
    return f"{comp} is refused", [] if b"does not unpack" in p.stderr else [p.stderr.decode()]


def small(top):
    """The tree of the vectors."""
    os.makedirs(top)
    put = lambda name, data: open(os.path.join(top, name), "wb").write(data)
    put("empty", b"")
    put("one", b"1")
    put("text", b"".join(b"line %d of a file with three blocks\n" % i for i in range(300)))
    put("exact", hashlib.shake_256(b"exact").digest(4096))
    put("tail", b"the tail of one file, " * 40)
    os.mkdir(os.path.join(top, "dir"))
    os.mkdir(os.path.join(top, "dir/nothing in it"))
    put("dir/sparse", b"start" + bytes(70000) + b"end")
    os.link(os.path.join(top, "text"), os.path.join(top, "dir/text again"))
    os.symlink("../../etc/passwd", os.path.join(top, "dir/link"))
    os.mkfifo(os.path.join(top, "dir/fifo"))
    os.mknod(os.path.join(top, "dir/char"), stat.S_IFCHR, os.makedev(259, 70000))
    os.mknod(os.path.join(top, "dir/block"), stat.S_IFBLK, os.makedev(8, 1))
    s = socket.socket(socket.AF_UNIX)
    s.bind(os.path.join(top, "dir/socket"))
    s.close()
    # More than 8 KiB of names give the directory an index.
    os.mkdir(os.path.join(top, "long"))
    for i in range(50):
        put("long/" + "x" * 190 + "%02d" % i, b"")
    for i, name in enumerate(["one", "tail", "dir"]):
        os.setxattr(os.path.join(top, name), "security.shared", b"in many places " * 20)
        os.setxattr(os.path.join(top, name), "trusted.own", b"\x00%d" % i)
    os.setxattr(os.path.join(top, "one"), "user.empty", b"")
    os.setxattr(os.path.join(top, "dir/link"), "trusted.link", b"on a link", follow_symlinks=False)
    n = 0
    for d, dirs, files in os.walk(top, topdown=False):
        for name in sorted(dirs + files):
            p = os.path.join(d, name)
            n += 1
            os.chown(p, [0, 1000, 4000000000][n % 3], [0, 100][n % 2], follow_symlinks=False)
            if not os.path.islink(p):
                os.chmod(p, [0o644, 0o755, 0o4711, 0o1777][n % 4])
            os.utime(p, (n, 1700000000 + n * 1000), follow_symlinks=False)


def vectors():
    src = os.path.join(WORK, "src")
    small(src)
    # gensquashfs makes two files of a hard link, and leaves out attributes without a value.
    want = {}
    for name, pack in {
        "mk-gzip": mk(),
        "mk-xz": mk("-comp", "xz"),
        "mk-zstd": mk("-comp", "zstd", "-no-exports"),
        "mk-plain": mk("-noI", "-noD", "-noF", "-noX", "-noId"),
        "ng-zstd": ng("-c", "zstd", "-e"),
    }.items():
        image = os.path.join(WORK, name + ".sqfs")
        pack(src, image, "4096")
        with Mounted(image, os.path.join(WORK, "mnt-" + name)) as at:
            got = linux(at)
        assert not (bad := differ(want.setdefault(name[:2], got), got, name)), bad
        assert not verify(image, os.path.join(WORK, name)), name
    for program, lines in want.items():
        with open(os.path.join(WORK, program + ".txt"), "w") as f:
            f.write("\n".join(lines) + "\n")


def main():
    if WHAT == "vectors":
        return vectors()
    os.makedirs(WORK, exist_ok=True)
    with concurrent.futures.ThreadPoolExecutor(4) as pool:
        jobs = []
        if WHAT == "read":
            jobs = [pool.submit(read_case, i, n, p) for i, (n, p) in enumerate(READ.items())]
            jobs += [pool.submit(refused, i, c) for i, c in enumerate(["lz4", "lzo"])]
        if WHAT == "write":
            sizes = [4096, 16384, 131072, 1 << 20]
            cases = [(n, sizes[(i + SEED + j) % 4], o) for i, (n, o) in enumerate(WRITE.items()) for j in (0, 1)]
            jobs = [pool.submit(write_case, i, *c) for i, c in enumerate(cases)]
        failed = 0
        for j in jobs:
            try:
                name, bad = j.result()
            except (Exception, SystemExit) as e:
                name, bad = "a case", [repr(e)[:1500]]
            print(f"{'FAILED' if bad else 'ok'} {name}", *bad, sep="\n  " if bad else " ", flush=True)
            failed += bool(bad)
    print(f"{WHAT} {SEED}: {len(jobs)} cases, {failed} failed")
    sys.exit(failed != 0)


main()
