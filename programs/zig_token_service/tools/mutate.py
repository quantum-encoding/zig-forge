#!/usr/bin/env python3
"""Makes each change of mutations.txt in a copy, one at a time, and says which tests notice.
usage: mutate.py ZIG WORKDIR [JOBS]      WORKDIR has to be new
A line there is: file, text and new text, separated by " ==> "."""
import concurrent.futures as cf, os, re, shutil, subprocess, sys

zig, work, jobs = sys.argv[1], os.path.abspath(sys.argv[2]), int((sys.argv + ["4"])[3])
here = os.path.dirname(os.path.abspath(__file__))
programs = os.path.abspath(here + "/../..")
os.mkdir(work)
for p in os.listdir(programs):
    if p != "zig_token_service":
        os.symlink(f"{programs}/{p}", f"{work}/{p}")


def attempt(m):
    n, (name, old, new) = m
    # Next to the packages that build.zig.zon names.
    d = f"{work}/copy{n}"
    shutil.copytree(here + "/..", d, ignore=shutil.ignore_patterns(".zig-cache", "zig-out"))
    path = f"{d}/src/{name}.zig"
    text = open(path).read()
    assert text.count(old) == 1, (name, old, text.count(old))
    open(path, "w").write(text.replace(old, new))
    try:
        r = subprocess.run([zig, "build", "test", "--cache-dir", d + "/.zig-cache"], cwd=d, capture_output=True, text=True, errors="replace", timeout=300)
        names = re.findall(r"'\w+\.test\.(.*?)' (?:failed|leaked|terminated|panic|exited|crash)", r.stderr)
        verdict = "SURVIVED" if r.returncode == 0 else "; ".join(dict.fromkeys(names)) or ("BUILD " + r.stderr[:300].replace("\n", " ") if re.search(r"^src/\S+: error: ", r.stderr, re.M) else "crash")
    except subprocess.TimeoutExpired:
        verdict = "endless"
    return name, old, new, verdict


todo = [l.rstrip("\n").replace("\\n", "\n").split(" ==> ") for l in open(here + "/mutations.txt") if l.strip() and l[0] != "#"]
bad = 0
with cf.ThreadPoolExecutor(jobs) as pool:
    for name, old, new, verdict in pool.map(attempt, enumerate(todo)):
        bad += verdict == "SURVIVED" or verdict.startswith("BUILD")
        print(f"| `{name}` | `{old} => {new}` | {verdict} |".replace("\n", "\\n"), flush=True)
print(f"{len(todo)} mutations, {bad} not noticed or not built")
