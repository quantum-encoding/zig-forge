#!/usr/bin/env python3
"""Break the code in one place at a time and say which tests notice:

    python3 -I tools/mutate.py ZIG WORKDIR [JOBS [PATTERN]]

WORKDIR has to be new. Every check that refuses input (`if (...) return error.X`, `orelse
return error.X`) is switched off, and the changes of mutations.txt are made: file, text and
new text, between " ==> ". A program that ends well on the unchanged source is the condition.
"""
import concurrent.futures as cf, os, re, shutil, signal, subprocess, sys, threading

zig, work = sys.argv[1], os.path.abspath(sys.argv[2])
jobs = int(sys.argv[3]) if len(sys.argv) > 3 else 4
pattern = re.compile(sys.argv[4] if len(sys.argv) > 4 else "")
root = os.path.realpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
names = ["zip", "xml", "shared_strings", "styles", "workbook", "worksheet", "file", "convert", "main"]


def checks(name):
    text = open(f"{root}/src/{name}.zig").read()
    end = re.search(r"^test\b", text, re.M)
    for m in re.finditer(r"\) return (?:error|ZipError)\.(\w+)", text[: end.start() if end else None]):
        depth, i = 0, m.start()
        while True:
            depth += {")": 1, "(": -1}.get(text[i], 0)
            if depth == 0:
                break
            i -= 1
        if text[i - 3 : i] == "if ":
            cond = text[i + 1 : m.start()]
            yield name, text.count("\n", 0, i) + 1, f"off: `{' '.join(cond.split())} -> {m[1]}`", text[: i + 1] + "false and (" + cond + ")" + text[m.start() :]


def chosen():
    for line in open(root + "/tools/mutations.txt"):
        if not line.strip() or line[0] == "#":
            continue
        name, old, new = line.rstrip("\n").split(" ==> ")
        text = open(f"{root}/src/{name}.zig").read()
        assert text.count(old) == 1, (name, old, text.count(old))
        yield name, text.count("\n", 0, text.index(old)) + 1, f"`{old}` is `{new}`", text.replace(old, new)


os.mkdir(work)
local = threading.local()
ids = iter(range(1000))


def place():
    if not hasattr(local, "dir"):
        n = next(ids)
        local.dir = f"{work}/{n}/{os.path.basename(root)}"
        shutil.copytree(root, local.dir, ignore=shutil.ignore_patterns(".zig-cache", "zig-out", "__pycache__"))
        os.symlink(f"{root}/../zig_inflate", f"{work}/{n}/zig_inflate")


def run():
    # A group of its own: a test that never ends is a grandchild, and has to go too.
    p = subprocess.Popen([zig, "build", "test", "--cache-dir", local.dir + "/.zig-cache"], cwd=local.dir, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace", start_new_session=True)
    try:
        out = p.communicate(timeout=200)[0]
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        p.communicate()
        return "endless"
    if p.returncode == 0:
        return "SURVIVED"
    if "compilation error" in out:
        return "BUILD " + " ".join(out.split())[:300]
    return "; ".join(dict.fromkeys(re.findall(r"error: '(?:[\w.]+\.)?test\.(.*?)' (?:failed|terminated|panicked|crashed|leaked)", out) + re.findall(r"while executing test '(?:[\w.]+\.)?test\.(.*?)'", out))) or "crash"


def attempt(m):
    name, line, what, text = m
    place()
    path = f"{local.dir}/src/{name}.zig"
    before = open(path).read()
    open(path, "w").write(text)
    verdict = run()
    open(path, "w").write(before)
    return name, line, what, verdict


todo = [m for n in names for m in checks(n)] + list(chosen())
todo = [m for m in todo if pattern.search(f"{m[0]}:{m[1]} {m[2]}")]
place()
if run() != "SURVIVED":
    sys.exit("the tests are not green on the unchanged source")
survived = 0
with cf.ThreadPoolExecutor(jobs) as pool:
    for name, line, what, verdict in pool.map(attempt, todo):
        survived += verdict == "SURVIVED"
        print("| `%s:%d` | %s | %s |" % (name, line, what.replace("|", "\\|"), verdict), flush=True)
print(f"{len(todo)} mutations, {survived} survived")
