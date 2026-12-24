#!/usr/bin/env python3
"""changes.py ZTAR: the four operations that change an archive, with every system call failing
or the program killed at it. The archive must be the old one or the new one, whole, and an
original may go only if it is in the archive. Needs Linux and strace; works in a new folder
under $TMPDIR and leaves it there."""
import collections, concurrent.futures as F, os, re, subprocess as S, sys, tempfile
Z = os.path.abspath(sys.argv[1]); W = tempfile.mkdtemp(prefix="ztar-changes-")
SKIP = {"execve", "exit_group", "brk", "mmap", "munmap", "mremap", "rt_sigaction", "rt_sigprocmask", "arch_prctl", "prlimit64", "umask", "clock_gettime", "getpid", "geteuid"}
BODY = {f: (f * 5000).encode() for f in ("one", "two", "three", "four")}
OPS = {"-r": (["-rf", "a.tar", "three"], ["one", "two", "three"]), "-r --remove-files": (["-rf", "a.tar", "--remove-files", "three"], ["one", "two", "three"]),
       "-u": (["-uf", "a.tar", "one", "three"], ["one", "two", "three"]), "-A": (["-Af", "a.tar", "b.tar"], ["one", "two", "four"]), "--delete": (["--delete", "-f", "a.tar", "one"], ["two"])}
def make(n):
    d = f"{W}/{n}"; os.makedirs(d)
    for f, b in BODY.items(): open(f"{d}/{f}", "wb").write(b)
    S.run(["tar", "-cf", "a.tar", "one", "two"], cwd=d, check=True); S.run(["tar", "-cf", "b.tar", "four"], cwd=d, check=True); return d
def members(d):
    """Names in the archive when GNU tar reads it without complaint and all is whole."""
    r = S.run(["tar", "-tf", "a.tar"], cwd=d, capture_output=True, text=True)
    if r.returncode or r.stderr: return None
    names = r.stdout.split()
    return names if all(S.run(["tar", "-xOf", "a.tar", n], cwd=d, capture_output=True).stdout == BODY[n] for n in names) else None
def go(j):
    n, op, inj = j; d = make(n); args, new = OPS[op]; c = inj.split("=")[1].split(":")[0]; log = d + "/log"
    r = S.run(["strace", "-f", "-qq", "-o", log, "-e", "trace=" + c, "-e", inj, Z] + args, cwd=d, stdin=S.DEVNULL, capture_output=True)
    kill = "signal" in inj; m = members(d); bad = None
    if ("SIGKILL" if kill else "INJECTED") not in open(log, errors="replace").read(): return op, inj, "the fault never came", r
    if m is None: bad = "the archive is damaged"
    elif m not in (["one", "two"], new): bad = f"the archive holds {m}"
    elif not kill and r.returncode == 0 and m != new: bad = "exit 0, but nothing changed"
    elif not kill and r.returncode < 0: bad = f"ended by signal {-r.returncode}"
    elif "three" not in m and not any(open(f"{d}/{x}", "rb").read() == BODY["three"] for x in os.listdir(d) if x == "three" or x.startswith(".ztar-old-")): bad = "an original is lost"
    elif not kill and [x for x in os.listdir(d) if re.match(r"\.ztar-[0-9a-f]{16}$", x)] and "unlink" not in c: bad = "a temporary file stays"
    return op, inj, bad, r
jobs = []
for op, (args, new) in OPS.items():
    d = make("plain" + op.replace(" ", "")); r = S.run(["strace", "-qq", "-o", d + "/log", Z] + args, cwd=d, capture_output=True)
    print(op, "without a fault: exit", r.returncode, members(d) == new, r.stderr.decode()[:100])
    calls = collections.Counter(m[1] for l in open(d + "/log", errors="replace") if (m := re.match(r"(\w+)\(", l)))
    for c, m in sorted(calls.items()):
        if c not in SKIP:
            for i in sorted({*range(1, min(m, 12) + 1), m // 2, m - 1, m} - {0}): jobs += [(op, f"inject={c}:{e}:when={i}") for e in ["error=" + x for x in ("EIO", "ENOSPC", "EPERM", "EINVAL", "EOPNOTSUPP", "ENOSYS")] + ["signal=KILL"]]
bad = 0
with F.ThreadPoolExecutor(4) as p:
    for op, inj, b, r in p.map(go, [(n, *j) for n, j in enumerate(jobs)]):
        if b: bad += 1; print("BAD", op, inj, b, f"(exit {r.returncode})", r.stderr.decode(errors="replace")[:150].replace("\n", " | "))
print(len(jobs), "checks,", bad, "bad;", W); sys.exit(bad > 0)
