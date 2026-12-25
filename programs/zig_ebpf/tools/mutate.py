#!/usr/bin/env python3
"""mutate.py ZIG WORKDIR [JOBS [FILE...]]: break the code in one place at a time and see whether the
tests notice. Switches off every condition that refuses something, and makes the changes in
tools/mutations.txt (file, old text, new text, tab separated). Prints a table; each result is
also added to WORKDIR/results.tsv when it is known. With ONLY=text in the environment, only the
mutations whose old text contains it (several: separated by lines)."""
import concurrent.futures as cf, os, re, shutil, signal, subprocess, sys, threading

zig, work = sys.argv[1], sys.argv[2]
jobs = int(sys.argv[3]) if len(sys.argv) > 3 else 4
here = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
FILES = sys.argv[4:] or ["insn.zig", "asm.zig", "builder.zig", "interp.zig", "check.zig", "btf.zig", "elf.zig", "core_relo.zig", "object.zig", "section.zig"]


def read(name):
    return open(os.path.join(here, "src", name)).read()


found = []  # name, line, kind, what, new text
for name in FILES:
    text = read(name)
    pos = 0
    for line in text.splitlines(keepends=True):
        number = text.count("\n", 0, pos) + 1
        new = None
        s = line.strip()
        if re.match(r"try need\(.*\);$", s):
            new = line.replace(s, "")
        elif m := re.match(r"(.*?\bif \()(.*)(\) (?:return (?:error\.|a\.fail|b\.fail|o\.fail|c\.report|false;|null;)|c\.report\().*)$", line.rstrip("\n"), re.S):
            if "|" not in m[3][:4] and m[2].count("(") == m[2].count(")"):
                new = m[1] + "(" + m[2] + ") and mutantOff()" + m[3] + "\n"
        elif re.match(r"(\.\w+ => )?c\.report\(.*\)[;,]$", s):
            new = line.replace("c.report(", "if (mutantOff()) c.report(")
        if new is not None:
            t = text[:pos] + new + text[pos + len(line):] + "\nfn mutantOff() bool {\n    return false;\n}\n"
            found.append((name, number, "off", s, t))
        pos += len(line)
for line in open(os.path.join(here, "tools", "mutations.txt")):
    if line.strip() and not line.startswith("#"):
        name, old, new = line.rstrip("\n").replace("\\n", "\n").split("\t")
        if name not in FILES:
            continue
        text = read(name)
        assert text.count(old) == 1, (name, old, text.count(old))
        found.append((name, text.count("\n", 0, text.index(old)) + 1, "changed", f"{old} -> {new}", text.replace(old, new)))


if only := os.environ.get("ONLY"):
    found = [f for f in found if any(o in f[3] for o in only.splitlines())]
found.append(("insn.zig", 0, "unchanged", "", read("insn.zig")))


def run(n):
    r = attempt(n)
    with open(os.path.join(work, "results.tsv"), "a") as f:
        f.write("\t".join(" ".join(str(x).split()) for x in found[n][:4]) + "\t" + r + "\n")
    return r


# The tests of objects are looked at first for what only objects use.
OBJECTS = ("btf.zig", "elf.zig", "core_relo.zig", "object.zig", "section.zig")


def attempt(n):
    name, number, kind, what, text = found[n]
    d = os.path.join(work, str(n % jobs) + "-" + str(n))
    shutil.rmtree(d, ignore_errors=True)
    for part in ("src", "vectors"):
        shutil.copytree(os.path.join(here, part), os.path.join(d, part))
    open(os.path.join(d, "src", name), "w").write(text)
    try:
        first = tests(d, ["--test-filter", "object_test"]) if name in OBJECTS else "**nothing**"
        return first if first != "**nothing**" else tests(d, [])
    finally:
        shutil.rmtree(d)


def tests(d, more):
    p = subprocess.Popen([zig, "test", "-fno-llvm", "-fno-lld", "--dep", "vectors", "-Mroot=src/root.zig", "-Mvectors=vectors/data.zig",
                          "--cache-dir", os.path.join(d, "cache")] + more, cwd=d, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True)
    # One test that fails is enough, and the slow ones are last.
    stop = threading.Timer(240, os.killpg, (p.pid, signal.SIGKILL))
    stop.start()
    out = ""
    for line in p.stdout:
        out += line.decode(errors="replace")
        if "...FAIL (" in out:
            os.killpg(p.pid, signal.SIGKILL)
            break
    p.communicate()
    if not stop.is_alive():
        out = None
    stop.cancel()
    if out is None:
        return "they do not end"
    if p.returncode == 0:
        return "**nothing**"
    m = re.search(r"error: '(?:\w+\.)*?test\.(.*?)' (?:failed|leaked|timed|terminated)", out) or re.search(r"\d+/\d+ (?:\w+\.)*?test\.(.*?)\.\.\.(?!OK)", out)
    if m:
        return m[1]
    return "does not compile" if ": error: " in out else "crash"


os.makedirs(work, exist_ok=True)
assert run(len(found) - 1) == "**nothing**", "the tests fail as it is"
found.pop()
with cf.ThreadPoolExecutor(jobs) as pool:
    results = list(pool.map(run, range(len(found))))
print("| Place | What | Mutation | Noticed by |\n|---|---|---|---|")
for (name, number, kind, what, _), r in zip(found, results):
    if r != "does not compile":
        print(f"| `{name[:-4]}:{number}` | {kind} | `{' '.join(what.split()).replace('|', chr(92) + '|')}` | {r} |")
real = [r for r in results if r != "does not compile"]
print(f"\n{len(real) - real.count('**nothing**')} of {len(real)} noticed; {len(results) - len(real)} did not compile", file=sys.stderr)
