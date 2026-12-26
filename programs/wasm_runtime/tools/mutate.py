#!/usr/bin/env python3
"""Breaks the source one check at a time and runs the tests, which must fail.

mutate.py ZIG WORKDIR [-j N] [-k TEXT] [-o MUTATIONS.md]
tools/mutations.json holds {"file", "what", "old", "new"}; `old` must occur once.
"""
import argparse, concurrent.futures as cf, json, pathlib, queue, shutil, subprocess, sys

HERE = pathlib.Path(__file__).resolve().parent.parent
p = argparse.ArgumentParser()
p.add_argument("zig"); p.add_argument("work"); p.add_argument("-j", type=int, default=4)
p.add_argument("-k", default=""); p.add_argument("-o")
a = p.parse_args()
work = pathlib.Path(a.work)
mutations = [m for m in json.loads((HERE / "tools/mutations.json").read_text()) if a.k in m["file"] + m["what"]]


def tree(i):
    t = work / f"t{i}" / HERE.name
    shutil.copytree(HERE, t, ignore=shutil.ignore_patterns(".zig-cache", "zig-out"), dirs_exist_ok=True)
    for other in HERE.parent.iterdir():
        link = t.parent / other.name
        if not link.exists():
            link.symlink_to(other)
    return t


def test(t):
    """ok, red, or what went wrong instead"""
    try:
        r = subprocess.run([a.zig, "build", "test", "--summary", "all"], cwd=t, capture_output=True, text=True, errors="replace", timeout=120)
    except subprocess.TimeoutExpired:
        return "red (does not end)"
    if r.returncode == 0:
        return "ok"
    if "compilation errors" in r.stderr and "test pass" not in r.stderr:
        return "does not compile: " + next(l for l in r.stderr.splitlines() if "error:" in l)
    return "red"


trees = queue.Queue()
for i in range(a.j):
    trees.put(tree(i))
t = trees.get()
base = test(t)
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
        return test(t)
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
    rows.append(f"| `{m['file']}` | {m['what']} | {r} |")
print(f"{len(rows) - bad} of {len(rows)} caught")
if a.o:
    pathlib.Path(a.o).write_text("# Mutations\n\nEach row breaks one check in the source; `red` means that `zig build test` then fails. "
        "Made by `tools/mutate.py` from `tools/mutations.json`, whose entries have the exact edits.\n\n"
        "| File | Broken | Result |\n|---|---|---|\n" + "\n".join(rows) + "\n")
sys.exit(bad != 0)
