#!/usr/bin/env python3
"""Take Brotli's static dictionary and word transforms out of the text of RFC 7932.
usage: python3 -I tools/gen_brotli.py rfc7932.txt src/font
Both are checked against the CRC-32 values the RFC gives."""
import os, re, sys, zlib

lines = open(sys.argv[1]).read().split("\n")
# Page breaks: a footer, a form feed and a header.
lines = [l for l in lines if not re.search(r"\[Page \d+\]$", l) and not l.startswith("RFC 7932") and "\f" not in l]
text = "\n".join(lines)
a = text.rindex("Appendix A.  Static Dictionary Data")
b = text.rindex("Appendix B.  List of Word Transformations")
c = text.rindex("Appendix C.  Computing CRC-32 Check Values")
words = bytes.fromhex("".join(re.findall(r"^      ([0-9a-f]+)$", text[a:b], re.M)))
assert len(words) == 122784 and zlib.crc32(words) == 0x5136CB04, (len(words), hex(zlib.crc32(words)))

kinds = ["Identity", "FermentFirst", "FermentAll"] + [f"OmitFirst{i}" for i in range(1, 10)] + [f"OmitLast{i}" for i in range(1, 10)]
rows = re.findall(r'^\s+(\d+)\s+("(?:[^"\\]|\\.)*")\s+(\w+)\s+("(?:[^"\\]|\\.)*")\s*$', text[b:c], re.M)
assert [int(r[0]) for r in rows] == list(range(121)), len(rows)


def raw(s):
    return s[1:-1].encode().decode("unicode_escape").encode("latin-1")


flat = b"".join(raw(p) + b"\0" + bytes([kinds.index(k)]) + raw(s) + b"\0" for _, p, k, s in rows)
assert len(flat) == 648 and zlib.crc32(flat) == 0x3D965F81, (len(flat), hex(zlib.crc32(flat)))

open(os.path.join(sys.argv[2], "brotli_dictionary.dat"), "wb").write(words)
esc = lambda x: '"' + "".join(chr(v) if 32 <= v < 127 and v not in (34, 92) else "\\x%02x" % v for v in x) + '"'
with open(os.path.join(sys.argv[2], "brotli_transforms.zig"), "w") as f:
    f.write("//! Word transforms of Brotli's static dictionary, from RFC 7932, appendix B, by\n//! `tools/gen_brotli.py`. The number is 0 to keep the word, 1 to raise its first letter, 2 to\n//! raise all, 3 to 11 to drop 1 to 9 bytes at the front, 12 to 20 to drop them at the end.\n\npub const Transform = struct { []const u8, u8, []const u8 };\n\npub const list = [121]Transform{\n")
    for _, p, k, s in rows:
        f.write(f"    .{{ {esc(raw(p))}, {kinds.index(k)}, {esc(raw(s))} }},\n")
    f.write("};\n")
