"""Breaks the code in one place at a time and says which tests notice:
mutate.py ZIG WORKDIR [JOBS [PATTERN]]. WORKDIR has to be new.

The changes are those of mutations.txt: file, text and new text, separated by " ==> ".
What the unit tests do not notice is given to 4000 random patterns and to RE2's exhaustive tests."""
import concurrent.futures as cf, os, re, shutil, subprocess, sys, threading

zig, work = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
jobs = int(sys.argv[3]) if len(sys.argv) > 3 else 4
pattern = re.compile(sys.argv[4] if len(sys.argv) > 4 else "")
root = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))

todo = []
for l in open(root + "/tools/mutations.txt", encoding="utf-8"):
    if not l.strip() or l[0] == "#": continue
    name, old, new = l.rstrip("\n").split(" ==> ")
    text = open(f"{root}/src/{name}.zig", encoding="utf-8").read()
    if text.count(old) != 1: sys.exit(f"{name}: {text.count(old)} times: {old}")
    line = text.count("\n", 0, text.index(old)) + 1
    if pattern.search(f"{name}:{line} {old}"): todo.append((name, line, old, new, text.replace(old, new)))

os.mkdir(work)
local = threading.local()
ids = iter(range(1000))
SKIP = shutil.ignore_patterns(".zig-cache", "zig-out")

def run(step, *more):
    try:
        r = subprocess.run([zig, "build", step, "--cache-dir", local.dir + "/cache", *more], cwd=local.dir + "/zig_regex", capture_output=True, text=True, errors="replace", timeout=240)
    except subprocess.TimeoutExpired:
        return "endless"
    out = r.stdout + r.stderr
    if r.returncode == 0: return None
    if re.search(r"^\S+\.zig:\d+:\d+: error: ", out, re.M) and "compile" in out: return "BUILD " + out[:600].replace("\n", " ")
    names = re.findall(r"'(?:\w+\.)?test\.(.*?)' (?:failed|terminated)", out)
    return "; ".join(dict.fromkeys(names)) or step

def attempt(m):
    name, line, old, new, text = m
    if not hasattr(local, "dir"):
        local.dir = f"{work}/{next(ids)}"
        shutil.copytree(root, local.dir + "/zig_regex", ignore=SKIP)
        shutil.copytree(root + "/../zig_toml", local.dir + "/zig_toml", ignore=SKIP)
    path = f"{local.dir}/zig_regex/src/{name}.zig"
    before = open(path, encoding="utf-8").read()
    open(path, "w", encoding="utf-8").write(text)
    verdict = run("test", "-Dtest-filter=test.") or run("fuzz-some") or run("exhaustive") or "SURVIVED"
    open(path, "w", encoding="utf-8").write(before)
    return name, line, old, new, verdict

counts = {"SURVIVED": 0, "BUILD": 0}
with cf.ThreadPoolExecutor(jobs) as pool:
    for name, line, old, new, verdict in pool.map(attempt, todo):
        for k in counts: counts[k] += verdict.startswith(k)
        print(f"| `{name}:{line}` | `{old}` | `{new}` | {verdict} |".replace("||", "\\|\\|"), flush=True)
print(f"{len(todo)} mutations, {counts['SURVIVED']} survived, {counts['BUILD']} did not build")
