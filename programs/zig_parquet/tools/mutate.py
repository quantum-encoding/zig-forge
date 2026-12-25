#!/usr/bin/env python3
"""Break the code in one place at a time and say which tests notice:

    mutate.py ZIG WORKDIR [JOBS [PATTERN]]

WORKDIR has to be new. Every check that refuses input ("if (...) return error.") is switched
off, and the changes of mutations.txt are made: file, text and new text, between " ==> ".
"""
import concurrent.futures as cf, glob, os, re, shutil, signal, subprocess, sys, threading

zig, work = sys.argv[1], os.path.abspath(sys.argv[2])
jobs = int(sys.argv[3]) if len(sys.argv) > 3 else 4
pattern = re.compile(sys.argv[4] if len(sys.argv) > 4 else "")
root = os.path.realpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
names = ["thrift", "snappy", "lz4", "codec", "hybrid", "delta", "alp", "Schema", "Source", "File", "Column", "Rows", "value", "bounds", "Bloom", "Pages", "encode", "compress", "Writer", "flat", "arrow", "ipc", "IpcWriter"]


def checks(name):
    text = open("%s/src/%s.zig" % (root, name)).read()
    # Behind the code are the tests and what helps them.
    ends = re.search(r'^(?:test\b|fn test|const Test|const Of\b)', text, re.M)
    for m in re.finditer(r"\) return error\.(\w+)", text[:ends.start() if ends else None]):
        depth, i = 0, m.start()
        while True:
            depth += {")": 1, "(": -1}.get(text[i], 0)
            if depth == 0:
                break
            i -= 1
        if text[i - 3:i] != "if ":
            continue
        cond = text[i + 1:m.start()]
        yield name, text.count("\n", 0, i) + 1, "off: %s -> %s" % (" ".join(cond.split()), m[1]), text[:i + 1] + "false and (" + cond + ")" + text[m.start():]


def chosen():
    for l in open(root + "/tools/mutations.txt"):
        if not l.strip() or l[0] == "#":
            continue
        name, old, new = l.rstrip("\n").split(" ==> ")
        text = open("%s/src/%s.zig" % (root, name)).read()
        assert text.count(old) == 1, (name, old, text.count(old))
        yield name, text.count("\n", 0, text.index(old)) + 1, "`%s` is `%s`" % (old, new), text.replace(old, new)


os.mkdir(work)
local = threading.local()
ids = iter(range(1000))


steps = ("unit", "files", "written", "arrow")


def run(some):
    # A group of its own: a test that never ends is a grandchild, and has to go too.
    r = subprocess.Popen([zig, "build", *some, "-Dquick-tests", "--cache-dir", local.dir + "/.zig-cache"], cwd=local.dir, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace", start_new_session=True)
    try:
        out = r.communicate(timeout=300)[0]
        if r.returncode == 0:
            return "SURVIVED"
        if "compilation errors" in out:
            return "BUILD " + " ".join(out.split())[:300]
        t = re.findall(r"error: '(?:[\w.]+\.)?test\.(.*?)' (?:failed|terminated|panicked|crashed)", out) + re.findall(r"while executing test '(?:[\w.]+\.)?test\.(.*?)'", out)
        return "; ".join(dict.fromkeys(t)) or "crash"
    except subprocess.TimeoutExpired:
        os.killpg(r.pid, signal.SIGKILL)
        r.communicate()
        return "endless"


def attempt(m):
    name, line, what, text = m
    if not hasattr(local, "dir"):
        n = next(ids)
        local.dir = "%s/%d/zig_parquet" % (work, n)
        shutil.copytree(root, local.dir, ignore=shutil.ignore_patterns(".zig-cache", "zig-out", "__pycache__"))
        for other in ("zig_zstd", "zig_inflate"):
            os.symlink("%s/../%s" % (root, other), "%s/%d/%s" % (work, n, other))
    path = "%s/src/%s.zig" % (local.dir, name)
    before = open(path).read()
    open(path, "w").write(text)
    # Those that are most likely to notice go first, and the others only if they do not.
    first = {"encode": ["unit", "written"], "compress": ["unit", "written"], "Writer": ["unit", "written"], "flat": ["unit", "arrow"], "arrow": ["unit", "arrow"], "ipc": ["unit", "arrow"], "IpcWriter": ["unit", "arrow"]}.get(name, ["unit", "files"])
    verdict = run(first)
    if verdict == "SURVIVED":
        verdict = run([s for s in steps if s not in first])
    open(path, "w").write(before)
    # The test programs just built: 90 MB for each attempt.
    for f in glob.glob(local.dir + "/.zig-cache/o/*/*"):
        if os.path.basename(f) in steps:
            os.remove(f)
    return name, line, what, verdict


todo = [m for n in names for m in checks(n)] + list(chosen())
todo = [m for m in todo if pattern.search("%s:%d %s" % (m[0], m[1], m[2]))]
survived = 0
with cf.ThreadPoolExecutor(jobs) as pool:
    for name, line, what, verdict in pool.map(attempt, todo):
        survived += verdict == "SURVIVED"
        print("| `%s:%d` | %s | %s |" % (name, line, what.replace("|", "\\|"), verdict), flush=True)
print("%d mutations, %d survived" % (len(todo), survived))
