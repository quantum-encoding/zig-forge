#!/usr/bin/env python3
"""Write src/testdata/expected.txt: what CPython's zipfile and Info-ZIP's zipinfo find in
the vectors. The unit tests compare zip.zig with it.

    python3 -I test/expect.py          # from zunzip, needs unzip

A line is: file, then "after" (junk) or entries as size:packed:crc:method:name, by tabs.
"""
import gzip, os, struct, subprocess, tempfile, zipfile

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DATA = os.path.join(HERE, "src", "testdata")
# Archives that the two disagree on, or that Go's own test wants refused.
REFUSED = {"go/comment-truncated.zip", "go/test-badbase.zip", "go/test-baddirsz.zip"}


def sparse(path, out):
    d = gzip.open(path).read()
    size, n = struct.unpack_from("<QI", d)
    at = 12
    with open(out, "wb") as f:
        f.truncate(size)
        for _ in range(n):
            off, length = struct.unpack_from("<QI", d, at)
            f.seek(off)
            f.write(d[at + 12:at + 12 + length])
            at += 12 + length


def names(path):
    r = subprocess.run(["unzip", "-Z1", path], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    return r.stdout.decode().splitlines()


lines = []
for sub in ("", "go", "go/zip64"):
    for f in sorted(os.listdir(os.path.join(DATA, sub))):
        rel = os.path.join(sub, f)
        path = os.path.join(DATA, rel)
        if rel in REFUSED:
            lines.append(rel + "\trefused")
            continue
        with tempfile.TemporaryDirectory() as tmp:
            if f.endswith(".zsparse"):
                sparse(path, tmp + "/x.zip")
                path = tmp + "/x.zip"
            elif not f.endswith(".zip"):
                continue
            z = zipfile.ZipFile(path)
            row = [rel]
            ns = names(path)
            assert len(ns) == len(z.infolist()), rel
            for n, i in zip(ns, z.infolist()):
                row.append(f"{i.file_size}:{i.compress_size}:{i.CRC:08x}:{i.compress_type}:{n}")
            lines.append("\t".join(row))
with open(os.path.join(DATA, "expected.txt"), "w") as f:
    f.write("\n".join(lines) + "\n")
