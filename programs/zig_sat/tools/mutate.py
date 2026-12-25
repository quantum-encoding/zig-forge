#!/usr/bin/env python3
"""Breaks the code in one place at a time and says which tests notice.

    mutate.py ZIG WORKDIR [JOBS [PATTERN]]      WORKDIR must not exist

The changes are those of mutations.txt: file, text and new text, with " ==> " between. The
text has to stand in the file once. Exit status 1 when a change goes unnoticed.
"""
import concurrent.futures, os, re, shutil, subprocess, sys, threading

zig, work = sys.argv[1], os.path.abspath(sys.argv[2])
jobs = int(sys.argv[3]) if len(sys.argv) > 3 else 4
pattern = re.compile(sys.argv[4] if len(sys.argv) > 4 else "")
root = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")


def mutations():
    with open(os.path.join(root, "tools", "mutations.txt")) as f:
        for line in f:
            if not line.strip() or line[0] == "#":
                continue
            name, old, new = line.rstrip("\n").split(" ==> ")
            old, new = (x.replace("\\n", "\n") for x in (old, new))
            text = open(f"{root}/src/{name}.zig").read()
            if text.count(old) != 1:
                sys.exit(f"{name}: {text.count(old)} times: {old}")
            if pattern.search(line):
                yield name, text.count("\n", 0, text.index(old)) + 1, old, new, text.replace(old, new)


os.mkdir(work)
local, ids = threading.local(), iter(range(1000))


def show(code):
    return " ".join(code.split()).replace("|", "\\|") or " "


def attempt(m):
    name, line, old, new, text = m
    if not hasattr(local, "dir"):
        local.dir = f"{work}/{next(ids)}"
        shutil.copytree(f"{root}/src", f"{local.dir}/src")
    path = f"{local.dir}/src/{name}.zig"
    before = open(path).read()
    with open(path, "w") as f:
        f.write(text)
    cmd = [zig, "test", "-OReleaseSafe", "-fllvm", "src/root.zig", "--cache-dir", f"{local.dir}/cache"]
    if sys.platform == "linux":
        cmd.append("-flld")
    try:
        r = subprocess.run(cmd, cwd=local.dir, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=240)
        out = r.stdout.decode(errors="replace")
        failed = re.findall(r"\d+/\d+ (\S*?)\.?test\.(.*?)\.\.\.(?!OK)", out)
        if r.returncode == 0:
            verdict = "NOT NOTICED"
        elif not re.search(r"^\d+/\d+ ", out, re.M):
            verdict = "DOES NOT COMPILE " + out[:300].replace("\n", " ")
        else:
            verdict = "; ".join(dict.fromkeys(t for _, t in failed)) or "crash"
    except subprocess.TimeoutExpired:
        verdict = "never ends"
    with open(path, "w") as f:
        f.write(before)
    return f"| `{name}:{line}` | `{show(old)}` | `{show(new)}` | {verdict} |", verdict


todo = list(mutations())
bad = 0
with concurrent.futures.ThreadPoolExecutor(jobs) as pool:
    for text, verdict in pool.map(attempt, todo):
        bad += verdict.startswith(("NOT", "DOES"))
        print(text, flush=True)
print(f"{len(todo)} changes, {bad} not noticed or not compiled")
sys.exit(bad != 0)
