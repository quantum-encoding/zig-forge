#!/usr/bin/env python3
"""Writes DIR/expected.txt: what CPython (tar), libarchive (cpio, and tar where CPython is
wrong) and Go (ZIP) find in the archives there. usage: expect.py DIR"""
import os, subprocess, sys
import judge

# CPython reads the prefix of GNU headers as a name, and the map of a sparse file with the data.
LIBARCHIVE = {"gnu-incremental.tar", "invalid-go17.tar", "pax-nil-sparse-data.tar"}
d = sys.argv[1]
with open(d + "/expected.txt", "w") as out:
    for f in sorted(os.listdir(d)):
        if not f.endswith((".tar", ".cpio", ".zip")) or "big" in f:
            continue
        if f.endswith(".zip"):
            go = subprocess.run(["go", "run", os.path.dirname(os.path.abspath(__file__)) + "/judge.go", d + "/" + f], capture_output=True, text=True, check=True)
            out.write(go.stdout)
            continue
        # libarchive stops at the first end mark.
        parts = ["gnu-newc.cpio", "busybox-newc.cpio"] if f == "joined.cpio" else [f]
        print("==", f, file=out)
        for p in parts:
            j = judge.libarchive if not f.endswith(".tar") or f in LIBARCHIVE else judge.python
            lines, why = j(d + "/" + p)
            for x in lines:
                print(x, file=out)
            if why:
                print("!!", why, file=out)
