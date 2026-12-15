#!/usr/bin/env python3
"""mkcpio.py <out.cpio.gz> <init> <zconform>: the oracle's initramfs (newc format).

Directories /proc /dev /tmp /bin, /init and /bin/zconform, owned by root.
"""
import gzip, sys

def entry(name, mode, data=b""):
    n = name.encode() + b"\0"
    head = "070701" + "".join("%08x" % v for v in (
        0, mode, 0, 0, 1, 0, len(data), 0, 0, 0, 0, len(n), 0))
    out = head.encode() + n
    out += b"\0" * (-len(out) % 4)
    out += data + b"\0" * (-len(data) % 4)
    return out

out, init, zc = sys.argv[1:4]
blob = b""
for d in ("proc", "dev", "tmp", "bin"):
    blob += entry(d, 0o040755)
blob += entry("init", 0o100755, open(init, "rb").read())
blob += entry("bin/zconform", 0o100755, open(zc, "rb").read())
blob += entry("TRAILER!!!", 0)
with gzip.open(out, "wb") as f:
    f.write(blob)
