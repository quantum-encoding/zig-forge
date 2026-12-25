#!/usr/bin/env python3
"""Compares zsym with llvm-symbolizer: compare-symbols.py ZSYM [-n COUNT] FILE...

For addresses all over the code of each file: the chain of inlined functions, and for each its
linker name, file, line, column, discriminator and the line the function starts at.

Three habits of llvm-symbolizer are allowed for:
- It names the outermost function after the symbol table ("f.cold", "f.constprop.0"). zsym
  gives both names, so its symbol is what has to match there.
- Without debugging information it takes the file from the symbol table, where only the name
  of the object is.
- A symbol without a size reaches into the next sections, so that the PLT is "_init". Here it
  ends with its section. These are counted as "beyond"."""
import argparse
import json
import os
import random
import re
import subprocess
import sys
from collections import Counter
from concurrent.futures import ThreadPoolExecutor


def run(command, text):
    r = subprocess.run(command, input=text, capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f"{command[0]}: exit {r.returncode}: {r.stderr[-800:]}")
    return r.stdout


def addresses(path, count):
    if open(path, "rb").read(4) in (b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe"):
        # One architecture at a time: `lipo -thin` first.
        out = subprocess.run(["objdump", "-h", path], capture_output=True, text=True).stdout
        code = [(int(m[2], 16), int(m[1], 16)) for m in re.finditer(r"__(?:text|stubs) +([0-9a-f]+) ([0-9a-f]+) TEXT", out)]
    else:
        out = subprocess.run(["readelf", "-SW", path], capture_output=True, text=True).stdout
        code = [(int(m[1], 16), int(m[2], 16)) for m in re.finditer(r"PROGBITS\s+([0-9a-f]+) [0-9a-f]+ ([0-9a-f]+) \d\d\s+AX", out)]
    size = sum(n for _, n in code)
    if size <= count:
        return [a + i for a, n in code for i in range(n)]
    picked = set()
    r = random.Random(1)
    while len(picked) < count:
        a, n = r.choices(code, [n for _, n in code])[0]
        picked.add(a + r.randrange(n))
    return sorted(picked)


def readelf(option, path):
    if open(path, "rb").read(4) != b"\x7fELF":
        return ""
    return subprocess.run(["readelf", option, path], capture_output=True, text=True).stdout


def sizeless(path):
    """Symbols without a size, and the end of the section each is in."""
    sections = {}
    for m in re.finditer(r"\[ *(\d+)\] .*?(?:PROGBITS|NOBITS)\s+([0-9a-f]+) [0-9a-f]+ ([0-9a-f]+) ", readelf("-SW", path)):
        sections[m[1]] = int(m[2], 16) + int(m[3], 16)
    out = readelf("-sW", path)
    return {m[3]: sections[m[2]] for m in re.finditer(r": [0-9a-f]+ +(0) \w+ +\w+ +\w+ +(\d+) (\S+)", out) if m[2] in sections}


def aliases(path):
    """Several names of one place: which one is told is a matter of taste."""
    if not readelf("-h", path):
        out = subprocess.run(["nm", path], capture_output=True, text=True).stdout
        return {m[2]: m[1] for m in re.finditer(r"^([0-9a-f]+) \w _(\S+)", out, re.M)}
    out = readelf("-sW", path)
    return {m[3]: (m[1], m[2]) for m in re.finditer(r": ([0-9a-f]+) +(\d+) (?:FUNC|NOTYPE|IFUNC) .* ([^\s@]+)", out)}


def clean(name):
    return os.path.normpath(name) if name else ""


def theirs(o):
    return [(f["FunctionName"], clean(f["FileName"]), f["Line"], f["Column"], f.get("Discriminator", 0), f["StartLine"]) for f in o.get("Symbol", [])]


def ours(o):
    return [(f["linkage"] or "", clean(f["file"]), f["line"], f["column"], f["discriminator"], f["declared"]) for f in o["frames"]]


def compare(tool, path, count, llvm):
    text = "".join(f"0x{a:x}\n" for a in addresses(path, count))
    a = [json.loads(l) for l in run([tool, "--json", path], text).splitlines()]
    b = [json.loads(l) for l in run([llvm, "--output-style=JSON", "--no-demangle", f"--obj={path}"], text).splitlines()]
    assert len(a) == len(b), (len(a), len(b))
    differ = Counter()
    first = {}
    known = beyond = 0
    ends = sizeless(path)
    place = aliases(path)
    separate = "debug_info" not in readelf("-SW", path)
    for x, y in zip(a, b):
        p, q = ours(x), theirs(y)
        if p and x["symbol"]:
            same = q and place.get(q[-1][0]) == place.get(x["symbol"], ())
            # It does not look for symbols in a separate debug file, whose local names are others.
            # Without one it says the entry's name, or nothing.
            same = same or (q and separate and q[-1][0] in (p[-1][0], ""))
            if q and separate and (at := place.get(q[-1][0])):
                same = same or int(at[0], 16) <= int(x["address"], 16) < int(at[0], 16) + int(at[1])
            p[-1] = (q[-1][0] if same else x["symbol"].split("@")[0],) + p[-1][1:]
        if p and q and p[-1][1:4] == ("", 0, 0) and q[-1][2:4] == (0, 0):
            q[-1] = (q[-1][0], "") + q[-1][2:]
        # Without debugging information llvm-symbolizer makes a frame of the symbol.
        if len(q) == 1 and q[0][2] == 0 and not p:
            if (x["symbol"] or "") == q[0][0] or (x["symbol"] and place.get(x["symbol"]) == place.get(q[0][0])):
                continue
            if x["symbol"] is None and int(x["address"], 16) >= ends.get(q[0][0], 1 << 64):
                beyond += 1
                continue
            kind = "symbol"
        elif p == q:
            known += 1
            continue
        elif len(p) != len(q):
            kind = "depth"
        else:
            i = next(i for i in range(len(p)) if p[i] != q[i])
            kind = ("function", "file", "line", "column", "discriminator", "declared")[next(j for j in range(6) if p[i][j] != q[i][j])]
        differ[kind] += 1
        first.setdefault(kind, (x["address"], x["symbol"], p, q))
    return path, len(a), known, beyond, differ, first


def main():
    p = argparse.ArgumentParser()
    p.add_argument("tool")
    p.add_argument("files", nargs="+")
    p.add_argument("-n", type=int, default=20000)
    p.add_argument("-v", action="store_true")
    p.add_argument("--llvm", default="llvm-symbolizer")
    o = p.parse_args()
    total = same = 0
    with ThreadPoolExecutor(os.cpu_count()) as pool:
        for path, n, known, beyond, differ, first in pool.map(lambda f: compare(o.tool, f, o.n, o.llvm), o.files):
            total += n
            same += n - sum(differ.values())
            print(f"{os.path.basename(path)}: {n} addresses, {known} with lines, {beyond} beyond, differences: {dict(differ) or 'none'}")
            if o.v:
                for kind, (at, symbol, a, b) in first.items():
                    print(f"  {kind} at {at} in {symbol}\n    zsym {a}\n    llvm {b}")
    print(f"{same} of {total} the same")
    return same != total


if __name__ == "__main__":
    sys.exit(main())
