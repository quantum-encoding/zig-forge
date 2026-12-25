#!/usr/bin/env python3
"""Breaks the code in one place at a time and says which tests notice:
mutate.py ZIG WORKDIR [JOBS [PATTERN]]. WORKDIR has to be new.

The changes are in mutations.txt: file, text and new text, separated by " ==> "."""
import concurrent.futures as cf
import os
import re
import shutil
import subprocess
import sys
import threading

zig, work = sys.argv[1], os.path.abspath(sys.argv[2])
jobs = int(sys.argv[3]) if len(sys.argv) > 3 else 4
pattern = re.compile(sys.argv[4] if len(sys.argv) > 4 else "")
root = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
local = threading.local()
ids = iter(range(1000))

DEPS = ["--dep", "zig_inflate", "--dep", "zig_zstd"]
SIBLINGS = ["-Mzig_inflate=../zig_inflate/src/lib.zig", "-Mzig_zstd=../zig_zstd/src/root.zig"]
RUNS = [
    [*DEPS, "-Mroot=src/root.zig", *SIBLINGS],
    ["--dep", "zdbg", "--dep", "exercise", "--dep", "guard", "--dep", "data", "-Mroot=tests/anchors.zig", *DEPS, "-Mzdbg=src/root.zig",
     "--dep", "zdbg", "-Mexercise=tools/exercise.zig", "-Mguard=../zig_zstd/tools/guard.zig", "-Mdata=tests/data/data.zig", *SIBLINGS],
]


def changes():
    for l in open(root + "/tools/mutations.txt"):
        if not l.strip() or l[0] == "#":
            continue
        name, old, new = l.rstrip("\n").split(" ==> ")
        text = open(f"{root}/src/{name}.zig").read()
        assert text.count(old) == 1, (name, old, text.count(old))
        yield name, text.count("\n", 0, text.index(old)) + 1, old, new


def attempt(m):
    name, line, old, new = m
    if not hasattr(local, "dir"):
        top = f"{work}/{next(ids)}"
        local.dir = top + "/zdbg"
        shutil.copytree(root, local.dir, ignore=shutil.ignore_patterns(".zig-cache", "zig-out"))
        for x in ("zig_inflate", "zig_zstd"):
            os.symlink(os.path.abspath(f"{root}/../{x}"), f"{top}/{x}")
    path = f"{local.dir}/src/{name}.zig"
    before = open(path).read()
    open(path, "w").write(before.replace(old, new))
    noticed = []
    for run in RUNS:
        try:
            r = subprocess.run([zig, "test", "-Osafe", "-fno-llvm", "-lc", *run, "--cache-dir", local.dir + "/.zig-cache"], cwd=local.dir, capture_output=True, text=True, timeout=40)
        except subprocess.TimeoutExpired:
            noticed.append("endless")
            break
        out = r.stdout + r.stderr
        if r.returncode == 0:
            continue
        if not re.search(r"^\d+/\d+ ", out, re.M):
            noticed.append("DOES NOT COMPILE " + out[:300].replace("\n", " "))
            break
        noticed += dict.fromkeys(re.findall(r"^\d+/\d+ \w+\.test\.(.*?)\.\.\.(?!OK)", out, re.M)) or ["crash"]
        break
    open(path, "w").write(before)
    return name, line, old, new, "; ".join(noticed)


os.mkdir(work)
todo = [m for m in changes() if pattern.search(f"{m[0]}:{m[1]} {m[2]}")]
survived = 0
with cf.ThreadPoolExecutor(jobs) as pool:
    for name, line, old, new, by in pool.map(attempt, todo):
        survived += not by
        print(f"| `{name}:{line}` | `{old}` → `{new}` | {by or 'NOT NOTICED'} |", flush=True)
print(f"{len(todo)} changes, {survived} not noticed")
