#!/usr/bin/env python3
"""Runs zsat on DIMACS files, beside another solver, and has every answer checked by others.

    compare.py ZSAT FILE_OR_FOLDER... [--reference CADICAL] [--cake CAKE_LPR]
               [--lrat-check LRAT_CHECK] [--drat-trim DRAT_TRIM]
               [--timeout SECONDS] [--jobs N] [--args "..."]

A model is evaluated here. A refutation is written as a file and given to every checker named.
Prints one line for each file that is wrong or without an answer, then totals. The exit
status is 1 when anything was wrong.
"""
import argparse, concurrent.futures, os, shlex, subprocess, sys, tempfile, time


def run(cmd, timeout):
    start = time.monotonic()
    try:
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout)
        return p.returncode, p.stdout.decode(errors="replace"), time.monotonic() - start
    except subprocess.TimeoutExpired:
        return None, "", time.monotonic() - start


def model_holds(path, out):
    true = {int(x) for l in out.splitlines() if l.startswith("v") for x in l[1:].split()}
    clause, header = [], False
    with open(path) as f:
        for line in f:
            if line[0] == "%":
                break
            if line[0] in "cp":
                header = header or line[0] == "p"
                continue
            for x in map(int, line.split()):
                if x:
                    clause.append(x)
                elif not any(l in true for l in clause):
                    return False
                else:
                    clause = []
    return header and not any(-x in true for x in true if x)


def one(path, o):
    wrong = []
    with tempfile.TemporaryDirectory(prefix="zsat-compare-") as d:
        lrat, drat = os.path.join(d, "p.lrat"), os.path.join(d, "p.drat")
        extra = shlex.split(o.args)
        code, out, took = run([o.zsat, *extra, "--lrat", lrat, path], o.timeout)
        answer = {10: "sat", 20: "unsat", 0: "unknown", None: "timeout"}.get(code, "error")
        if answer == "error":
            wrong.append(f"exit {code}: {out[-200:]!r}")
        if answer == "sat" and not model_holds(path, out):
            wrong.append("the model does not satisfy the formula")
        if answer == "unsat":
            for tool in filter(None, [o.cake, o.lrat_check]):
                _, text, _ = run([tool, path, lrat], 20 * o.timeout)
                if "VERIFIED" not in text or "NOT VERIFIED" in text:
                    wrong.append(f"{os.path.basename(tool)}: {text[-200:]!r}")
            if o.drat_trim:
                run([o.zsat, *extra, "--no-check", "--drat", drat, path], 2 * o.timeout)
                _, text, _ = run([o.drat_trim, path, drat, "-t", str(20 * o.timeout)], 20 * o.timeout)
                if "s VERIFIED" not in text:
                    wrong.append(f"drat-trim: {text[-200:]!r}")
        other, other_took = None, 0
        if o.reference:
            code, _, other_took = run([o.reference, "-q", "-n", path], o.timeout)
            other = {10: "sat", 20: "unsat"}.get(code)
            if other and answer in ("sat", "unsat") and other != answer:
                wrong.append(f"the reference says {other}, zsat {answer}")
    return path, answer, took, other, other_took, wrong


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("zsat")
    p.add_argument("paths", nargs="+")
    for x in ("--reference", "--cake", "--lrat-check", "--drat-trim"):
        p.add_argument(x)
    p.add_argument("--timeout", type=float, default=20)
    p.add_argument("--jobs", type=int, default=4)
    p.add_argument("--args", default="")
    p.add_argument("-v", "--verbose", action="store_true")
    o = p.parse_args()
    files = []
    for x in o.paths:
        if os.path.isdir(x):
            files += sorted(os.path.join(r, f) for r, _, fs in os.walk(x) for f in fs if f.endswith(".cnf"))
        else:
            files.append(x)
    count, bad, ours, theirs, solved = {}, 0, 0.0, 0.0, 0
    with concurrent.futures.ThreadPoolExecutor(o.jobs) as pool:
        for path, answer, took, other, other_took, wrong in pool.map(lambda f: one(f, o), files):
            count[answer] = count.get(answer, 0) + 1
            bad += bool(wrong)
            ours, theirs, solved = ours + took, theirs + other_took, solved + (other is not None)
            if wrong or answer in ("timeout", "unknown", "error") or o.verbose:
                print(f"{path}: {answer} {took:.2f} s, reference {other} {other_took:.2f} s", *wrong, sep="\n    ", flush=True)
    print(f"{len(files)} files, {count}, {bad} wrong; {ours:.1f} s" + (f"; reference solved {solved} in {theirs:.1f} s" if o.reference else ""))
    return bad != 0 or not files


sys.exit(main())
