#!/usr/bin/env python3
"""faults.py ZTAR: ztar --remove-files on a plain file, a file with an attribute, a link
and a folder, with every system call failing in turn. An original may go only if it is in
the archive, and never if it has an attribute, as the archive holds none. Needs Linux and strace; works in a new
folder under $TMPDIR and leaves it there."""
import collections, concurrent.futures as F, os, re, subprocess as S, sys, tempfile
Z = os.path.abspath(sys.argv[1]); W = tempfile.mkdtemp(prefix="ztar-faults-"); DATA = b"contents\n" * 900
SKIP = {"execve", "exit_group", "brk", "mmap", "munmap", "mremap", "rt_sigaction", "rt_sigprocmask", "arch_prctl", "prlimit64", "umask", "clock_gettime", "getpid", "geteuid"}
def make(n):
    d = f"{W}/{n}"; os.makedirs(d + "/s/dir")
    for x in ("plain", "tagged", "dir/in"): open(f"{d}/s/{x}", "wb").write(DATA)
    os.setxattr(d + "/s/tagged", "user.t", b"1"); os.symlink("plain", d + "/s/link"); return d
def there(d, x):
    """An original, under its name or the one it has while it is set aside."""
    b = os.path.dirname(f"{d}/s/{x}")
    try: names = [f"{d}/s/{x}"] + [f"{b}/{n}" for n in os.listdir(b) if n.startswith(".ztar-old-")]
    except OSError: return []
    return [p for p in names if os.path.lexists(p)]
def go(j):
    n, inj = j; d = make(n); t = f"{d}/log"; c = inj.split("=")[1].split(":")[0]
    r = S.run(["strace", "-f", "-qq", "-o", t, "-e", "trace=" + c, "-e", inj, Z, "-cf", "a.tar", "--remove-files", "s"], cwd=d, stdin=S.DEVNULL, capture_output=True)
    kill = "signal" in inj; log = open(t, errors="replace").read()
    if ("SIGKILL" if kill else "INJECTED") not in log: return inj, "the fault never came", r
    x = S.run(["tar", "-xOf", d + "/a.tar", "s/plain"], capture_output=True).stdout; y = S.run(["tar", "-xOf", d + "/a.tar", "s/dir/in"], capture_output=True).stdout
    bad = None
    if not any(os.path.isfile(p) and "user.t" in os.listxattr(p) for p in there(d, "tagged")): bad = "the file with an attribute is gone"
    elif not there(d, "plain") and x != DATA: bad = "the plain file is gone and not in the archive"
    elif not there(d, "dir/in") and y != DATA: bad = "the file in the folder is gone and not in the archive"
    elif not kill and r.returncode < 0: bad = f"ended by signal {-r.returncode}"
    elif not kill and r.returncode == 0: bad = "exit 0, though an original had to stay"
    return inj, bad, r
d = make("plain-run"); r = S.run(["strace", "-qq", "-o", W + "/trace", Z, "-cf", "a.tar", "--remove-files", "s"], cwd=d, capture_output=True); print("without a fault: exit", r.returncode, r.stderr.decode()[:160].replace("\n", " | "), sorted(os.listdir(d + "/s")))
calls = collections.Counter(m.group(1) for l in open(W + "/trace", errors="replace") if (m := re.match(r"(\w+)\(", l)))
jobs = [f"inject={c}:{e}:when={i}" for c, m in sorted(calls.items()) if c not in SKIP for i in range(1, m + 1) for e in ["error=" + x for x in ("EIO", "ENOSPC", "EPERM", "EACCES", "EINVAL", "EOPNOTSUPP", "ENOSYS", "EINTR", "ENODATA")] + ["signal=KILL"]]
n = bad = 0
with F.ThreadPoolExecutor(4) as p:
    for inj, b, r in p.map(go, enumerate(jobs)):
        n += 1
        if b: bad += 1; print("BAD", inj, b, f"(exit {r.returncode})", r.stderr.decode(errors="replace")[:140].replace("\n", " | "))
print(n, "checks,", bad, "bad;", W); sys.exit(bad > 0)
