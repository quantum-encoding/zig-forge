#!/usr/bin/env python3
"""unflushed.py BIN: kernels that can flush neither folders nor whole file systems. For each
fsync of a run, that one and every syncfs give ENOSYS. A folder that cannot be flushed must
be named once on standard error, with the exit status and the result of a run without the
fault; a file that cannot be flushed must stay an error. Needs Linux, root, strace and the
tools of BIN; works in new folders under $TMPDIR and /dev/shm and leaves them there."""
import os, re, subprocess as S, sys, tempfile
B = os.path.abspath(sys.argv[1]); W = tempfile.mkdtemp(prefix="unflushed-"); X = tempfile.mkdtemp(prefix="unflushed-", dir="/dev/shm")
SAY = b"cannot be flushed to the disk"
bad = n = 0
def setup(i):
    d = f"{W}/{i}"; x = f"{X}/{i}"; os.makedirs(d + "/o"); os.makedirs(x)
    for f in ("f", "g", "o/h"): open(f"{d}/{f}", "w").write("old text\n" * 300)
    S.run(["tar", "-cf", "a.tar", "f", "g"], cwd=d, check=True); return d, x
def tree(d, x):
    r = {}
    for top in (d, x):
        for p, _, fs in os.walk(top):
            for f in fs:
                if f != "log" and not f.endswith((".gz", ".tar", ".tgz")): r[os.path.relpath(os.path.join(p, f), top) + ("" if top == d else "@x")] = open(os.path.join(p, f), "rb").read()
                elif f != "log": r[f] = "there"
    return r
RUNS = {"zsed -i.bak": lambda x: ["zsed", "-i.bak", "s/old/new/", "f", "g", "o/h"], "zmv": lambda x: ["zmv", "f", "o", x], "zgzip": lambda x: ["zgzip", "f", "g", "o/h"],
        "ztar -r --remove-files": lambda x: ["ztar", "-rf", "a.tar", "--remove-files", "o/h"], "ztar -c --remove-files": lambda x: ["ztar", "-cf", "n.tar", "--remove-files", "f", "o"], "ztar --delete": lambda x: ["ztar", "--delete", "-f", "a.tar", "g"]}
for name, run in RUNS.items():
    def go(i, *inject):
        d, x = setup(f"{re.sub('[^a-z]', '', name)}-{i}"); a = run(x)
        r = S.run(["strace", "-f", "-y", "-qq", "-o", d + "/log", "-e", "trace=fsync,syncfs", *inject, f"{B}/{a[0]}"] + a[1:], cwd=d, stdin=S.DEVNULL, capture_output=True)
        return r, tree(d, x), re.findall(r"^\d+ +(\w+)\(\d+<([^>]*)>", open(d + "/log").read(), re.M), (d, x)
    good, want, calls, _ = go("plain"); assert good.returncode == 0 and SAY not in good.stderr, (name, good.stderr)
    syncs = [p for c, p in calls if c == "fsync"]; folders = 0
    for i, p in enumerate(syncs, 1):
        n += 1; r, got, _, (d, x) = go(i, "-e", f"inject=fsync:error=ENOSYS:when={i}", "-e", "inject=syncfs:error=ENOSYS")
        # A folder that is moved has a temporary name while it is made.
        if os.path.isdir(p) or "/.zmv-" in p and "/.zmv-" not in p.rsplit("/", 1)[0] and not os.path.exists(p) and any(q.startswith(p + "/") for q in syncs):
            folders += 1; ok = r.returncode == 0 and got == want and r.stderr.count(SAY) == 1 and b"/.zmv-" not in r.stderr
        else: ok = r.returncode != 0 and SAY not in r.stderr
        if not ok: bad += 1; print("BAD", name, "fsync", i, "of", p, "exit", r.returncode, r.stderr[:200], got == want)
    # All folders at once: still said only once.
    n += 1; fs = [str(i) for i, p in enumerate(syncs, 1) if os.path.isdir(p)]
    r, got, _, _ = go("all", "-e", "inject=syncfs:error=ENOSYS", "-e", "inject=fsync:error=ENOSYS:when=" + (f"{fs[-1]}" if len(fs) == 1 else f"{fs[0]}+" if len(syncs) == int(fs[0]) - 1 + len(fs) else f"{fs[-1]}"))
    if r.returncode or got != want or r.stderr.count(SAY) != 1: bad += 1; print("BAD", name, "all folders", r.returncode, r.stderr[:300])
    # Without syncfs only, nothing is lost and nothing said.
    n += 1; r, got, _, _ = go("syncfs", "-e", "inject=syncfs:error=ENOSYS")
    if r.returncode or got != want or SAY in r.stderr: bad += 1; print("BAD", name, "syncfs only", r.returncode, r.stderr[:200])
    print(f"{name}: {len(syncs)} flushes, {folders} of folders; {good.stderr.decode()[:80]}")
print(n, "checks,", bad, "bad;", W, X); sys.exit(bad > 0)
