#!/usr/bin/env python3
"""Breaks the code in one place at a time and says which tests notice.
usage: mutate.py ZIG WORKDIR [JOBS [PATTERN]]      WORKDIR has to be new

Every check that refuses input ("if (...) return error.") is switched off, and the changes of
mutations.txt are made: file, text and new text, separated by " ==> "."""
import concurrent.futures as cf, glob, os, re, shutil, subprocess, sys, threading

zig, work = sys.argv[1], os.path.abspath(sys.argv[2])
jobs = int(sys.argv[3]) if len(sys.argv) > 3 else 4
pattern = re.compile(sys.argv[4] if len(sys.argv) > 4 else "")
here = os.path.dirname(os.path.abspath(__file__))
root = os.path.join(here, "..")
SKIP = {"tests", "zip_tests", "extract_tests", "listing", "freestanding", "root", "main"}


def checks(name, text):
    end = text.find("\ntest ")
    for m in re.finditer(r"\) return (?:r\.fail\()?error\.(\w+)", text[: end if end > 0 else None]):
        depth, i = 0, m.start()
        while True:
            depth += {")": 1, "(": -1}.get(text[i], 0)
            if depth == 0:
                break
            i -= 1
        if text[i - 3 : i] != "if ":
            continue
        cond = text[i + 1 : m.start()]
        yield name, text.count("\n", 0, i) + 1, " ".join(cond.split()) + " -> " + m[1], text[: i + 1] + "false and (" + cond + ")" + text[m.start() :]


def chosen():
    for l in open(here + "/mutations.txt"):
        if not l.strip() or l[0] == "#":
            continue
        name, old, new = l.rstrip("\n").replace("\\n", "\n").split(" ==> ")
        text = open(f"{root}/src/{name}.zig").read()
        assert text.count(old) == 1, (name, old, text.count(old))
        yield name, text.count("\n", 0, text.index(old)) + 1, f"{old} => {new}", text.replace(old, new)


os.mkdir(work)
local, ids = threading.local(), iter(range(1000))
programs = os.path.abspath(root + "/..")


def attempt(m):
    name, line, what, text = m
    if not hasattr(local, "dir"):
        local.dir = f"{work}/{next(ids)}"
        shutil.copytree(root, local.dir, ignore=shutil.ignore_patterns(".zig-cache", "zig-out"))
    path = f"{local.dir}/src/{name}.zig"
    before = open(path).read()
    open(path, "w").write(text)
    cmd = [zig, "test", "-ODebug", "-fno-llvm", "--dep", "vectors", "--dep", "guard", "--dep", "zig_inflate", "--dep", "zig_zstd", "-Mroot=src/root.zig", "-Mvectors=vectors/data.zig",
           f"-Mguard={programs}/zig_zstd/tools/guard.zig", f"-Mzig_inflate={programs}/zig_inflate/src/lib.zig", f"-Mzig_zstd={programs}/zig_zstd/src/root.zig", "--cache-dir", local.dir + "/.zig-cache"]
    try:
        r = subprocess.run(cmd, cwd=local.dir, capture_output=True, text=True, errors="replace", timeout=100)
        out = r.stdout + r.stderr
        names = re.findall(r"\d+/\d+ (?:\w+\.test\.)?(.*?)\.\.\.(?!OK)", out)
        if r.returncode == 0:
            verdict = "SURVIVED"
        elif re.search(r"^src/\S+: error: ", out, re.M) and not names:
            verdict = "BUILD " + out[:300].replace("\n", " ")
        else:
            verdict = "; ".join(dict.fromkeys(names)) or "crash"
    except subprocess.TimeoutExpired:
        verdict = "endless"
    open(path, "w").write(before)
    return name, line, what, verdict


names = sorted(os.path.basename(f)[:-4] for f in glob.glob(root + "/src/*.zig"))
todo = [m for n in names if n not in SKIP for m in checks(n, open(f"{root}/src/{n}.zig").read())] + list(chosen())
todo = [m for m in todo if pattern.search(f"{m[0]}:{m[1]} {m[2]}")]
bad = 0
with cf.ThreadPoolExecutor(jobs) as pool:
    for name, line, what, verdict in pool.map(attempt, todo):
        bad += verdict == "SURVIVED" or verdict.startswith("BUILD")
        print(f"| `{name}:{line}` | `{what.replace('|', chr(92) + '|')}` | {verdict} |", flush=True)
print(f"{len(todo)} mutations, {bad} not noticed or not built")
