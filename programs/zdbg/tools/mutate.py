#!/usr/bin/env python3
"""Breaks the code in one place at a time and says which tests notice:
mutate.py ZIG WORKDIR [JOBS [PATTERN]]. WORKDIR has to be new. What only runs with a process
under it is tried with check-live.py, on Linux.

The changes are in mutations.txt: file, text and new text, separated by " ==> "."""
import concurrent.futures as cf
import os
import platform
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
# The quicker one where it is complete.
BACKEND = ["-fno-llvm"] if platform.machine() == "x86_64" else ["-fllvm"]
RUNS = [
    [*DEPS, "-Mroot=src/root.zig", *SIBLINGS],
    ["--dep", "zdbg", "--dep", "exercise", "--dep", "guard", "--dep", "data", "-Mroot=tests/anchors.zig", *DEPS, "-Mzdbg=src/root.zig",
     "--dep", "zdbg", "-Mexercise=tools/exercise.zig", "-Mguard=../zig_zstd/tools/guard.zig", "-Mdata=tests/data/data.zig", *SIBLINGS],
    ["--dep", "zdbg", "-Mroot=src/files.zig", *DEPS, "-Mzdbg=src/root.zig", *SIBLINGS],
]
LIVE = {"Live": ["new_processes", "let_go", "first_thread_gone"]}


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
    open(path, "w").write(before.replace(old, new) if old else before)
    noticed = []
    if name in LIVE:
        c = subprocess.run([zig, "build", "-Doptimize=ReleaseSafe", "--cache-dir", local.dir + "/.zig-cache"], cwd=local.dir, capture_output=True, text=True)
        if c.returncode:
            noticed.append("DOES NOT COMPILE " + c.stderr[:300].replace("\n", " "))
        else:
            r = subprocess.run([sys.executable, "tools/check-live.py", "zig-out/bin/zdbg", local.dir + "/live", *LIVE[name]], cwd=local.dir, capture_output=True, text=True)
            noticed += ["check-live: " + x for x in re.findall(r"^FAIL (\w+)", r.stdout, re.M)]
    for i, run in enumerate(RUNS if name not in LIVE else []):
        exe = f"{local.dir}/test{i}"
        c = subprocess.run([zig, "test", "-Osafe", "-lc", *BACKEND, *run, "--test-no-exec", "-femit-bin=" + exe, "--cache-dir", local.dir + "/.zig-cache"], cwd=local.dir, capture_output=True, text=True)
        if c.returncode:
            noticed.append("DOES NOT COMPILE " + c.stderr[:300].replace("\n", " "))
            break
        try:
            r = subprocess.run([exe], cwd=local.dir, capture_output=True, text=True, timeout=60)
        except subprocess.TimeoutExpired:
            noticed.append("endless")
            break
        out = r.stdout + r.stderr
        if r.returncode == 0:
            continue
        noticed += dict.fromkeys(re.findall(r"^\d+/\d+ \w+\.test\.(.*?)\.\.\.(?!OK)", out, re.M)) or ["crash"]
        break
    open(path, "w").write(before)
    return name, line, old, new, "; ".join(noticed)


os.mkdir(work)
# Without a change nothing may fail, or everything would count as noticed.
todo = [m for m in changes() if pattern.search(f"{m[0]}:{m[1]} {m[2]}")]
survived = 0
for name in {"Live" if m[0] in LIVE else "bytes" for m in todo}:
    if by := attempt((name, 0, "", ""))[4]:
        sys.exit("the tests fail without a change: " + by)
with cf.ThreadPoolExecutor(jobs) as pool:
    for name, line, old, new, by in pool.map(attempt, todo):
        survived += not by
        print(f"| `{name}:{line}` | `{old}` → `{new}` | {by or 'NOT NOTICED'} |", flush=True)
print(f"{len(todo)} changes, {survived} not noticed")
