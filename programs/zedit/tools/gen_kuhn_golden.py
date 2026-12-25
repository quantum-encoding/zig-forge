#!/usr/bin/env python3
"""CPython's strict UTF-8 decoder on vectors/UTF-8-test.txt, one line per unit:

    python3 -I tools/gen_kuhn_golden.py vectors/UTF-8-test.txt > vectors/UTF-8-test.cpython.txt

`U+XXXX` is a decoded code point, `!XX` a byte the decoder refused (surrogateescape keeps
each such byte, so this says exactly which bytes are invalid).
"""
import sys

print(f"# CPython {sys.version.split()[0]} bytes.decode('utf-8', 'surrogateescape')")
for ch in open(sys.argv[1], "rb").read().decode("utf-8", "surrogateescape"):
    cp = ord(ch)
    print(f"!{cp - 0xDC00:02X}" if 0xDC80 <= cp <= 0xDCFF else f"U+{cp:04X}")
