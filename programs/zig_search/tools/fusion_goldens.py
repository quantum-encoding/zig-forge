#!/usr/bin/env python3
"""Rankings joined by ranx (pip install ranx==0.3.21): python3 -I tools/fusion_goldens.py > tests/fusion.txt

A case is five lines: `ranks` or `scores` with the two weights, the first ranking, the second, the joined
one as document:score, and an empty line.
"""
import random
from ranx import Run, fuse

rnd = random.Random(4)
for case in range(60):
    lists = []
    for _ in range(2):
        docs = rnd.sample(range(1, 40), rnd.randint(2, 20))
        lists.append(dict(zip(map(str, docs), sorted((round(rnd.uniform(-3, 9), 4) for _ in docs), reverse=True))))
    if any(len(set(l.values())) != len(l) for l in lists):
        continue
    runs = [Run({"q": l}) for l in lists]
    if case % 2:
        w = (1, 1)
        out = fuse(runs=runs, norm=None, method="rrf", params={"k": 60})
        kind = "ranks"
    else:
        w = (rnd.randint(1, 9) / 10, rnd.randint(1, 9) / 10)
        out = fuse(runs=runs, norm="min-max", method="wsum", params={"weights": w})
        kind = "scores"
    print(kind, *w)
    for l in lists:
        print(*(f"{d}:{s}" for d, s in l.items()))
    print(*(f"{d}:{s!r}" for d, s in sorted(((int(d), float(s)) for d, s in dict(out)["q"].items()), key=lambda x: (-x[1], x[0]))))
    print()
