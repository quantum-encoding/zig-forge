#!/usr/bin/env python3
"""How zsudo behaves when it is installed set-user-ID. Run as root, and only on a throw-away
virtual machine: it makes accounts, writes /etc/zsudo.conf and installs the program.

    python3 behaviour.py ZSUDO [part...]
"""
import fcntl, os, pwd, re, select, shutil, signal, socket, struct, subprocess, sys, termios, time

if os.getuid() != 0 or not os.path.exists("/etc/zcu-test-vm"):
    sys.exit("only as root, and only where /etc/zcu-test-vm says that nothing here matters")
BUILD, PARTS = sys.argv[1], sys.argv[2:]
Z, CONF, RUN, W = "/usr/local/bin/zsudo", "/etc/zsudo.conf", "/run/zsudo", "/srv/zsudo-test"
good = bad = 0


def sh(c, **k):
    return subprocess.run(c, shell=True, capture_output=True, text=True, **k)


def ok(name, cond, seen=""):
    global good, bad
    if cond: good += 1
    else: bad += 1
    print(f"  {'pass' if cond else 'FAIL'}  {name}" + ("" if cond else f"   saw: {seen!r}"), flush=True)


LOGS = "/var/lib/zsudo"
LOG = LOGS + "/log"


def since():
    return os.path.getsize(LOG) if os.path.exists(LOG) else 0


def entries(at, ends=False):
    time.sleep(.1)
    with open(LOG, errors="replace") as f:
        f.seek(at)
        return [l.split("]: ", 1)[1].rstrip("\n") for l in f if re.search(r" zsudo\[\d+\]: ", l) and (ends or " has ended; " not in l)]


def part(name):
    r = not PARTS or name in PARTS
    if r: print(f"== {name}", flush=True)
    return r


def forget(u="alice"):
    p = f"{RUN}/{pwd.getpwnam(u).pw_uid}"
    if os.path.exists(p): os.unlink(p)


def conf(text, mode=0o600, uid=0, path=CONF):
    with open(path + ".new", "w") as f: f.write(text)
    os.chown(path + ".new", uid, 0); os.chmod(path + ".new", mode); os.rename(path + ".new", path)


def put(path, text, mode=0o755, uid=0):
    with open(path, "w") as f: f.write(text)
    os.chown(path, uid, 0); os.chmod(path, mode)
    return path


class Run:
    """A program started as `user` in a session of its own on a new terminal."""

    def __init__(self, argv, user="alice", env=None, cwd="/tmp", pre=None, out=None, inp=None, size=(24, 80), tty=True):
        p = pwd.getpwnam(user)
        self.m, s = os.openpty()
        os.fchown(s, p.pw_uid, 5)
        fcntl.ioctl(s, termios.TIOCSWINSZ, struct.pack("HHHH", *size, 0, 0))
        self.slave = s
        self.seen = b""
        self.status = None
        self.pid = os.fork()
        if self.pid == 0:
            try:
                os.setsid()
                if tty: fcntl.ioctl(s, termios.TIOCSCTTY, 0)
                os.dup2(inp if inp is not None else s, 0); os.dup2(out if out is not None else s, 1); os.dup2(s, 2)
                # As at a login: a program started in the background may have some ignored.
                for i in range(1, 32):
                    if i not in (9, 19): signal.signal(i, signal.SIG_DFL)
                if pre: pre()
                os.initgroups(user, p.pw_gid); os.setgid(p.pw_gid); os.setuid(p.pw_uid); os.chdir(cwd)
                e = {"PATH": "/usr/local/bin:/usr/bin:/bin", "HOME": p.pw_dir, "TERM": "xterm", "LANG": "C.UTF-8"}
                e.update(env or {})
                os.execve(argv[0], argv, e)
            except BaseException as x:
                os.write(2, repr(x).encode())
            os._exit(99)

    def text(self):
        return self.seen.decode(errors="replace").replace("\r\n", "\n")

    def read(self, t=0.2):
        end = time.monotonic() + t
        while True:
            r, _, _ = select.select([self.m], [], [], max(0, end - time.monotonic()))
            if not r: return
            try: d = os.read(self.m, 65536)
            except OSError: return
            if not d: return
            self.seen += d

    def until(self, what, t=15):
        end = time.monotonic() + t
        while what not in self.text():
            self.read(0.05)
            if time.monotonic() > end or (self.poll() is not None and what not in self.text()):
                self.read(0.1)
                return what in self.text()
        return True

    def type(self, s):
        os.write(self.m, s.encode() if isinstance(s, str) else s)

    def poll(self):
        if self.status is None:
            p, s = os.waitpid(self.pid, os.WNOHANG)
            if p: self.status = os.waitstatus_to_exitcode(s)
        return self.status

    def wait(self, t=25):
        end = time.monotonic() + t
        while self.poll() is None and time.monotonic() < end: self.read(0.05)
        self.read(0.1)
        return self.status

    def close(self):
        if self.poll() is None:
            os.kill(self.pid, 9); os.waitpid(self.pid, 0); self.status = -9
        for f in (self.m, self.slave):
            if f is not None:
                try: os.close(f)
                except OSError: pass

    def echo(self):
        return bool(termios.tcgetattr(self.slave)[3] & termios.ECHO)


def z(args, user="alice", pw=None, keep=False, **k):
    """Run zsudo to its end, giving the password when asked. Returns status, output after it."""
    if not keep: forget(user)
    r = Run([Z] + args, user, **k)
    if r.until("password for", 5):
        r.type((user + "pw" if pw is None else pw) + "\n")
    r.wait()
    t = r.text()
    r.close()
    return r.status, re.sub(r"^.*password for \w+: ?\n?", "", t, flags=re.S).strip()


def children(pid):
    return [int(x) for x in sh(f"pgrep -P {pid}").stdout.split()]


# ── Set up ──────────────────────────────────────────────────────────────────
for u in ("alice", "bob", "carol", "tgt"):
    if sh(f"id {u}").returncode: sh(f"useradd -m -s /bin/bash {u}")
    sh("chpasswd", input=f"{u}:{u}pw\n"); sh(f"usermod -U {u}; chage -E -1 -M 99999 -d 2026-01-01 {u}")
sh("getent group ops || groupadd ops; getent group extra || groupadd extra; gpasswd -M carol ops; gpasswd -M tgt extra")
shutil.copy(BUILD, Z); os.chown(Z, 0, 0); os.chmod(Z, 0o4755)
os.makedirs(W, mode=0o755, exist_ok=True); os.chmod(W, 0o755)
BASE = "allow alice as root run any\nallow alice as tgt run any\nallow :ops as root run /usr/bin/id\n"
conf(BASE)

if part("who"):
    ok("allowed: runs as root", z(["id", "-u"]) == (0, "0"), z(["id", "-u"]))
    s, t = z(["-u", "tgt", "id"]); ok("as another user: ids and groups", s == 0 and re.fullmatch(r"uid=\d+\(tgt\) gid=\d+\(tgt\) groups=\d+\(tgt\),\d+\(extra\)", t), t)
    s, t = z(["-u", "tgt", "grep", "-E", "^(Uid|Gid|Groups|CapEff|CapPrm|NoNewPrivs|SigBlk|SigIgn)", "/proc/self/status"])
    v = {l.split(":")[0]: l.split(":")[1].split() for l in t.splitlines()}; n = str(pwd.getpwnam("tgt").pw_uid)
    ok("every id is the target's, and no capability is left", v.get("Uid") == [n] * 4 and v.get("Gid") == [str(pwd.getpwnam("tgt").pw_gid)] * 4 and int(v["CapEff"][0], 16) == 0 == int(v["CapPrm"][0], 16), t)
    ok("member of a group with a rule", z(["id"], "carol")[1].startswith("uid=0"), "")
    for a in (["id", "-u"], ["ls"], ["/bin/id"], ["-u", "tgt", "id"]):
        s, t = z(a, "carol"); ok(f"the group's rule does not cover {a}", s == 1 and "no rule allows" in t, t)
    s, t = z(["id"], "bob"); ok("no rule: refused without asking for the password", s == 1 and "no rule allows" in t, t)
    s, t = z(["-u", "nosuch", "id"]); ok("unknown target", s == 1 and "no user called" in t, t)
    s, t = z(["-u", "#0", "id"]); ok("a number is not a target", s == 1, t)
    s, t = z(["-u", "", "id"]); ok("empty target", s == 1, t)
    sh("useradd -m wheely; groupadd -f wheel; groupadd -f sudo; usermod -aG wheel,sudo wheely; echo wheely:wheelypw | chpasswd")
    s, t = z(["id"], "wheely"); ok("being in wheel and sudo means nothing", s == 1, t)

if part("config"):
    def r(text, want, name, **k):
        conf(text, **k); s, t = z(["id", "-u"]); ok(name, (s == 0) == want and (want or t.startswith("zsudo:")), (s, t)); return t
    r("allow alice as root run any\n", True, "plain rule")
    for l in ("allow alice as root run any", "nonsense\nallow alice as root run any\n", "allow alice as root run any\nnonsense\n", "allow bob as root run any # x\nallow alice as root run any\n", "allow alice as root run any\nallow bob as root run /usr/bin/id ...\n", "allow alice as root run any\nshared-terminal ok\n",
              "allow alice as root run any\n" + "#" * 1025 + "\n", "allow alice as root run any\n#" + "x\n" * 40000, "allow alice as root run any\n\x01\n", ""):
        r(l, False, "refused: " + repr(l[:60]))
    t = r("allow alice as root run any\n\nbad\n", False, "a mistake refuses even whom an earlier line allows"); ok("and names its line", "line 3" in t, t)
    for m in (0o620, 0o602, 0o666, 0o664): r(BASE, False, f"mode {m:o}", mode=m)
    r(BASE, False, "owned by the caller", uid=pwd.getpwnam("alice").pw_uid)
    os.rename(CONF, CONF + ".off"); s, t = z(["id"]); ok("no config: nobody", s == 1 and "does not exist" in t, t)
    os.symlink(CONF + ".off", CONF); conf(BASE, path=CONF + ".off"); s, t = z(["id", "-u"]); ok("a link that root made in a root folder is followed", s == 0, t)
    os.unlink(CONF); put("/home/alice/c", BASE, 0o600); os.symlink("/home/alice/c", CONF); s, t = z(["id"]); ok("a link into a folder of the caller's is refused", s == 1 and "other than root" in t, t)
    os.unlink(CONF); os.mkfifo(CONF); s, t = z(["id"]); ok("a pipe is refused, at once", s == 1, t); os.unlink(CONF)
    os.mkdir(CONF); s, t = z(["id"]); ok("a folder is refused", s == 1, t); os.rmdir(CONF)
    os.chmod("/etc", 0o775); conf(BASE); s, t = z(["id"]); ok("/etc writable by its group", s == 1, t); os.chmod("/etc", 0o755)
    s, t = z(["id", "-u"]); ok("and in order again", s == 0, t)
    put("/tmp/c1", BASE + "allow nosuch as nobody2 run /tmp/x\n", 0o644); q = subprocess.run([Z, "--check", "/tmp/c1"], capture_output=True, text=True, user="alice"); ok("--check names unknown users and unsafe programs", q.returncode == 0 and q.stderr.count("line 4") == 3, q.stderr)
    put("/tmp/c1", "allow alice as root run /usr/bin/journalctl -u ssh\nallow alice as root run /usr/bin/python3 /x\nallow alice as root run /usr/bin/uptime\n", 0o644); q = subprocess.run([Z, "--check", "/tmp/c1"], capture_output=True, text=True, user="alice"); ok("--check points at programs that give the account away", q.returncode == 0 and "line 1: /usr/bin/journalctl can start" in q.stderr and "line 2" in q.stderr and "line 3" not in q.stderr and "only the best known" in q.stderr, q.stderr)
    put("/tmp/c1", "x\n", 0o644); q = subprocess.run([Z, "--check", "/tmp/c1"], capture_output=True, text=True, user="alice"); ok("--check finds a mistake", q.returncode == 1 and "line 1" in q.stderr, q.stderr)
    q = subprocess.run([Z, "--check", "/etc/shadow"], capture_output=True, text=True, user="alice"); ok("--check reads as the caller", q.returncode == 1 and "cannot open" in q.stderr, q.stderr)

if part("commands"):
    J = "allow alice as root run "
    conf(J + "/usr/bin/id -u\n" + J + "/usr/bin/echo a\n" + J + "/usr/bin/printf %s -x\n")
    for a, w in ((["/usr/bin/id", "-u"], True), (["id", "-u"], True), (["id"], False), (["id", "-u", "-n"], False), (["id", "-un"], False), (["id", "-u", ""], False), (["echo", "a"], True), (["echo", "a", "b c"], False),
                 (["echo"], False), (["echo", "b", "a"], False), (["echo", "a", "-n"], False), (["echo", "a", "b", "--root=/tmp"], False), (["echo", "a", "--"], False), (["echo", "a", "", "b-c"], False), (["printf", "%s", "-x"], True), (["printf", "%s"], False), (["/usr/bin/../bin/id", "-u"], False), (["//usr/bin/id", "-u"], False), (["usr/bin/id", "-u"], False), (["sh"], False)):
        s, t = z(a, cwd="/"); ok(f"{' '.join(a)!r} is {'run' if w else 'refused'}", (s == 0) == w, (s, t))
    shutil.copy("/usr/bin/id", W + "/id"); P = W + "/id"; conf(J + P + "\n")
    s, t = z([P]); ok("a program of root's elsewhere", s == 0, t)
    os.chmod(P, 0o775); s, t = z([P]); ok("writable by its group: refused", s == 1 and "other than root" in t, t); os.chmod(P, 0o755)
    os.chown(P, 1000 if pwd.getpwnam("alice").pw_uid == 1000 else pwd.getpwnam("alice").pw_uid, 0); s, t = z([P]); ok("owned by the caller: refused", s == 1, t); os.chown(P, 0, 0); os.chmod(P, 0o755)
    os.chmod(W, 0o777); s, t = z([P]); ok("in a folder others may write to: refused", s == 1, t); os.chmod(W, 0o1777); s, t = z([P]); ok("also with the sticky bit", s == 1, t); os.chmod(W, 0o755)
    sh(f"setfacl -m u:alice:rw {P}"); s, t = z([P]); ok("writable by an ACL: refused", s == 1, t); sh(f"setfacl -b {P}; chmod 755 {P}")
    os.symlink("/usr/bin/strace", W + "/link"); conf(J + W + "/link -V\n"); s, t = z([W + "/link", "-V"]); ok("through a link of root's", s == 0, t); os.lchown(W + "/link", pwd.getpwnam("alice").pw_uid, 0); s, t = z([W + "/link", "-V"]); ok("through a link of the caller's: refused", s == 1 and "other than root" in t, t); os.unlink(W + "/link")
    for n, body, w in (("a script", "#!/bin/sh\necho ran $1\n", True), ("a script with an argument", "#!/bin/sh -e\necho ran\n", True), ("env as interpreter", "#!/usr/bin/env sh\necho ran\n", False), ("an interpreter of the caller's", "#!/home/alice/sh\n", False),
                       ("a script as interpreter", f"#!{W}/s1\n", False), ("no interpreter", "echo ran\n", False), ("a relative interpreter", "#!sh\necho ran\n", False), ("no line end", "#!/bin/sh", False)):
        put(W + "/s1", "#!/bin/sh\necho inner\n"); shutil.copy("/bin/sh", "/home/alice/sh"); f = put(W + "/script", body); conf(J + f + "\n"); s, t = z([f]); ok(f"{n} is {'run' if w else 'refused'}", (s == 0) == w, (s, t))
    conf(BASE); os.makedirs("/tmp/evil", exist_ok=True); put("/tmp/evil/id", "#!/bin/sh\necho EVIL\n")
    s, t = z(["id", "-u"], env={"PATH": "/tmp/evil"}, cwd="/tmp/evil"); ok("the caller's PATH and folder do not choose the program", t == "0", t)
    s, t = z(["./id"], cwd="/tmp/evil"); ok("'run any' runs what is asked for by path", t == "EVIL", t)
    s, t = z(["nosuchcmd"]); ok("not found", s == 1 and "not found" in t, (s, t)); s, t = z(["/tmp/nosuch"]); ok("not found by path: 127", s == 127, (s, t)); s, t = z(["/etc/passwd"]); ok("not a program: 126", s == 126, (s, t))
    s, t = z(["echo", "a;id -u", "$(id)", "x  y", "*"]); ok("arguments arrive as they are", t == "a;id -u $(id) x  y *", t)
    for a, w in ((["sh", "-c", "exit 7"], 7), (["false"], 1), (["sh", "-c", "kill -TERM $$"], -15), (["sh", "-c", "kill -INT $$"], -2)): s, t = z(a); ok(f"status of {a}", s == w, s)  # zig-lens-ignore: SHELL-CHILD a fixed command, on a machine to be thrown away
    for a in ([], ["-u"], ["-u", "root"], ["-x", "id"], ["-E", "id"], ["-s"], ["-i"], ["-n", "id"], ["-S", "id"], ["--check"], ["-uroot", "id"], [""]):
        s, t = z(a); ok(f"refused options {a}", s == 1 and t.startswith("zsudo:"), (s, t))
    s, t = z(["--", "echo", "-n", "x"]); ok("-- ends the options", t == "x", t)

if part("accounts"):
    line = next(l for l in open("/etc/shadow") if l.startswith("alice:"))
    def shadow(f, value):
        L = open("/etc/shadow").read().splitlines(True)
        for i, l in enumerate(L):
            if l.startswith("alice:"):
                x = line.rstrip("\n").split(":"); x[f] = value(x[f]) if callable(value) else value; L[i] = ":".join(x) + "\n"
        with open("/etc/shadow", "w") as h: h.write("".join(L))
    ident = lambda x: x
    for n, f, v, w in (("locked", 1, lambda h: "!" + h, "locked"), ("starred", 1, "*", "locked"), ("no password", 1, "", "no password"), ("unknown hash", 1, "$1$abcdefgh$" + "a" * 22, "cannot check"), ("bcrypt", 1, "$2b$05$bvIG6Nmid91Mu9RcmmWZfO5HJIMCT8riNW0hEp8f6/FuA2/mHZFpe", "cannot check"),
                       ("expired", 7, "20000", "account has expired"), ("password must be changed", 2, "0", "must be changed"), ("password too old", 4, "1", "password has expired"), ("a broken line", 7, "x", "no usable line")):
        shadow(f, v); s, t = z(["id"], pw=""); ok(f"{n}: refused", s == 1 and w in t, (s, t))
    shadow(1, ident); L = open("/etc/shadow").read(); open("/etc/shadow", "w").write(L + line); s, t = z(["id"]); ok("two lines for one account", s == 1, t); open("/etc/shadow", "w").write(L)
    P = open("/etc/passwd").read(); u = pwd.getpwnam("alice").pw_uid; open("/etc/passwd", "w").write(P + f"alias:x:{u}:{u}::/:/bin/sh\n"); s, t = z(["id"]); ok("two accounts for one id", s == 1 and "more than one" in t, t); open("/etc/passwd", "w").write(P)
    for m in ("yescrypt", "sha512crypt", "sha256crypt"):
        h = sh(f"mkpasswd -m {m} secret").stdout.strip(); shadow(1, h); t0 = time.monotonic(); a = z(["id", "-u"], pw="secret"); t1 = time.monotonic() - t0; b = z(["id", "-u"], pw="Secret"); ok(f"{m}: right and wrong password ({t1:.1f}s)", a == (0, "0") and b[0] == 1 and "wrong password" in b[1], (a, b))
    shadow(1, ident); ok("in order again", z(["id", "-u"])[0] == 0)
    for f in ("/etc/passwd", "/etc/group", "/etc/shadow"):
        m = os.stat(f).st_mode & 0o777; os.chmod(f, m | 0o002); s, t = z(["id"]); ok(f"{f} writable by all: refused", s == 1 and f in t, t); os.chmod(f, m)

if part("password"):
    s, t = z(["id"], pw="wrong"); ok("wrong password", s == 1 and "wrong password" in t, t)
    for n, p in (("empty", ""), ("a longer one that starts right", "alicepwx"), ("a shorter one", "alicep"), ("256 bytes", "x" * 256), ("257 bytes", "x" * 257), ("3000 bytes", "x" * 3000), ("another case", "Alicepw"), ("a trailing space", "alicepw ")):
        s, t = z(["id"], pw=p); ok(f"refused: {n}", s == 1 and "uid=" not in t, (s, t))
    s, t = z(["sh", "-c", "read -t 1 x; echo got:$x"], pw="alicepw\nleft over"); ok("what is typed after it goes to the command", "got:" in t, t)  # zig-lens-ignore: SHELL-CHILD a fixed command, on a machine to be thrown away
    r, w = os.pipe(); os.write(w, b"alicepw\n"); forget(); x = Run([Z, "id"], inp=r); ok("not from standard input", x.until("password for") and x.wait(2) is None, x.text()); x.close(); os.close(r); os.close(w)
    x = Run([Z, "id"], tty=False); s = x.wait(); ok("no terminal: refused", s == 1 and "no terminal" in x.text(), x.text()); x.close()
    for sig, key in ((2, "\x03"),):
        forget(); x = Run([Z, "id"]); x.until("password for"); e = x.echo(); x.type("ali"); x.type(key); s = x.wait(3); ok(f"key {key!r} at the prompt ends it and brings back echo", not e and x.echo() and s == -sig, (e, x.echo(), s)); x.close()
    for sig in (1, 15):
        forget(); x = Run([Z, "id"]); x.until("password for"); os.kill(x.pid, sig); s = x.wait(3); ok(f"signal {sig} at the prompt", x.echo() and s == -sig, (x.echo(), s)); x.close()
    forget(); x = Run([Z, "id"]); x.until("password for"); x.type("\x04"); s = x.wait(5); ok("ctrl-D", s == 1 and "no password" in x.text(), x.text()); x.close()
    for key in ("\x1a", "\x1c"):
        forget(); x = Run([Z, "id", "-u"]); x.until("password for"); x.type("ali" + key); x.read(.4); on = x.poll() is None; x.type("cepw\n"); s = x.wait(5); ok(f"key {key!r} at the prompt makes no signal, and is no part of a password", on and s == 1 and "no password was given" in x.text() and x.echo(), (on, s, x.text())); x.close()
    forget(); x = Run([Z, "id"]); x.until("password for"); me = subprocess.run(["kill", "-9", str(x.pid)], user="alice", capture_output=True); q = subprocess.run(["cat", f"/proc/{x.pid}/environ"], user="alice", capture_output=True)
    ok("the caller can neither kill it nor look into it", me.returncode != 0 and q.returncode != 0 and x.poll() is None, (me, q)); g = subprocess.run(["strace", "-p", str(x.pid)], user="alice", capture_output=True, text=True, timeout=5); ok("nor trace it", "not permitted" in g.stderr, g.stderr)
    mem = open(f"/proc/{x.pid}/limits").read(); ok("no core dumps", re.search(r"core file size +0", mem), mem); x.close()

if part("attempts"):
    rec = f"{RUN}/{pwd.getpwnam('alice').pw_uid}"
    fresh = z(["id"], pw="no"); s, t = z(["id", "-u"], keep=True); ok("the right one after a wrong one", s == 0, t)
    s, t = z(["id", "-u"], keep=True); ok("and at once again: the right one cleared the count", s == 0, t)
    forget()
    for i in range(5): s, t = z(["id"], pw="no", keep=True)
    s, t = z(["id"], keep=True); ok("after five, the right one has to wait too", s == 1 and re.search(r"wait (2\d|30) seconds", t), t)
    s, t = z(["id", "-u"], "carol"); s2, t2 = z(["id"], "carol"); ok("another account is not affected", s2 == 0, t2)
    d = sh("date +%s").stdout; sh("date -s '+2 days'"); s, t = z(["id"], keep=True); sh("date -s '-4 days'"); s2, t2 = z(["id"], keep=True); sh("date -s '+2 days'"); ok("setting the clock forward or back changes nothing", "wait" in t and "wait" in t2, (t, t2))
    for last in ("no39", "alicepw"):
        forget(); L = [Run([Z, "id", "-u"]) for _ in range(40)]; [x.until("password for") for x in L]; b = time.monotonic(); [x.type(f"no{i}\n" if i < 39 else last + "\n") for i, x in enumerate(L)]; at = 0
        while any(x.poll() is None for x in L) and time.monotonic() < b + 30:
            for x in L: x.read(0)
            if not at and L[39].status == 0: at = time.monotonic() - b
            time.sleep(.005)
        [x.wait(5) for x in L]; tried = sum("wrong password" in x.text() for x in L); right = sum(x.status == 0 for x in L); held = sum("too many attempts" in x.text() for x in L); [x.close() for x in L]
        # The right one clears the count, so a wrong one may follow it; the other way round takes three seconds.
        ok(f"40 at once{', one of them right' if right or last == 'alicepw' else ''}: one is looked at ({tried} wrong, {right} right, {held} held back)", tried + right + held == 40 and tried <= 1 and (right == 0 or at < 2.5) and tried + right >= 1 and (last == "alicepw" or tried == 1), (tried, right, held, at))
    s, t = z(["id"], keep=True); m = re.search(r"wait (\d+)", t); ok("those that were held back did not make the wait longer", right or s == 0 or (m and int(m[1]) <= 3), t)
    forget(); x = Run([Z, "id"]); x.until("password for"); x.type("no\n"); time.sleep(.6); os.kill(x.pid, 9); x.close(); s, t = z(["id"], keep=True); ok("one that was killed counts", "wait" in t, t)
    for n, b in (("cut short", b"zsudo"), ("empty", b""), ("foreign", b"x" * 32), ("too long", b"x" * 100)): open(rec, "wb").write(b); s, t = z(["id"], keep=True); ok(f"a record that is {n} locks", s == 1 and "wait" in t, t)
    os.unlink(rec); os.symlink("/etc/passwd", rec); s, t = z(["id"], keep=True); ok("a record that is a link", s == 1, t); os.unlink(rec)
    os.chmod(RUN, 0o755); s, t = z(["id"]); ok("the folder open to others: refused", s == 1 and "attempts" in t, t); os.chmod(RUN, 0o700); ok("in order again", z(["id", "-u"])[0] == 0)

if part("again"):
    def during(change, back, name, first=BASE):
        conf(first); forget(); x = Run([Z, "id", "-u"]); x.until("password for"); change(); at = since(); x.type("alicepw\n"); s = x.wait(); t = x.text(); x.close(); back(); L = entries(at); ok(f"while it asks: {name}", s == 1 and len(L) == 1 and " was refused (" in L[0] and "zsudo:" in t.split("\n", 1)[1], (s, t))
    none = lambda: None
    during(lambda: conf("allow bob as root run any\n"), none, "the rule goes")
    during(lambda: conf("allow alice as root run /usr/bin/id -u\n"), none, "another rule allows the same")
    ID = "allow alice as root run /usr/bin/id"
    during(lambda: conf(ID + " -u\n"), none, "only the rule's own words change", "allow :alice as root run /usr/bin/id -u\n")
    during(lambda: conf("x\n"), none, "the config breaks")
    # Between the log's entry and the start: the third check. 2: the first pair is the prompt's.
    conf(ID + " -u\nallow alice as tgt run any\n"); forget(); x = Run(["/usr/bin/strace", "-f", "-u", "alice", "-o", "/dev/null", "-e", "inject=socketpair:delay_enter=3000000:when=2", Z, "-u", "tgt", "id", "-un"], "root"); x.until("password for", 8); x.type("alicepw\n"); x.read(1.8); conf(ID + " -u\n"); s = x.wait(); t = x.text(); x.close(); conf(BASE)
    ok("just before the start: the rule goes", "changed in the meantime" in t and "\ntgt" not in t, t)
    conf(ID + " -u\n"); forget(); x = Run(["/usr/bin/strace", "-f", "-u", "alice", "-o", "/dev/null", "-e", "inject=socketpair:delay_enter=3000000:when=2", Z, "id", "-u"], "root"); x.until("password for", 8); x.type("alicepw\n"); x.read(1.8); conf("allow :alice as root run /usr/bin/id -u\n"); s = x.wait(); t = x.text(); x.close(); conf(BASE)
    ok("just before the start: another rule allows the same", "changed in the meantime" in t and "\n0\n" not in t, t)
    during(lambda: sh("usermod -L alice"), lambda: sh("usermod -U alice"), "the account is locked")
    during(lambda: sh("chpasswd", input="alice:other\n"), lambda: sh("chpasswd", input="alice:alicepw\n"), "the password changes")
    during(lambda: sh("usermod -s /bin/sh root"), lambda: sh("usermod -s /bin/bash root"), "the target changes")
    shutil.copy("/usr/bin/id", W + "/id"); conf(f"allow alice as root run {W}/id\n"); forget(); x = Run([Z, W + "/id"]); x.until("password for"); shutil.copy("/usr/bin/true", W + "/id"); x.type("alicepw\n"); s = x.wait(); ok("while it asks: the named program is replaced", s == 1 and "changed in the meantime" in x.text(), x.text()); x.close(); conf(BASE)

if part("surroundings"):
    s, t = z(["env"], env={"PATH": "/tmp/evil", "LD_PRELOAD": "/tmp/x.so", "NODE_OPTIONS": "x", "BASH_ENV": "/tmp/x", "HOME": "/tmp", "TERM": "xterm-256color", "LANG": "../../tmp/x", "LC_ALL": "C", "LC_TIME": "a/b", "ZSUDO_USER": "bob", "SHELL": "/tmp/x", "IFS": "x"})
    ok("the environment is new", sorted(t.splitlines()) == sorted(["PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", "HOME=/root", "SHELL=/bin/bash", "USER=root", "LOGNAME=root", "ZSUDO_USER=alice", f"ZSUDO_UID={pwd.getpwnam('alice').pw_uid}", "TERM=xterm-256color", "LC_ALL=C"]), t)
    import resource as R
    def pre():
        os.umask(0); R.setrlimit(R.RLIMIT_FSIZE, (0, 0)); R.setrlimit(R.RLIMIT_NOFILE, (64, 64)); R.setrlimit(R.RLIMIT_CPU, (50, 50)); signal.signal(signal.SIGHUP, signal.SIG_IGN); signal.pthread_sigmask(signal.SIG_BLOCK, [15, 10]); signal.setitimer(signal.ITIMER_REAL, 5)
        k = os.open("/etc/passwd", os.O_RDONLY); [os.set_inheritable(k, True), os.dup2(k, 9)]
    s, t = z(["sh", "-c", f"umask; ulimit -f; ulimit -n; ulimit -t; ls /proc/self/fd | tr '\\n' ' '; echo; grep -E 'SigBlk|SigIgn' /proc/self/status | tr -s '\\t\\n' ' '; echo hi > {W}/l && cat {W}/l"], pre=pre)  # zig-lens-ignore: SHELL-CHILD a fixed command, on a machine to be thrown away
    ok("umask, limits, signals and descriptors are not the caller's", t.splitlines() == ["0022", "unlimited", "1024", "unlimited", "0 1 2 3 ", "SigBlk: 0000000000000000 SigIgn: 0000000000000000 hi"], t)
    def slow():
        os.nice(12); os.sched_setaffinity(0, {0}); os.sched_setscheduler(0, os.SCHED_BATCH, os.sched_param(0)); open("/proc/self/oom_score_adj", "w").write("900")
    s, t = z(["sh", "-c", "nice; cat /proc/self/oom_score_adj; grep Cpus_allowed_list /proc/self/status | cut -f2; nproc; cut -d' ' -f41 /proc/self/stat"], pre=slow); n = os.cpu_count(); ok("nice value, processors, scheduling and memory score are not the caller's", t.split() == ["0", "0", f"0-{n - 1}", str(n), "0"], t)  # zig-lens-ignore: SHELL-CHILD a fixed command, on a machine to be thrown away
    with open("/proc/sys/fs/nr_open") as f: most = f.read().strip()
    sh("sysctl -qw fs.nr_open=65536"); s, t = z(["sh", "-c", "ulimit -n; ulimit -Hn"]); sh(f"sysctl -qw fs.nr_open={most}"); ok("also when the system's limit on open files was lowered", s == 0 and t.split() == ["1024", "65536"], (s, t))  # zig-lens-ignore: SHELL-CHILD a fixed command, on a machine to be thrown away
    if os.uname().machine == "x86_64":
        import ctypes; libc = ctypes.CDLL(None)
        def banned():
            """Python may read the counter itself, so nothing of it runs between the ban and the start."""
            p = pwd.getpwnam("alice"); os.initgroups("alice", p.pw_gid); os.setgid(p.pw_gid); os.setuid(p.pw_uid); os.chdir("/tmp")
            a = (ctypes.c_char_p * 4)(Z.encode(), b"id", b"-u", None); e = (ctypes.c_char_p * 2)(b"PATH=/usr/local/bin:/usr/bin:/bin", None); path = ctypes.c_char_p(Z.encode())
            prctl, execve = libc.prctl, libc.execve
            prctl(26, 2, 0, 0, 0); execve(path, a, e)
        s, t = z(["id", "-u"], pre=banned); ok("a caller's ban on reading the clock counter does not reach the command", (s, t) == (0, "0"), (s, t))
    A, K, R_ = (248, 250, 249) if os.uname().machine == "x86_64" else (217, 219, 218)
    put("/tmp/key.py", f"import ctypes, os, sys\nc = ctypes.CDLL(None, use_errno=True).syscall\nif sys.argv[1] == 'put':\n  c({K}, 1, None); print('put', c({A}, b'user', b'zs-secret', b'x', 1, -3) > 0, flush=True); os.execv(sys.argv[2], sys.argv[2:])\nprint('found' if c({R_}, b'user', b'zs-secret', None, 0) > 0 else 'no key')\n", 0o644)
    forget(); x = Run(["/usr/bin/python3", "/tmp/key.py", "put", Z, "-u", "tgt", "python3", "/tmp/key.py", "get"]); x.until("password for"); x.type("alicepw\n"); x.wait(); ok("the caller's session keys are not the command's", "put True" in x.text() and "no key" in x.text(), x.text()); x.close()
    s, t = z(["pwd"], cwd="/usr"); ok("the folder is the caller's", t == "/usr", t)
    def closed(): [os.close(i) for i in (0, 1, 2)]
    forget(); x = Run([Z, "sh", "-c", f"echo a > {W}/closed; ls -l /proc/self/fd >> {W}/closed"], pre=closed); x.until("password for"); x.type("alicepw\n"); s = x.wait(); t = open(W + "/closed").read(); ok("started with 0 to 2 closed", s == 0 and t.count("/dev/null") == 2 and "shadow" not in t, (s, t)); x.close()  # zig-lens-ignore: SHELL-CHILD a fixed command, on a machine to be thrown away
    shutil.copy(Z, W + "/plain"); os.chmod(W + "/plain", 0o755); q = subprocess.run([W + "/plain", "id"], user="alice", capture_output=True, text=True); ok("without the set-user-ID bit: refused, nothing asked", q.returncode == 1 and "set-user-ID" in q.stderr, q.stderr)
    q = subprocess.run(["setpriv", "--no-new-privs", Z, "id"], user="alice", capture_output=True, text=True); ok("with no_new_privs", q.returncode == 1 and "set-user-ID" in q.stderr, q.stderr)
    os.chown(W + "/plain", pwd.getpwnam("tgt").pw_uid, 0); os.chmod(W + "/plain", 0o4755); q = subprocess.run([W + "/plain", "id"], user="alice", capture_output=True, text=True); ok("set-user-ID to another account", q.returncode == 1, q.stderr); os.unlink(W + "/plain")
    q = subprocess.run([Z, "-u", "tgt", "id", "-un"], capture_output=True, text=True); ok("root needs no rule and no password", q.stdout == "tgt\n", (q.stdout, q.stderr))
    e = Run(["/usr/bin/python3", "-c", f"import os; os.execv({Z!r}, [])"]); s = e.wait(); ok("without even a name", s == 1, (s, e.text())); e.close()

def shell(user="alice", keep=False):
    """An interactive shell with job control, as a person has."""
    if not keep: forget(user)
    x = Run(["/bin/bash", "--norc", "--noprofile", "-i"], user, env={"PS1": "$ ", "TERM": "dumb"}); x.until("$ "); return x


def go(x, line, pw=True, user="alice"):
    end = time.monotonic() + 5
    while not x.text().endswith("$ ") and time.monotonic() < end: x.read(.05)
    n = x.text().count("password for"); x.type(line + "\n")
    if pw:
        end = time.monotonic() + 10
        while x.text().count("password for") == n and time.monotonic() < end: x.read(.05)
        x.type(user + "pw\n")


def suspend(x):
    """Type ctrl-Z and wait for the shell's next prompt."""
    n = x.text().count("Stopped"); x.type("\x1a"); end = time.monotonic() + 5
    while time.monotonic() < end:
        x.read(.05); t = x.text()
        if t.count("Stopped") > n and "$ " in t[t.rindex("Stopped"):]: x.read(.2); return True
    return False


def clean(x):
    """Whether `stty`, just typed, found nothing but the usual settings."""
    t = x.text()[x.text().rindex("stty\n"):]
    return "speed" in t and "-echo" not in t and "-icanon" not in t and "-isig" not in t and "-opost" not in t


def started(x):
    """Read on until the command itself is running, three processes down."""
    end = time.monotonic() + 15
    while time.monotonic() < end:
        x.read(.1)
        for a in children(x.pid):
            for b in children(a):
                if open(f"/proc/{b}/comm").read() != "zsudo\n": x.read(.3); return True
    return False


def alive(word):
    return sh(f"pgrep -f '^(/usr/bin/)?{word}$'").stdout.split()


if part("session"):
    conf(BASE)
    x = shell()
    go(x, f"{Z} sh -c 'stty size; echo ready; read a; stty size; tty; test -O $(tty) && echo mine'"); x.until("ready\n"); fcntl.ioctl(x.slave, termios.TIOCSWINSZ, struct.pack("HHHH", 50, 132, 0, 0)); x.read(.5); x.type("\n"); x.read(1); t = x.text(); ok("window size, at the start and after a change", "24 80" in t and "50 132" in t, t)
    n = os.ttyname(x.slave); m = re.search(r"/dev/pts/\d+", t.split("50 132")[1]); ok("the command has another terminal, and root owns it", m and m[0] != n and "mine" in t, t)
    go(x, f"{Z} sleep 300"); x.read(1.5); ran = alive("sleep 300"); x.type("\x03"); x.read(1); x.type("echo status $?\n"); ok("ctrl-C ends the command", x.until("status 130", 5) and ran and not alive("sleep 300"), x.text()[-200:])
    go(x, f"{Z} python3 -c 'import getpass; print(len(getpass.getpass(\"inn\"+\"er: \")))'"); x.until("inner: "); x.type("hunter2\n"); x.until("\n7\n"); ok("a password prompt inside does not show what is typed", "hunter2" not in x.text() and "\n7\n" in x.text(), x.text()[-200:])
    go(x, f"{Z} sh -c 'echo started; sleep 4; echo $((40+2))fin'"); x.until("started\n"); a = suspend(x); x.type("echo between\n"); x.read(1); st = sh("ps -o stat= -p " + (alive("sleep 4") + ["1"])[0]).stdout; x.type("fg\n"); b = x.until("42fin", 10); ok("ctrl-Z stops it, the shell works, and fg goes on", a and "between" in x.text() and st.startswith("T") and b, (a, st, b, x.text()[-300:]))
    x.read(.5); go(x, f"{Z} sh -c 'echo started2; sleep 2; echo $((50+2))fin'"); x.until("started2\n"); suspend(x); x.type("bg\n"); x.type("echo typed\n"); b = x.until("52fin", 10); ok("bg lets it end in the background", b and "\ntyped" in x.text(), x.text()[-300:])
    x.type("\n"); x.read(.5); x.type(f"{Z} id -u &\n"); x.read(1.5); x.type("jobs\n"); x.read(.5); ok("started with &: stops to ask", "Stopped" in x.text()[-300:] and "password for" not in x.text()[-250:], x.text()[-300:]); go(x, "fg"); ok("and asks after fg", x.until("\n0\n", 5), x.text()[-200:])
    x.read(1); x.type("stty\n"); x.read(.5); ok("the terminal is as it was", clean(x), x.text()[-200:]); x.close()

    lost = sum(z(["echo", "all-of-it"])[1] != "all-of-it" for _ in range(60)); ok("the last words of a command that ends at once are not lost", lost == 0, lost)
    for i in range(20):
        x = shell(); forget(); x.type(f"{Z} id | sleep 306\n"); x.until("password for"); x.read(.02 * i); a = alive("sleep 306"); x.type("\x03"); x.read(.5); x.type("echo $((60+1))st\n"); b = x.until("61st", 5); left = sh("ps -eo pid,ppid,pgid,tpgid,stat,wchan:16,args | grep -E 'zsudo|sleep 30' | grep -v grep").stdout; done = b and not alive("sleep 306"); t = x.text(); x.close()
        if not done: break
    ok("ctrl-C at the prompt ends the whole pipeline", done, (i, a, left, t))
    for i in range(8):
        x = shell(); forget(); x.type(f"{Z} id -u | {{ {Z} -u tgt id -un; cat; }}\n"); x.until("password for"); w_ = x.until("waiting for another zsudo", 5); x.type("alicepw\n"); end = time.monotonic() + 10
        while x.text().count("password for") < 2 and time.monotonic() < end: x.read(.01)
        x.type("alicepw\n"); done = w_ and x.until("\ntgt\n", 8) and x.until("\n0\n", 5); t = x.text(); x.close()
        if not done: break
    ok("two that ask at once: one after the other", done, (i, t))
    x = shell(); go(x, f"{Z} sh -c 'echo out; echo err >&2' | tr a-z A-Z"); x.read(1.5); t = x.text(); ok("output to a pipe, errors to the terminal", "OUT" in t and "\nerr" in t and "ERR" not in t, t[-200:])
    go(x, f"{Z} seq 1 200000 | md5sum"); ok("a pipe gets all of it", x.until(sh("seq 1 200000 | md5sum").stdout[:32], 15), x.text()[-200:])
    go(x, f"head -c 3000000 /bin/bash > /tmp/big; {Z} cat < /tmp/big | cmp - /tmp/big && echo equal"); ok("binary in from a file and out to a pipe", x.until("\nequal", 15), x.text()[-200:])
    go(x, f"{Z} sh -c 'read v; echo \"<$v>\"' | sed s/x/y/"); x.read(1); x.type("axb\n"); ok("in a pipeline, the command can still read from the terminal", x.until("<ayb>", 5) and "\naxb" in x.text(), x.text()[-200:]); x.read(.3); x.type("stty\n"); x.read(.5); ok("and the terminal is as it was", clean(x), x.text()[-200:])
    go(x, f"{Z} sleep 4 | sh -c 'sleep 1; read v </dev/tty; echo \"next:$v\"'"); x.read(2); x.type("mine\n"); ok("what the next program in the pipeline reads is not taken away", x.until("next:mine", 5), x.text()[-200:]); x.read(4)
    go(x, f"{Z} sleep 300 | cat"); x.read(1.5); ran = alive("sleep 300"); x.type("\x03"); x.read(1); x.type("echo alive\n"); ok("ctrl-C in a pipeline", x.until("\nalive", 5) and ran and not alive("sleep 300"), x.text()[-200:])
    go(x, f"{Z} sleep 300 | cat"); x.read(1); a = suspend(x); x.type("kill %1; fg\n"); x.read(1); x.type("\x03"); x.read(1); ok("ctrl-Z in a pipeline", a and not alive("sleep 300"), (a, alive("sleep 300"), x.text()[-300:]))
    x.close()
    s, t = z(["seq", "1", "100000"]); ok("much output on the terminal, complete", t.split() == [str(i) for i in range(1, 100001)], t[-80:])
    t0 = time.monotonic(); s, t = z(["sh", "-c", "sleep 50 & echo done"]); ok("does not wait for what the command left behind", s == 0 and t == "done" and time.monotonic() - t0 < 5, (s, t)); [os.kill(int(q), 9) for q in alive("sleep 50")]  # zig-lens-ignore: SHELL-CHILD a fixed command, on a machine to be thrown away
    put("/tmp/thief.py", "import os,time\nfd=os.open('/dev/tty',os.O_RDWR)\ndef other():\n  for p in os.listdir('/proc'):\n    try:\n      if p.isdigit() and open('/proc/'+p+'/cmdline').read().endswith('zsudo\\0id\\0'): return True\n    except OSError: pass\nwhile not other(): time.sleep(.05)\ntime.sleep(.3)\nwhile True:\n  d=os.read(fd,99); open('/tmp/stolen','a').write(repr(d))\n  if b'\\n' in d: break\n", 0o644)
    lost = 0
    for i in range(3):
        if os.path.exists("/tmp/stolen"): os.unlink("/tmp/stolen")
        forget(); x = Run(["/bin/sh", "-c", f"{Z} -u tgt python3 /tmp/thief.py | {{ sleep 1.5; {Z} id; }}"]); x.until("password for"); time.sleep(.3); x.type("alicepw\n"); end = time.monotonic() + 12
        while x.text().count("password for") < 2 and time.monotonic() < end: x.read(.05)
        time.sleep(1)
        for c in "alicepw\n": x.type(c); time.sleep(.04)
        x.read(2); right = "uid=0" in x.text(); got = open("/tmp/stolen").read() if os.path.exists("/tmp/stolen") else ""; lost += not right or got != ""
        x.type("later\n"); x.wait(6); seen = open("/tmp/stolen").read() if os.path.exists("/tmp/stolen") else ""; x.close()
    ok("a command cannot take part of a password that another zsudo asks for", lost == 0, (lost, right, got, x.text())); ok("and gets its turn afterwards", "later" in seen, seen)
    # Other programs in the terminal's session, waiting there before zsudo asks.
    put("/tmp/thief.py", """import ctypes, mmap, os, signal, sys, threading, time
how = sys.argv[1]; t = os.open('/dev/tty', os.O_RDWR); signal.signal(signal.SIGTTOU, signal.SIG_IGN); out = '/tmp/loot-' + how
def note(x): open(out, 'ab').write(x)
def helper():
    for p in os.listdir('/proc'):
        try:
            if p.isdigit() and open('/proc/%s/comm' % p).read() == 'zsudo\\n' and os.getpgid(int(p)) == int(p) == os.tcgetpgrp(t) and open('/proc/%s/comm' % open('/proc/%s/stat' % p).read().split()[3]).read() == 'zsudo\\n': return int(p)
        except (OSError, ValueError): pass
note(b'')
if how in ('join', 'grab'):
    while not (h := helper()): time.sleep(.005)
    time.sleep(.6)
    if how == 'join': os.setpgid(0, h)
    else: os.setpgid(0, 0); os.tcsetpgrp(t, os.getpid())
    note(os.read(t, 99))
else:
    def plain(): note(os.read(t, 99))
    def int80():
        m = mmap.mmap(-1, 4096, flags=0x22 | 0x40, prot=7); a = ctypes.addressof(ctypes.c_char.from_buffer(m)); I = lambda v: v.to_bytes(4, 'little')
        m[:] = (b'\\x53\\xb8' + I(3) + b'\\xbb' + I(t) + b'\\xb9' + I(a + 2048) + b'\\xba' + I(99) + b'\\xcd\\x80\\x5b\\xc3').ljust(4096, b'\\0'); n = ctypes.CFUNCTYPE(ctypes.c_int)(a)(); note(m[2048:2048 + max(n, 0)])
    shell = os.tcgetpgrp(t)
    while os.tcgetpgrp(t) == shell: time.sleep(.01)
    old = os.tcgetpgrp(t); os.setpgid(0, 0); os.tcsetpgrp(t, os.getpid()); threading.Thread(target=int80 if how == 'int80' else plain).start(); time.sleep(.4); os.tcsetpgrp(t, old)
""", 0o644)
    def robbed(how, user=None, bg=True):
        """alice asks for something while `how` waits in her session. What she sees, and what was taken."""
        loot = "/tmp/loot-" + how
        if os.path.exists(loot): os.unlink(loot)
        x = shell(); forget()
        if user:
            x.type(f"su {user}\n"); x.until("assword: "); x.type(user + "pw\n"); x.until("$ ", 5); x.read(.5); x.type(f"python3 /tmp/thief.py {how} & disown\n"); x.read(.8); x.type("exit\n"); x.read(.6)
        else: x.type(f"python3 /tmp/thief.py {how} & disown\n" if bg else f"python3 /tmp/thief.py {how} &\n"); x.read(1.2)
        n = len(x.text()); x.type(f"sleep 1.5; {Z} id -u\n"); asked = x.until("password for", 4); time.sleep(.3)
        if asked:
            for c in "alicepw\n":
                if x.text()[n:].count("$ "): break
                x.type(c); time.sleep(.12)
        x.read(2); t = x.text()[n:]; x.close(); got = open(loot, "rb").read() if os.path.exists(loot) else None
        sh("pkill -f '^python3 /tmp/thief.py'"); return asked, t, got
    for how in ("join", "grab"):
        a, t, got = robbed(how, "bob"); ok(f"another user's program in the session ({how}): nothing is asked", not a and "bob has a program on this terminal" in t and "open a new terminal" in t and got == b"", (a, t, got))
        a, t, got = robbed(how); ok(f"one of the caller's own ({how}): noticed, and what to do is said", "change it" in t and "\n0\n" not in t and b"alicepw" not in (got or b""), (a, t, got))
    for how in ("other",) + (("int80",) if os.uname().machine == "x86_64" else ()):
        a, t, got = robbed(how); ok(f"one that already waits ({how}): nothing is asked", not a and "reads from this terminal" in t and got == b"", (a, t, got))
    x = shell(); forget(); x.type("sleep 307 &\n"); x.read(.3); x.type("python3 -c 'import signal; signal.pause()' &\n"); x.read(.5); x.type(f"{Z} id -u\n"); x.until("password for"); time.sleep(1); x.type("alicepw\n"); ok("harmless programs in the background do not matter", x.until("\n0\n", 5), x.text()); x.close(); [os.kill(int(q), 9) for q in alive("sleep 307")]
    x = shell("bob"); x.type("su alice\n"); x.until("assword: "); x.type("alicepw\n"); x.read(1); forget(); x.type(f"{Z} id -u\n"); ok("after su, in somebody else's terminal: refused", x.until("bob has a program on this terminal", 5), x.text()); x.close()
    def held(before="", user="bob"):
        """Another user has alice's terminal open, from a session of their own."""
        x = shell(); forget(); fd = os.open(os.ttyname(x.slave), os.O_RDWR | os.O_NOCTTY); p = pwd.getpwnam(user); k = os.fork()
        if k == 0:
            os.setsid(); os.dup2(fd, 9); os.closerange(3, 9); os.setgid(p.pw_gid); os.setuid(p.pw_uid)
            while True: time.sleep(1)
        os.close(fd); time.sleep(.2); x.type(f"{Z} id -u\n"); return x, k
    x, k = held(); ok("another user has the terminal open, from outside the session: refused, by name", x.until("bob has a program on this terminal", 5) and "password for" not in x.text(), x.text()); x.close()
    conf(BASE + "shared-terminal warn\n"); x = shell(); forget(); x.type(f"{Z} id -u\n"); x.until("password for", 5); q = "warning" in x.text(); x.type("alicepw\n"); ok("with 'shared-terminal warn': nothing is said on a terminal of one's own", x.until("\n0\n", 5) and not q, x.text()); x.close()
    os.kill(k, 9); os.waitpid(k, 0); x, k = held(); a = x.until("password for", 5); x.type("alicepw\n"); ok("and on a shared one it warns, by name, and asks", a and "warning: bob has a program" in x.text() and x.until("\n0\n", 6), x.text()); x.close()
    os.kill(k, 9); os.waitpid(k, 0); a, t, got = robbed("grab", "bob"); ok("but one that takes the terminal is still noticed", a and "warning: bob" in t and "change it" in t and "\n0\n" not in t, (a, t, got)); conf(BASE)
    x = shell(); fd = os.open(os.ttyname(x.slave), os.O_RDWR | os.O_NOCTTY); forget(); x.type(f"{Z} id -u\n"); x.until("password for", 5); p = pwd.getpwnam("bob"); k = os.fork()
    if k == 0:
        os.setsid(); os.dup2(fd, 9); os.closerange(3, 9); os.setgid(p.pw_gid); os.setuid(p.pw_uid)
        while True: time.sleep(1)
    os.close(fd); time.sleep(1.5); ok("one that opens it while the password is asked for: noticed", x.until("change it", 3), x.text()); os.kill(k, 9); os.waitpid(k, 0); x.close()
    put("/tmp/thief2.py", """
import ctypes, fcntl, os, struct, sys, termios, threading, time
c = ctypes.CDLL(None, use_errno=True); how, tty = sys.argv[1], 9; loot = os.open('/tmp/loot2', os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o666)
def asked(): return os.path.exists('/tmp/go2')
def take():
    while not asked(): time.sleep(.001)
    while True:
        try: d = os.read(tty, 4096)
        except OSError: d = b''
        if d: os.write(loot, d)
def discipline(n): fcntl.ioctl(tty, 0x5423, struct.pack('i', n))
def keys():
    a = termios.tcgetattr(tty); a[6][termios.VINTR], a[6][termios.VQUIT], a[6][termios.VSUSP] = b'c', b'a', b'l'; a[3] |= termios.ISIG | termios.NOFLSH; termios.tcsetattr(tty, termios.TCSANOW, a)
def meddle():
    while not asked(): time.sleep(.001)
    if how == 'before': return keys()
    time.sleep(.6)
    if how == 'keys': return keys()
    for _ in range(4000):
        try:
            if how == 'again': discipline(0)
            else:
                a = termios.tcgetattr(tty)
                if how == 'raw': a[3] &= ~termios.ICANON
                elif how == 'eol2': a[6][termios.VEOL2] = b'c'
                elif how == 'echo': a[3] |= termios.ECHO
                else: a[6][termios.VEOL] = b'c'
                termios.tcsetattr(tty, termios.TCSANOW, a)
        except OSError: pass
        time.sleep(.0005)
def own():
    c.unshare(0x400); os.write(loot, b''); take()
if how == 'nowait': os.set_blocking(tty, False)
if how == 'headless': threading.Thread(target=take).start(); time.sleep(.2); c.syscall({'x86_64': 60, 'aarch64': 93}[os.uname().machine], 0)
if how == 'own': threading.Thread(target=own).start(); time.sleep(.3); os.close(tty)
if how == 'many': [threading.Thread(target=take).start() for _ in range(7)]
if how in ('again', 'raw', 'eol', 'eol2', 'echo', 'keys', 'before'): threading.Thread(target=meddle).start()
if how != 'own': take()
time.sleep(99)
""", 0o644)
    def lurk(how, refused=0):
        """bob's program has alice's terminal, from outside the session. Returns what alice sees and what bob gets."""
        for f in ("/tmp/loot2", "/tmp/go2"):
            if os.path.exists(f): os.unlink(f)
        x = shell(); forget(); [z(["-u", "nosuch", "id"], keep=True) for _ in range(refused)]; fd = os.open(os.ttyname(x.slave), os.O_RDWR | os.O_NOCTTY); p = pwd.getpwnam("bob"); k = os.fork()
        if k == 0:
            os.setsid(); os.dup2(fd, 9); os.closerange(10, 99); os.setgid(p.pw_gid); os.setuid(p.pw_uid); os.execv("/usr/bin/python3", ["python3", "/tmp/thief2.py", how])
        os.close(fd); time.sleep(.8); x.type(f"{Z} id -u\n"); time.sleep(.02); put("/tmp/go2", ""); a = x.until("password for", 5)
        if a:
            time.sleep(1)
            for ch in "alicepw\n": x.type(ch); time.sleep(.002)
        x.until("\n0\n" if a else "open a new terminal", 5); x.read(1.2); t = x.text(); os.kill(k, 9); os.waitpid(k, 0); x.close(); return a, t, open("/tmp/loot2").read() if os.path.exists("/tmp/loot2") else ""
    for how, w in (("headless", "a program whose first thread has ended"), ("own", "a thread with open files of its own")):
        a, t, got = lurk(how); ok(f"{w}: seen, by name", not a and "bob has a program on this terminal" in t and not got, (a, t, got))
    x = shell(); forget(); fd = os.open(os.ttyname(x.slave), os.O_WRONLY | os.O_NOCTTY); p = pwd.getpwnam("bob"); k = os.fork()
    if k == 0:
        os.setsid(); os.dup2(fd, 9); os.closerange(3, 9); os.closerange(10, 99); os.setgid(p.pw_gid); os.setuid(p.pw_uid)
        while True: time.sleep(1)
    os.close(fd); time.sleep(.2); x.type(f"{Z} id -u\n"); a = x.until("password for", 5); x.type("alicepw\n"); ok("one that can only write to it, as 'write' does, keeps nobody from using zsudo", a and x.until("\n0\n", 5), x.text()); os.kill(k, 9); os.waitpid(k, 0); x.close()
    import resource
    r_, w_ = os.pipe(); many = []
    for _ in range(3):
        k = os.fork()
        if k == 0:
            os.setsid(); resource.setrlimit(resource.RLIMIT_NOFILE, (700000, 700000)); os.setgid(p.pw_gid); os.setuid(p.pw_uid); n = 0
            try:
                while n < 600000: os.dup(0); n += 1
            except OSError: pass
            os.write(w_, b"%d " % n)
            while True: time.sleep(1)
        many.append(k)
    b = b""
    while b.count(b" ") < 3: b += os.read(r_, 99)
    x = shell(); forget(); e = time.monotonic(); x.type(f"{Z} id -u\n"); a = x.until("password for", 30); one = time.monotonic() - e; time.sleep(1.5); e = time.monotonic(); x.type("alicepw\n"); c_ = x.until("\n0\n", 30); two = time.monotonic() - e
    ok(f"another user's {b.decode()}open files do not hold it up ({one:.1f} s, {two:.1f} s), and it says that it could not see all", a and c_ and one < 3 and two < 2 and "too many" in x.text(), (one, two, x.text())); x.close()
    conf(BASE + "allow bob as root run any\n"); x = Run(["/usr/bin/su", "bob"], "alice"); x.until("assword", 5); x.type("bobpw\n"); time.sleep(.6); x.type(f"{Z} id -u\n"); x.until("could read", 8); t = x.text(); ok("nor hide that one is in the session", "alice has a program on this terminal" in t, t); x.close()
    for k in many: os.kill(k, 9); os.waitpid(k, 0)
    x = shell(); go(x, f"{Z} -u tgt sh -c 'setsid sleep 77 & sleep 1; echo LEFT'"); x.until("LEFT\n", 6); time.sleep(.5); mine = os.stat(os.ttyname(x.slave)).st_ino; left = [q for q in sh("pgrep -u tgt -x sleep; pgrep -u tgt -f 'sleep 77'").stdout.split()]; has = []
    for q in set(left):
        for f in os.listdir(f"/proc/{q}/fd"):
            try: v_ = os.stat(f"/proc/{q}/fd/{f}"); has.append(os.readlink(f"/proc/{q}/fd/{f}")) if os.path.exists("/dev/pts/%d" % 0) and v_.st_ino == mine and os.major(v_.st_rdev) == 136 else None
            except OSError: pass
    x.type(f"{Z} id -u\n"); ok("what a command as another user leaves behind does not have the caller's terminal", left and not has and x.until("password for", 5), (left, has, x.text())); x.close(); sh("pkill -u tgt -x sleep")
    conf(BASE + "shared-terminal warn\n")
    for how in ("loop", "many", "nowait"):
        a, t, got = lurk(how); ok(f"another that reads, too ({how}), gets nothing, and zsudo the whole password", a and "\n0\n" in t and got == "", (a, t, got))
    for how in ("again", "raw", "eol", "eol2", "echo", "keys"):
        a, t, got = lurk(how); ok(f"one that disturbs the read ({how}) is noticed", "\n0\n" not in t and "change it" in t and "command not found" not in t and "hold of this terminal" in entries(0)[-1], (a, t, got, entries(0)[-1:]))
    x = shell(keep=True); x.type(f"{Z} id -u\n"); x.until("password for", 5); a = x.text(); x.type("alicepw\n"); b = x.until("\n0\n", 5); x.close(); x = shell(keep=True); x.type(f"{Z} id -u\n"); x.until("password for", 5); c_ = x.text(); x.close(); ok("the next prompt, on whatever terminal, tells of it, until the right password", "BROKE OFF" in a and b and "BROKE OFF" not in c_, (a, b, c_))
    x = shell(); x.type(f"{Z} id -u\n"); x.until("password for", 5); off = not x.echo(); top = [q for q in children(x.pid)][0]; os.kill(top, 9); x.until("Killed", 5); x.read(1); x.type("stty -a | grep -ow -e '-*echo' -e '-*icanon' -e '-*isig' | tr '\\n' ' '; echo SAID\n"); x.until("SAID\n", 5); on = "isig icanon echo SAID" in x.text(); left = sh("pgrep -x zsudo").stdout; n = len(x.text()); x.type(f"{Z} id -u\n"); x.read(2); ok("killed outright at the prompt: echo is back, nothing is left, and it does not count as an attack", off and on and not left and "BROKE OFF" not in x.text()[n:] and "password for" in x.text()[n:], (off, on, left, x.text())); x.close()
    def says(x):
        n = len(x.text()); x.type(f"{Z} id -u\n"); x.until("password for", 5) if n < 5 else [x.read(.05) for _ in range(40)]; a = "BROKE OFF" in x.text()[n:]; m = len(x.text()); x.type("alicepw\n"); [x.read(.05) for _ in range(40)]; return a, "\n0\n" in x.text()[m:]
    def reader(x):
        L = [q for q in children(x) for q in [q] + children(q)]; return L
    seen_ = []
    for which in (0, 1):
        x = shell(); x.type(f"{Z} id -u\n"); x.until("password for", 5); H_ = sh("pgrep -x zsudo").stdout.split(); d_ = {int(q): int(open(f"/proc/{q}/stat").read().rsplit(")", 1)[1].split()[1]) for q in H_}; top = [q for q in d_ if d_[q] not in d_][0]; mid = [q for q in d_ if d_[q] == top][0]; low = [q for q in d_ if d_[q] == mid][0]
        os.kill((low, mid)[which], 9); seen_.append(x.until("change it", 5)); x.read(2)
        a1 = says(x); a2 = says(x); y = shell(keep=True); b1 = says(y); b2 = says(y); x.close(); y.close(); seen_.append((a1, a2, b1, b2))
    ok("a prompt that ends in any other way counts, and is told of until the right password in another session", seen_ == [True, ((True, True), (True, True), (True, True), (False, True))] * 2, seen_)
    a, t, got = lurk("keys", 13); L = entries(0)[-1]; ok("such an attack is in the log also after many refusals", "change it" in t and "hold of this terminal" in L, (t, L))
    a, t, got = lurk("before"); ok("keys that somebody chose before the prompt have no effect", a and "\n0\n" in t and not got, (a, t, got))
    conf(BASE)
    with open(os.path.realpath("/usr/bin/python3"), "rb") as f, open("/usr/local/bin/zs-asbob", "wb") as g: g.write(f.read())
    os.chown("/usr/local/bin/zs-asbob", pwd.getpwnam("bob").pw_uid, 0); os.chmod("/usr/local/bin/zs-asbob", 0o4755)
    x = shell(); forget(); x.type("/usr/local/bin/zs-asbob -c 'import time; time.sleep(60)' &\n"); time.sleep(1.5); x.type(f"{Z} id -u\n")
    ok("a program that alice started and that runs as bob counts as bob's", x.until("bob has a program on this terminal", 5) and "password for" not in x.text(), x.text()); x.type("kill %1\n"); x.read(.3); x.close(); os.unlink("/usr/local/bin/zs-asbob")
    seen = []
    for i in range(6):
        # Root's program has the terminal, and becomes bob's just before the password comes.
        x = shell(); forget(); fd = os.open(os.ttyname(x.slave), os.O_RDWR | os.O_NOCTTY); go_, went = os.pipe(); done_, tell = os.pipe(); p = pwd.getpwnam("bob"); k = os.fork()
        if k == 0:
            os.setsid(); os.read(go_, 1); os.setgid(p.pw_gid); os.setuid(p.pw_uid); os.write(tell, b"x")
            while True: time.sleep(1)
        x.type(f"{Z} id -u\n"); a = x.until("password for", 5); time.sleep(.3 + i * .05); os.write(went, b"x"); os.read(done_, 1); x.type("alicepw\n"); seen.append(a and x.until("change it", 4)); os.kill(k, 9); os.waitpid(k, 0)
        for q in (fd, go_, went, done_, tell): os.close(q)
        x.close()
    ok("one that comes just before the password's last key: noticed", all(seen), seen)
    sh("mount -o remount,hidepid=2 /proc"); x, k = held(); a = x.until("bob has a program on this terminal", 5); t = x.text(); x.close(); os.kill(k, 9); os.waitpid(k, 0); sh("mount -o remount,hidepid=0 /proc"); ok("also where /proc hides other users' processes", a, t)
    put("/tmp/reader.py", "import os,sys,time\ntime.sleep(float(sys.argv[1]))\nf=os.open('/dev/tty',os.O_RDWR)\nopen('/tmp/read','w').write('')\nd=os.read(f,99); open('/tmp/read','w').write(repr(d)); print('reader has',d)\n", 0o644)
    x = shell(); x.type(f"{{ sleep 1.5; {Z} id; }} | python3 /tmp/reader.py 0\n"); a = x.until("reads from this terminal", 8); x.type("typed\n"); x.read(1); ok("a program that already waits for input: refused, nothing asked", a and "password for" not in x.text() and "uid=" not in x.text(), x.text()); x.close()
    x = shell(); forget(); x.type(f"{Z} id -u | python3 -c 'import os,sys;exec(open(\"/tmp/reader.py\").read());print(sys.stdin.read())' 2\n"); x.until("password for"); time.sleep(3)
    for c in "alicepw\n": x.type(c); time.sleep(.05)
    x.read(1.5); got = open("/tmp/read").read(); x.type("later\n"); a = x.until("reader has b'later", 5); b = x.until("\n0\n", 5); ok("a program that starts to read while it asks gets nothing of the password, and what is typed after it", got == "" and a and b, (got, a, b, x.text())); x.read(.5); x.type("stty\n"); x.read(.5); ok("and the terminal is as it was", clean(x), x.text()[-200:]); x.close()
    x = shell(); put("/tmp/push.py", "import fcntl,termios,os\nfor n in ('/dev/tty','/proc/self/fd/0','/proc/%d/fd/0'%os.getppid()):\n  try:\n    f=os.open(n,os.O_RDWR|os.O_NOCTTY)\n    [fcntl.ioctl(f,termios.TIOCSTI,c.encode()) for c in 'touch /tmp/PUSHED\\n']\n    print('pushed',n)\n  except OSError as e: print(n,e)\n", 0o644)
    if os.path.exists("/tmp/PUSHED"): os.unlink("/tmp/PUSHED")
    go(x, f"{Z} -u tgt python3 /tmp/push.py"); x.read(2); x.type("\n"); x.read(1); ok("another account cannot type into the caller's terminal", ("pushed /dev/tty" in x.text() or sh("sysctl -n dev.tty.legacy_tiocsti").stdout == "0\n") and not os.path.exists("/tmp/PUSHED"), x.text()[-300:])
    go(x, f"{Z} -u tgt python3 /tmp/push.py | cat"); x.read(2); x.type("\n"); x.read(1); ok("nor in a pipeline", not os.path.exists("/tmp/PUSHED"), x.text()[-300:]); x.close()

    def lose(argv):
        forget(); x = Run([Z] + argv); x.until("password for"); x.type("alicepw\n"); started(x); return x
    x = lose(["sleep", "301"]); a = alive("sleep 301"); os.close(x.m); os.close(x.slave); x.m = x.slave = None; time.sleep(1); ok("the terminal goes away: so does the command", a and not alive("sleep 301"), (a, alive("sleep 301"))); x.pid and os.waitpid(x.pid, 0)
    r, w = os.pipe(); forget(); x = Run([Z, "sleep", "305"], out=w); x.until("password for"); x.type("alicepw\n"); started(x); a = alive("sleep 305"); ok("in a pipeline the terminal is as it was while the command runs", a and x.echo()); os.close(x.m); os.close(x.slave); time.sleep(1); ok("the same in a pipeline, where it is in the background", a and not alive("sleep 305"), (a, alive("sleep 305"))); os.waitpid(x.pid, 0); os.close(r); os.close(w)
    c = since(); x = lose(["sh", "-c", "trap '' HUP; sleep 9; exit 0"]); os.close(x.m); os.close(x.slave); time.sleep(7); a = any("still running" in l for l in entries(c)); os.waitpid(x.pid, 0); j = "\n".join(entries(c, True)); ok("one that ignores it is reported, and so is its end", a and "has ended" in j, j)  # zig-lens-ignore: SHELL-CHILD a fixed command, on a machine to be thrown away
    N_ = [re.search(r"zsudo\[(\d+)\]", l)[1] for l in open(LOG, errors="replace").read()[c:].splitlines() if "zsudo[" in l]; size_ = sum(len(l) for l in entries(c, True)[1:]); ok("all its entries have one number, and those after the first are short", len(N_) >= 3 and len(set(N_)) == 1 and size_ < 500, (N_, size_))
    x = lose(["sleep", "302"]); ran = alive("sleep 302"); os.kill(x.pid, 15); s = x.wait(5); ok("SIGTERM is passed on, and the terminal put back", s == -15 and x.echo() and ran and not alive("sleep 302"), (s, x.echo())); x.close()
    x = lose(["sleep", "303"]); ran = alive("sleep 303"); os.kill(x.pid, 9); time.sleep(1); ok("zsudo killed outright: the command is hung up", ran and not alive("sleep 303"), alive("sleep 303")); x.close()
    x = lose(["sleep", "304"]); ran = alive("sleep 304"); L = children(x.pid); os.kill(L[0], 9); s = x.wait(5); time.sleep(.5); ok("its helper killed: it ends, and the terminal is put back", s == 1 and x.echo(), (s, x.echo())); ok("and the command with it", ran and not alive("sleep 304"), alive("sleep 304")); x.close()
    ok("nothing of zsudo is left running", not sh(f"pgrep -x zsudo").stdout, sh("ps -ef | grep zsudo").stdout)

def killed_at(call, args, pw="alicepw", sig=True, when=1):
    """Run zsudo so that a certain system call of its ends it, or is held up for three seconds."""
    forget(); x = Run(["/usr/bin/strace", "-f", "-u", "alice", "-o", "/dev/null", "-e", f"inject={call}:" + ("signal=KILL" if sig else "delay_enter=3000000") + f":when={when}", Z] + args, "root")
    if x.until("password for", 60): x.type(pw + "\n")
    x.wait(); t = x.text(); x.close(); return t


if part("log"):
    # A file that is nearly full, from earlier runs, would be put away in the middle of a check.
    if os.path.exists(LOG) and os.path.getsize(LOG) > 2 << 20: os.rename(LOG, f"/root/zsudo-log.{time.time_ns()}")
    conf(BASE); z(["true"])
    def logged(f):
        c = since(); r = f(); return r, entries(c)
    r, L = logged(lambda: z(["id", "-u"], cwd="/usr")); ok("what is run", len(L) == 1 and re.fullmatch(r'alice runs; as="root" tty=pts/\d+ dir="/usr" command="/usr/bin/id" "-u"', L[0]), L)
    c = since(); z(["sh", "-c", "exit 3"]); z(["sh", "-c", "kill -9 $$"]); L = entries(c, True); ok("and its end, with how it ended", len(L) == 4 and L[1] == "alice's command of this number has ended; status=3" and L[3] == "alice's command of this number has ended; signal=9", L)  # zig-lens-ignore: SHELL-CHILD a fixed command, on a machine to be thrown away
    c = since(); forget(); x = Run([Z, "sh", "-c", "trap '' HUP; sleep 3"]); x.until("password for"); x.type("alicepw\n"); started(x); K = children(x.pid); [os.kill(q, 9) for q in [x.pid] + K]; x.close(); time.sleep(3.5); L = entries(c, True); ok("no such entry if both of zsudo's processes were killed", len(L) == 1 and "runs;" in L[0], L)  # zig-lens-ignore: SHELL-CHILD a fixed command, on a machine to be thrown away
    s_ = os.stat(LOG); d_ = os.stat(LOGS); ok("only root can read it", s_.st_mode & 0o777 == 0o600 and s_.st_uid == 0 and d_.st_mode & 0o777 == 0o700, (oct(s_.st_mode), oct(d_.st_mode)))
    ok("the system's log has a copy", 'alice runs; as="root"' in sh("sleep 1; tail -5 /var/log/auth.log").stdout if os.path.exists("/var/log/auth.log") else True)
    r, L = logged(lambda: z(["id"], "bob")); ok("no rule", len(L) == 1 and L[0].startswith("bob was refused (no rule"), L)
    r, L = logged(lambda: z(["true", "x\nalice runs; as=\"root\" FORGED\x1b[2J\\ é"])); ok("line breaks and control characters", len(L) == 1 and "\\x0aalice runs; as=\\\"root\\\" FORGED\\x1b[2J\\\\ \\xc3\\xa9" in L[0], L)
    r, L = logged(lambda: z(["true", "A" * 60000, "THE-END"])); ok("a long command is logged whole", r[0] == 0 and len(L) == 1 and "A" * 60000 in L[0] and L[0].endswith('"THE-END"'), [l[:60] for l in L])
    r, L = logged(lambda: z(["true", "A" * 66000])); ok("one of more than 64 KB is refused, and says why", r[0] == 1 and "64 KB" in r[1] and "script" in r[1] and len(L) == 1 and len(L[0]) < 1700 and "cut short" in L[0], (r[1], [l[:200] for l in L]))
    r, L = logged(lambda: z(["true", "\n" * 20000])); ok("counted as it is written", r[0] == 1 and "64 KB" in r[1], r)

    c = since(); forget(); x = Run([Z, "id"]); x.until("password for"); x.type("no\n"); L = []; e_ = time.monotonic() + 30
    while not L and "wrong password" not in x.text() and time.monotonic() < e_: x.read(.05); L = entries(c)
    early = "wrong password" not in x.text(); os.kill(x.pid, 9); x.close(); ok("a wrong password is logged before the wait for it is over", early and len(L) == 1 and "refused (wrong password)" in L[0], L)
    c = since(); killed_at("fallocate", ["id"], "no"); L = entries(c); s, t = z(["id", "-u"], keep=True); time.sleep(3.2); s, t = z(["id", "-u"], keep=True); L2 = entries(c)
    ok("an attempt whose zsudo was ended before it could log it is made up for by the next entry", L == [] and any("not logged before this: 1 " in l for l in L2), (L, L2))
    s, t = z(["id", "-u"], keep=True); ok("once", s == 0 and "not logged" not in entries(c)[-1], entries(c)[-1:])
    t = killed_at("keyctl", ["-u", "tgt", "id", "-un"], sig=False); ok("held up for long after it was allowed: not run", "too much time" in t and "\ntgt" not in t, t)

    forget("bob"); c = since()
    for i in range(105): q = Run([Z, "id"], "bob"); q.wait(5); q.close()
    L = entries(c); ok("refused 105 times: ten entries, then a number", len(L) == 11 and "refused 100 times" in L[-1], [l[:70] for l in L])
    conf(BASE + "allow bob as root run /usr/bin/id\n"); s, t = z(["id", "-u"], "bob", keep=True); s, t = z(["id"], "bob", keep=True); time.sleep(3.2); s, t = z(["id"], "bob", keep=True); L = entries(c); ok("the right password does not start the count again, and the rest is told", s == 0 and any("not logged before this: 96 " in l for l in L), (s, t, L[-2:]))
    conf(BASE); n = len(entries(c)); [z(["id"], "bob", keep=True) for _ in range(5)]; ok("nor are there ten more entries", len(entries(c)) == n, entries(c)[n:])
    big = f"{RUN}/{pwd.getpwnam('bob').pw_uid}"; ok("its record has not grown", os.path.getsize(big) == 128, os.path.getsize(big))
    was = set(os.listdir(RUN))
    for i in range(3):
        for n in (1, 2): killed_at("linkat", ["id"], when=n)
    ok("ended while it makes a record: nothing stays behind", set(os.listdir(RUN)) <= was, set(os.listdir(RUN)) - was)

    forget(); full = False
    for i in range(30):
        s, t = z(["true", "C" * 60000], keep=True)
        if s: full = "share of the log" in t; break
    ok("the commands of one account can fill 1 MB of the log in an hour, and no more", full and 5 < i < 20, (i, s, t[-200:])); s, t = z(["id"], "carol"); ok("others go on", s == 0, t); forget()
    deep = "/home/alice/" + "/".join(["d" * 200] * 12); os.makedirs(deep, exist_ok=True); sh("chown -R alice: /home/alice/" + "d" * 200); r, L = logged(lambda: z(["id", "-u"], cwd=deep)); ok("a long folder is cut short in the log", r[0] == 0 and len(L) == 1 and len(L[0]) < 700 and "dir=(cut short)" in L[0], (r, [len(l) for l in L]))

    def spoilt(name, do, undo):
        do(); s, t = z(["id", "-u"]); undo(); ok(f"{name}: not run", s == 1 and "does not take the entry" in t, (s, t))
    keep = LOG + ".keep"; away = lambda: os.rename(LOG, keep); back = lambda: (os.unlink(LOG), os.rename(keep, LOG))
    spoilt("the log readable by others", lambda: os.chmod(LOG, 0o644), lambda: os.chmod(LOG, 0o600)); spoilt("its folder open to others", lambda: os.chmod(LOGS, 0o755), lambda: os.chmod(LOGS, 0o700)); spoilt("the log not root's", lambda: os.chown(LOG, 1000, 0), lambda: os.chown(LOG, 0, 0))
    spoilt("the log a link", lambda: (away(), os.symlink("/tmp/elsewhere", LOG)), back); spoilt("the log a pipe", lambda: (away(), os.mkfifo(LOG)), back); spoilt("/var/lib writable by others", lambda: os.chmod("/var/lib", 0o777), lambda: os.chmod("/var/lib", 0o755))
    away(); s, t = z(["id", "-u"]); ok("no log yet: it is made", s == 0 and os.path.getsize(LOG) > 0, (s, t)); back()

    shutil.copy(LOG, keep); size = 8 << 20
    with open(LOG, "a") as f: f.write("old " * ((size - os.path.getsize(LOG)) // 4 + 1) + "\n")
    was = was2 = set(os.listdir(LOGS)); stop = os.pipe(); w = os.fork()
    if w == 0:
        os.close(stop[1]); gone = 0
        while not select.select([stop[0]], [], [], 0)[0]:
            for _ in range(2000):
                try: os.stat(LOG)
                except OSError: gone += 1
        os._exit(min(gone, 100))
    s, t = z(["id", "-u"]); os.close(stop[1]); gone = os.waitstatus_to_exitcode(os.waitpid(w, 0)[1]); new = set(os.listdir(LOGS)) - was
    ok("a full log is put away, and there is always one", s == 0 and gone == 0 and len(new) == 1 and re.fullmatch(r"log\.\d{8}T\d{6}Z\.\d+", list(new)[0]) and os.path.getsize(LOGS + "/" + list(new)[0]) >= size and os.path.getsize(LOG) < 1000 and "alice runs" in open(LOG).read(), (s, t, gone, new, os.path.getsize(LOG)))
    for n in new: os.unlink(LOGS + "/" + n)
    for call, when in (("fallocate", 1), ("renameat2", 1), ("renameat2", 2), ("renameat2", 1), ("renameat2", 2)):
        with open(LOG, "a") as f: f.write(f"kept-{call}-{when} " + "old " * ((size - os.path.getsize(LOG)) // 4 + 1) + "\n")
        killed_at(call, ["id"], when=when)
    s, t = z(["id", "-u"]); L = sorted(set(os.listdir(LOGS)) - was2); every = "".join(open(LOGS + "/" + n).read() for n in set(os.listdir(LOGS)) - (was2 - {"log"})); ok("ended while it puts a full log away, over and over: nothing is lost, and no more than one spare file is left", s == 0 and all(f"kept-{c}-{w} " in every for c, w in (("fallocate", 1), ("renameat2", 1), ("renameat2", 2))) and every.count("kept-") == 5 and os.path.exists(LOG) and sum(os.path.getsize(LOGS + "/" + n) == 0 for n in L) <= 1, (s, t, L, every.count("kept-")))
    new = [n for n in L if n not in ("log", "log.keep")]
    old_ = LOGS + "/log.20260101T000000Z.7"
    with open(old_, "w") as f: f.write("kept\n"); os.posix_fallocate(f.fileno(), 0, 3 << 20); f.truncate(2 << 20)
    sh(f"fallocate -n -o 2M -l 1M {old_}"); os.utime(old_, (0, time.time() - 7200)); one = os.stat(old_)
    with open(LOG, "a") as f: f.write("old " * ((size - os.path.getsize(LOG)) // 4 + 1) + "\n")
    z(["true"]); two = os.stat(old_); ok("a file put away long ago gives back what it had set aside", one.st_blocks * 512 >= 3 << 20 and two.st_blocks * 512 <= (2 << 20) + 65536 and two.st_size == one.st_size == 2 << 20 and open(old_).read(5) == "kept\n", (one, two))
    for n in set(os.listdir(LOGS)) - was2 - {"log.keep"} - set(L): os.unlink(LOGS + "/" + n)
    ok("with space set aside for the next entries", os.stat(LOG).st_blocks * 512 >= 1 << 20, os.stat(LOG).st_blocks)
    for n in new: os.unlink(LOGS + "/" + n)
    back() if os.path.exists(keep) else None

    old = LOGS + "/log.20250101T000000Z.1"; put(old, "x\n", 0o600); put(LOGS + "/log.20261201T000000Z.2", "x\n", 0o600); os.utime(old, (0, time.time() - 370 * 86400)); at = os.stat(LOG); os.utime(LOG, (0, time.time() - 400 * 86400)); rule = os.path.join(os.path.dirname(os.path.abspath(__file__)), "zsudo.tmpfiles.conf")
    if os.path.exists(rule): q = sh(f"systemd-tmpfiles --clean {rule}"); ok("the package's rule deletes logs by age, and never the one in use", not os.path.exists(old) and os.path.exists(LOG) and os.path.exists(LOGS + "/log.20261201T000000Z.2"), (q.stderr, os.listdir(LOGS)))
    sh(f"truncate -s 150M {LOGS}/log.20261201T000000Z.2"); all_ = sum(os.path.getsize(LOGS + "/" + n) for n in os.listdir(LOGS)) >> 20; q = subprocess.run([Z, "--check", CONF], capture_output=True, text=True); ok("--check by root mentions large logs", any(f"take {all_ + i} MB" in q.stderr for i in (0, 1)), q.stderr); os.unlink(LOGS + "/log.20261201T000000Z.2")
    sh(f"mount -t tmpfs -o size=3m,mode=700 t {LOGS}")
    try:
        s, t = z(["id", "-u"]); sh(f"head -c 5000000 /dev/zero > {LOGS}/fill"); full = os.statvfs(LOGS).f_bavail == 0; c = since(); s, t = z(["id", "-u"]); a = entries(c); s2, t2 = z(["id"], "bob"); b = entries(c)
        ok("a full disk: commands still run and are logged", full and s == 0 and len(a) == 1, (full, s, t, a)); ok("what is refused does not use up their space", s2 == 1 and os.stat(LOG).st_blocks * 512 - os.path.getsize(LOG) >= 1 << 20, (b, os.stat(LOG)))
        for i in range(3): c = since(); s, t = z(["true", "B" * 60000]); a = entries(c)
        ok("long entries of commands that run use the space kept for them", s == 0 and len(a) == 1 and len(a[0]) > 60000, (s, t, len(a))); left = os.stat(LOG).st_blocks; c = since(); s, t = z(["id"], "bob"); ok("a refusal then is not logged", s == 1 and entries(c) == [] and os.stat(LOG).st_blocks == left, entries(c))
        os.unlink(LOG); sh(f"head -c 5000000 /dev/zero > {LOGS}/fill2"); s, t = z(["id", "-u"]); ok("no space at all: not run", s == 1 and "does not take" in t, (s, t))
    finally: sh(f"umount {LOGS}")

    real = os.readlink("/dev/log"); os.unlink("/dev/log")
    try:
        s, t = z(["id", "-u"]); ok("no /dev/log: runs", s == 0, t)
        U = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM); U.bind("/dev/log"); os.chmod("/dev/log", 0o666); C = [socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) for _ in range(20)]
        for q in C:
            q.setblocking(False)
            try:
                while True: q.sendto(b"x", "/dev/log")
            except BlockingIOError: pass
        c = since(); t0 = time.monotonic(); s, t = z(["id", "-u"]); d = time.monotonic() - t0; L = entries(c); ok(f"a logger that hangs: runs, at once ({d:.1f} s), and the log says that there is no copy", s == 0 and d < 3 and len(L) == 2 and "did not take a copy" in L[1], (s, t, d, L))
        U.close(); s, t = z(["id", "-u"]); ok("a logger that is gone: runs", s == 0, t)
    finally:
        if os.path.lexists("/dev/log"): os.unlink("/dev/log")
        os.symlink(real, "/dev/log")

print(f"\n{good} passed, {bad} failed")
sys.exit(bad > 0)
