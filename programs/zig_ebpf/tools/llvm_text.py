#!/usr/bin/env python3
"""llvm_text.py RFC9669.TSV [SUFFIX]: instructions and how llvm-objdump writes them, as tab
separated hex bytes and text. Every row of the RFC's table is there with several values in
its fields, and so are the sign-extending loads, load-acquire and store-release.

SUFFIX goes behind the names of llvm-mc and llvm-objdump, as in "-22"."""
import os, re, struct, subprocess, sys, tempfile

suffix = sys.argv[2] if len(sys.argv) > 2 else ""
rows = [l.rstrip("\n").split("\t") for l in open(sys.argv[1])]
rows += [[f"0x{c:02x}", "any", "any", "0x00", ""] for c in (0x81, 0x89, 0x91)]
rows += [[f"0x{c:02x}", "any", "any", i, ""] for c in (0xc3, 0xcb, 0xd3, 0xdb) for i in ("0x100", "0x110")]

FIELDS = [(1, 2, 0, 1), (9, 10, 1, -1), (0, 6, -1, 0x7FFFFFFF), (3, 0, 32767, -0x80000000), (8, 7, -32768, 64)]
code = []
for op, src, off, imm, _ in rows:
    op = int(op, 16)
    if op == 0 or (op == 0x18 and src != "0x0"):
        continue
    for d, s, o, i in FIELDS:
        s = s if src == "any" else int(src, 16)
        o = o if off == "any" else int(off, 0)
        i = i if imm == "any" else int(imm, 0)
        # Fields that the table describes in words only.
        if op in (0x05, 0x06, 0x85, 0x95) or op & 7 == 0 and op != 0x18:
            d = 0
        if op in (0x40, 0x48, 0x50):
            i = 0  # llvm-objdump leaves this one out
        b = struct.pack("<BBhi", op, s << 4 | d, o, i)
        if op == 0x18:
            b += struct.pack("<BBhi", 0, 0, 0, i ^ 0x1234)
        if b not in code:
            code.append(b)

with tempfile.TemporaryDirectory() as tmp:
    s, o = os.path.join(tmp, "a.s"), os.path.join(tmp, "a.o")
    with open(s, "w") as f:
        for b in code:
            f.write(".byte " + ",".join(str(x) for x in b) + "\n")
    subprocess.run(["llvm-mc" + suffix, "-triple", "bpfel", "-filetype=obj", s, "-o", o], check=True)
    out = subprocess.run(["llvm-objdump" + suffix, "-d", "--mcpu=v4", o], check=True, capture_output=True, text=True).stdout
at = 0
for line in out.splitlines():
    m = re.match(r"\s*\d+:\s+((?:[0-9a-f]{2} )+)\s*(.*)", line.replace("\t", " "))
    if not m:
        continue
    raw = bytes.fromhex(m[1])
    assert raw == code[at], (raw.hex(), code[at].hex())
    at += 1
    print(raw.hex(), re.sub(r" <.text.*>$", "", m[2]).strip(), sep="\t")
assert at == len(code)
