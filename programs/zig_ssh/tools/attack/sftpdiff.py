"""sftpdiff.py SECONDS SEED SERVER_A SERVER_B: the same requests to two SFTP servers in twin directories; replies and trees compared."""
import os, sys, random, struct, subprocess, tempfile, shutil, time, collections, stat, select
u = lambda n: struct.pack(">I", n & 0xffffffff); q = lambda n: struct.pack(">Q", n & (2**64 - 1))
def s(b): b = b.encode() if isinstance(b, str) else b; return u(len(b)) + b
end, rnd = time.time() + float(sys.argv[1]), random.Random(int(sys.argv[2])); servers = sys.argv[3:5]
NAMES = ["a", "b", "c", "d", "d/e", "d/f", "d/e/g", "l", "l/x", "loop", "nope/x", ".", "..", "../" + "T" + "/a", "./a", "d/../b", "d//f", "", "x" * 255, "x" * 256, "y/" * 2100 + "a", "a/", "d/", "\xff\xfe", "fifo", "ro", "secret", "a/b"]
BIG = [0, 1, 5, 100, 4096, 2**31 - 1, 2**31, 2**32 - 1, 2**32, 2**63 - 1, 2**63, 2**64 - 1, 2**64 - 5]
class Srv:
    def __init__(self, exe, root):
        self.root = root; self.p = subprocess.Popen([exe], cwd=root, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE); self.h = []
        self.raw(b"\1" + u(3)); self.reply()
    def raw(self, m): self.p.stdin.write(s(m)); self.p.stdin.flush()
    def rd(self, n):
        b = b""
        while len(b) < n:
            if not select.select([self.p.stdout], [], [], 8)[0]: raise TimeoutError("no reply")
            c = os.read(self.p.stdout.fileno(), n - len(b))
            if not c: raise EOFError(f"exit {self.p.wait()} {self.p.stderr.read()[-1500:]!r}")
            b += c
        return b
    def reply(self): return self.rd(struct.unpack(">I", self.rd(4))[0])
    def end(self): self.p.kill(); self.p.wait(); [f.close() for f in (self.p.stdin, self.p.stdout, self.p.stderr)]
def fresh(root):
    os.makedirs(root + "/d/e"); os.mkdir(root + "/ro")
    for n in ("a", "b", "d/f", "ro/z", "secret"): open(f"{root}/{n}", "wb").write(n.encode() * 50)
    os.symlink("d", root + "/l"); os.symlink("loop", root + "/loop"); os.symlink("/nowhere/x", root + "/dang")
    os.chmod(root + "/ro", 0o555); os.chmod(root + "/secret", 0)
def attrs(allow_big=True):
    f = 0; b = b""
    if rnd.random() < .4: f |= 1; b += q(rnd.choice([0, 1, 77, 2**63, 2**64 - 1, 2**40]))
    if rnd.random() < .1: f |= 2; b += u(rnd.choice([os.getuid(), 0, 2**32 - 1])) + u(rnd.choice([os.getgid(), 0, 2**32 - 1]))
    if rnd.random() < .4: f |= 4; b += u(rnd.choice([0o644, 0o600, 0o755, 0o4755, 0o100644, 0o7777, 0o700, 0xffffffff]) | 0o200)
    if rnd.random() < .4: f |= 8; b += u(rnd.choice([0, 1, 10**9, 2**31, 2**32 - 1])) * 2
    if rnd.random() < .05: f |= 0x80000000; b += u(1) + s("a@b") + s("v")
    return u(f) + b
def handle(srvs):
    if srvs[0].h and rnd.random() < .93: i = rnd.randrange(len(srvs[0].h)); return [x.h[i] for x in srvs]
    return [rnd.choice([b"", b"\xff" * 4, b"\0" * 7, b"\0\0\0\1\0\0\0\0\0", b"x" * 300])] * 2
def request(srvs):
    path = lambda: s(rnd.choice(NAMES[:12] if rnd.random() < .7 else NAMES).encode("latin-1"))
    k = rnd.choice(["open"] * 4 + ["close", "read", "read", "write", "write", "lstat", "stat", "fstat", "setstat", "fsetstat", "opendir", "readdir", "readdir", "remove", "mkdir", "rmdir", "realpath", "rename", "readlink", "symlink", "posix", "hard", "fsync", "lset", "junk"])
    n = dict(open=3, close=4, read=5, write=6, lstat=7, fstat=8, setstat=9, fsetstat=10, opendir=11, readdir=12, remove=13, mkdir=14, rmdir=15, realpath=16, stat=17, rename=18, readlink=19, symlink=20)
    ext = dict(posix="posix-rename@openssh.com", hard="hardlink@openssh.com", fsync="fsync@openssh.com", lset="lsetstat@openssh.com", junk="zz@y")
    head = bytes([n.get(k, 200)]) + u(7) + (s(ext[k]) if k in ext else b"")
    if k == "close":
        # Its number may name another file from then on, or none.
        hs = handle(srvs); [x.h.remove(h) for x, h in zip(srvs, hs) if h in x.h]; return k, [head + s(h) for h in hs]
    if k in ("fstat", "readdir", "fsync"): return k, [head + s(h) for h in handle(srvs)]
    if k == "fsetstat": a = attrs(); return k, [head + s(h) + a for h in handle(srvs)]
    if k == "read": t = q(rnd.choice(BIG)) + u(rnd.choice([0, 1, 10, 32768, 261120, 2**31, 2**32 - 1])); return k, [head + s(h) + t for h in handle(srvs)]
    if k == "write": t = q(rnd.choice(BIG[:5] if rnd.random() < .8 else BIG)) + s(rnd.randbytes(rnd.choice([0, 1, 10, 5000]))); return k, [head + s(h) + t for h in handle(srvs)]
    b = path()
    if b == s("fifo"): b = s("a")
    if k == "open": b += u(rnd.choice([1, 1, 2, 3, 3, 0, 4, 5, 6, 10, 11, 26, 27, 42, 43, 0x3f, 0xffffffff & ~0x30, 0x3b])) + attrs()
    if k in ("setstat", "mkdir", "lset"): b += attrs()
    if k in ("rename", "symlink", "posix", "hard"): b += path()
    return k, [head + b] * 2
def norm(m, root):
    t = m[0]
    # Which error it is differs widely, and says nothing.
    if t == 101: c = struct.unpack(">I", m[5:9])[0]; return ("status", c if c < 2 else "error")
    if t == 102: return ("handle",)
    if t == 103: return ("data", m[9:])
    if t == 105:
        f = struct.unpack(">I", m[5:9])[0]; return ("attrs", f, m[9:17], m[25:29]) if f & 1 else ("attrs", m[5:])
    if t == 104:
        c, i, o = struct.unpack(">I", m[5:9])[0], 9, []
        for _ in range(c):
            n = struct.unpack(">I", m[i:i + 4])[0]; name = m[i + 4:i + 4 + n]; i += 4 + n
            n = struct.unpack(">I", m[i:i + 4])[0]; i += 4 + n
            f = struct.unpack(">I", m[i:i + 4])[0]; i += 4 + (8 if f & 1 else 0) + (8 if f & 2 else 0) + (4 if f & 4 else 0) + (8 if f & 8 else 0)
            if name not in (b".", b".."): o.append(name.replace(root.encode(), b"ROOT"))
        if not o: return ("status", 1)
        return ("names", tuple(sorted(o)))
    return ("other", t)
def tree(root):
    o = {}
    for d, ds, fs in os.walk(root):
        for n in ds + fs:
            p = os.path.join(d, n); r = os.path.relpath(p, root)
            try: st = os.lstat(p)
            except PermissionError: o[r] = "closed to us"; continue
            o[r] = (oct(st.st_mode), st.st_size if not stat.S_ISDIR(st.st_mode) and not stat.S_ISLNK(st.st_mode) else 0, os.readlink(p) if os.path.islink(p) else "")
    return o
diffs, runs, reqs = {}, 0, 0; count = collections.Counter()
def clean(top):
    for d, ds, _ in os.walk(top): os.chmod(d, 0o755) if not os.path.islink(d) else None; [os.chmod(os.path.join(d, x), 0o755) for x in ds if not os.path.islink(os.path.join(d, x))]
    shutil.rmtree(top, ignore_errors=True)
while time.time() < end:
    runs += 1; top = tempfile.mkdtemp(prefix="sftpdiff."); roots = [f"{top}/{i}/T" for i in "AB"]
    for r in roots: os.makedirs(r); fresh(r)
    srvs = [Srv(e, r) for e, r in zip(servers, roots)]; hist = []
    try:
        for _ in range(rnd.randrange(5, 60)):
            k, ms = request(srvs); reqs += 1; hist.append((k, ms[0][5:45]))
            got = []
            for x, m in zip(srvs, ms):
                try: x.raw(m); got.append(x.reply())
                except (EOFError, TimeoutError, BrokenPipeError) as e: got.append(e)
            if any(isinstance(g, Exception) for g in got):
                key = (k, "DIED", *[str(g)[:300] if isinstance(g, Exception) else "fine" for g in got]); count[key] += 1; diffs.setdefault(key, hist[-3:]); break
            ns = [norm(g, r) for g, r in zip(got, [os.path.dirname(r) for r in roots])]
            if all(n[0] == "handle" for n in ns): [x.h.append(g[9:]) for x, g in zip(srvs, got)]
            if ns[0] != ns[1]:
                key = (k, str(ns[0])[:60], str(ns[1])[:60]); count[key] += 1; diffs.setdefault(key, hist[-3:])
                break
            t = [tree(r) for r in roots]
            if t[0] != t[1]:
                d = [(n, t[0].get(n), t[1].get(n)) for n in sorted(set(t[0]) | set(t[1])) if t[0].get(n) != t[1].get(n)][:2]
                key = (k, "TREE", str([x[1:] for x in d])); count[key] += 1; diffs.setdefault(key, (d, hist[-1])); break
    finally:
        [x.end() for x in srvs]; clean(top)
print(f"{runs} runs, {reqs} requests")
for k, n in count.most_common(60): print(n, k, "e.g.", str(diffs[k])[:260])
