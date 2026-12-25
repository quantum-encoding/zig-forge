#!/usr/bin/env python3
"""Write src/upcase.bin and src/upcase_pages.bin from the exFAT specification.

    python3 -I tools/upcase.py exfat-specification.md SRC_DIR

The specification's source, with the sha256 of the version used:
https://raw.githubusercontent.com/MicrosoftDocs/win32/docs/desktop-src/FileIO/exfat-specification.md
09454c9663cbd7b33c6dfe3ad37baa1351779ad5ab73034c53fcf864ccdee825
"""
import re
import struct
import sys

text = open(sys.argv[1], encoding="utf-8").read()
text = text[text.index("**Table 25 Recommended"):]
units = []
for line in text.split("\n")[4:]:
    if not line.startswith("|"):
        break
    cells = [re.sub(r"[*\s]", "", c) for c in line.strip().strip("|").split("|")]
    assert int(cells[0].rstrip("h"), 16) == len(units)
    units += [int(c.rstrip("h"), 16) for c in cells[1:] if c]
raw = struct.pack(f"<{len(units)}H", *units)
total = 0
for b in raw:
    total = ((total & 1) << 31) + (total >> 1) + b & 0xFFFFFFFF
assert total == 0xE619D30D, hex(total)  # section 7.2.5.1
open(sys.argv[2] + "/upcase.bin", "wb").write(raw)

# Unpacked, as pages of 256 differences. Page 0 is the one with none.
full, i = [], 0
while i < len(units):
    if units[i] == 0xFFFF and i + 1 < len(units):
        full += range(len(full), len(full) + units[i + 1])
        i += 2
    else:
        full.append(units[i])
        i += 1
assert len(full) == 65536
pages, index = [(0,) * 256], []
for p in range(256):
    page = tuple((full[p * 256 + k] - p * 256 - k) & 0xFFFF for k in range(256))
    if page not in pages:
        pages.append(page)
    index.append(pages.index(page))
open(sys.argv[2] + "/upcase_pages.bin", "wb").write(bytes(index) + b"".join(struct.pack("<256H", *p) for p in pages))
