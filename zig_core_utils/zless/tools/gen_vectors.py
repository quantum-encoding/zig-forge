#!/usr/bin/env python3
"""Write src/testdata/less.txt: keys typed into less and the screens it showed.

    gen_vectors.py [LESS]

Each session: "SESSION rows options file-length", the file, then for each key "KEY hex
rows" and that many rows of the screen, with {attributes|text|} as test/screen.py has it.
"""
import os, random, shutil, subprocess, sys, tempfile

here = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(here, "../test"))
import compare_less as c


def main():
    less = sys.argv[1] if len(sys.argv) > 1 else shutil.which("less")
    zless = os.path.join(here, "../zig-out/bin/zless")
    version = subprocess.run([less, "--version"], stdout=subprocess.PIPE, env={}).stdout.decode().split("\n")[0]
    others = 0
    out, n, seed = ["# %s; written by tools/gen_vectors.py" % version], 0, 0
    while n < 60:
        seed += 1
        with tempfile.TemporaryDirectory() as d:
            case = c.make(random.Random("vector %d" % seed), d)
            args, keys, rows, cols, piped = case
            data = open(os.path.join(d, "f0"), "rb").read()
            if "f1" in args or len(data) > 6000 or len(keys) < 3 or rows > 11 or any("!" in k for k in keys) or "-s" in args:
                continue
            want = c.screens(less, case, d)[0]
            if any(not isinstance(x, list) for x in want):
                continue
        # Half of them have to show something that a search found.
        found = any("s|" in y for x, k in zip(want[1:], keys) if k[0] in "/?nN23" for y in x[:-1])
        if not found and others >= 30:
            continue
        others += not found
        n += 1
        out.append("SESSION %d %s %d" % (rows, ",".join(a for a in args if a not in ("-f", "f0")) or "-", len(data)))
        out.append(data.hex())
        for k, screen in zip([""] + keys, want):
            s = c.level(screen)
            out.append("KEY %s %d" % (k.encode().hex() or "-", len(s)))
            out += s
    os.makedirs(os.path.join(here, "../src/testdata"), exist_ok=True)
    with open(os.path.join(here, "../src/testdata/less.txt"), "w") as f:
        f.write("\n".join(out) + "\n")


main()
