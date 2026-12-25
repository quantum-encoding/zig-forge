#!/usr/bin/env python3
"""Write vectors/reference.ben and vectors/libtorrent.ben: other programs' answers.

    python3 -I tools/make_vectors.py CREATOR.PY TORRENT_DIR OUTDIR WORKDIR

CREATOR.PY: BEP 52's reference creator. TORRENT_DIR: test/test_torrents of libtorrent. Both are
fetched; README.md has the URLs and hashes. libtorrent itself is the Python package.
"""
import hashlib
import importlib.util
import os
import shutil
import sys
import warnings

import libtorrent as lt

warnings.simplefilter("ignore")


def contents(seed, n):
    """What src/core_tests.zig makes too: SHA-256 of "seed:0", "seed:1", ..."""
    return b"".join(hashlib.sha256(b"%d:%d" % (seed, i)).digest() for i in range(n // 32 + 1))[:n]


K = 1024
CASES = [
    # name, piece length, single, [(path, length)]
    ("one", 16 * K, True, [("", 1)]),
    ("block", 16 * K, True, [("", 16 * K)]),
    ("block-and-one", 16 * K, True, [("", 16 * K + 1)]),
    ("five-blocks", 64 * K, True, [("", 5 * 16 * K)]),
    ("three-blocks-in-a-piece", 64 * K, True, [("", 40000)]),
    ("eleven-pieces", 32 * K, True, [("", 11 * 32 * K - 5)]),
    ("tree", 32 * K, False, [("a/b/c", 70000), ("a/b-", 0), ("a.b", 100), ("a/z", 32 * K), ("b", 1), ("a/b/d/e/f", 32 * K + 1), ("é/日本", 99999)]),
    ("empty-around", 16 * K, False, [("a", 0), ("b", 5), ("c", 0), ("d", 16 * K), ("e", 0)]),
]


def main():
    creator_path, torrents, out, work = sys.argv[1:]
    spec = importlib.util.spec_from_file_location("creator", creator_path)
    creator = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(creator)
    cases = []
    for name, pl, single, files in CASES:
        for hybrid in (False, True):
            shutil.rmtree(work, ignore_errors=True)
            os.makedirs(work)
            top = os.path.join(work, name)
            for i, (path, n) in enumerate(files):
                f = top if single else os.path.join(top, path)
                os.makedirs(os.path.dirname(f), exist_ok=True)
                open(f, "wb").write(contents(i, n))
            t = creator.Torrent(top, pl)
            data = creator.encode(t.create("http://tracker/announce", hybrid))
            cases.append({b"name": name, b"piece length": pl, b"single": int(single), b"hybrid": int(hybrid), b"torrent": data,
                          b"v2": bytes.fromhex(t.info_hash_v2()), b"files": [{b"path": p, b"length": n} for p, n in files]})
    open(os.path.join(out, "reference.ben"), "wb").write(creator.encode(cases))

    cases = []
    for n in sorted(os.listdir(torrents)):
        data = open(os.path.join(torrents, n), "rb").read()
        if not n.endswith(".torrent") or n.startswith(".") or len(data) > 8000:
            continue
        case = {b"name": n, b"torrent": data}
        try:
            i = lt.torrent_info(data)
        except RuntimeError as e:
            case[b"error"] = str(e)
        else:
            h, fs = i.info_hashes(), i.files()
            if h.has_v1():
                case[b"v1"] = h.v1.to_bytes()
            if h.has_v2():
                case[b"v2"] = h.v2.to_bytes()
            case[b"pieces"] = i.num_pieces()
            case[b"magnet"] = lt.make_magnet_uri(i)
            case[b"files"] = [{b"path": fs.file_path(k), b"length": fs.file_size(k)} for k in range(fs.num_files())
                              if not fs.file_flags(k) & lt.file_storage.flag_pad_file]
        cases.append(case)
    open(os.path.join(out, "libtorrent.ben"), "wb").write(creator.encode(cases))
    print(len(cases), "torrents judged by libtorrent", lt.version)


main()
