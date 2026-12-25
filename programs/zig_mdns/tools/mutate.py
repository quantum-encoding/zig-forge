#!/usr/bin/env python3
"""Break one rule at a time and record which tests turn red.

    python3 -I tools/mutate.py <zig> <scratch dir> [mutation-id ...]

Each mutation replaces one exact snippet (it must occur once) in a copy of src/ under the
scratch dir, so the working tree is never touched. Four run at a time, one compiler job each.
A mutation that does not compile is a fault of this list, not a catch. Prints the table for
MUTATIONS.md; exit 1 if one survived or did not compile.
"""
import concurrent.futures as cf
import os
import re
import shutil
import subprocess
import sys
import threading

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(HERE, "tools"))
from mutations import MUTATIONS  # noqa: E402

args = sys.argv[1:]
zig, scratch, only = os.path.abspath(os.path.expanduser(args[0])), os.path.abspath(args[1]), set(args[2:])
os.makedirs(scratch, exist_ok=True)
shutil.copytree(os.path.join(HERE, "../zig_dns_server/src"), os.path.join(scratch, "zig_dns_server/src"), dirs_exist_ok=True)
slots = threading.local()
counter = iter(range(100))
lock = threading.Lock()


def slot():
    if not hasattr(slots, "dir"):
        with lock:
            slots.dir = os.path.join(scratch, f"w{next(counter)}")
        os.makedirs(slots.dir, exist_ok=True)
        for name in ("build.zig", "build.zig.zon"):
            shutil.copy(os.path.join(HERE, name), slots.dir)
        for name in ("src", "vectors", "tools"):
            shutil.copytree(os.path.join(HERE, name), os.path.join(slots.dir, name), dirs_exist_ok=True)
    return slots.dir


def run(m):
    d = slot()
    path = os.path.join(HERE, "src", m[1])
    source = open(path).read()
    if source.count(m[3]) != 1:
        return m, "bad snippet", [f"occurs {source.count(m[3])} times"]
    target = os.path.join(d, "src", m[1])
    with open(target, "w") as f:
        f.write(source.replace(m[3], m[4]))
    try:
        p = subprocess.run([zig, "build", "suite", "-j1"], cwd=d, capture_output=True, text=True, timeout=120)
        out = p.stderr + p.stdout
    except subprocess.TimeoutExpired:
        return m, "red", ["(hung: timed out)"]
    finally:
        shutil.copy(path, target)
    if p.returncode == 0:
        return m, "SURVIVED", []
    red = sorted(set(re.findall(r"error: '[\w.]*?test\.(.+?)' (?:failed|terminated|leaked|logged|exceeded)", out)))
    if red:
        return m, "red", red
    if re.search(r"terminated|panic", out) and "compilation errors" not in out:
        return m, "red", ["(crashed)"]
    return m, "DOES NOT COMPILE", [out[-600:]]


todo = [m for m in MUTATIONS if not only or m[0] in only]
bad = 0
print("| mutation | file | result | tests red |\n|---|---|---|---|")
with cf.ThreadPoolExecutor(4) as pool:
    for m, result, red in pool.map(run, todo):
        bad += result != "red"
        print(f"| `{m[0]}`: {m[2]} | `src/{m[1]}` | {result} | {len(red)}: {'; '.join(red)} |", flush=True)
print(f"\n{len(todo)} mutations, {len(todo) - bad} red, {bad} not.")
sys.exit(bad != 0)
