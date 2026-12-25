#!/usr/bin/env python3
"""Torrents of random trees, made by zbt, by BEP 52's reference creator and by libtorrent.

    python3 -I tools/create_compare.py ZBT CREATOR.PY WORKDIR [SECONDS] [SEED]

CREATOR.PY is beps/bep_0052_torrent_creator.py of https://github.com/bittorrent/bittorrent.org.
The info dictionary and the piece layers have to be the same bytes as the reference creator's,
and libtorrent has to read the same hashes, files and trackers out of the file.
"""
import importlib.util
import os
import random
import shutil
import subprocess
import sys
import time

import libtorrent as lt


def load(path):
    spec = importlib.util.spec_from_file_location("creator", path)
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m


NAMES = ["a", "b", "ab", "a-b", "a b", "a.txt", "Z", "é", "日本", "_", "0", "a0", "x" * 100]


def tree(r, top, pl):
    """A file, or a directory with files of lengths around every boundary."""
    def length():
        return max(0, r.choice([0, 1, 100, 16384, 32768, pl, 2 * pl, 3 * pl, 5 * pl]) + r.choice([-1, 0, 0, 1, r.randrange(20000)]))

    def put(path, n):
        with open(path, "wb") as f:
            f.write(r.randbytes(n))

    if r.random() < 0.2:
        return put(top, max(1, length()))
    os.mkdir(top)
    dirs = [top]
    for _ in range(r.randrange(4)):
        d = os.path.join(r.choice(dirs), r.choice(NAMES))
        if not os.path.exists(d):
            os.mkdir(d)
            dirs.append(d)
    used = 0
    last = None
    for _ in range(r.randrange(1, 9)):
        f = os.path.join(r.choice(dirs), r.choice(NAMES))
        if os.path.exists(f):
            continue
        if last and r.random() < 0.2:
            shutil.copy(last, f)  # the same contents twice
        else:
            put(f, length())
        used += os.path.getsize(f)
        last = f
    if not used:
        put(os.path.join(top, "zz"), 5)
    for d in reversed(dirs):  # torrents have no empty directories
        if not os.listdir(d):
            os.rmdir(d)


def main():
    zbt, creator, work = sys.argv[1], load(sys.argv[2]), sys.argv[3]
    seconds = float(sys.argv[4]) if len(sys.argv) > 4 else 20
    seed = int(sys.argv[5]) if len(sys.argv) > 5 else random.randrange(1 << 32)
    print("seed", seed)
    r = random.Random(seed)
    end, n = time.time() + seconds, 0
    while time.time() < end:
        n += 1
        d = os.path.join(work, "case")
        shutil.rmtree(d, ignore_errors=True)
        os.makedirs(d)
        pl = 16384 << r.randrange(4)
        top = os.path.join(d, r.choice(NAMES))
        tree(r, top, pl)
        for hybrid in (False, True):
            out = os.path.join(d, "t.torrent")
            subprocess.run([zbt, "create", "-o", out, "--piece-length", str(pl), "--tracker", "http://t/a", *(["--hybrid"] if hybrid else []), top], check=True, stdout=subprocess.PIPE)
            ours = open(out, "rb").read()
            t = creator.Torrent(top, pl)
            theirs = creator.encode(t.create("http://t/a", hybrid))
            assert ours == theirs, (d, hybrid)
            i = lt.torrent_info(out)
            assert i.info_hashes().v2.to_bytes().hex() == t.info_hash_v2()
            assert i.info_hashes().has_v1() == hybrid
            # In version 2 one file in a directory is the torrent of that file (BEP 52).
            alone = not hybrid and os.path.isdir(top) and [os.path.isfile(os.path.join(top, x)) for x in os.listdir(top)] == [True]
            check = subprocess.run([zbt, "verify", out, top if alone else d], stdout=subprocess.PIPE)
            assert check.returncode == 0, check.stdout
            fs = i.files()
            listed = [(fs.file_path(k), fs.file_size(k)) for k in range(fs.num_files()) if not fs.file_flags(k) & lt.file_storage.flag_pad_file]
            shown = subprocess.run([zbt, "show", out], check=True, stdout=subprocess.PIPE).stdout.decode()
            files = [(l[16:], int(l[:14])) for l in shown.splitlines() if l[:14].strip().isdigit()]
            assert listed == files, (listed, files)
    print(n, "trees, each as version 2 and as a hybrid: the same bytes")


main()
