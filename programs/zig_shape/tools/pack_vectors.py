#!/usr/bin/env python3
"""Pack vector files and the fonts they name into testdata/shape/, for `zig build test`.

    python3 -I tools/pack_vectors.py <name> <font directory> <vectors.txt> [regular expression]

Writes <name>.txt (the vectors whose test file matches), <name>.idx (font name, offset and length,
SHA-256) and <name>.fonts.xz (the fonts end to end).
"""
import hashlib
import lzma
import os
import re
import sys

name, fonts, vectors = sys.argv[1:4]
want = re.compile(sys.argv[4] if len(sys.argv) > 4 else "")
out = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "testdata", "shape", name)
lines, blob, index = [], b"", {}
for ln in open(vectors, encoding="utf-8"):
    if ln.startswith("#") or not want.search(ln.split("\t")[0]):
        continue
    f = ln.split("\t")
    base = os.path.basename(f[1])
    if base not in index:
        data = open(os.path.join(fonts, f[1]), "rb").read()
        index[base] = (len(blob), len(data), hashlib.sha256(data).hexdigest())
        blob += data
    f[1] = base
    lines.append("\t".join(f))
open(out + ".txt", "w", encoding="utf-8").writelines(lines)
with open(out + ".idx", "w", encoding="utf-8") as o:
    for k, v in index.items():
        o.write(f"{k}\t{v[0]}\t{v[1]}\t{v[2]}\n")
open(out + ".fonts.xz", "wb").write(lzma.compress(blob, preset=9 | lzma.PRESET_EXTREME))
print(f"{name}: {len(lines)} vectors, {len(index)} fonts, {len(blob)} bytes")
