#!/usr/bin/env python3
"""The account tools against shadow-utils, stopped at every step, and run at the same time.

    zig build anchors        or      python3 -I test/anchors.py ZIG [compare|crash|together|home]

Everything happens on copies in a new directory below $TMPDIR, with --prefix, in a user
namespace where the user is root and has other numbers to give away. This machine's accounts
are not read or changed. Needs shadow-utils, and unshare with --map-auto (/etc/subuid).
"""
import os, re, shutil, stat, subprocess, sys, tempfile, time

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
TOOLS = ["useradd", "userdel", "usermod", "groupadd"]
passed = failed = 0
ENV = {"PATH": "/usr/bin:/usr/sbin:/bin:/sbin", "LC_ALL": "C.UTF-8", "TZ": "UTC"}


def check(what, ok, note=""):
    global passed, failed
    passed, failed = passed + bool(ok), failed + (not ok)
    if not ok:
        print("FAIL", what, str(note)[:700], flush=True)


def base(d, defs=""):
    shutil.rmtree(d, ignore_errors=True)
    for x in ("etc/default", "etc/skel/.config", "home/alice", "var/spool/mail"):
        os.makedirs(f"{d}/{x}")
    files = {
        "passwd": "root:x:0:0:root:/root:/bin/sh\ndaemon:x:1:1::/:/usr/bin/nologin\nalice:x:1000:1000:Alice,,:/home/alice:/bin/sh\n",
        "shadow": "root:$6$x$y:19000::::::\ndaemon:!*:19000::::::\nalice:$6$a$b:19000::99999:7:::\n",
        "group": "root:x:0:root\ndaemon:x:1:\nwheel:x:998:alice\nusers:x:984:\nalice:x:1000:\n",
        "gshadow": "root:::root\ndaemon:::\nwheel:!*::alice\nusers:!*::\nalice:!::\n",
        "login.defs": "# x\nMAIL_DIR\t/var/spool/mail\nUMASK\t\t022\nHOME_MODE 0700\nUID_MIN 1000\nUID_MAX 60000\nSYS_UID_MIN 500\nSYS_UID_MAX 999\n"
                      "GID_MIN 1000\nGID_MAX 60000\nSYS_GID_MIN 500\nSYS_GID_MAX 999\nUSERGROUPS_ENAB yes\n" + defs,
        "default/useradd": "SHELL=/bin/sh\nHOME=/home\n",
        "skel/.profile": "hi\n", "skel/.config/c": "c\n",
    }
    for n, t in files.items():
        open(f"{d}/etc/{n}", "w").write(t)
    os.symlink(".profile", d + "/etc/skel/.link")
    os.chmod(d + "/etc/skel/.config", 0o750), os.chmod(d + "/etc/skel/.profile", 0o4755)
    os.chmod(d + "/etc/shadow", 0o600), os.chmod(d + "/etc/gshadow", 0o600)
    open(d + "/home/alice/mine", "w").write("m")
    open(d + "/home/alice/others", "w").write("o")
    os.symlink("/etc/passwd", d + "/home/alice/link")
    for p in ("", "/mine"):
        os.chown(d + "/home/alice" + p, 1000, 1000)
    os.lchown(d + "/home/alice/link", 1000, 1000)
    open(d + "/var/spool/mail/alice", "w").close()
    os.chown(d + "/var/spool/mail/alice", 1000, 1000)


def tree(d):
    """All files with mode, owner and contents. Both tools keep the files as they were."""
    r = {}
    for dp, ds, fs in os.walk(d):
        for n in ds + fs:
            p = os.path.join(dp, n)
            s = os.lstat(p)
            if n == ".pwd.lock":
                continue
            c = os.readlink(p) if stat.S_ISLNK(s.st_mode) else open(p).read() if stat.S_ISREG(s.st_mode) else ""
            r[os.path.relpath(p, d)] = (oct(s.st_mode), s.st_uid, s.st_gid, c)
    return r


def run(d, exe, *args, env={}):
    p = subprocess.run([exe, "-P", d, *args], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=dict(ENV, **env))
    return p.returncode, (p.stdout + p.stderr).decode()


# Every line is a command; "---" starts again from the first files.
COMMANDS = r"""
useradd -m bob
useradd -M -N -g users -G wheel,alice -c "Car Ol" -s /bin/zsh -d /srv/carol -u 1500 -e 2030-01-02 -f 5 -p $6$q$r carol
useradd -r svc
useradd -r -g daemon svc2
useradd -m -d /srv/deep/er/dan -g 998 dan
useradd 9ab
useradd -b /srv -e 0 -f 0 base
useradd -u 1000 -o twin
useradd bob
useradd -u 1000 x
useradd -g nogroup x
useradd -G wheel,nogroup x
useradd Bad:n
useradd -- -x
useradd 123
useradd ..
useradd users
useradd -c a:b x
useradd -d relative x
useradd -e 2030-13-01 x
useradd -u -5 x
useradd -u 4294967295 x
useradd -U -g users x
useradd
useradd a b
useradd --nothing x
groupadd g1
groupadd -g 1500 g2
groupadd -r g3
groupadd -r g4
groupadd g1
groupadd -f g1
groupadd -g 1500 g5
groupadd -g 1500 -f g6
groupadd -g 1500 -o g6b
groupadd -U alice,bob g7
groupadd -U nobody g9
groupadd -p pw g8
groupadd -g x g9
groupadd bad:name
usermod -l robert -c new bob
usermod -aG g1 alice
usermod -G g1,g2 alice
usermod -L robert
usermod -s /bin/zsh -c "" robert
usermod -d /home/robert -m robert
usermod -u 2000 -g g1 robert
usermod -e 1 -f 3 robert
usermod -rG g1 alice
usermod -e "" -f -1 robert
usermod -u 1000 robert
usermod -l alice robert
usermod -g nogroup robert
usermod -G nogroup robert
usermod -a robert
usermod -L -U robert
usermod nosuch
usermod alice
userdel carol
userdel -r robert
userdel nosuch
userdel
---
usermod -u 3000 alice
usermod -g users alice
usermod -p $6$new$hash alice
usermod -L alice
usermod -U alice
useradd -g alice -M tenant
userdel alice
---
useradd -g users -M -N other
usermod -G alice other
userdel alice
userdel -r other
""".strip().splitlines()

# What shadow-utils says in other words, or not at all.
WORDS = re.compile(r"-U nobody|^useradd$|^userdel$|a b$|--nothing|-u -5|-g x|-U -g|-a robert|-L -U|bad:name|-- -x|-d relative|-e 2030|usermod -u 1000|userdel -r|-u 4294|-c a:b|-m root|deep|2000|usermod -u 3000|usermod -g users")


def compare(tmp, bin):
    for defs, name in ("", ""), ("PASS_MAX_DAYS 90\nPASS_WARN_AGE 0x7\n", "with login.defs: "):
        a, b = tmp + "/theirs", tmp + "/ours"
        def start():
            base(a, defs), base(b, defs)

        start()
        for line in COMMANDS:
            if line == "---":
                start()
                continue
            words = [w.strip('"') for w in re.findall(r'"[^"]*"|\S+', line)]
            # With --prefix shadow-utils takes this system's skel, unless told.
            theirs = ["-k", a + "/etc/skel"] if "-m" in words and words[0] == "useradd" else []
            x, y = run(a, "/usr/bin/" + words[0], *theirs, *words[1:]), run(b, bin + "/z" + words[0], *words[1:])
            check(name + line + ": status", x[0] == y[0], (x, y))
            ta, tb = tree(a), tree(b)
            for t in (ta, tb):
                # The copies of the files before the change; and set-user-ID in skel, which goes to
                # a home directory with shadow-utils.
                for n in ("passwd-", "group-", "shadow-", "gshadow-"):
                    t.pop("etc/" + n, None)
                for k, v in t.items():
                    # A renamed user goes to the end of shadow-utils' file.
                    if k in ("etc/passwd", "etc/shadow"):
                        t[k] = (*v[:3], sorted(v[3].splitlines()))
                    if k.endswith(".profile"):
                        t[k] = (v[0].replace("0o104", "0o100"), *v[1:])
            check(name + line + ": files", ta == tb, "\n" + "\n".join(f"- {k} {ta.get(k)}\n+ {k} {tb.get(k)}" for k in sorted(set(ta) | set(tb)) if ta.get(k) != tb.get(k)))
            if not WORDS.search(line):
                m = [t.replace("zuser", "user").replace("zgroup", "group").replace(a, "").replace(b, "") for t in (x[1], y[1])]
                m = [re.sub(r"Group 'mail' not found.*\n", "", t) for t in m]
                check(name + line + ": words", m[0] == m[1], m)
            if ta != tb or x[0] != y[0]:
                shutil.rmtree(b)
                shutil.copytree(a, b, symlinks=True)
                for dp, ds, fs in os.walk(a):
                    for n in ds + fs:
                        s = os.lstat(os.path.join(dp, n))
                        os.lchown(os.path.join(b, os.path.relpath(os.path.join(dp, n), a)), s.st_uid, s.st_gid)


def contents(d):
    return {n: open(f"{d}/etc/{n}").read() for n in ("passwd", "shadow", "group", "gshadow")}


def sane(d):
    """No account may ever be there without what locks it, or with a file cut short."""
    f = contents(d)
    for n, count in ("passwd", 7), ("shadow", 9), ("group", 4), ("gshadow", 4):
        if not f[n].endswith("\n") or any(l.count(":") != count - 1 for l in f[n].splitlines()):
            return f"{n} is damaged"
    names = {l.split(":")[0] for l in f["shadow"].splitlines()}
    for l in f["passwd"].splitlines():
        if l.split(":")[0] not in names and l.split(":")[1] == "x":
            return "no shadow entry for " + l
    if stat.S_IMODE(os.stat(d + "/etc/shadow").st_mode) != 0o600:
        return "shadow can be read"
    return ""


def crash(tmp, bin):
    d = tmp + "/crash"
    for args in (["zuseradd", "-G", "wheel", "bob"], ["zuserdel", "alice"], ["zusermod", "-l", "al", "-u", "1700", "alice"],
                 ["zusermod", "-L", "alice"], ["zgroupadd", "-U", "alice", "new"]):
        what = " ".join(args)
        base(d)
        before = contents(d)
        check(what + ": without a crash", run(d, bin + "/" + args[0], *args[1:])[0] == 0)
        after = contents(d)
        n = finished = 0
        while True:
            base(d)
            r = run(d, bin + "/" + args[0], *args[1:], env={"CRASH_AFTER": str(n)})
            if r[0] != 99:
                break
            # A rename of a user takes two files, so between them there is a moment without.
            state = sane(d)
            check(f"{what}, stopped after {n}: sound", not state or args[0] == "zusermod", state)
            interrupted = contents(d)
            r = run(d, bin + "/zgroupadd", "-g", "4000", "later")
            now = contents(d)
            check(f"{what}, stopped after {n}: the next one works", r[0] == 0 and "later:x:4000:\n" in now["group"], r)
            for k in ("group", "gshadow"):
                now[k] = "".join(l for l in now[k].splitlines(True) if not l.startswith("later:"))
            check(f"{what}, stopped after {n}: all or nothing", now in (before, after), (r, now))
            check(f"{what}, stopped after {n}: not undone", interrupted == before or now == after, (r, now))
            check(f"{what}, stopped after {n}: sound at last", not sane(d) and not [x for x in os.listdir(d + "/etc") if x.endswith(".lock") and x != ".pwd.lock" or "journal" in x], os.listdir(d + "/etc"))
            finished += now == after

            # Between the crash and the next change another program sets a password.
            base(d)
            run(d, bin + "/" + args[0], *args[1:], env={"CRASH_AFTER": str(n)})
            t = open(d + "/etc/shadow").read().replace("root:$6$x$y", "root:$6$changed")
            open(d + "/etc/shadow", "w").write(t)
            r = run(d, bin + "/zgroupadd", "-g", "4000", "later")
            check(f"{what}, stopped after {n}: a password set meanwhile", r[0] == 0 and "root:$6$changed" in contents(d)["shadow"], r)
            n += 1
        check(what + ": stopped at every step", r[0] == 0 and n >= 4 and finished > 0, (n, finished, r))
    # A journal that is nonsense or names other files does nothing.
    for j in ("", "end\n", "../x " + "0" * 64 + " " + "0" * 64 + "\nend\n", "passwd 00 00\nend\n", "x" * 5000):
        base(d)
        before = contents(d)
        open(d + "/etc/.accounts.journal", "w").write(j)
        open(d + "/etc/passwd+", "w").write("evil::0:0::/:/bin/sh\n")
        r = run(d, bin + "/zgroupadd", "later")
        check(f"journal {j[:20]!r}", r[0] == 0 and contents(d)["passwd"] == before["passwd"] and ".accounts.journal" not in os.listdir(d + "/etc"), r)


def together(tmp, bin):
    d = tmp + "/together"
    base(d)
    ps = [subprocess.Popen([(bin + "/zuseradd") if i % 3 else "/usr/bin/useradd", "-P", d, "-G", "wheel", f"u{i}"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=ENV) for i in range(12)]
    out = [(p.communicate()[0], p.returncode) for p in ps]
    # shadow-utils gives up at once if a lock is there; ours wait.
    ours = [i for i in range(12) if i % 3]
    check("at the same time: ours all succeed", all(out[i][1] == 0 for i in ours), out)
    f = contents(d)
    done = {f"u{i}" for i in range(12) if out[i][1] == 0}
    check("at the same time: nothing is lost", done == {l.split(":")[0] for l in f["passwd"].splitlines()} - {"root", "daemon", "alice"}
          == {l.split(":")[0] for l in f["shadow"].splitlines()} - {"root", "daemon", "alice"}, f)
    check("at the same time: in the group", {m for l in f["group"].splitlines() if l.startswith("wheel") for m in l.split(":")[3].split(",")} == done | {"alice"}, f["group"])
    ids = [l.split(":")[2] for l in f["passwd"].splitlines()]
    check("at the same time: numbers differ", len(set(ids)) == len(ids), ids)
    # A lock of a program that runs is respected, one of a program that is gone is not.
    base(d)
    p = subprocess.Popen(["sleep", "100"])
    open(d + "/etc/shadow.lock", "w").write(str(p.pid))
    q = subprocess.Popen([bin + "/zuseradd", "-P", d, "x"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=ENV)
    time.sleep(1)
    check("locked: it waits", q.poll() is None and "\nx:" not in contents(d)["passwd"])
    p.kill(), p.wait()
    check("locked: it goes on", q.wait(timeout=20) == 0 and "\nx:" in contents(d)["passwd"], q.stdout.read())
    base(d)
    open(d + "/etc/passwd.lock", "w").write("x")
    q = subprocess.Popen([bin + "/zuseradd", "-P", d, "x"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=ENV)
    time.sleep(.5)
    q.terminate()
    check("a signal: no locks stay", q.wait() == -15 and sorted(x for x in os.listdir(d + "/etc") if "lock" in x) == [".pwd.lock", "passwd.lock"], os.listdir(d + "/etc"))


def home(tmp, bin):
    """Homes hold what their users put there."""
    d = tmp + "/home"
    base(d)
    h = d + "/home/alice"
    secret = d + "/etc/secret"
    open(secret, "w").write("s")
    os.link(secret, h + "/hard")
    os.symlink(secret, h + "/soft")
    os.symlink(d + "/etc", h + "/dir")
    os.mkfifo(h + "/fifo")
    os.chown(h + "/fifo", 1000, 1000), os.lchown(h + "/soft", 1000, 1000)
    os.makedirs(h + "/a/b"), os.chown(h + "/a", 1000, 1000), os.chown(h + "/a/b", 1000, 1000)
    r = run(d, bin + "/zusermod", "-u", "4242", "alice")
    own = lambda p: os.lstat(p).st_uid
    check("new number: what is outside stays", r[0] == 0 and own(secret) == 0 and own(d + "/etc") == 0 and own(h + "/hard") == 0, r)
    check("new number: what is theirs follows", all(own(h + p) == 4242 for p in ("", "/mine", "/soft", "/fifo", "/a", "/a/b")) and own(h + "/others") == 0)
    r = run(d, bin + "/zuserdel", "-r", "alice")
    check("removed: what is outside stays", r[0] == 0 and os.path.exists(secret) and not os.path.exists(h), r)
    for at, why in ("/", "root"), ("/home", "others' homes in it"), ("/etc", "not theirs"), ("/home/../etc", "with .."):
        base(d)
        t = open(d + "/etc/passwd").read() + "zoe:x:1005:1000::/home/zoe:/bin/sh\n"
        open(d + "/etc/passwd", "w").write(t.replace(":/home/alice:", f":{at}:"))
        r = run(d, bin + "/zuserdel", "-r", "alice")
        check(f"home {at}, {why}: stays", os.path.exists(d + "/etc/passwd") and os.path.exists(d + "/home/alice/mine"), r)
    base(d)
    os.symlink("/etc", d + "/home/bob")
    r = run(d, bin + "/zuseradd", "-m", "bob")
    run(d, bin + "/zuseradd", "-m", "sue")
    check("skel: no set-user-ID", stat.S_IMODE(os.stat(d + "/home/sue/.profile").st_mode) == 0o755)
    check("home is a link: nothing goes there", not os.path.exists(d + "/etc/.config") and os.path.islink(d + "/home/bob"), r)
    for n, f in ("passwd", "passwd"), ("shadow", "shadow"):
        base(d)
        os.rename(d + "/etc/" + f, d + "/x")
        os.symlink("../x", d + "/etc/" + f)
        r = run(d, bin + "/zuseradd", "bob")
        check(f"{n} is a link: refused", r[0] == 1 and "bob" not in open(d + "/x").read(), r)
    base(d)
    open(d + "/etc/passwd", "a").write("alice:x:0:0::/:/bin/sh\n+nis::::::\n# end")
    before = contents(d)
    r = run(d, bin + "/zusermod", "-c", "x", "alice")
    check("two entries of one name", r[0] == 1 and contents(d) == before, r)
    r = run(d, bin + "/zuseradd", "bob")
    check("other lines stay", r[0] == 0 and contents(d)["passwd"].startswith(before["passwd"] + "\nbob:"), contents(d)["passwd"])
    base(d)
    p = subprocess.run([bin + "/zuseradd", "--root", d, "-m", "-G", "wheel", "bob"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=ENV)
    check("--root", p.returncode == 0 and "\nbob:x:1001:" in contents(d)["passwd"] and os.lstat(d + "/home/bob/.config/c").st_uid == 1001, p)
    # A link that leads out of the image leads nowhere from inside it.
    base(d)
    os.rename(d + "/etc", d + "/other")
    os.symlink(tmp + "/outside", d + "/etc")
    os.mkdir(tmp + "/outside")
    p = subprocess.run([bin + "/zuseradd", "--root", d, "bob"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=ENV)
    check("--root: links stay inside", p.returncode == 1 and not os.listdir(tmp + "/outside"), p)
    os.unlink(d + "/etc")
    base(d)
    os.unlink(d + "/etc/gshadow")
    r = run(d, bin + "/zuseradd", "-G", "wheel", "bob")
    check("without gshadow, as on Zigix", r[0] == 0 and not os.path.exists(d + "/etc/gshadow") and "wheel:x:998:alice,bob" in open(d + "/etc/group").read(), r)
    r = run(d, bin + "/zuseradd", "-m", "-e", "2030-02-30", "x")
    check("a day that is not in the calendar", r[0] == 3, r)
    open(d + "/etc/login.defs", "a").write("CREATE_HOME yes\nPASS_MIN_DAYS 2\n")
    r = run(d, bin + "/zuseradd", "eve")
    check("login.defs", r[0] == 0 and os.path.exists(d + "/home/eve/.config/c") and re.search(r"^eve:!:\d+:2::::", open(d + "/etc/shadow").read(), re.M), r)
    r = run(d, bin + "/zuseradd", "a" * 33)
    check("a name that does not fit utmp", r[0] == 19, r)
    r = run(d, bin + "/zusermod", "-U", "bob")
    check("no password: not unlocked", r[0] == 1 and "bob:!:" in open(d + "/etc/shadow").read(), r)


PARTS = {"compare": compare, "crash": crash, "together": together, "home": home}
if sys.argv[1] == "--inside":
    tmp, part = sys.argv[2:4]
    d = f"{tmp}/{part}"
    os.mkdir(d)
    PARTS[part](d, tmp + "/bin/bin")
    print(f"{part}: {passed} checks passed, {failed} failed")
    sys.exit(1 if failed else 0)

zig = os.path.abspath(sys.argv[1])
parts = sys.argv[2:] or list(PARTS)
tmp = tempfile.mkdtemp(prefix="zaccounts-")
os.chmod(tmp, 0o755)
bad = 0
try:
    for t in TOOLS:
        subprocess.run([zig, "build", "-j2", "-Dcrash-tests", "-p", tmp + "/bin"], cwd=f"{ROOT}/z{t}", check=True)
    # Each part has files of its own, so they run side by side.
    ps = [subprocess.Popen(["unshare", "-Ur", "--map-auto", sys.executable, "-I", os.path.abspath(__file__), "--inside", tmp, p]) for p in parts]
    bad = sum(p.wait() != 0 for p in ps)
finally:
    # What belongs to other numbers can only be removed by who gave it to them.
    subprocess.run(["unshare", "-Ur", "--map-auto", "rm", "-rf", *(f"{tmp}/{p}" for p in PARTS)])
    shutil.rmtree(tmp, ignore_errors=True)
sys.exit(1 if bad else 0)
