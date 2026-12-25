#!/usr/bin/env python3
"""Damage files and compare what zparquet and pyarrow make of them:

    damaged.py ZPARQUET COUNT SEED FILE...

Prints how often both agree, and one example for each other outcome, which stays in WORK."""
import collections, os, random, re, sys, tempfile
from concurrent.futures import ProcessPoolExecutor
from compare import attempt

tool, count, seed = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
files = [open(f, "rb").read() for f in sys.argv[4:]]


def one(i):
    r = random.Random(seed * 1000003 + i)
    b = bytearray(r.choice(files))
    for _ in range(r.choice((1, 1, 1, 2))):
        at = r.randrange(4, len(b) - 8) if r.random() < 0.7 else r.randrange(max(4, len(b) - 1500), len(b) - 8)
        b[at] = r.choice((b[at] ^ 1 << r.randrange(8), r.randrange(256), b[at] + 1 & 255, b[at] - 1 & 255))
    path = os.path.join(work, "%06d.parquet" % i)
    with open(path, "wb") as f:
        f.write(b)
    _, ok, why = attempt(tool, path)
    if ok:
        os.remove(path)
        return "both refuse" if why else "same rows", i, why
    kind = re.sub(r"\d+", "N", why.split(": ")[0] if why.startswith(("only pyarrow", "the comp")) else why.split("(")[0] if why.startswith("row") else why)
    if why.startswith("row"):
        kind = "other values"
    elif why.startswith("only"):
        kind = re.sub(r"\d+", "N", why)[:90]
    return kind, i, why


work = tempfile.mkdtemp(prefix="damaged-", dir=os.environ.get("WORK", None))
if __name__ == "__main__":
    kinds = collections.defaultdict(list)
    with ProcessPoolExecutor() as pool:
        for kind, i, why in pool.map(one, range(count), chunksize=16):
            kinds[kind].append((i, why))
    for kind, l in sorted(kinds.items(), key=lambda x: -len(x[1])):
        print(len(l), kind, "" if kind in ("same rows", "both refuse") else "| %06d %s" % (l[0][0], l[0][1][:160]))
    print(work)
