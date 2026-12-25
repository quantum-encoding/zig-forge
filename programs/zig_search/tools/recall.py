#!/usr/bin/env python3
"""Vector search against numpy's brute force, on GloVe vectors.

    python3 -I tools/recall.py ZSEARCH glove-100-angular.hdf5 WORKDIR [COUNT]

The file is http://ann-benchmarks.com/glove-100-angular.hdf5 (Pennington et al.; Public Domain
Dedication and License v1.0). Takes the first COUNT (50000) vectors and 500 of the test queries.
Lengths differ, so the dot product ranks otherwise than the cosine. An emb.npz of tools/embed.py will do
in place of the file. Needs numpy and h5py.
"""
import json
import os
import subprocess
import sys
import time

import h5py
import numpy as np


def main():
    exe, path, work = os.path.abspath(sys.argv[1]), sys.argv[2], sys.argv[3]
    count = int(sys.argv[4]) if len(sys.argv) > 4 else 50000
    if path.endswith(".npz"):
        with np.load(path) as f:
            docs, queries = f["docs"][:count], f["queries"][:500]
    else:
        with h5py.File(path) as f:
            docs, queries = f["train"][:count].astype(np.float32), f["test"][:500].astype(np.float32)
    lines = os.path.join(work, "vectors.jsonl")
    with open(lines, "w") as f:
        for i, x in enumerate(docs):
            f.write(json.dumps({"key": str(i), "vector": [float(c) for c in x]}) + "\n")
    asked = os.path.join(work, "queries.tsv")
    with open(asked, "w") as f:
        for i, x in enumerate(queries):
            f.write(f"{i}\t\t{json.dumps([float(c) for c in x])}\n")
    norms = np.linalg.norm(docs.astype(np.float64), axis=1)
    print(f"{len(docs)} vectors of {docs.shape[1]}, lengths {norms.min():.2f} to {norms.max():.2f}, median {np.median(norms):.2f}; {len(queries)} queries")
    dots = queries.astype(np.float64) @ docs.astype(np.float64).T
    angles = dots / norms / np.linalg.norm(queries.astype(np.float64), axis=1)[:, None]

    def run(*args):
        p = subprocess.run([exe, *args], capture_output=True, text=True)
        if p.returncode:
            sys.exit(f"{args}: {p.stderr}")
        return p

    for name, want, options in (
        ("cosine, f32", angles, []),
        ("cosine, i8", angles, ["--i8"]),
        ("dot product, f32", dots, ["--dot", "--max-norm", repr(float(norms.max()) * 1.0001)]),
    ):
        best = np.argsort(-want, axis=1, kind="stable")[:, :10]
        db = os.path.join(work, "vectors.db")
        for x in (db, db + "-lock"):
            if os.path.exists(x):
                os.remove(x)
        run("create", db, "--vectors", str(docs.shape[1]), *options)
        t = time.time()
        run("add", db, "--jsonl", lines)
        print(f"{name}: added in {time.time() - t:.1f} s")

        def measure(label, *flags):
            p = run("run", db, asked, *flags)
            hits = [[] for _ in queries]
            worst = 0.0
            for line in p.stdout.splitlines():
                q, _, key, _, score, _ = line.split()
                hits[int(q)].append(int(key))
                worst = max(worst, abs(float(score) - want[int(q), int(key)]))
            recall = np.mean([len(set(h) & set(b)) / 10 for h, b in zip(hits, best.tolist())])
            print(f"  {label}: recall@10 {recall:.4f}, {p.stderr.split(',')[1].strip()}, largest difference in score {worst:.1e}")

        measure("exact", "--exact")
        t = time.time()
        run("graph", db, "on")
        print(f"  graph built in {time.time() - t:.1f} s, file {os.path.getsize(db) / 1e6:.0f} MB")
        for ef in (32, 128, 512):
            measure(f"graph, ef {ef}", "--ef", str(ef))
        print(f"  {run('check', db).stdout.strip()}")


main()
