#!/usr/bin/env python3
"""Make each system call of the tools that replace or remove a file fail, and see that nothing is lost.

  audit/tool-faults.py DIR [WORK] [-v]

DIR holds zgzip, zxz, zzstd, zsed and ztar. Linux, any user; needs strace and zstd, and in WORK
(/var/tmp) a file system with room for user attributes. A file with an attribute is compressed,
decompressed, edited in place or archived with --remove-files, once for every system call and each
of several errors, and once killed at every call. Afterwards the original or the new file must be
whole, with the attribute; ztar must keep the original, as the archive cannot hold attributes.
Success may only be claimed when the new file is whole. An error must be reported, and a file that
is left only under another name must be named in a message. audit/move-faults.py does the same for
zmv. Works in one new folder and leaves it, some 50 MB, behind. The status is 1 if anything failed.
"""
import argparse, collections, concurrent.futures as F, gzip, lzma, os, re, subprocess as S, sys, tarfile, tempfile

A = argparse.ArgumentParser(); A.add_argument("dir"); A.add_argument("work", nargs="?", default="/var/tmp"); A.add_argument("-v", action="store_true"); A = A.parse_args()
BIN = os.path.abspath(A.dir); T = tempfile.mkdtemp(prefix="tools-", dir=A.work)
ERRORS = ("EIO", "ENOSPC", "EPERM", "EACCES", "EINVAL", "EOPNOTSUPP", "ENOSYS", "EINTR")
# These cannot fail, or not without ending the program, or strace cannot make them.
SKIP = {"umask", "clock_gettime", "getpid", "geteuid", "execve", "exit_group", "exit", "brk", "mmap", "munmap", "mremap", "rt_sigaction", "rt_sigprocmask", "arch_prctl", "prlimit64"}
OLD = b"old line of text\n" * 300
NEW = OLD.replace(b"old", b"new")
ZST = S.run(["zstd", "-q", "-c"], input=OLD, capture_output=True, check=True).stdout


def gunzips(b):
    try: return gzip.decompress(b) == OLD
    except Exception: return False


# The program and its arguments, the original and its contents, the new file, and a test of its contents.
KINDS = {
    "zgzip": (["zgzip", "f"], "f", OLD, "f.gz", gunzips),
    "zgzip -d": (["zgzip", "-d", "f.gz"], "f.gz", gzip.compress(OLD, mtime=0), "f", OLD.__eq__),
    "zxz -d": (["zxz", "-d", "f.xz"], "f.xz", lzma.compress(OLD), "f", OLD.__eq__),
    "zzstd -d": (["zzstd", "-q", "-d", "--rm", "f.zst"], "f.zst", ZST, "f", OLD.__eq__),
    "zsed -i": (["zsed", "-i", "s/old/new/", "f"], "f", OLD, "f", NEW.__eq__),
    "zsed -i.bak": (["zsed", "-i.bak", "s/old/new/", "f"], "f", OLD, "f", NEW.__eq__),
    "ztar, attribute": (["ztar", "-cf", "a.tar", "--remove-files", "f"], "f", OLD, None, None),
    "ztar": (["ztar", "-cf", "a.tar", "--remove-files", "f"], "f", OLD, None, None),
}


def read(p, tagged):
    """The contents of a file, if it has the attribute where it must."""
    try:
        if tagged and os.getxattr(p, "user.zcu") != b"v": return None
        with open(p, "rb") as f: return f.read()
    except OSError: return None


def archived(p):
    try:
        with tarfile.open(p) as t: return t.extractfile("f").read() == OLD
    except Exception: return False


def verdict(kind, d, code, err, killed):
    """What is wrong afterwards, if anything."""
    _, name, body, new, good = KINDS[kind]; tagged = kind != "ztar"
    names = os.listdir(d); have = {n: read(f"{d}/{n}", tagged) for n in names}
    kept = have.get(name) == body; somewhere = body in have.values()
    if kind == "ztar, attribute":
        if not somewhere: return "the original is gone, and the archive lacks its attribute"
        if code == 0: return "success, although the original had to stay"
    elif kind == "ztar":
        whole = archived(f"{d}/a.tar")
        if not somewhere and not whole: return "neither the original nor the archive is whole"
        if code == 0 and (kept or not whole): return "success, but it is not done"
    else:
        done = have.get(new) is not None and good(have[new])
        if not somewhere and not any(x is not None and good(x) for x in have.values()): return "neither file is whole with its attribute"
        if code == 0 and not done: return "success, but the new file is not whole with its attribute"
        if code == 0 and name != new and name in names: return "success, but the original is still there"
        if not killed and not kept and not done and not any(n.encode() in err for n in names): return "only under another name, and no message names it"
    return None


def run(kind, number, inject=None):
    args, name, body, _, _ = KINDS[kind]; d = f"{T}/{re.sub('[ ,]+', '_', kind)}-{number}"; os.mkdir(d); log = d + ".trace"
    with open(f"{d}/{name}", "wb") as f: f.write(body)
    if kind != "ztar": os.setxattr(f"{d}/{name}", "user.zcu", b"v")
    # strace makes only those calls fail that it also traces.
    faults = ["-e", "trace=" + inject.split("=")[1].split(":")[0], "-e", inject] if inject else []
    r = S.run(["strace", "-f", "-qq", "-o", log, *faults, f"{BIN}/{args[0]}", *args[1:]], cwd=d, stdin=S.DEVNULL, capture_output=True)
    with open(log, errors="replace") as f: trace = f.read()
    if not inject: return r, trace, verdict(kind, d, r.returncode, r.stderr, False)
    killed = "signal=" in inject
    if ("SIGKILL" if killed else "INJECTED") not in trace: return inject, "the fault never came", r
    bad = verdict(kind, d, r.returncode, r.stderr, killed)
    # Nothing can be said when it is the message itself that fails.
    mute = re.search(r"write\(2, .*INJECTED", trace)
    if not bad and not killed and r.returncode and not r.stderr and not mute: bad = "an error without a message"
    return inject, bad, r


total = wrong = 0
with F.ThreadPoolExecutor(4) as pool:
    for kind in KINDS:
        r, trace, bad = run(kind, "plain"); expected = 2 if kind == "ztar, attribute" else 0
        if bad or r.returncode != expected: sys.exit(f"{kind}: goes wrong without any fault: {bad} (exit {r.returncode}) {r.stderr.decode(errors='replace')}")
        calls = collections.Counter(re.findall(r"^\d+ +(\w+)\(", trace, re.M))
        jobs = [f"inject={c}:{e}:when={i}" for c, m in sorted(calls.items()) if c not in SKIP for i in range(1, m + 1) for e in [f"error={x}" for x in ERRORS] + ["signal=KILL"]]
        n = 0
        for inject, bad, r in pool.map(lambda j: run(kind, *j), enumerate(jobs)):
            n += bad is not None
            if bad or A.v: print("BAD " if bad else "ok  ", f"{kind} {inject}: {bad or ''} (exit {r.returncode}) {r.stderr.decode(errors='replace').strip()[:200]}", flush=True)
        print(f"{kind}: {len(jobs)} checks, {n} bad", flush=True); total += len(jobs); wrong += n
print(f"{total} checks, {wrong} bad; files in {T}")
sys.exit(wrong > 0)
