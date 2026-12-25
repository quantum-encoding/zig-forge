#!/usr/bin/env python3
"""Compares the optima of `zsat --maxsat` with those of RC2 (PySAT) on random problems.

    compare_maxsat.py ZSAT [COUNT [SEED]]

Needs the package python-sat. Problems are written in both forms of WCNF. Exit status 1 when
an answer differs or a model does not cost what is said.
"""
import random, subprocess, sys, time
from pysat.examples.rc2 import RC2
from pysat.formula import WCNF

zsat, count = sys.argv[1], int(sys.argv[2]) if len(sys.argv) > 2 else 200
seed = int(sys.argv[3]) if len(sys.argv) > 3 else 0
wrong = unsat = 0
seconds = [0.0, 0.0]
for n in range(seed, seed + count):
    r = random.Random(n)
    nv = r.randint(15, 40)
    clause = lambda k: [r.choice((-1, 1)) * v for v in r.sample(range(1, nv + 1), k)]
    hard = [clause(3) for _ in range(int(nv * r.uniform(1, 4.4)))]
    top = r.choice((1, 5, 1000, 1 << 33))
    soft = [(r.randint(1, top), clause(r.choice((1, 1, 2, 3)))) for _ in range(r.randint(5, nv))]
    w = WCNF()
    for c in hard:
        w.append(c)
    for x, c in soft:
        w.append(c, weight=x)
    start = time.monotonic()
    with RC2(w) as solver:
        expected = solver.cost if solver.compute() is not None else None
    seconds[1] += time.monotonic() - start
    if n % 2:
        text = "".join("h " + " ".join(map(str, c)) + " 0\n" for c in hard)
        text += "".join(f"{x} " + " ".join(map(str, c)) + " 0\n" for x, c in soft)
    else:
        total = sum(x for x, _ in soft) + 1
        text = f"p wcnf {nv} {len(hard) + len(soft)} {total}\n"
        text += "".join(f"{total} " + " ".join(map(str, c)) + " 0\n" for c in hard)
        text += "".join(f"{x} " + " ".join(map(str, c)) + " 0\n" for x, c in soft)
    start = time.monotonic()
    out = subprocess.run([zsat, "--maxsat"], input=text, capture_output=True, text=True)
    seconds[0] += time.monotonic() - start
    lines = out.stdout.splitlines()
    if expected is None:
        unsat += 1
        good = out.returncode == 20 and "s UNSATISFIABLE" in lines
    else:
        costs = [int(l[2:]) for l in lines if l.startswith("o ")]
        model = {int(x) for l in lines if l.startswith("v") for x in l[1:].split()}
        # A variable that is not printed is in no clause.
        holds = lambda c: any(l in model for l in c)
        paid = sum(x for x, c in soft if not holds(c))
        good = out.returncode == 30 and costs[-1:] == [expected] and paid == expected and all(map(holds, hard))
    if not good:
        wrong += 1
        print(f"seed {n}: expected {expected}, exit {out.returncode}: {out.stdout[:80]!r} {out.stderr[:200]}")
print(f"{count} problems, {unsat} without a model, {wrong} wrong; zsat {seconds[0]:.1f} s, RC2 {seconds[1]:.1f} s")
sys.exit(wrong != 0)
