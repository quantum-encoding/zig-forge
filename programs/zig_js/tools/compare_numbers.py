#!/usr/bin/env python3
"""Compare Number formatting and parsing with Node.

    python3 -I tools/compare_numbers.py <zig-js-run> [values per seed] [seeds]

Prints every kind of difference and exits 1 if there is any.
"""
import os, subprocess, sys, tempfile

exe = os.path.abspath(sys.argv[1])
count = sys.argv[2] if len(sys.argv) > 2 else "2000"
seeds = int(sys.argv[3]) if len(sys.argv) > 3 else 4
src = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "numbers.js")).read()
names = "toString toFixed toExponential toExponential() toPrecision toPrecision(80..100) toString(radix) roundtrip parseFloat Number(prefix) fround".split()
total, bad = 0, {}
for seed in range(1, seeds + 1):
    text = src.replace("SEED", str(seed * 7919)).replace("COUNT", count)
    with tempfile.NamedTemporaryFile("w", suffix=".js") as f:
        f.write(text)
        f.flush()
        # The runner prints a string completion value on stderr.
        ours = subprocess.run([exe, f.name], capture_output=True, text=True, timeout=300)
        code = "const fs=require('fs');process.stdout.write((0,eval)(fs.readFileSync(process.argv[1],'utf8')))"
        node = subprocess.run(["node", "-e", code, f.name], capture_output=True, text=True, timeout=300, check=True)
    a, b = ours.stderr.rstrip("\n").split("\n"), node.stdout.split("\n")
    if ours.returncode or len(a) != len(b):
        sys.exit("runner failed: %s" % ours.stderr[:400])
    for x, y in zip(a, b):
        for name, p, q in zip(names, x.split(" "), y.split(" ")):
            total += 1
            if p != q:
                bad.setdefault(name, []).append((y.split(" ")[0], p, q))
print("%d results compared with Node %s: %d differ" % (total, subprocess.check_output(["node", "--version"], text=True).strip(), sum(map(len, bad.values()))))
for name, rows in bad.items():
    print(" ", name, len(rows), "e.g. value %s: ours %s, node %s" % rows[0])
sys.exit(1 if bad else 0)
