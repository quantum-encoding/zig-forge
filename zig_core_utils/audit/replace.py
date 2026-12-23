#!/usr/bin/env python3
"""Check that zgzip, zxz and zzstd cannot lose a file they replace.

  sudo audit/replace.py BIN [-v]

BIN holds the three programs. Runs only as root on a disposable machine that has the
file /etc/zcu-test-vm, in a mount namespace of its own, and needs strace, gzip, xz and
zstd. Each system call that a replacement makes is made to fail in turn, with several
errors; afterwards either the original or a complete new file must be there, the
original whenever the program says that something failed, and no temporary file. Then
come the order of the calls, attributes on file systems with and without room for
them, and files that others change meanwhile.
"""
import os, re, subprocess as S, sys, tempfile, threading, time
if os.geteuid() or not os.path.exists("/etc/zcu-test-vm"): sys.exit("replace.py: needs root on a disposable test machine (/etc/zcu-test-vm)")
if "ZCU_NS" not in os.environ:
    os.environ["ZCU_NS"] = "1"; os.execvp("unshare", ["unshare", "--mount", "--propagation", "private", sys.executable] + sys.argv)
B = os.path.abspath(sys.argv[1]); V = "-v" in sys.argv; W = tempfile.mkdtemp(prefix="replace-", dir="/var/tmp"); bad = n = 0
DATA = b"".join(b"line %d of the data\n" % i for i in range(20000))
KINDS = {"zgzip": (["zgzip"], "f", "f.gz", None, ["gzip", "-dc"]), "zgzip -d": (["zgzip", "-d"], "f.gz", "f", ["gzip", "-nc"], ["cat"]),
         "zxz -d": (["zxz", "-d"], "f.xz", "f", ["xz", "-c"], ["cat"]), "zzstd -d --rm": (["zzstd", "-d", "--rm"], "f.zst", "f", ["zstd", "-qc"], ["cat"])}
IN = {k: S.run(v[3], input=DATA, stdout=S.PIPE).stdout if v[3] else DATA for k, v in KINDS.items()}
def ok(name, good, info=""):
    global bad, n
    n += 1
    if not good: bad += 1
    if not good or V: print("ok  " if good else "FAIL", name, info if not good else "")
def make(d, k, attr=None):
    os.makedirs(d, exist_ok=True)
    for f in os.listdir(d): os.unlink(d + "/" + f)
    p = d + "/" + KINDS[k][1]; open(p, "wb").write(IN[k])
    if attr: os.setxattr(p, attr, b"value")
    return p
def run(k, d, pre=(), **o): return S.run([*pre, B + "/" + KINDS[k][0][0], *KINDS[k][0][1:], KINDS[k][1]], cwd=d, stdout=S.PIPE, stderr=S.PIPE, **o)
def read(p):
    try: return open(p, "rb").read()
    except OSError: return None
def whole(k, d):
    b = read(d + "/" + KINDS[k][2]); return b is not None and S.run(KINDS[k][4], input=b, stdout=S.PIPE, stderr=S.DEVNULL).stdout == DATA
def after(name, k, d, r):
    old = read(d + "/" + KINDS[k][1]) == IN[k]; err = r.stderr.decode(errors="replace")
    ok(name + ": data", old or whole(k, d), err)
    if r.returncode: ok(name + ": original kept", old, err)
    else: ok(name + ": replaced", not os.path.exists(d + "/" + KINDS[k][1]) and whole(k, d), err)
    ok(name + ": nothing left", not [f for f in os.listdir(d) if f.startswith(".z")], os.listdir(d))
T = W + "/t"
for k in KINDS:
    make(T, k, "user.zcu"); t = W + "/trace"; r = run(k, T, ["strace", "-f", "-o", t]); after(k + " plain", k, T, r)
    calls = [m[1] for m in re.finditer(r"^\d+ +([a-z0-9_]+)\(", open(t).read(), re.M)]
    ok(k + ": attribute carried", os.path.exists(T + "/" + KINDS[k][2]) and "user.zcu" in os.listxattr(T + "/" + KINDS[k][2]))
    # The file is synced before it gets its name, the folder before the original goes.
    s = [c for c in calls if c in ("fsync", "renameat2", "renameat", "unlinkat", "unlink")]
    ok(k + ": order", s == ["fsync", "renameat2", "fsync", "unlinkat"], s)
    seen = {}
    for c in calls: seen[c] = seen.get(c, 0) + 1
    for c, m in seen.items():
        if c in ("execve", "exit_group", "brk", "mmap", "munmap", "rt_sigaction", "rt_sigprocmask", "arch_prctl", "getrandom", "mremap"): continue
        for e in ("EIO", "ENOSPC", "EPERM", "EINVAL", "EOPNOTSUPP"):
            for i in sorted({1, 2, 3, m // 2, m - 1, m} & set(range(1, m + 1))):
                make(T, k, "user.zcu"); r = run(k, T, ["strace", "-f", "-o", "/dev/null", "-e", f"inject={c}:error={e}:when={i}"])
                after(f"{k} {c} {i} {e}", k, T, r)
                if c == "fsync" and e in ("EIO", "ENOSPC"): ok(f"{k} {c} {i} {e}: says so", r.returncode != 0 and r.stderr)
    # Killed at any call, without a chance to clean up.
    for c, m in seen.items():
        if c in ("execve", "exit_group"): continue
        for i in sorted({1, m // 2, m} & set(range(1, m + 1))):
            make(T, k); run(k, T, ["strace", "-f", "-o", "/dev/null", "-e", f"inject={c}:signal=KILL:when={i}"])
            ok(f"{k} killed at {c} {i}", read(T + "/" + KINDS[k][1]) == IN[k] or whole(k, T))
    # Others write to the file, or put another in its place, while it is held up near the end.
    for c in ("fsync", "renameat2"):
        for what in ("grown", "rewritten", "replaced", "touched"):
            p = make(T, k); q = S.Popen(["strace", "-f", "-o", "/dev/null", "-e", f"inject={c}:delay_exit=600000:when=1", B + "/" + KINDS[k][0][0], *KINDS[k][0][1:], KINDS[k][1]], cwd=T, stderr=S.PIPE)
            for _ in range(400):
                if any(f != KINDS[k][1] and os.path.getsize(T + "/" + f) for f in os.listdir(T)): break
                time.sleep(.01)
            time.sleep(.25)
            if not os.path.exists(p): q.wait(); ok(f"{k} {what} during {c}", False, "already removed"); continue
            if what == "grown": open(p, "ab").write(b"NEW")
            elif what == "rewritten": f = open(p, "r+b"); f.write(b"NEW"); f.close()
            elif what == "replaced": open(T + "/n", "wb").write(b"NEW"); os.rename(T + "/n", p)
            else: os.utime(p, (1, 1))
            q.wait(); now = read(p)
            ok(f"{k} {what} during {c}", q.returncode != 0 and now is not None and (what == "touched" or b"NEW" in now), (q.returncode, q.stderr.read(), now and len(now)))
# File systems: one without attributes of users' own, and one that numbers files its own way.
def image(kind, mkfs, opts):
    i = f"{W}/{kind}.img"; m = f"{W}/{kind}"; os.mkdir(m); S.run(["truncate", "-s", "40M", i], check=True); S.run([*mkfs, i], check=True, stdout=S.DEVNULL, stderr=S.DEVNULL)
    S.run(["mount", "-o", "loop" + opts, i, m], check=True); os.mkdir(m + "/d"); return m + "/d"
fat = image("fat", ["mkfs.vfat"], ""); full = image("full", ["mkfs.ext4", "-q", "-m0"], "")
for k in KINDS:
    make(fat, k); after(k + " on FAT", k, fat, run(k, fat))
    make(full, k); f = open(full + "/fill", "wb")
    try:
        while True: f.write(bytes(65536)); f.flush()
    except OSError: pass
    try: f.close()
    except OSError: pass
    r = run(k, full); os.unlink(full + "/fill"); after(k + " on a full disk", k, full, r); ok(k + " on a full disk: says so", r.returncode != 0)
    # No room for the attribute: the original has to stay.
    make(T, k, "user.zcu"); r = run(k, T, ["strace", "-f", "-o", "/dev/null", "-e", "inject=fsetxattr:error=EOPNOTSUPP"])
    ok(k + ": no place for attributes", r.returncode != 0 and read(T + "/" + KINDS[k][1]) == IN[k] and whole(k, T) and b"not removed" in r.stderr, r.stderr)
    # With -k nothing is removed, so nothing has to wait for the disk.
    make(T, k); a = KINDS[k][0]; S.run([B + "/" + a[0], *[x for x in a[1:] if x != "--rm"], "-k", KINDS[k][1]], cwd=T); ok(k + " -k", read(T + "/" + KINDS[k][1]) == IN[k] and whole(k, T))
for m in (fat, full): S.run(["umount", os.path.dirname(m)])
print(n, "checks,", bad, "bad; files in", W); sys.exit(bad > 0)
