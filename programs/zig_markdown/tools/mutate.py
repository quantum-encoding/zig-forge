"""Breaks the code in one place at a time and says which tests notice:
mutate.py ZIG WORKDIR [JOBS [PATTERN]]. WORKDIR has to be new.

The changes are those of mutations.txt: file, text and new text, separated by " ==> "."""
import concurrent.futures as cf, os, re, shutil, subprocess, sys, threading

zig, work = sys.argv[1], os.path.abspath(sys.argv[2])
jobs = int(sys.argv[3]) if len(sys.argv) > 3 else 4
pattern = re.compile(sys.argv[4] if len(sys.argv) > 4 else "")
root = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
guard = os.path.abspath(root + "/../zig_zstd/tools/guard.zig")

todo = []
for l in open(root + "/tools/mutations.txt"):
    if not l.strip() or l[0] == "#": continue
    name, old, new = l.rstrip("\n").split(" ==> ")
    text = open(f"{root}/src/{name}.zig").read()
    if text.count(old) != 1: sys.exit(f"{name}: {text.count(old)} times: {old}")
    m = (name, text.count("\n", 0, text.index(old)) + 1, f"`{old}` => `{new}`", text.replace(old, new))
    if pattern.search(f"{m[0]}:{m[1]} {m[2]}"): todo.append(m)

os.mkdir(work)
names = re.findall(r'^test "(.*)"', open(root + "/tests/tests.zig").read(), re.M)
quick = [x for n in names if not n.startswith(("long and", "between", "memory", "definitions", "output is")) for x in ("--test-filter", n)]
local, ids = threading.local(), iter(range(1000))

def attempt(m):
    name, line, what, text = m
    if not hasattr(local, "dir"):
        local.dir = f"{work}/{next(ids)}"
        shutil.copytree(root, local.dir, ignore=shutil.ignore_patterns(".zig-cache", "zig-out"))
    path = f"{local.dir}/src/{name}.zig"
    before = open(path).read()
    open(path, "w").write(text)
    verdict = "SURVIVED"
    all_tests = ["--dep", "markdown", "--dep", "check", "--dep", "guard", "-Mroot=tests/tests.zig", "-Mmarkdown=src/root.zig", "--dep", "markdown", "-Mcheck=tools/check.zig", "-Mguard=" + guard]
    # The slow tests run only if the others notice nothing.
    try:
        for modules in (all_tests + quick, ["-Mroot=src/root.zig"], all_tests):
            r = subprocess.run([zig, "test", "-ODebug", "-fno-llvm", "--cache-dir", local.dir + "/.zig-cache"] + modules, cwd=local.dir, capture_output=True, text=True, timeout=150, errors="replace")
            if r.returncode == 0: continue
            out = r.stdout + r.stderr
            if not re.search(r"^\d+/\d+ ", out, re.M):
                verdict = "BUILD " + out[:300].replace("\n", " ")
                break
            failed = re.findall(r"^\d+/\d+ (?:\w+\.test\.)?(.*?)\.\.\.(?!OK)", out, re.M)
            verdict = "; ".join(dict.fromkeys(failed)) or "crash"
            break
    except subprocess.TimeoutExpired:
        verdict = "endless"
    open(path, "w").write(before)
    return name, line, what, verdict

survived = 0
with cf.ThreadPoolExecutor(jobs) as pool:
    for name, line, what, verdict in pool.map(attempt, todo):
        survived += verdict == "SURVIVED"
        print(f"{name}:{line} | {what} | {verdict}", flush=True)
print(f"{len(todo)} mutations, {survived} survived")
