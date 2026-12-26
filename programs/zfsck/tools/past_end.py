#!/usr/bin/env python3
"""Files with blocks past their end, as a power cut leaves them, repaired by zfsck-boot.

mke2fs makes an image from files with holes, and debugfs gives some of them a smaller size and
the block count that goes with it: what `debugfs punch` leaves in a copy. zfsck-boot has to repair
the image so that `e2fsck -fn` finds nothing, those files are their first bytes as they were with
as many blocks as after the punch (or up to three map blocks more that are empty), and all others are as they were. In every third case one
file keeps the full count, or on filesystems with checksums a wrong one: then nothing may change.

    python3 -I tools/past_end.py WORKDIR [COUNT] [SEED]

Needs e2fsprogs and zig-out/bin/zfsck-boot-<this machine>."""
import os, platform, random, re, shutil, subprocess, sys

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BOOT = os.path.join(HERE, "zig-out", "bin", "zfsck-boot-" + platform.machine())
KINDS = [["-t", "ext2", "-b", "1024"], ["-t", "ext2", "-b", "4096"], ["-t", "ext3", "-b", "2048"],
         ["-t", "ext4", "-b", "1024"], ["-t", "ext4", "-b", "4096"], ["-t", "ext4", "-O", "^metadata_csum", "-b", "1024"],
         ["-t", "ext4", "-O", "^metadata_csum,^has_journal", "-b", "4096"], ["-t", "ext4", "-O", "bigalloc", "-b", "4096"],
         ["-t", "ext4", "-O", "bigalloc,^metadata_csum", "-b", "1024", "-C", "4096"]]


def sh(*a, ok=(0,), text=True):
    p = subprocess.run(a, capture_output=True, stdin=subprocess.DEVNULL)
    if p.returncode not in ok:
        sys.exit(f"{a}: {p.returncode}\n{p.stdout[-2000:]}{p.stderr[-2000:]}")
    return p.stdout.decode(errors="replace") if text else p.stdout


def debugfs(img, *cmds, write=False):
    out = ""
    for c in cmds:
        out += sh("debugfs", *(["-w"] if write else []), "-R", c, img)
    return out


def count(img, name):
    return int(re.search(r"Blockcount: (\d+)", debugfs(img, f"stat /{name}")).group(1))


def case(r, d, kind, refuse):
    src, img = f"{d}/src", f"{d}/img"
    os.mkdir(src)
    bs = int(kind[kind.index("-b") + 1])
    data = {}
    for i in range(r.randint(2, 8)):
        blocks = r.choice([3, 11, 13, 40, 300, 700])
        body = bytearray(blocks * bs - r.choice([0, 0, r.randrange(bs)]))
        holes = r.choice([0, 0, 0.3, 0.5])
        for b in range(blocks):
            if r.random() >= holes or b == blocks - 1:
                part = body[b * bs:(b + 1) * bs]
                body[b * bs:(b + 1) * bs] = bytes(x | 1 for x in r.randbytes(len(part)))
        with open(f"{src}/f{i}", "wb") as f:
            f.truncate(len(body))
            for b in range(blocks):
                part = body[b * bs:(b + 1) * bs]
                if any(part):
                    f.seek(b * bs)
                    f.write(part)
        data[f"f{i}"] = bytes(body)
    sh("mke2fs", "-q", "-F", *kind, "-d", src, img, "24M")
    sh("e2fsck", "-fn", img)
    sizes, want = {n: len(b) for n, b in data.items()}, {}
    ahead = r.sample(sorted(data), r.randint(1, len(data)))
    bad = r.choice(ahead) if refuse else None
    csum = "metadata_csum" in sh("dumpe2fs", "-h", img).split("Filesystem features:")[1].split("\n")[0].split()
    punched = f"{d}/punched"
    shutil.copyfile(img, punched)
    for n in ahead:
        blocks = (len(data[n]) + bs - 1) // bs
        # More than one block past the end; with one e2fsck does not mind.
        size = r.choice([0, r.randrange((blocks - 2) * bs + 1), r.randrange(blocks - 2) * bs])
        keep = (size + bs - 1) // bs
        debugfs(punched, f"punch /{n} {keep}", write=True)
        want[n] = count(punched, n)
        sizes[n] = size
        full = n == bad and not csum
        if full and want[n] >= count(img, n):
            return "skipped"
        debugfs(img, f"sif /{n} size {size}", *([] if full else [f"sif /{n} blocks {want[n]}"]), write=True)
        if n == bad and csum:
            debugfs(img, f"sif /{n} checksum {r.randrange(1 << 32)}", write=True)
    found = sh("e2fsck", "-fn", img, ok=(4,))
    # In a tree with index blocks e2fsck does as zfsck-boot does; else it wants a larger size.
    if "i_size is" not in found and "end of extent exceeds allowed value" not in found:
        return "E2FSCK SAYS NOTHING: " + found
    before = open(img, "rb").read()
    p = subprocess.run([BOOT, "-f", img], capture_output=True, text=True)
    if refuse:
        return "refused" if p.returncode == 4 and open(img, "rb").read() == before else f"NOT REFUSED {bad} {sizes[bad]}: {p.returncode} {p.stdout}"
    if p.returncode != 3:
        return f"NOT REPAIRED: {p.returncode} {p.stdout}"
    p = subprocess.run(["e2fsck", "-fn", img], capture_output=True, text=True)
    if p.returncode:
        return "E2FSCK: " + p.stdout
    for n, body in data.items():
        if sh("debugfs", "-R", f"cat /{n}", img, text=False) != body[:sizes[n]]:
            return f"CONTENTS of {n}"
        # Where a hole was in front of the end, a map block may be left with nothing in it.
        empty = 3 * bs // 512 if "ext4" not in kind else 0
        if n in want and count(img, n) > want[n] + empty:
            return f"BLOCKS of {n}: {count(img, n)}, {want[n]} after a punch"
    # The end of the last block, which a longer size would show.
    for n in ahead:
        if sizes[n] % bs:
            debugfs(img, f"sif /{n} size {-(-sizes[n] // bs) * bs}", write=True)
            if any(sh("debugfs", "-R", f"cat /{n}", img, text=False)[sizes[n]:]):
                return f"TAIL of {n}"
    return "repaired"


def main():
    work, n, seed = sys.argv[1], int((sys.argv + ["90"])[2]), int((sys.argv + ["", "1"])[3])
    tally, wrong = {}, 0
    for i in range(n):
        r = random.Random(seed + i)
        d = f"{work}/{seed + i}"
        os.mkdir(d)
        kind = KINDS[i % len(KINDS)]
        res = case(r, d, kind, (i // len(KINDS)) % 3 == 2)
        if res in ("repaired", "refused", "skipped"):
            shutil.rmtree(d)
            tally[res] = tally.get(res, 0) + 1
        else:
            wrong += 1
            print(f"case {seed + i} {' '.join(kind)}: {res[:1500]}", flush=True)
    print(f"past_end: {n} images, {tally}, {wrong} wrong")
    sys.exit(wrong != 0)


main()
