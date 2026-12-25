#!/usr/bin/env python3
"""Breaks the source one check at a time and runs the tests, which must fail.

mutate.py ZIG WORKDIR [-j N] [-k TEXT] [-o MUTATIONS.md] [--openssh PREFIX]
tools/mutations.json holds {"file", "what", "old", "new", "tests"}; `old` must occur once.
A test is a suite of build.zig, or `interop:TEXT` for tools/interop.py -k TEXT, which needs OpenSSH.
"""
import argparse, concurrent.futures as cf, json, pathlib, queue, shutil, subprocess, sys

HERE = pathlib.Path(__file__).resolve().parent.parent
p = argparse.ArgumentParser()
p.add_argument("zig"); p.add_argument("work"); p.add_argument("-j", type=int, default=4)
p.add_argument("-k", default=""); p.add_argument("-o"); p.add_argument("--openssh")
a = p.parse_args()
work = pathlib.Path(a.work)
mutations = [m for m in json.loads((HERE / "tools/mutations.json").read_text()) if a.k in m["file"] + m["what"]]


def tree(i):
    t = work / f"t{i}"
    skip = shutil.ignore_patterns(".zig-cache", "zig-out")
    shutil.copytree(HERE, t / "zig_ssh", ignore=skip, dirs_exist_ok=True)
    shutil.copytree(HERE.parent / "zig-quantum-encryption/src", t / "zig-quantum-encryption/src", dirs_exist_ok=True)
    return t / "zig_ssh"


def test(t, steps):
    """ok, red, or what went wrong instead"""
    suites = ["test-" + s for s in steps if not s.startswith("interop:")]
    for s in steps:
        if s.startswith("interop:"):
            r = subprocess.run([a.zig, "build", "--summary", "all"], cwd=t, capture_output=True, text=True, timeout=120)
            if r.returncode:
                return "does not compile: " + next(l for l in r.stderr.splitlines() if "error:" in l)
            if subprocess.run([sys.executable, "tools/interop.py", "zig-out/bin", a.openssh, "-k", s[8:]], cwd=t, capture_output=True, timeout=240).returncode:
                return "red"
    if not suites:
        return "ok"
    try:
        r = subprocess.run([a.zig, "build", *suites, "-Dtest-optimize=debug", "--summary", "all"], cwd=t, capture_output=True, text=True, timeout=120)
    except subprocess.TimeoutExpired:
        return "red (does not end)"
    if r.returncode == 0:
        return "ok"
    if "compilation errors" in r.stderr:
        return "does not compile: " + next(l for l in r.stderr.splitlines() if "error:" in l)
    return "red"


if not a.openssh and any(s.startswith("interop:") for m in mutations for s in m["tests"]):
    sys.exit("some of these need --openssh PREFIX")
trees = queue.Queue()
for i in range(a.j):
    trees.put(tree(i))
t = trees.get()
base = test(t, sorted({s for m in mutations for s in m["tests"]}))
trees.put(t)
if base != "ok":
    sys.exit(f"the tests fail without a mutation: {base}")


def one(m):
    text = (HERE / m["file"]).read_text()
    if text.count(m["old"]) != 1:
        return f"`old` occurs {text.count(m['old'])} times"
    t = trees.get()
    try:
        (t / m["file"]).write_text(text.replace(m["old"], m["new"]))
        return test(t, m["tests"])
    finally:
        (t / m["file"]).write_text(text)
        trees.put(t)


with cf.ThreadPoolExecutor(a.j) as pool:
    results = list(pool.map(one, mutations))
bad = 0
rows = []
for m, r in zip(mutations, results):
    if not r.startswith("red"):
        bad += 1
        print(f"NOT CAUGHT {m['file']}: {m['what']}: {r}", flush=True)
    rows.append(f"| `{m['file']}` | {m['what']} | {', '.join(m['tests'])} | {r} |")
print(f"{len(rows) - bad} of {len(rows)} caught")
if a.o:
    pathlib.Path(a.o).write_text("# Mutations\n\nEach row breaks one check in the source; `red` means that the named tests then fail. "
        "Made by `tools/mutate.py` from `tools/mutations.json`, whose entries have the exact edits.\n\n"
        "| File | Broken | Tests | Result |\n|---|---|---|---|\n" + "\n".join(rows) + "\n")
sys.exit(bad != 0)
