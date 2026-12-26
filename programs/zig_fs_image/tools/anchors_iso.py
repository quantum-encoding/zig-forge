"""Compares zfsimg with genisoimage, xorriso, bsdtar and the Linux kernel on ISO 9660. As root:

    python3 -I tools/anchors_iso.py ZFSIMG WORKDIR read SEED

`read`: trees with files of every kind, in images made in many ways. For each kind of names that an
image has, `zfsimg ls -l -c` has to say what the mounted image says; `get` has to give it all back,
`check` must find nothing, and `info` must know what the machine starts from.

    python3 -I tools/anchors_iso.py ZFSIMG WORKDIR write SEED

`write`: such trees, packed by zfsimg. The mounted image, and what bsdtar and xorriso unpack, have to
be what the directory is; ISOLINUX and a boot sector have to start from it in QEMU.

    python3 -I tools/anchors_iso.py ZFSIMG WORKDIR large 0

A file of more than 4 GiB, which has several records; made by zfsimg if the last word is 1. Needs 5 GB.

    python3 -I tools/anchors_iso.py ZFSIMG WORKDIR vectors 0

makes the images in src/vectors, and the listings that Linux gives for them. Nothing of any of these
projects is in this repository.
"""

import concurrent.futures
import os
import random
import re
import shutil
import stat
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from trees import Mounted, contents, differ, linux, run, tree  # noqa: E402

ZFSIMG, WORK, WHAT, SEED = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2]), sys.argv[3], int(sys.argv[4])
os.umask(0)

# How Linux is told to use them.
NAMES = {"rock": "", "joliet": ",norock", "iso": ",norock,nojoliet"}


def ours(image, names):
    return sorted(run(ZFSIMG, "ls", "-l", "-c", *names, image).stdout.decode().split("\n")[:-1])


def verify(image, work, kinds, first):
    bad = []
    for kind in kinds:
        with Mounted(image, os.path.join(work, "mnt-" + kind), "iso9660", NAMES[kind]) as at:
            want = linux(at)
        # "A" and "A." are one name without Rock Ridge and Joliet, and Linux then has the first for both.
        path = lambda x: x.split(" ", 8)[8]
        all_paths = [path(x) for x in want]
        twice = {x for x in all_paths if all_paths.count(x) > 1} if kind == "iso" else set()
        only = lambda lines: [x for x in lines if not any(path(x) == t or path(x).startswith(t + "/") for t in twice)]
        bad += differ(only(want), only(ours(image, ["--names", kind])), kind)
        if kind == first:
            bad += differ(only(want), only(ours(image, [])), "by itself")
    p = run(ZFSIMG, "check", image, ok=(0, 1, 4))
    if p.returncode:
        bad.append(f"check: {p.stdout.decode()[:600]} {p.stderr.decode()[:300]}")
    if twice and first == "iso":
        return bad
    back = os.path.join(work, "back")
    run(ZFSIMG, "get", image, "/", back, ok=(0, 1))

    def plain(lines):
        # Owners, times, links and set-ID bits do not come along.
        out = []
        for x in lines:
            w = x.split(" ", 8)
            if w[0] in "-dl":
                out.append(" ".join([w[0], "0777" if w[0] == "l" else f"{int(w[1], 8) & 0o777:04o}", w[5], w[7], w[8]]))
        return sorted(out)
    with Mounted(image, os.path.join(work, "mnt"), "iso9660") as at:
        bad += differ(plain(linux(at)), plain(linux(back)), "get")
    return bad


def gen(*options):
    return lambda src, image: run("genisoimage", "-quiet", *options, "-o", image, src)


def xo(*options):
    return lambda src, image: run("xorriso", "-as", "mkisofs", "-quiet", *options, "-o", image, src)


def bsd(*options):
    return lambda src, image: run("bsdtar", "-c", "-f", image, "--format=iso9660", *options, "-C", src, ".")


ALL = ["rock", "joliet", "iso"]
# How to make it, the names it has, and whether it takes only simple trees.
READ = {
    "gen rock": (gen("-R", "-l"), ["rock", "iso"], False),
    "gen rational": (gen("-r"), ["rock", "iso"], False),
    "gen both": (gen("-R", "-J", "-joliet-long"), ALL, True),
    "gen joliet": (gen("-J", "-joliet-long"), ["joliet", "iso"], True),
    "gen plain": (gen(), ["iso"], True),
    "gen level 4": (gen("-iso-level", "4", "-R"), ["rock", "iso"], False),
    "gen deep": (gen("-R", "-D"), ["rock", "iso"], False),
    "gen untranslated": (gen("-U", "-R"), ["rock", "iso"], False),
    "gen no versions": (gen("-N", "-d", "-J", "-joliet-long"), ["joliet", "iso"], True),
    "xorriso rock": (xo("-R"), ["rock", "iso"], True),
    "xorriso both": (xo("-R", "-J", "-joliet-long"), ALL, True),
    "xorriso level 3": (xo("-iso-level", "3", "-J"), ALL, True),
    "xorriso relocated": (xo("-R", "-rr_reloc_dir", "/moved", "-disallow_dir_id_ext"), ["rock", "iso"], True),
    "xorriso links": (lambda src, image: run("xorriso", "-hardlinks", "on", "-outdev", image, "-map", src, "/", "-commit"), ["rock", "iso"], True),
    "bsdtar": (bsd("--options", "iso9660:joliet=long"), ALL, True),
    "bsdtar rock": (bsd("--options", "iso9660:!joliet,iso9660:rockridge=strict"), ["rock", "iso"], True),
}


def read_case(i, name, pack, kinds, simple):
    r = random.Random(SEED * 1000 + i)
    work = os.path.join(WORK, f"r{SEED}-{i}")
    os.makedirs(work)
    src, image = os.path.join(work, "src"), os.path.join(work, "i.iso")
    tree(src, r, 2048, r.choice([10, 60, 300]), iso=True, simple=simple)
    if not name.startswith("gen"):
        for n, to in enumerate(["t/" * 350 + "s" * 240 + "/.././u", "/" + "w" * 249 + "/" + "x" * 250, "é" * 125 + "/v"]):
            os.symlink(to, os.path.join(src, f"long link {n}"))
    pack(src, image)
    return name, verify(image, work, kinds, kinds[0])


def boot_case():
    """Three ways to start, one behind the other."""
    r = random.Random(SEED)
    work = os.path.join(WORK, f"b{SEED}")
    src, image = os.path.join(work, "src"), os.path.join(work, "i.iso")
    os.makedirs(src)
    for name, size in [("bios.img", 2048 * 3), ("floppy.img", 1474560), ("efi.img", 50000)]:
        with open(os.path.join(src, name), "wb") as f:
            f.write(contents(r, size))
    run("xorriso", "-as", "mkisofs", "-quiet", "-R", "-o", image, "-c", "boot.cat",
        "-b", "bios.img", "-no-emul-boot", "-boot-load-size", "4",
        "-eltorito-alt-boot", "-b", "floppy.img",
        "-eltorito-alt-boot", "-e", "efi.img", "-no-emul-boot", src)
    got = [x[6:] for x in run(ZFSIMG, "info", image).stdout.decode().split("\n") if x.startswith("boot: ")]
    said = run("xorriso", "-indev", image, "-report_el_torito", "plain").stdout.decode()
    want = []
    # El Torito boot img :   1  BIOS  y   none  0x0000  0x00      4          46
    for m in re.finditer(r"El Torito boot img :\s+\d+\s+(\S+)\s+(\S)\s+(\S+)\s+\S+\s+\S+\s+(\d+)\s+(\d+)", said):
        platform = {"BIOS": "x86", "UEFI": "efi"}[m[1]]
        media = {"none": "no emulation", "fd1.4": "1.44M floppy"}[m[3]]
        want.append(f"{platform}, {media}, {m[4]} sectors at {m[5]}" + ("" if m[2] == "y" else ", not bootable"))
    bad = [] if got == want and len(got) == 3 else [f"info: {got} is not {want}: {said[:900]}"]
    return "boot", bad + verify(image, work, ["rock", "iso"], "rock")


def write_case(i, name, options):
    r = random.Random(SEED * 1000 + i)
    work = os.path.join(WORK, f"w{SEED}-{i}")
    os.makedirs(work)
    src, image = os.path.join(work, "src"), os.path.join(work, "i.iso")
    if name.startswith("empty"):
        os.makedirs(src)
    else:
        tree(src, r, 2048, r.choice([10, 60, 300]), iso=True)
        for n, to in enumerate(["t/" * (700 if i == 0 else 350) + "s" * 255 + "/.././u", "/" + "w" * 249 + "/" + "x" * 250, "//a///b/", ".", "é" * 125 + "/v"]):
            os.symlink(to, os.path.join(src, f"long link {n}"))
    run(ZFSIMG, "pack", "--type", "iso", *options, src, image)
    want = linux(src)
    if name == "all root":
        rows = [x.split(" ", 7) for x in want]
        want = sorted(" ".join(w[:2] + ["0", "0"] + w[4:6] + ["77", w[7]]) for w in rows)
    bad = verify(image, work, ["rock", "iso"] if "--no-joliet" in options else ALL, "rock")
    with Mounted(image, os.path.join(work, "mnt-w"), "iso9660") as at:
        bad += differ(want, linux(at), "mounted")
    un = os.path.join(work, "bsdtar")
    os.makedirs(un)
    p = run("bsdtar", "-x", "-p", "--numeric-owner", "-f", image, "-C", un, ok=None)
    # Left out is what goes wrong with images made by xorriso too: libarchive makes files of sockets and
    # loses a "/" where a link has a second entry, both change links with "//" or a "/" at their end, and
    # xorriso unpacks no devices and sockets and does not set the owners and times of links.
    odd = {"bsdtar": set(), "xorriso": set()}
    for x in want:
        w = x.split(" ", 8)
        path, _, to = w[8].partition(" -> ")
        if w[0] == "s" or w[0] == "l" and ("//" in to or to.endswith("/")):
            odd["bsdtar"].add(path)
            odd["xorriso"].add(path)
        # And libarchive has 32 bits for device numbers.
        if w[0] == "l" and len(to) > 200 or w[0] in "bc" and int(w[5].split(",")[1]) > 255:
            odd["bsdtar"].add(path)
        if w[0] in "bc":
            odd["xorriso"].add(path)

    def some(lines, tool):
        rows = []
        for x in lines:
            w = x.split(" ", 8)
            if w[8].partition(" -> ")[0] in odd[tool]:
                continue
            if w[0] == "l" and tool == "xorriso":
                w[2] = w[3] = w[6] = ""
            # Both make files of their own of hard links to empty files, and xorriso of all.
            if tool == "xorriso" or w[5] == "0":
                w[4] = ""
            rows.append(" ".join(w))
        return sorted(rows)
    bad += differ(some(want, "bsdtar"), some(linux(un), "bsdtar"), "bsdtar " + p.stderr.decode(errors="replace")[:300])
    if i == 0:
        # xorriso reads no image with a link of more than 1024 bytes.
        return name, bad
    un = os.path.join(work, "xorriso")
    p = run("xorriso", "-osirrox", "on", "-indev", image, "-extract", "/", un, "-rollback_end", ok=None)
    if p.returncode or b"FAILURE" in p.stderr or b"SORRY" in p.stderr:
        bad.append("xorriso: " + p.stderr.decode(errors="replace")[-600:])
    bad += differ(some(want, "xorriso"), some(linux(un), "xorriso"), "xorriso")
    return name, bad


def start(image, what, *more):
    """What the machine says on its serial port."""
    try:
        p = subprocess.run(["qemu-system-x86_64", "-M", "pc,accel=tcg", "-m", "64", "-display", "none", "-monitor", "none", "-serial", "stdio", "-no-reboot", "-cdrom", image, *more], capture_output=True, timeout=40, stdin=subprocess.DEVNULL)
        said = p.stdout
    except subprocess.TimeoutExpired as e:
        said = e.stdout or b""
    return [] if what in said else [f"started, but said {said[-300:]!r}"]


def boot_write():
    r = random.Random(SEED)
    work = os.path.join(WORK, f"bw{SEED}")
    src, image = os.path.join(work, "src"), os.path.join(work, "i.iso")
    os.makedirs(os.path.join(src, "isolinux"))
    # Writes its text to the first serial port, and stops.
    text = b"started by itself"
    code = bytes.fromhex("31c0 8ed8 be1d7c b9") + len(text).to_bytes(2, "little") + bytes.fromhex("baf803 ac ee e2fc baf404 b031 ef f4 ebfd")
    code = code.ljust(0x1d, b"\x90") + text
    with open(os.path.join(src, "own.bin"), "wb") as f:
        f.write(code.ljust(2048, b"\0"))
    with open(os.path.join(src, "efi.img"), "wb") as f:
        f.write(contents(r, 50000))
    run(ZFSIMG, "pack", "--type", "iso", "--boot", "own.bin", "--efi", "efi.img", src, image)
    said = run("xorriso", "-indev", image, "-report_el_torito", "plain").stdout.decode()
    bad = []
    if not re.search(r"boot img :\s+1\s+BIOS\s+y\s+none.*\n.*boot img :\s+2\s+UEFI\s+y\s+none", said) or "/efi.img" not in said:
        bad.append("xorriso: " + said)
    bad += start(image, text)
    bad += verify(image, work, ALL, "rock")
    for name in ["isolinux.bin", "ldlinux.c32"]:
        path = next(p for p in ["/usr/lib/ISOLINUX/" + name, "/usr/lib/syslinux/modules/bios/" + name] if os.path.exists(p))
        shutil.copy(path, os.path.join(src, "isolinux", name))
    with open(os.path.join(src, "isolinux/isolinux.cfg"), "w") as f:
        f.write("SERIAL 0\nPROMPT 1\nTIMEOUT 0\n")
    second = os.path.join(work, "isolinux.iso")
    run(ZFSIMG, "pack", "--type", "iso", "--boot", "isolinux/isolinux.bin", "--boot-info", src, second)
    # It speaks on this port only once it has read that.
    bad += start(second, b"boot: ")
    return "boot", bad


WRITE = {
    "both": [],
    "no joliet": ["--no-joliet", "--label", "Some Label"],
    "all root": ["--all-root", "--time", "77"],
    "empty": [],
    "empty no joliet": ["--no-joliet"],
}


def large():
    src, image = os.path.join(WORK, "src"), os.path.join(WORK, "i.iso")
    os.makedirs(src)
    with open(os.path.join(src, "large"), "wb") as f:
        # With something in each piece that could be in the wrong place.
        for i in range(4200):
            f.seek(i << 20)
            f.write(b"%08d" % i)
        f.seek(4200 << 20)
        f.write(b"end")
    with open(os.path.join(src, "small"), "wb") as f:
        f.write(b"behind it")
    bad = []
    if SEED:
        run(ZFSIMG, "pack", "--type", "iso", src, image)
    else:
        xo("-iso-level", "3", "-R", "-J")(src, image)
    for kind in ALL:
        with Mounted(image, os.path.join(WORK, "mnt-" + kind), "iso9660", NAMES[kind]) as at:
            bad += differ(linux(at), ours(image, ["--names", kind]), kind)
    p = run(ZFSIMG, "check", image, ok=(0, 4))
    if p.returncode:
        bad.append(p.stdout.decode())
    print("FAILED" if bad else "ok", "large", *bad)
    sys.exit(bool(bad))


def small(top):
    """The tree of the vectors."""
    os.makedirs(top)
    put = lambda name, data: open(os.path.join(top, name), "wb").write(data)
    put("empty", b"")
    put("text", b"".join(b"line %d of a file with two blocks\n" % i for i in range(100)))
    put("exact.bin", bytes(range(256)) * 8)
    put("Ünicode € 😀", b"not ASCII")
    put("n" * 100 + " a long name", b"long")
    os.makedirs(os.path.join(top, "1/2/3/4/5/6/7/8/9"))
    put("1/2/3/4/5/6/7/8/9/deep", b"deep")
    os.mkdir(os.path.join(top, "nothing in it"))
    os.symlink("../../etc/passwd", os.path.join(top, "1/link"))
    os.symlink("/" + "s" * 150 + "/./" + "t" * 40 + "/", os.path.join(top, "long link"))
    os.link(os.path.join(top, "text"), os.path.join(top, "1/text again"))
    os.mkfifo(os.path.join(top, "1/fifo"))
    os.mknod(os.path.join(top, "1/char"), stat.S_IFCHR, os.makedev(5, 1))
    os.mknod(os.path.join(top, "1/block"), stat.S_IFBLK, os.makedev(8, 17))
    # A directory of several sectors.
    os.mkdir(os.path.join(top, "many"))
    for i in range(40):
        put("many/" + "x" * 60 + "%02d" % i, b"%d" % i)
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
    boot = ["-c", "boot.cat", "-b", "exact.bin", "-no-emul-boot", "-boot-load-size", "4"]
    for name, pack in {
        "gen": gen("-R", "-J", "-joliet-long", "-no-pad", *boot),
        "xorriso": xo("-R", "-J", "-joliet-long", "-no-pad", *boot, "-eltorito-alt-boot", "-e", "text", "-no-emul-boot"),
        "bsdtar": bsd("--options", "iso9660:joliet=long,iso9660:!pad,iso9660:boot=exact.bin,iso9660:boot-type=no-emulation"),
    }.items():
        image = os.path.join(WORK, name + ".iso")
        pack(src, image)
        assert not (bad := verify(image, os.path.join(WORK, name), ALL, "rock")), bad
        for kind in ALL:
            with Mounted(image, os.path.join(WORK, f"mnt-{name}-{kind}"), "iso9660", NAMES[kind]) as at:
                with open(os.path.join(WORK, f"{name}-{kind}.txt"), "w") as f:
                    f.write("\n".join(linux(at)) + "\n")


def main():
    if WHAT not in ("read", "write"):
        return {"large": large, "vectors": vectors}[WHAT]()
    os.makedirs(WORK, exist_ok=True)
    with concurrent.futures.ThreadPoolExecutor(4) as pool:
        if WHAT == "read":
            jobs = [pool.submit(read_case, i, n, *c) for i, (n, c) in enumerate(READ.items())]
            jobs.append(pool.submit(boot_case))
        else:
            jobs = [pool.submit(write_case, i, n, o) for i, (n, o) in enumerate(list(WRITE.items()) + [("both", [])] * 2)]
            jobs.append(pool.submit(boot_write))
        failed = 0
        for j in jobs:
            try:
                name, bad = j.result()
            except (Exception, SystemExit) as e:
                name, bad = "a case", [(str(e) or repr(e))[:1500]]
            print(f"{'FAILED' if bad else 'ok'} {name}", *bad, sep="\n  " if bad else " ", flush=True)
            failed += bool(bad)
    print(f"{WHAT} {SEED}: {len(jobs)} cases, {failed} failed")
    sys.exit(failed != 0)


main()
