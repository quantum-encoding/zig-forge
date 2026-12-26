"""Directories with files of every kind, and what Linux says about them, for the anchors."""

import errno
import hashlib
import os
import shutil
import socket
import stat
import subprocess


def run(*cmd, ok=(0,), **kw):
    p = subprocess.run(cmd, capture_output=True, **kw)
    if ok is not None and p.returncode not in ok:
        raise SystemExit(f"{' '.join(map(str, cmd))}: {p.returncode}\n{p.stdout[-1500:]!r}\n{p.stderr[-1500:]!r}")
    return p


def show(b):
    """As show.zig prints it."""
    out, i = "", 0
    while i < len(b):
        for n in (1, 2, 3, 4):
            try:
                c = b[i:i + n].decode("utf-8")
            except UnicodeDecodeError:
                continue
            if len(c) == 1:
                break
        else:
            out += f"\\x{b[i]:02x}"
            i += 1
            continue
        o = ord(c)
        out += "".join(f"\\x{x:02x}" for x in b[i:i + n]) if o < 0x20 or c == "\\" or 0x7f <= o < 0xa0 else c
        i += n
    return out


def contents(r, n):
    k = r.randrange(4)
    if k == 0:
        return r.randbytes(n)
    if k == 1:
        return (b"%d some text that repeats itself, " % r.randrange(100) * (n // 30 + 1))[:n]
    if k == 2:
        # x86 calls, for the filter of xz.
        return b"".join(b"\xe8" + r.randrange(1 << 20).to_bytes(4, "little") for _ in range(n // 5 + 1))[:n]
    out = bytearray(n)
    for _ in range(n // 100000 + 1):
        at = r.randrange(n + 1)
        out[at:at + 50] = r.randbytes(min(50, n - at))
    return bytes(out)


def tree(top, r, bs, big, iso=False, simple=False):
    """Every kind of node, names of every length, sizes around the block size. `iso`: no attributes, no times that
    Linux has wrong on ISO 9660, and no link as long as genisoimage has them wrong. `simple`: names,
    depths and device numbers that every program can have there."""
    names = [b"n%d", "ü%d €".encode(), b" sp ace%d\\"] + ([] if simple else [b"bad\xff\x1b[%d"])
    links = [b"/etc/passwd", b"../" * 7, b"a//b/./c", b"/"] + ([] if simple else [b"t\xfe/" * 50, b"s" * 200 + b"/t"] if iso else [b"t\xfe" * 700])
    os.makedirs(top)
    top = os.fsencode(top)
    dirs, files = [top], []
    latest = 1 << (31 if iso else 32)
    sizes = [0, 1, bs - 1, bs, bs + 1, 2 * bs, 3 * bs + 7]
    for i in range(big):
        d = r.choice(dirs)
        name = r.choice(names + [b"%d" + b"x" * r.randrange(1, 50 if simple else 200)]) % i
        p = os.path.join(d, name)
        k = r.randrange(20)
        if k < 4 and p.count(b"/") - top.count(b"/") < (5 if simple else 12):
            os.mkdir(p)
            dirs.append(p)
        elif k < 6:
            os.symlink(r.choice(links), p)
        elif k == 6:
            os.mkfifo(p)
        elif k == 7:
            os.mknod(p, stat.S_IFCHR, os.makedev(r.randrange(4096), r.randrange(256 if simple else 1 << 20)))
        elif k == 8:
            os.mknod(p, stat.S_IFBLK, os.makedev(r.randrange(256), r.randrange(256)))
        elif k == 9 and len(p) < 100:
            s = socket.socket(socket.AF_UNIX)
            s.bind(p)
            s.close()
        elif k == 10 and files:
            os.link(r.choice(files), p)
            continue
        elif k == 11 and files:
            shutil.copyfile(r.choice(files), p)
        else:
            with open(p, "wb") as f:
                f.write(contents(r, r.choice(sizes + [r.randrange(3000)] * 6)))
            files.append(p)
        if not os.path.islink(p):
            os.chmod(p, r.choice([0o644, 0o755, 0o600, 0o4755, 0o2711, 0o1777, 0]))
        os.chown(p, r.choice([0, 1000, 65534, 4000000000]), r.choice([0, 5, 100000]), follow_symlinks=False)
        for j in range(0 if iso else r.choice([0, 0, 0, 1, 3])):
            ns = r.choice(["trusted.", "security.", "user."] if os.path.isfile(p) and not os.path.islink(p) else ["trusted.", "security."])
            # The same long value in many places is stored once.
            value = r.choice([b"", b"value %d" % j, b"long" * 300, r.randbytes(40)])
            os.setxattr(p, (ns + "attr%d" % j).encode(), value, follow_symlinks=False)
        t = r.randrange(latest)
        os.utime(p, (t, t), follow_symlinks=False)
    # A listing of many blocks, which has an index.
    d = os.path.join(top, b"many")
    os.mkdir(d)
    for i in range(big * 4):
        open(os.path.join(d, b"file number %05d with some more" % i), "wb").close()
    # With holes.
    with open(os.path.join(top, b"sparse"), "wb") as f:
        f.seek(40 * bs + 3)
        f.write(b"end")
        f.truncate(60 * bs + 1)
    for d in dirs[1:]:
        os.utime(d, (1, r.randrange(latest)))


def linux(top, sums=True, devices=True):
    """What `zfsimg ls -l -c` should print."""
    out = []
    top = os.fsencode(top)
    todo = [top]
    while todo:
        d = todo.pop()
        for name in os.listdir(d):
            p = os.path.join(d, name)
            st = os.lstat(p)
            kind = {stat.S_IFREG: "-", stat.S_IFDIR: "d", stat.S_IFLNK: "l", stat.S_IFBLK: "b", stat.S_IFCHR: "c", stat.S_IFIFO: "p", stat.S_IFSOCK: "s"}[stat.S_IFMT(st.st_mode)]
            size = f"{os.major(st.st_rdev)},{os.minor(st.st_rdev)}" if kind in "bc" else str(0 if kind == "d" else st.st_size)
            total = "-"
            if kind == "-":
                h = hashlib.sha256()
                with open(p, "rb") as f:
                    while x := f.read(1 << 20):
                        h.update(x)
                total = h.hexdigest()
            line = f"{kind} {stat.S_IMODE(st.st_mode):04o} {st.st_uid} {st.st_gid} {1 if kind == 'd' else st.st_nlink} {size} {int(st.st_mtime)} {total} {show(p[len(top) + 1:])}"
            if kind == "l":
                line += " -> " + show(os.readlink(p))
            try:
                attrs = sorted(os.listxattr(p, follow_symlinks=False))
            except OSError as e:
                # An image without any.
                if e.errno != errno.EOPNOTSUPP:
                    raise
                attrs = []
            for x in attrs:
                line += f"\n  {show(x.encode())}={show(os.getxattr(p, x, follow_symlinks=False))}"
            out.append(line)
            if kind == "d":
                todo.append(p)
    return sorted(out)


def differ(a, b, what):
    if a == b:
        return []
    x, y = sorted(set(a) - set(b)), sorted(set(b) - set(a))
    return [f"{what}: {len(x)} lines only from Linux, {len(y)} only from zfsimg\n  {x[:2]}\n  {y[:2]}"]


class Mounted:
    def __init__(self, image, at, kind="squashfs", options=""):
        self.image, self.at, self.kind, self.options = image, at, kind, options

    def __enter__(self):
        os.makedirs(self.at)
        run("mount", "-t", self.kind, "-o", "loop,ro" + self.options, self.image, self.at)
        return self.at

    def __exit__(self, *_):
        run("umount", self.at)
