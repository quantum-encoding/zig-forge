#!/usr/bin/env python3
"""conformance.py SUITE BPF_ASM: the tests of https://github.com/Alan-Jowett/bpf_conformance
(MIT and Apache-2.0) as tab separated name, memory, code and result, all in hex.

SUITE is a checkout, and BPF_ASM the assembler it builds, so that neither the code nor the
answers come from here."""
import glob, os, subprocess, sys

suite, asm = sys.argv[1:]


def strip(lines):
    lines = (l.split("#")[0].strip() for l in lines)
    return "".join(l + "\n" for l in lines if l)


rows = 0
for path in sorted(glob.glob(os.path.join(suite, "tests", "*.data"))):
    parts, name = {}, None
    for line in open(path):
        if line.startswith("--"):
            name = line[2:].strip()
            parts[name] = []
        elif name:
            parts[name].append(line)
    if "raw" in parts:
        words = [int(w, 0) for w in strip(parts["raw"]).split()]
        code = b"".join(w.to_bytes(8, "little") for w in words).hex()
    else:
        out = subprocess.run([asm, "--stdin"], input=strip(parts["asm"]), capture_output=True, text=True, check=True)
        code = out.stdout.replace(" ", "").strip()
    mem = strip(parts.get("mem", [])).replace("0x", "").split()
    result = strip(parts["result"]).strip()
    print(os.path.basename(path)[:-5], "".join(mem) or "-", code, f"{int(result, 0):x}", sep="\t")
    rows += 1
print(rows, "tests", file=sys.stderr)
