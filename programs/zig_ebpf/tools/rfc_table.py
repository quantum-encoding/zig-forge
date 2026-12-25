#!/usr/bin/env python3
"""rfc_table.py RFC9669.TXT: the instruction table of RFC 9669, Appendix A, as tab separated
opcode, src_reg, offset, imm and conformance group ("any" where any value goes).

The text is https://www.rfc-editor.org/rfc/rfc9669.txt,
sha256 54f2d19798d73937befd63ebf7fa65f1a2f1d4a5be29404fb641ca73bb8a1469."""
import hashlib, sys

data = open(sys.argv[1], "rb").read()
assert hashlib.sha256(data).hexdigest() == "54f2d19798d73937befd63ebf7fa65f1a2f1d4a5be29404fb641ca73bb8a1469"
text = data.decode()
text = text[text.rindex("Appendix A.  Initial BPF"):]
for line in text.splitlines():
    cells = [c.strip() for c in line.split("|")[1:-1]]
    # A description can have a "|" of its own.
    if len(cells) >= 7 and cells[0].startswith("0x"):
        print("\t".join(cells[:4] + [cells[-2]]))
