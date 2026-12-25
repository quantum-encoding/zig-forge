#!/usr/bin/env python3
"""Damaged torrent files, read by zbt and by libtorrent.

    python3 -I tools/read_compare.py ZBT TORRENT_DIR WORKDIR [SECONDS] [SEED]

zbt may refuse more than libtorrent does. What it accepts libtorrent has to accept too, with the
same info hashes, piece count and files. Prints why each side refused, by count.
"""
import collections
import os
import random
import subprocess
import sys
import time

import libtorrent as lt


def theirs(data):
    try:
        i = lt.torrent_info(data)
    except RuntimeError as e:
        return str(e)
    fs = i.files()
    h = i.info_hashes()
    return (h.v1.to_bytes().hex() if h.has_v1() else None, h.v2.to_bytes().hex() if h.has_v2() else None, i.num_pieces(), i.piece_length(),
            [(fs.file_path(k), fs.file_size(k)) for k in range(fs.num_files()) if not fs.file_flags(k) & lt.file_storage.flag_pad_file])


def ours(zbt, path):
    p = subprocess.run([zbt, "show", path], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if p.returncode == 1:
        return p.stderr.decode().rsplit(": ", 1)[1].strip()
    assert p.returncode == 0, ("crash", p.returncode, p.stderr)
    v1 = v2 = count = size = None
    files = []
    for l in p.stdout.decode().splitlines():
        word = l.split()
        if l.startswith("v1 info hash"):
            v1 = word[3]
        elif l.startswith("v2 info hash"):
            v2 = word[3]
        elif l.startswith("pieces  "):
            count, size = int(word[1]), int(word[3])
        elif l[:14].strip().isdigit():
            files.append((l[16:].removesuffix(" (executable)"), int(l[:14])))
    return v1, v2, count, size, files


def damage(r, b):
    b = bytearray(b)
    for _ in range(r.choice([1, 1, 1, 2, 4])):
        at = r.randrange(min(len(b), 3000))
        k = r.randrange(6)
        if k == 0:
            b[at] = r.randrange(256)
        elif k == 1:
            b[at] ^= 1 << r.randrange(8)
        elif k == 2:
            del b[at:at + r.randrange(1, 40)]
        elif k == 3:
            b[at:at] = b[at:at + r.randrange(1, 40)]
        elif k == 4 and 0x30 <= b[at] <= 0x39:
            b[at] = r.randrange(0x30, 0x3a)
        else:
            key = r.choice([b"length", b"path", b"pieces root", b"attr", b"file tree", b"files", b"piece length", b"meta version", b"piece layers", b"name", b"private"])
            i = b.find(key)
            if i >= 0:
                j = i + len(key) + r.randrange(6)
                if j < len(b):
                    b[j] = r.choice(b"0123456789dlei:-./\\")
        if not b:
            return b"d"
    return bytes(b)


def main():
    zbt, src, work = sys.argv[1:4]
    seconds = float(sys.argv[4]) if len(sys.argv) > 4 else 20
    seed = int(sys.argv[5]) if len(sys.argv) > 5 else random.randrange(1 << 32)
    r = random.Random(seed)
    os.makedirs(work, exist_ok=True)
    seeds = {n: open(os.path.join(src, n), "rb").read() for n in sorted(os.listdir(src)) if n.endswith(".torrent")}
    out = os.path.join(work, "t.torrent")

    def one(data):
        with open(out, "wb") as f:
            f.write(data)
        return ours(zbt, out), theirs(data)

    print("| file | zbt | libtorrent |\n|---|---|---|")
    wrong = 0
    for n, data in seeds.items():
        a, b = one(data)
        if isinstance(a, str) or isinstance(b, str):
            print(f"| `{n}` | {a if isinstance(a, str) else 'accepted'} | {b if isinstance(b, str) else 'accepted'} |")
        if not isinstance(a, str) and a != b:
            wrong += 1
            print("DIFFERENT", n, a[:4], b if isinstance(b, str) else b[:4])
    counts = collections.Counter()
    end = time.time() + seconds
    names = [n for n in seeds if len(seeds[n]) < 100000]
    while time.time() < end:
        n = r.choice(names)
        data = damage(r, seeds[n])
        a, b = one(data)
        counts[("refused" if isinstance(a, str) else "accepted", "refused" if isinstance(b, str) else "accepted")] += 1
        if not isinstance(a, str) and a != b:
            if len({f.lower() for f, _ in a[4]}) < len(a[4]):
                continue  # libtorrent renames files whose names differ only in case
            if isinstance(b, str) and "invalid length" in b and max(n for _, n in a[4]) > 1 << 43:
                continue  # libtorrent's largest file is smaller than ours
            wrong += 1
            keep = os.path.join(work, f"different-{seed}-{wrong}.torrent")
            open(keep, "wb").write(data)
            print("DIFFERENT", n, keep, a[:5], b if isinstance(b, str) else b[:5])
            if wrong > 20:
                break
    print("seed", seed, "(zbt, libtorrent):", dict(counts), "different:", wrong)
    return 1 if wrong else 0


sys.exit(main())
