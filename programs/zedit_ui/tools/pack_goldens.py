#!/usr/bin/env python3
"""Recompress goldens/*.png losslessly: the harness writes them stored, 12 MB each at scale 2.

    zig build test -Dupdate-goldens=true && python3 -I tools/pack_goldens.py

Checks each file against goldens/manifest.txt as it goes: a PNG that does not hold the
pixels its hash names is an error.
"""
import hashlib
import os
import struct
import sys
import zlib

DIR = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "goldens")


def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))


def main():
    bad = 0
    for line in open(os.path.join(DIR, "manifest.txt")):
        name, size, want = line.split()
        width, height = map(int, size.split("x"))
        path = os.path.join(DIR, name + ".png")
        data = open(path, "rb").read()
        at, idat, head = 8, b"", None
        while at < len(data):
            n, kind = struct.unpack(">I4s", data[at:at + 8])
            if kind == b"IHDR":
                head = data[at + 8:at + 8 + n]
            if kind == b"IDAT":
                idat += data[at + 8:at + 8 + n]
            at += 12 + n
        raw = zlib.decompress(idat)
        row = 1 + width * 3
        if head != struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0) or len(raw) != row * height or any(raw[::row]):
            sys.exit("%s: not the harness's PNG" % name)
        # The manifest hashes B, G, R, A bytes; every output pixel is opaque.
        px = bytearray(b"\xff" * (width * height * 4))
        rgb = b"".join(raw[y * row + 1:(y + 1) * row] for y in range(height))
        px[0::4], px[1::4], px[2::4] = rgb[2::3], rgb[1::3], rgb[0::3]
        if hashlib.sha256(px).hexdigest() != want:
            print("%s: the pixels are not the manifest's" % name)
            bad += 1
            continue
        out = data[:8] + chunk(b"IHDR", head) + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b"")
        if len(out) < len(data):
            open(path, "wb").write(out)
        print("%-24s %9d bytes" % (name, min(len(out), len(data))))
    sys.exit(1 if bad else 0)


main()
