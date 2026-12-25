#!/usr/bin/env python3
"""Breaks one check at a time and runs the tests, which must then fail. Usage:
mutate.py ZIG WORKDIR [SHARD/SHARDS [ENTRIES]]
Prints a table row for each entry, by default those of tools/mutations.txt."""
import os, re, shutil, subprocess, sys

zig, work = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
shard, shards = map(int, sys.argv[3].split("/")) if len(sys.argv) > 3 else (0, 1)
here = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
entries = [l.rstrip("\n").replace("\\n", "\n").split(" ==> ") for l in open(sys.argv[4] if len(sys.argv) > 4 else f"{here}/tools/mutations.txt") if " ==> " in l]
tree = f"{work}/{shard}"
os.makedirs(tree, exist_ok=True)
env = dict(os.environ, ZIG_GLOBAL_CACHE_DIR=f"{tree}/global")
# The text files the tests embed are copied beside them, which does what build.zig does by name.
command = [zig, "test", "-ODebug", "-fno-llvm", "-fno-lld", "--cache-dir", f"{tree}/cache", "--dep", "zig_passkey",
           "-Mroot=src/tests.zig", "-ODebug", "-Mzig_passkey=src/root.zig"]


def run():
    # Compiled first, so that the time is that of the tests.
    subprocess.run(command + ["--test-no-exec"], cwd=tree, env=env, capture_output=True, timeout=600)
    try:
        p = subprocess.run(command, cwd=tree, env=env, capture_output=True, text=True, timeout=120)
    except subprocess.TimeoutExpired:
        return None, ""
    return p.returncode, p.stderr + p.stdout


for i, (path, old, new) in enumerate(entries):
    if i % shards != shard:
        continue
    for d in ("src", "testdata"):
        shutil.copytree(f"{here}/{d}", f"{tree}/{d}", dirs_exist_ok=True)
    for f in os.listdir(f"{tree}/testdata"):
        shutil.copy(f"{tree}/testdata/{f}", f"{tree}/src/{f}")
    text = open(f"{tree}/src/{path}").read()
    if text.count(old) != 1:
        print(f"| {path} | `{old}` | STALE: found {text.count(old)} times |", flush=True)
        continue
    open(f"{tree}/src/{path}", "w").write(text.replace(old, new))
    code, log = run()
    failed = re.findall(r"^\d+/\d+ \w+\.test\.(.*?)\.\.\.(?!OK).*$", log, re.M)
    if code == 0:
        verdict = "SURVIVED"
    elif code is None:
        verdict = "red: the tests do not end"
    elif failed:
        verdict = "red: " + "; ".join(dict.fromkeys(failed))[:150]
    else:
        verdict = "BUILD FAILED: " + " ".join(re.findall(r"error: .*", log)[:1])[:150]
    print(f"| {path} | `{old}` → `{new}` | {verdict} |".replace("\n", " "), flush=True)
