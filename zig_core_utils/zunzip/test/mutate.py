#!/usr/bin/env python3
"""Break one rule at a time, run the tests, record what turned red.

    python3 -I test/mutate.py ZIG TOOL [id ...]        # from zig_core_utils/zunzip

Works on copies of zig_core_utils below $TMPDIR, two at a time, so the tree here is never
touched. TOOL/test/mutations.json is a list of objects: id, what (the rule that is broken),
file (in TOOL), find (exactly once in the file), replace, and suite: a step of TOOL's
build.zig, "test" if left out. A mutation that does not compile is invalid, not caught.
Prints a Markdown table in the order of the list. Exit 1 if any survived or was invalid.
"""
import json, os, queue, re, shutil, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor

ZIG, TOOL, ONLY = os.path.abspath(sys.argv[1]), sys.argv[2], sys.argv[3:]
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
WORKERS = 2
OURS = ["zunzip", "zzip", "zdmesg", "zmount", "zumount", "zuseradd", "zuserdel", "zusermod", "zgroupadd"]


def attempt(m, trees):
    tree = trees.get()
    path = os.path.join(tree, TOOL, m["file"])
    text = open(path).read()
    where = f"| {m['id']}: {m['what']} | `{m['file']}` | {m.get('suite', 'test')} |"
    try:
        if text.count(m["find"]) != 1:
            return False, f"{where} INVALID: found {text.count(m['find'])} times | |"
        open(path, "w").write(text.replace(m["find"], m["replace"]))
        p = subprocess.run([ZIG, "build", "-j1", "--cache-dir", tree + "/cache", m.get("suite", "test")],
                           cwd=os.path.join(tree, TOOL), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    finally:
        open(path, "w").write(text)
        trees.put(tree)
    out = p.stdout.decode(errors="replace")
    red = [r.split("test.")[-1] for r in re.findall(r"^error: '(.*)' (?:failed|leaked|terminated|timed)", out, re.M)]
    red += re.findall(r"^FAIL (.*?)(?: [\[\({].*)?$", out, re.M)
    if re.search(r"compilation errors", out):
        return False, f"{where} INVALID: does not compile | |"
    if p.returncode == 0:
        return False, f"{where} SURVIVED | |"
    names = "; ".join(dict.fromkeys(red)).replace("|", "\\|")
    return True, f"{where} red | {names[:160]}{'…' if len(names) > 160 else ''} |"


mutations = [m for m in json.load(open(os.path.join(ROOT, TOOL, "test", "mutations.json"))) if not ONLY or m["id"] in ONLY]
top = tempfile.mkdtemp(prefix="mutate-")
try:
    trees = queue.Queue()
    for i in range(min(WORKERS, len(mutations))):
        t = f"{top}/{i}"
        for d in ["lib"] + OURS:
            if os.path.isdir(os.path.join(ROOT, d)):
                shutil.copytree(os.path.join(ROOT, d), f"{t}/{d}", ignore=shutil.ignore_patterns(".zig-cache", "zig-out"))
        trees.put(t)
    with ThreadPoolExecutor(WORKERS) as ex:
        results = list(ex.map(lambda m: attempt(m, trees), mutations))
finally:
    shutil.rmtree(top, ignore_errors=True)
print("| mutation | file | suite | result | red |\n|---|---|---|---|---|")
for _, line in results:
    print(line)
sys.exit(0 if all(ok for ok, _ in results) else 1)
