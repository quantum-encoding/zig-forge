#!/usr/bin/env python3
"""Compare zig_js with other engines on programs built by tools/differ.js.

    python3 -I tools/differ.py <zig-js-run> <seconds> <first seed> <jobs> <engine> [engine ...]

<zig-js-run> may be quoted with a flag: "zig-out/bin/zig-js-run --stress".
An engine is `node` or a path to `qjs`. Prints each program on which zig_js differs from the
first engine, and counts those on which only a later one differs.
"""
import concurrent.futures, os, re, subprocess, sys, tempfile, time

exe, seconds, first, jobs, others = sys.argv[1], float(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]), sys.argv[5:]
text = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "differ.js")).read()
# A collection at every allocation makes the generator itself slow.
COUNT, LIMIT = (6, 90) if "--stress" in exe else (60, 10)
work = tempfile.mkdtemp(prefix="differ")


def lines(cmd):
    try:
        r = subprocess.run(cmd, capture_output=True, timeout=LIMIT)
    except subprocess.TimeoutExpired:
        return "TIMEOUT", []
    s = (r.stderr if cmd[0] == exe.split()[0] else r.stdout).decode("utf-8", "replace").rstrip("\n")
    return r.returncode, s.split("\n")


def one(seed):
    src = text.replace("@SEED@", str(seed)).replace("@COUNT@", str(COUNT))
    f = os.path.join(work, "%d.js" % seed)
    open(f, "w").write(src)
    g = f + ".out.js"
    open(g, "w").write(re.sub(r"^\(function", "var OUT = (function", src, count=1, flags=re.M) + ";(typeof print === 'function' ? print : console.log)(OUT)")
    rc, ours = lines(exe.split() + [f])
    found = []
    if rc == "TIMEOUT" and all(lines([o, g])[0] == "TIMEOUT" for o in others):
        return 0, 0, []
    if rc != 0:
        found.append((seed, "zig_js ended with %s: %s" % (rc, "\n".join(ours[-12:])), "", []))
    res = [lines([o, g])[1] for o in others]
    os.unlink(g)
    if not found:
        os.unlink(f)
        for i, line in enumerate(ours):
            mine, _, prog = line.partition("\t")
            theirs = [(r[i] if i < len(r) else "MISSING\t").partition("\t") for r in res]
            if any(x[2] != prog for x in theirs):
                found.append((seed, "the generator itself differs at line %d" % i, prog, [x[2][:300] for x in theirs]))
                break
            if any(x[0] != mine for x in theirs):
                found.append((seed, mine, prog, [x[0] for x in theirs]))
    return len(ours), "\n".join(ours).count("var res=/*site*/"), found


n = programs = sites = all_differ = some_differ = 0
start = time.time()
with concurrent.futures.ThreadPoolExecutor(jobs) as pool:
    seed = first
    while time.time() - start < seconds:
        for k, j, found in pool.map(one, range(seed, seed + jobs * 4)):
            programs += k
            sites += j
            for s, mine, prog, theirs in found:
                every = all(x != mine for x in theirs)
                all_differ += every
                some_differ += not every
                if theirs and theirs[0] == mine:
                    continue
                print("%s seed %d\n  program %s\n  zig_js  %s" % ("ALL " if every else "some", s, prog, mine))
                for o, x in zip(others, theirs):
                    print("  %-7s %s" % (os.path.basename(o), x))
        seed += jobs * 4
print("%d programs (%d run one property site over objects of one shape), seeds %d to %d: %d differ from every engine, %d from some" % (programs, sites, first, seed - 1, all_differ, some_differ))
