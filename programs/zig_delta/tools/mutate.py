"""Breaks the code in one place at a time and says which tests notice:
mutate.py ZIG WORKDIR [JOBS [PATTERN]]. WORKDIR has to be new.

Every check that refuses input ("if (...) return error.") is switched off, and the changes
of mutations.txt are made: file, text and new text, separated by " ==> "."""
import concurrent.futures as cf, os, re, shutil, subprocess, sys, threading

zig, work = sys.argv[1], os.path.abspath(sys.argv[2])
jobs = int(sys.argv[3]) if len(sys.argv) > 3 else 4
pattern = re.compile(sys.argv[4] if len(sys.argv) > 4 else "")
root = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
READERS = ["format", "Applier", "Bsdiff", "Bzip2", "Source"]

def checks(name):
    whole = open(f"{root}/src/{name}.zig").read()
    text = whole.split("\ntest \"")[0]
    for m in re.finditer(r"\) return error\.(\w+)", text):
        depth, i = 0, m.start()
        while True:
            depth += {")": 1, "(": -1}.get(text[i], 0)
            if depth == 0: break
            i -= 1
        if text[i - 3:i] != "if ": continue
        cond = text[i + 1:m.start()]
        yield name, text.count("\n", 0, i) + 1, " ".join(cond.split()) + " -> " + m[1], whole[:i + 1] + "false and (" + cond + ")" + whole[m.start():]

def chosen():
    for l in open(root + "/tools/mutations.txt"):
        if not l.strip() or l[0] == "#": continue
        name, old, new = l.rstrip("\n").split(" ==> ")
        text = open(f"{root}/src/{name}.zig").read()
        assert text.count(old) == 1, (name, old, text.count(old))
        yield name, text.count("\n", 0, text.index(old)) + 1, f"{old} => {new}", text.replace(old, new)

todo = [m for n in READERS for m in checks(n)] + list(chosen())
todo = [m for m in todo if pattern.search(f"{m[0]}:{m[1]} {m[2]}")]
os.makedirs(work + "/programs")
os.symlink(os.path.realpath(os.path.join(root, "..", "zig_zstd")), work + "/programs/zig_zstd")
os.symlink(os.path.realpath(os.path.join(root, "..", "..", "zig_core_utils")), work + "/zig_core_utils")
local = threading.local()
ids = iter(range(1000))

def attempt(m):
    name, line, what, text = m
    if not hasattr(local, "dir"):
        local.dir = f"{work}/programs/{next(ids)}"
        shutil.copytree(root, local.dir, ignore=shutil.ignore_patterns(".zig-cache", "zig-out"))
    path = f"{local.dir}/src/{name}.zig"
    before = open(path).read()
    open(path, "w").write(text)
    cmd = [zig, "test", "--dep", "zstd", "--dep", "zdiff", "--dep", "vectors", "--dep", "guard", "-Mroot=src/root.zig",
           "-Mzstd=../zig_zstd/src/root.zig", "-Mzdiff=../../zig_core_utils/zdiff/src/diff.zig", "-Mvectors=vectors/data.zig", "-Mguard=tools/guard.zig",
           "--cache-dir", local.dir + "/.zig-cache"]
    # The tests of that part first; all of them only if those notice nothing.
    near = {"merge": ["merge_tests"], "Bsdiff": ["bsdiff_tests"], "Bzip2": ["bsdiff_tests"], "format": ["format", "delta_tests"]}.get(name, ["delta_tests"])
    try:
        r = subprocess.run(cmd + [x for n in near for x in ("--test-filter", n)], cwd=local.dir, capture_output=True, text=True, timeout=240)
        if r.returncode == 0: r = subprocess.run(cmd, cwd=local.dir, capture_output=True, text=True, timeout=240)
        out = r.stdout + r.stderr
        if r.returncode == 0: verdict = "SURVIVED"
        elif not re.search(r"^\d+/\d+ ", out, re.M): verdict = "BUILD " + out[:300].replace("\n", " ")
        else: verdict = "; ".join(dict.fromkeys(re.findall(r"^\d+/\d+ (?:\w+\.test\.)?(.*?)\.\.\.(?!OK)", out, re.M))) or "crash"
    except subprocess.TimeoutExpired:
        verdict = "endless"
    open(path, "w").write(before)
    return name, line, what, verdict

survived = 0
with cf.ThreadPoolExecutor(jobs) as pool:
    for f in cf.as_completed([pool.submit(attempt, m) for m in todo]):
        name, line, what, verdict = f.result()
        survived += verdict == "SURVIVED"
        print(f"| `{name}:{line}` | `{what}` | {verdict} |", flush=True)
print(f"{len(todo)} mutations, {survived} survived")
