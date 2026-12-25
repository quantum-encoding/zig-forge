#!/usr/bin/env python3
"""Time fixed-work scripts in several engines.

    python3 -I tools/bench/bench.py [--octane DIR] [--runs N] [--only NAME,...] <engine> [engine ...]

An engine is the path of zig-js-run or qjs. Every engine runs the same work in a fresh process;
runs alternate between engines and the smallest user time counts. Prints milliseconds, the
ratio of each engine to the last one, and the geometric mean of the ratios.
"""
import argparse, math, os, re, resource, subprocess, sys, tempfile

ap = argparse.ArgumentParser()
ap.add_argument("--octane")
ap.add_argument("--runs", type=int, default=3)
ap.add_argument("--only", default="")
ap.add_argument("engines", nargs="+")
a = ap.parse_args()
here = os.path.dirname(os.path.abspath(__file__))
# Octane suites and how often each of their benchmarks runs.
OCTANE = {"richards": 60, "deltablue": 40, "crypto": 1, "raytrace": 8, "earley-boyer": 1, "regexp": 1, "splay": 250, "navier-stokes": 2}
SHIM = """var performance = { now: function () { return 0 } };
Math.random = (function () { var seed = 49734321; return function () { // As in Octane's base.js.
  seed = ((seed + 0x7ed55d16) + (seed << 12)) & 0xffffffff; seed = ((seed ^ 0xc761c23c) ^ (seed >>> 19)) & 0xffffffff;
  seed = ((seed + 0x165667b1) + (seed << 5)) & 0xffffffff; seed = ((seed + 0xd3a2646c) ^ (seed << 9)) & 0xffffffff;
  seed = ((seed + 0xfd7046c5) + (seed << 3)) & 0xffffffff; seed = ((seed ^ 0xb55a4f09) ^ (seed >>> 16)) & 0xffffffff;
  return (seed & 0xfffffff) / 0x10000000; }; })();
function Benchmark(name, warm, det, a, b, c, d, rms, min) { if (typeof a != 'function') { a = b; b = c; c = d; } this.run = a; this.up = b; this.down = c; }
function BenchmarkSuite(name, ref, list) { SUITE = list; }
"""
DRIVE = """;for (var qi = 0; qi < SUITE.length; qi++) { var qb = SUITE[qi]; if (qb.up) qb.up(); for (var qj = 0; qj < %d; qj++) qb.run(); if (qb.down) qb.down(); } 'done'"""

work = tempfile.mkdtemp(prefix="bench")
jobs = []
kernels = open(os.path.join(here, "kernels.js")).read()
for name in re.findall(r"^  (\w+): function", kernels, re.M):
    jobs.append((name, kernels + "String(K.%s())" % name))
if a.octane:
    for name, n in OCTANE.items():
        jobs.append(("octane:" + name, SHIM + open(os.path.join(a.octane, name + ".js")).read() + DRIVE % n))
only = [x for x in a.only.split(",") if x]
jobs = [j for j in jobs if not only or j[0] in only]


def once(engine, path):
    before = resource.getrusage(resource.RUSAGE_CHILDREN).ru_utime
    r = subprocess.run([engine, path], capture_output=True, text=True, timeout=300)
    t = resource.getrusage(resource.RUSAGE_CHILDREN).ru_utime - before
    bad = r.returncode or re.search(r"Error|OutOfMemory|Throw|Terminated", r.stderr + r.stdout)
    return None if bad else t * 1000, (r.stderr + r.stdout)[:300]


logs = [[] for _ in a.engines]
print("| script | " + " | ".join("%s ms" % os.path.basename(e) for e in a.engines) + " | ratio |\n|---|" + "---:|" * (len(a.engines) + 1))
for name, src in jobs:
    p = os.path.join(work, name.replace(":", "_") + ".js")
    open(p, "w").write(src)
    best, note = [None] * len(a.engines), ""
    for _ in range(a.runs):
        for i, e in enumerate(a.engines):
            t, out = once(e, p)
            if t is None:
                note = " %s: %s" % (os.path.basename(e), out.strip().replace("\n", " ")[:120])
            elif best[i] is None or t < best[i]:
                best[i] = t
    ratios = [b / best[-1] if b and best[-1] else None for b in best[:-1]]
    for l, r in zip(logs, ratios):
        if r:
            l.append(math.log(r))
    print("| %s | %s | %s |%s" % (name, " | ".join("%.0f" % b if b is not None else "-" for b in best), " ".join("%.2f" % r if r else "-" for r in ratios), note), flush=True)
print("geometric mean of ratios: " + " ".join("%.2f" % math.exp(sum(l) / len(l)) for l in logs[:-1] if l))
