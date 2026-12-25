#!/usr/bin/env python3
"""What a repair saves, against what e2fsck saves.

    python3 -I tools/survive.py WORKDIR [COUNT] [SEED]

Run from programs/zfsck after `zig build`. Unlike `anchors.py mend`, which damages random words
and asks only whether the result is clean, this knows the format: it picks a field of the
superblock, a group descriptor, an inode, an extent node, a directory record, an index or the
journal's superblock, gives it a wrong value, and half of the time makes the checksums around
it right again, so that the damage has to be found by its meaning. The parser and the CRC are
its own. Then `zfsck -y` and `e2fsck -fy` each repair a copy. Reported:

  dirty   e2fsck -fn finds something after zfsck -y
  lost    a file's contents that e2fsck saved, at any name, and zfsck did not
  name    a file e2fsck left at its own path and zfsck did not

and in the totals, the same the other way round. Exits 1 if anything is dirty; `lost` and `name`
are for a person to judge, since the two programs may choose differently.
"""
import os
import random
import struct
import subprocess
import sys
import threading
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BIN = os.path.join(HERE, "zig-out", "bin")
ENV = dict(os.environ, LC_ALL="C", TZ="UTC", E2FSCK_CONFIG="/dev/null", MKE2FS_SKIP_PROGRESS="1")
WORKERS = 4

TABLE = []
for i in range(256):
    c = i
    for _ in range(8):
        c = c >> 1 ^ (0x82F63B78 if c & 1 else 0)
    TABLE.append(c)


def crc32c(c, data):
    for b in data:
        c = c >> 8 ^ TABLE[(c ^ b) & 255]
    return c


def run(*args, timeout=60):
    return subprocess.run(args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=ENV, timeout=timeout)


def u16(d, o):
    return struct.unpack_from("<H", d, o)[0]


def u32(d, o):
    return struct.unpack_from("<I", d, o)[0]


class Image:
    """Where the metadata of a sound image is."""

    def __init__(self, d):
        self.d = d
        s = 1024
        self.bs = 1024 << u32(d, s + 0x18)
        self.csum = bool(u32(d, s + 0x64) & 0x400)
        self.gdt = bool(u32(d, s + 0x64) & 0x410)
        self.wide = bool(u32(d, s + 0x60) & 0x80)
        self.dsize = u16(d, s + 0xFE) if self.wide else 32
        self.isize, self.ipg, self.bpg = u16(d, s + 0x58), u32(d, s + 0x28), u32(d, s + 0x20)
        self.first = u32(d, s + 0x14)
        self.groups = (u32(d, s + 4) - self.first + self.bpg - 1) // self.bpg
        self.gd = (self.first + 1) * self.bs
        self.seed = crc32c(0xffffffff, d[s + 0x68:s + 0x78])
        self.inodes, self.dirs, self.nodes, self.maps = [], [], [], []
        for g in range(self.groups):
            table = u32(d, self.gd + g * self.dsize + 8) * self.bs
            for i in range(self.ipg):
                at = table + i * self.isize
                ino = g * self.ipg + i + 1
                if u16(d, at + 0x1A) and (ino >= 11 or ino in (2, 7, 8)):
                    self.inodes.append((ino, at))
                    self.walk(ino, at)
        inode = dict(self.inodes)
        self.journal = None
        if 8 in inode:
            blocks = self.blocks(inode[8])
            self.journal = blocks[0] * self.bs if blocks else None

    def blocks(self, at):
        d, bs, out = self.d, self.bs, []
        flags, mode = u32(d, at + 0x20), u16(d, at) >> 12
        size = u32(d, at + 4)
        if flags & 0x10000000 or mode not in (4, 8, 10) or mode == 10 and size < 60:
            return out
        if flags & 0x80000:
            def node(o, own):
                n, depth = u16(d, o + 2), u16(d, o + 6)
                if own:
                    self.nodes.append((at, o))
                for k in range(n):
                    e = o + 12 + 12 * k
                    if depth:
                        node(u32(d, e + 4) * bs, True)
                    else:
                        out.extend(range(u32(d, e + 8), u32(d, e + 8) + (u16(d, e + 4) & 0x7fff or 0x8000)))
            node(at + 0x28, False)
        else:
            def pointer(b, level):
                if not b:
                    return
                if level == 0:
                    out.append(b)
                    return
                self.maps.append(b * bs)
                for k in range(bs // 4):
                    pointer(u32(d, b * bs + 4 * k), level - 1)
            for k in range(15):
                pointer(u32(d, at + 0x28 + 4 * k), max(0, k - 11))
        return out

    def walk(self, ino, at):
        blocks = self.blocks(at)
        if u16(self.d, at) >> 12 == 4:
            indexed = u32(self.d, at + 0x20) & 0x1000
            for k, b in enumerate(blocks):
                self.dirs.append((ino, at, b * self.bs, bool(indexed and k == 0)))

    # ---- checksums ----

    def inode_seed(self, at):
        ino = next(i for i, a in self.inodes if a == at)
        return crc32c(crc32c(self.seed, struct.pack("<I", ino)), self.d[at + 0x64:at + 0x68])

    def seal_super(self):
        if self.csum:
            struct.pack_into("<I", self.d, 1024 + 0x3FC, crc32c(0xffffffff, self.d[1024:1024 + 0x3FC]))

    def seal_desc(self, g):
        if self.csum:
            o = self.gd + g * self.dsize
            r = self.d[o:o + self.dsize]
            c = crc32c(crc32c(crc32c(crc32c(self.seed, struct.pack("<I", g)), r[:0x1E]), b"\0\0"), r[0x20:])
            struct.pack_into("<H", self.d, o + 0x1E, c & 0xffff)

    def seal_inode(self, at):
        if self.csum:
            r = bytearray(self.d[at:at + self.isize])
            r[0x7C:0x7E] = b"\0\0"
            high = self.isize > 128 and u16(r, 0x80) >= 4
            if high:
                r[0x82:0x84] = b"\0\0"
            c = crc32c(self.inode_seed(at), r)
            struct.pack_into("<H", self.d, at + 0x7C, c & 0xffff)
            if high:
                struct.pack_into("<H", self.d, at + 0x82, c >> 16)

    def seal_node(self, at, o):
        if self.csum:
            tail = min(12 + 12 * u16(self.d, o + 4), self.bs - 4)
            struct.pack_into("<I", self.d, o + tail, crc32c(self.inode_seed(at), self.d[o:o + tail]))

    def seal_dir(self, at, o, index):
        if self.csum and not index:
            struct.pack_into("<I", self.d, o + self.bs - 4, crc32c(self.inode_seed(at), self.d[o:o + self.bs - 12]))

    def seal_journal(self):
        o = self.journal
        if struct.unpack_from(">I", self.d, o + 0x28)[0] & 0x18:
            r = bytearray(self.d[o:o + 1024])
            r[0xFC:0x100] = bytes(4)
            struct.pack_into(">I", self.d, o + 0xFC, crc32c(0xffffffff, r))


SUPER = [(0, 4), (4, 4), (0x0C, 4), (0x10, 4), (0x14, 4), (0x18, 4), (0x1C, 4), (0x20, 4), (0x28, 4), (0x38, 2), (0x3A, 2), (0x4C, 4), (0x54, 4),
         (0x58, 2), (0x5C, 4), (0x60, 4), (0x64, 4), (0x68, 4), (0xCE, 2), (0xE0, 4), (0xE4, 4), (0xE8, 4), (0xFC, 1), (0xFE, 2), (0x10C, 4),
         (0x150, 4), (0x15C, 2), (0x160, 4), (0x175, 1), (0x3FC, 4)]
DESC = [(0, 4), (4, 4), (8, 4), (0x0C, 2), (0x0E, 2), (0x10, 2), (0x12, 2), (0x18, 2), (0x1A, 2), (0x1C, 2), (0x1E, 2)]
INODE = [(0, 2), (2, 2), (4, 4), (0x14, 4), (0x1A, 2), (0x1C, 4), (0x20, 4), (0x28, 2), (0x2A, 2), (0x2C, 2), (0x2E, 2), (0x34, 4), (0x38, 2),
         (0x3A, 2), (0x3C, 4), (0x40, 4), (0x44, 2), (0x48, 4), (0x54, 4), (0x58, 4), (0x5C, 4), (0x60, 4), (0x64, 4), (0x68, 4), (0x6C, 4), (0x74, 2),
         (0x7C, 2), (0x80, 2), (0x82, 2), (0xA0, 4)]
JOURNAL = [(0, 4), (4, 4), (0x0C, 4), (0x10, 4), (0x14, 4), (0x18, 4), (0x1C, 4), (0x24, 4), (0x28, 4), (0x2C, 4), (0x40, 4), (0x50, 1), (0x54, 4), (0xFC, 4)]


def poke(r, d, o, n, big=False):
    order = "big" if big else "little"
    v, top = int.from_bytes(d[o:o + n], order), (1 << 8 * n) - 1
    new = r.choice((v ^ 1 << r.randrange(8 * n), 0, top, r.randrange(top + 1), min(top, r.randrange(4096)), v + 1 & top, v - 1 & top, v * 2 & top))
    d[o:o + n] = new.to_bytes(n, order)
    return f"{o:#x}+{n}: {v:#x} -> {new:#x}"


def injure(m, r):
    d = m.d
    kinds = ["super", "desc", "desc", "inode", "inode", "inode", "dir", "dir", "copy"]
    kinds += ["node"] * bool(m.nodes) + ["map"] * bool(m.maps) + ["journal"] * bool(m.journal)
    kind, seal = r.choice(kinds), r.random() < 0.5
    if kind == "super":
        o, n = r.choice(SUPER)
        note = poke(r, d, 1024 + o, n)
        if seal:
            m.seal_super()
    elif kind == "desc":
        g = r.randrange(m.groups)
        o, n = r.choice(DESC)
        base = m.gd + g * m.dsize
        if r.random() < 0.3 and o < 12:  # another table's address
            v = u32(d, m.gd + r.randrange(m.groups) * m.dsize + r.choice((0, 4, 8)))
            struct.pack_into("<I", d, base + o, v)
            note = f"group {g} {o:#x} -> {v}"
        else:
            note = f"group {g} " + poke(r, d, base + o, n)
        if seal:
            m.seal_desc(g)
    elif kind == "inode":
        ino, at = r.choice(m.inodes)
        o, n = r.choice([x for x in INODE if x[0] + x[1] <= m.isize])
        note = f"inode {ino} field {o:#x} " + poke(r, d, at + o, n)
        if seal:
            m.seal_inode(at)
    elif kind == "copy":  # an inode's map, or all of it, from another
        (i, a), (j, b) = r.choice(m.inodes), r.choice(m.inodes)
        whole = r.random() < 0.5
        lo, hi = (0, m.isize) if whole else (0x28, 0x64)
        d[a + lo:a + hi] = d[b + lo:b + hi]
        note = f"inode {j} {'' if whole else 'map '}over inode {i}"
        if seal:
            m.seal_inode(a)
    elif kind == "dir":
        ino, at, o, index = r.choice(m.dirs)
        end = o + m.bs - (12 if m.csum else 0)
        recs, p = [], o
        while p < end and u16(d, p + 4) >= 12:
            recs.append(p)
            p += u16(d, p + 4)
        p = r.choice(recs)
        f, n = (r.randrange(0x18, 0x60, 4), 4) if index and r.random() < 0.5 else (p - o + r.choice((0, 4, 6, 7, 8)), 1)
        n = {0: 4, 4: 2}.get(o + f - p, n)
        note = f"directory {ino} record {p - o} " + poke(r, d, o + f, n)
        if seal:
            m.seal_dir(at, o, index)
    elif kind == "node":
        at, o = r.choice(m.nodes)
        f, n = r.choice(((0, 2), (2, 2), (4, 2), (6, 2), (12, 4), (16, 2), (18, 2), (20, 4), (24, 4), (28, 2), (32, 4)))
        note = "extent node " + poke(r, d, o + f, n)
        if seal:
            m.seal_node(at, o)
    elif kind == "map":
        note = "indirect block " + poke(r, d, r.choice(m.maps) + 4 * r.randrange(m.bs // 4), 4)
    else:
        o, n = r.choice(JOURNAL)
        note = "journal " + poke(r, d, m.journal + o, n, True)
        if seal:
            m.seal_journal()
    return f"{kind}{' (sealed)' if seal else ''} {note}"


BASES = [("s-ext2", "-t ext2 -b 1024 -N 768 -g 2048", "6M"), ("s-ext3", "-t ext3 -b 1024 -N 768 -g 2048 -J size=1", "6M"),
         ("s-ext4", "-t ext4 -b 1024 -N 768 -g 2048 -J size=1", "6M"), ("s-ext4-noflex", "-t ext4 -b 1024 -N 768 -O ^flex_bg,^64bit,^has_journal -g 2048", "6M"),
         ("s-ext4-4k", "-t ext4 -b 4096 -N 512 -O ^has_journal", "4M"),
         ("s-quota", "-t ext4 -b 1024 -N 768 -O quota,^has_journal -g 2048", "6M")]


def tree(path):
    if os.path.exists(path):
        return
    r = random.Random(3)
    for d in ("a/b/c/d/e", "names", "x/y"):
        os.makedirs(os.path.join(path, d))
    dirs = ["", "a", "a/b", "a/b/c", "a/b/c/d/e", "x", "x/y", "names"]
    for i in range(90):
        with open(os.path.join(path, r.choice(dirs), f"file-{i:03d}-{'n' * r.randrange(60)}"), "wb") as f:
            f.write(b"%d:" % i + r.randbytes(r.choice((20, 900, 5000, 30000))))
    for i in range(3):  # in pieces, so that the map needs a block of its own
        with open(f"{path}/x/frag-{i}", "wb") as f:
            for k in range(30):
                f.seek(k * 9000)
                f.write(b"%d.%d" % (i, k))
    os.symlink("z" * 90, path + "/a/slow")
    os.setxattr(path + "/x/frag-0", "user.a", b"v" * 300)


def listing(image):
    p = run(os.path.join(BIN, "zfsls"), "-c", image)
    out = {}
    for line in p.stdout.decode(errors="replace").splitlines():
        t = line.split(" ", 7)
        if len(t) == 8 and t[0][0] == "-" and " sha256=" in t[7]:
            name, _, s = t[7].partition(" sha256=")
            out[name] = s
    return out


def one(work, bases, undo, seed):
    slot = threading.current_thread().name.rsplit("_")[-1]
    r = random.Random(seed)
    name = r.choice(sorted(bases))
    raw, before = bases[name]
    m = Image(bytearray(raw))
    notes = [injure(m, r) for _ in range(r.choice((1, 1, 1, 2, 3)))]
    paths = [os.path.join(work, f"sv-{x}-{slot}.img") for x in "ze"]
    # "sv-d" stays damaged, for a look afterwards.
    for p in paths + [os.path.join(work, f"sv-d-{slot}.img")]:
        with open(p, "wb") as f:
            f.write(m.d)
    u = os.path.join(undo, str(seed))
    try:
        z = run(os.path.join(BIN, "zfsck"), "-y", "-z", u, paths[0])
    except subprocess.TimeoutExpired:
        return seed, name, notes, -1, -1, ["dirty: zfsck still running after a minute"], 0
    if os.path.exists(u):
        os.truncate(u, 0)
    try:
        e = run("e2fsck", "-fy", paths[1], timeout=20).returncode
    except subprocess.TimeoutExpired:
        e = -1
    problems, gained = [], 0
    if z.returncode not in (0, 1):
        if b"panic" in z.stdout or z.returncode < 0:
            problems.append("dirty: zfsck crashed")
        elif not e & ~3 and e >= 0:
            problems.append(f"refused: {z.stdout.decode(errors='replace').strip().splitlines()[-1][-120:]}")
        return seed, name, notes, z.returncode, e, problems, 0
    try:
        c = run("e2fsck", "-fn", paths[0], timeout=10)
        text = c.stdout.decode(errors="replace")
        if c.returncode or any("? no" in x and "Optimize?" not in x for x in text.splitlines()):
            problems.append("dirty: " + " | ".join(x for x in text.splitlines()[1:] if x and not x.startswith("Pass"))[:250])
    except subprocess.TimeoutExpired:
        problems.append("dirty: e2fsck -fn hangs")
    if e >= 0 and not e & ~3:
        mine, theirs = listing(paths[0]), listing(paths[1])
        a, b = set(mine.values()), set(theirs.values())
        lost = [n for n, s in before.items() if s in b and s not in a]
        gained = len([n for n, s in before.items() if s in a and s not in b])
        if lost:
            problems.append(f"lost: {len(lost)}, e.g. {lost[0][:40]}")
        moved = [n for n, s in before.items() if s in a and theirs.get(n) == s and mine.get(n) != s]
        if moved:
            problems.append(f"name: {len(moved)}, e.g. {moved[0][:40]}")
    return seed, name, notes, z.returncode, e, problems, gained


def main():
    work = os.path.abspath(sys.argv[1])
    count, first = int(sys.argv[2]) if len(sys.argv) > 2 else 500, int(sys.argv[3]) if len(sys.argv) > 3 else 1
    os.makedirs(work, exist_ok=True)
    src = os.path.join(work, "survive-src")
    tree(src)
    undo = os.path.join(work, f"undo-survive-{os.getpid()}")
    os.makedirs(undo)
    bases = {}
    for name, opts, size in BASES:
        image = os.path.join(work, name + ".img")
        open(image, "wb").close()
        p = run("mke2fs", "-q", "-F", "-d", src, *opts.split(), image, size)
        if p.returncode:
            sys.exit(p.stdout.decode())
        run("e2fsck", "-fyD", image)
        with open(image, "rb") as f:
            raw = f.read()
        # The checksums above are this script's own: they must agree with e2fsprogs'.
        m = Image(bytearray(raw))
        m.seal_super()
        for g in range(m.groups):
            m.seal_desc(g)
        for _, at in m.inodes:
            m.seal_inode(at)
        for n in m.nodes:
            m.seal_node(*n)
        for _, at, o, index in m.dirs:
            m.seal_dir(at, o, index)
        if m.d != raw:
            sys.exit(f"{name}: checksums computed here differ from mke2fs's")
        bases[name] = (raw, listing(image))
    totals, saved = {}, 0
    with ThreadPoolExecutor(WORKERS) as pool:
        for seed, name, notes, z, e, problems, gained in pool.map(lambda s: one(work, bases, undo, s), range(first, first + count)):
            saved += bool(gained)
            for p in problems:
                k = p.split(":")[0]
                totals[k] = totals.get(k, 0) + 1
            if problems:
                print(f"seed {seed} {name} zfsck={z} e2fsck={e}: " + "; ".join(notes) + "\n     " + "\n     ".join(problems), flush=True)
    print(f"survive: {count} cases from seed {first}: " + (", ".join(f"{v} {k}" for k, v in sorted(totals.items())) or "no difference")
          + f"; {saved} where zfsck saved contents that e2fsck did not")
    sys.exit("dirty" in totals)


if __name__ == "__main__":
    main()
