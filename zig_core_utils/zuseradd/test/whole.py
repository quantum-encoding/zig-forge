#!/usr/bin/env python3
"""zuseradd --whole and --password-fd: the account with its home directory, or neither, wherever it is stopped.

    zig build whole        or      python3 -I test/whole.py ZIG

On copies in a new directory below $TMPDIR, with --prefix, as an ordinary user: the new account has that user's own
number. It needs neither shadow-utils nor Linux.
"""
import hashlib, os, shutil, subprocess, sys, tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
HASH = "$6$rounds=35000$abcdefgh$" + "x" * 86
passed = failed = 0


def check(what, ok, note=""):
    global passed, failed
    passed, failed = passed + bool(ok), failed + (not ok)
    if not ok:
        print("FAIL", what, str(note)[:700], flush=True)


def base(d):
    shutil.rmtree(d, ignore_errors=True)
    for x in ("etc/skel/.config", "home"):
        os.makedirs(f"{d}/{x}")
    for n, t in {"passwd": "root:x:0:0:root:/root:/bin/sh\n", "shadow": "root:!:19000::::::\n", "group": f"root:x:0:\nmine:x:{os.getgid()}:\n",
                 "skel/.profile": "hi\n", "skel/.config/c": "c\n"}.items():
        open(f"{d}/etc/{n}", "w").write(t)
    os.chmod(d + "/etc/shadow", 0o600)


def run(d, exe, *args, password=None, env={}):
    """`password`: what the program finds on the descriptor."""
    fds, extra = (), []
    if password is not None:
        r, w = os.pipe()
        os.write(w, password.encode())
        os.close(w)
        fds, extra = (r,), ["--password-fd", str(r)]
    p = subprocess.run([exe, "-P", d, *extra, *args], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, pass_fds=fds, env=dict(env))
    for fd in fds:
        os.close(fd)
    return p.returncode, p.stdout.decode()


def add(d, bin, *more, name="ann", **how):
    return run(d, bin + "/zuseradd", "-m", "--whole", "-u", str(os.getuid()), "-g", str(os.getgid()), *more, name, **how)


def there(d, name="ann"):
    """(the account, its password, its home, whole)"""
    r = lambda n: open(f"{d}/etc/{n}").read()
    h = f"{d}/home/{name}"
    return f"\n{name}:x:" in r("passwd"), f"\n{name}:{HASH}:" in r("shadow"), os.path.isdir(h) and os.path.exists(h + "/.config/c") and os.path.exists(h + "/.profile")


def leftovers(d):
    return [x for x in os.listdir(d + "/etc") if x not in ("passwd", "shadow", "group", "skel", "passwd-", "shadow-", "group-", ".pwd.lock")] + [x for x in os.listdir(d + "/home") if x.startswith(".")]


def main(tmp, bin):
    d = tmp + "/d"
    base(d)
    r = add(d, bin, "-c", "Ann Öz", password=HASH)
    check("made", r == (0, "") and there(d) == (True, True, True) and ":Ann Öz:/home/ann:" in open(d + "/etc/passwd").read(), (r, there(d)))
    check("nothing is left over", leftovers(d) == [], leftovers(d))
    check("the home's mode", os.stat(d + "/home/ann").st_mode & 0o777 == 0o700 and os.stat(d + "/home/ann").st_uid == os.getuid())

    for bad in ("", "a:b", "a\nb", "x" * 513):
        base(d)
        r = add(d, bin, password=bad)
        check(f"no password in {bad[:5]!r}", r[0] == 3 and there(d) == (False, False, False) and leftovers(d) == [], (r, leftovers(d)))
    for fd in ("x", "-1", "", "99", "4294967294"):
        base(d)
        r = add(d, bin, "--password-fd", fd)
        check(f"descriptor {fd!r}", r[0] in (1, 3) and there(d)[0] is False, r)

    # Stopped at every step; the next of the tools then finishes or forgets it.
    seen = set()
    for after in ("zusermod", "zuserdel", "zgroupadd", "zuseradd"):
        n = 0
        while True:
            base(d)
            r = add(d, bin, password=HASH, env={"CRASH_AFTER": str(n)})
            if r[0] != 99:
                break
            if after == "zusermod":
                x = run(d, bin + "/zusermod", "root")
            elif after == "zuserdel":
                x = run(d, bin + "/zuserdel", "nobody")
            elif after == "zgroupadd":
                x = run(d, bin + "/zgroupadd", "-g", "4000", "later")
            else:
                x = add(d, bin, password=HASH)
            t = there(d)
            if after == "zuseradd":
                check(f"stopped after {n}, then again: it is there", x[0] in (0, 9) and t == (True, True, True), (x, t))
            else:
                check(f"stopped after {n}, then {after}: whole or not at all", x[0] == (6 if after == "zuserdel" else 0) and t in ((True,) * 3, (False,) * 3), (x, t))
                seen.add(t[0])
            check(f"stopped after {n}, then {after}: nothing is left over", leftovers(d) == [], leftovers(d))
            n += 1
        check(f"{after}: stopped at every step", r[0] == 0 and n > 12, (n, r))
    check("both ends were seen", seen == {True, False}, seen)

    # A change of the shadow alone, and one of two files, stopped at every step: what was being written holds passwords, and
    # the next of the tools leaves none of it, also when it cannot finish the change.
    for args in (["-L"], ["-p", HASH[:-1] + "y"], ["-l", "anna"]):
        n = 0
        while True:
            for meanwhile in (False, True):
                base(d)
                add(d, bin, password=HASH)
                r = run(d, bin + "/zusermod", *args, "ann", env={"CRASH_AFTER": str(n)})
                if r[0] != 99:
                    break
                if meanwhile:
                    with open(d + "/etc/shadow", "a") as f:
                        f.write("zoe:!:19000::::::\n")
                x = run(d, bin + "/zusermod", "root")
                check(f"zusermod {args[0]} stopped after {n}, {meanwhile}: nothing is left over", x[0] == 0 and leftovers(d) == [], (x, leftovers(d)))
                check(f"zusermod {args[0]} stopped after {n}, {meanwhile}: and nothing is lost", ("\nzoe:" in open(d + "/etc/shadow").read()) == meanwhile, x)
            if r[0] != 99:
                break
            n += 1
        check(f"zusermod {args[0]}: stopped at every step", r[0] == 0 and n > 3, (n, r))

    # A journal that did not get its name is removed and not read, whatever it says; with and without one that did.
    sha = lambda t: hashlib.sha256(t.encode()).hexdigest()
    evil = "evil::0:0::/:/bin/sh\n"
    for finished in (None, "end\n"):
        base(d)
        before = open(d + "/etc/passwd").read()
        open(d + "/etc/.accounts.journal+", "w").write(f"passwd {sha(before)} {sha(evil)}\nend\n")
        for x in ("passwd+", "shadow-+", ".accounts.home+"):
            open(d + "/etc/" + x, "w").write(evil)
        if finished:
            open(d + "/etc/.accounts.journal", "w").write(finished)
        r = run(d, bin + "/zusermod", "root")
        check(f"an unfinished journal, {finished!r} beside it", r[0] == 0 and open(d + "/etc/passwd").read() == before and leftovers(d) == [], (r, leftovers(d)))

    # And gone with it. A group of its own number, or it would be another's.
    def made():
        base(d)
        r = add(d, bin, password=HASH)
        open(d + "/home/ann/mine", "w").write("m")
        return r
    made()
    r = run(d, bin + "/zuserdel", "-r", "--whole", "ann")
    check("removed", r == (0, "") and there(d) == (False, False, False) and os.listdir(d + "/home") == [] and leftovers(d) == [], (r, leftovers(d)))
    seen = set()
    for after in ("zusermod", "zgroupadd", "zuseradd"):
        n = 0
        while True:
            made()
            r = run(d, bin + "/zuserdel", "-r", "--whole", "ann", env={"CRASH_AFTER": str(n)})
            if r[0] != 99:
                break
            x = add(d, bin, password=HASH, name="bea", *["-o"]) if after == "zuseradd" else run(d, bin + "/" + after, *(["root"] if after == "zusermod" else ["-g", "4000", "later"]))
            t, mine = there(d), os.path.exists(d + "/home/ann/mine")
            check(f"removal stopped after {n}, then {after}: whole or not at all", x[0] == 0 and (t == (True,) * 3 and mine or t == (False,) * 3 and not os.path.exists(d + "/home/ann")), (x, t, mine))
            check(f"removal stopped after {n}, then {after}: nothing is left over", leftovers(d) == [], leftovers(d))
            seen.add(t[0])
            n += 1
        check(f"removal, {after}: stopped at every step", r[0] == 0 and n > 10, (n, r))
    check("both ends of a removal were seen", seen == {True, False}, seen)
    # A home that has to stay keeps the account.
    made()
    open(d + "/etc/passwd", "a").write("zoe:x:1005:1000::/home/ann/zoe:/bin/sh\n")
    r = run(d, bin + "/zuserdel", "-r", "--whole", "ann")
    check("another's home in it: both stay", r[0] == 12 and there(d) == (True, True, True) and leftovers(d) == [], (r, leftovers(d)))
    made()
    shutil.rmtree(d + "/home/ann")
    r = run(d, bin + "/zuserdel", "-r", "--whole", "ann")
    check("without a home: the account goes", r[0] == 0 and there(d) == (False, False, False) and leftovers(d) == [], (r, leftovers(d)))

    # A home that cannot be made: no account.
    base(d)
    os.chmod(d + "/home", 0o555)
    r = add(d, bin, password=HASH)
    os.chmod(d + "/home", 0o755)
    check("no home, no account", r[0] == 12 and there(d) == (False, False, False) and leftovers(d) == [], (r, leftovers(d)))
    base(d)
    os.mkfifo(d + "/etc/skel/x")
    os.chmod(d + "/etc/skel/.profile", 0)
    r = add(d, bin, password=HASH)
    check("half a home, no account", r[0] == 12 and there(d) == (False, False, False) and leftovers(d) == [], (r, leftovers(d)))
    # Account files that cannot be written: no home.
    base(d)
    os.mkdir(d + "/etc/passwd+")
    r = add(d, bin, password=HASH)
    check("no account, no home", r[0] == 1 and there(d) == (False, False, False) and not os.listdir(d + "/home"), (r, os.listdir(d + "/home")))
    # A directory that is there stays as it is, and is not taken for a part of this.
    base(d)
    os.mkdir(d + "/home/ann")
    open(d + "/home/ann/mine", "w").write("m")
    r = add(d, bin, password=HASH)
    check("a home that is there", r[0] == 0 and os.listdir(d + "/home/ann") == ["mine"] and leftovers(d) == [], (r, leftovers(d)))
    # A home whose name is the other name of ann's: it is another's, and stays, whatever is done with ann and wherever that stops.
    for other in (".ann.new", ".ann~new"):
        def planted(with_ann):
            base(d)
            if with_ann:
                add(d, bin, password=HASH)
            with open(d + "/etc/passwd", "a") as f:
                f.write(f"{other}:x:4242:4242::/home/{other}:/bin/sh\n")
            os.mkdir(f"{d}/home/{other}")
            open(f"{d}/home/{other}/diary", "w").write("mine\n")
        mine = lambda: os.path.exists(f"{d}/home/{other}/diary") and f"\n{other}:x:4242:" in open(d + "/etc/passwd").read()
        for what, with_ann, do in (("made", False, lambda **e: add(d, bin, password=HASH, **e)), ("removed", True, lambda **e: run(d, bin + "/zuserdel", "-r", "--whole", "ann", **e))):
            n = 0
            while True:
                planted(with_ann)
                r = do(env={"CRASH_AFTER": str(n)})
                check(f"{other}, ann {what}, stopped after {n}: it is there", mine(), r)
                x = run(d, bin + "/zusermod", "root")
                check(f"{other}, ann {what}, after {n} and the next tool: it is there", x[0] == 0 and mine(), (r, x))
                if r[0] != 99:
                    break
                n += 1
            # In the way: nothing is begun, and it says so. Not in the way: done.
            in_the_way = other == ".ann~new"
            check(f"{other}, ann {what}: {'refused' if in_the_way else 'done'}", (r[0] != 0 and "in the way" in r[1] and there(d)[0] == with_ann) if in_the_way else r[0] == 0 and there(d)[0] != with_ann, (r, there(d)))

    # A note that is not done stays the only word of its directory.
    base(d)
    os.makedirs(d + "/home/.mon~new/in")
    os.chmod(d + "/home/.mon~new", 0o500)
    note = "mon\n/home/mon\nremove\nend\n"
    open(d + "/etc/.accounts.home", "w").write(note)
    r = add(d, bin, password=HASH)
    check("a directory that cannot be removed: its note is not written over", r[0] != 0 and not there(d)[0] and open(d + "/etc/.accounts.home").read() == note, r)
    os.chmod(d + "/home/.mon~new", 0o700)
    r = add(d, bin, password=HASH)
    check("and then it can", r[0] == 0 and there(d) == (True, True, True) and leftovers(d) == [], (r, leftovers(d)))

    # Names.
    for bad in (".ann.new", ".ann~new", "Ann", "a.b", "9a", "-a", "a$", "a" * 33, "é", ""):
        base(d)
        r = [add(d, bin, name=bad), run(d, bin + "/zuseradd", "-m", "--", bad), run(d, bin + "/zgroupadd", "--", bad)]
        add(d, bin)
        r.append(run(d, bin + "/zusermod", "-l", bad, "ann"))
        check(f"no account is called {bad!r}", all(x[0] for x in r) and there(d)[0] and os.listdir(d + "/home") == ["ann"] and open(d + "/etc/group").read().count("\n") == 2, r)
    # One that is there already can go.
    made()
    for f in ("passwd", "shadow"):
        t = open(f"{d}/etc/{f}").read().replace("ann", "An.n")
        open(f"{d}/etc/{f}", "w").write(t)
    os.rename(d + "/home/ann", d + "/home/An.n")
    r = run(d, bin + "/zuserdel", "-r", "--whole", "An.n")
    check("an old name can be removed", r == (0, "") and os.listdir(d + "/home") == [] and leftovers(d) == [], r)

    # A rule that names the user.
    for file, defs in (("/etc/zsudo.conf", ""), ("/etc/some/rules", "RUN_RULES /etc/some/rules\n")):
        for rule in ("allow ann as root run any", "allow :ann as root run /bin/x", "allow bob as ann run /bin/x", "allow bob as root run /bin/passwd ann"):
            for args in (["zuserdel", "ann"], ["zuserdel", "-f", "-r", "ann"], ["zuserdel", "-r", "--whole", "ann"], ["zusermod", "-l", "bea", "ann"]):
                made()
                os.makedirs(d + "/etc/some")
                open(d + "/etc/login.defs", "w").write(defs)
                open(d + file, "w").write("# rules\nallow annika as root run any\n" + rule + "\n")
                r = run(d, bin + "/" + args[0], *args[1:])
                check(f"{rule}: {' '.join(args)}", r[0] == 14 and "line 3 of" in r[1] and file in r[1] and there(d) == (True, True, True) and os.path.exists(d + "/home/ann/mine"), r)
                open(d + file, "w").write("# ann\nallow annika as root run any\n")
                r = run(d, bin + "/" + args[0], *args[1:])
                check(f"without that rule: {' '.join(args)}", r[0] == 0 and not there(d)[0], r)
    made()
    os.mkdir(d + "/etc/zsudo.conf")
    r = run(d, bin + "/zuserdel", "ann")
    check("rules that cannot be read", r[0] == 14 and there(d)[0], r)

    # Something mounted inside. A disk image needs no rights on macOS; on Linux a guest's test has this.
    if sys.platform == "darwin":
        made()
        os.makedirs(d + "/home/ann/a/in")
        subprocess.run(["hdiutil", "create", "-quiet", "-size", "2m", "-fs", "HFS+", "-volname", "zwhole", tmp + "/disk.dmg"], check=True)
        subprocess.run(["hdiutil", "attach", "-quiet", "-nobrowse", "-mountpoint", d + "/home/ann/a/in", tmp + "/disk.dmg"], check=True)
        try:
            for args in (["-r", "--whole"], ["-r"], ["-f", "-r"]):
                r = run(d, bin + "/zuserdel", *args, "ann")
                check(f"mounted inside, {args}", r[0] == 13 and "/home/ann/a/in" in r[1] and there(d) == (True, True, True) and os.path.exists(d + "/home/ann/mine") and leftovers(d) == [], r)
        finally:
            subprocess.run(["hdiutil", "detach", "-quiet", d + "/home/ann/a/in"], check=True)
        r = run(d, bin + "/zuserdel", "-r", "--whole", "ann")
        check("and not any more", r == (0, "") and os.listdir(d + "/home") == [], r)

    # What a note can make the next tool do: nothing outside the one name beside a home.
    for note in ("", "ann\n", "ann\n/home/ann\n", "ann\n/home/ann\nmake\n", "ann\n/home/ann\nend\n", "ann\n/keep\nmove\nend\n", "ann\n/home/../keep\nremove\nend\n", "ann\n/\nremove\nend\n", "-x\n/keep\nremove\nend\n", "ann\nkeep\nremove\nend\n", "x" * 9000):
        base(d)
        os.mkdir(d + "/home/.ann~new")
        os.mkdir(d + "/keep")
        open(d + "/etc/.accounts.home", "w").write(note)
        r = run(d, bin + "/zusermod", "root")
        check(f"note {note[:20]!r}", r[0] == 0 and os.path.isdir(d + "/keep") and os.path.exists(d + "/etc/passwd") and os.path.isdir(d + "/home/.ann~new") and leftovers(d) == [".ann~new"], (r, leftovers(d)))


zig = os.path.abspath(sys.argv[1])
tmp = tempfile.mkdtemp(prefix="zwhole-")
try:
    for t in ("useradd", "userdel", "usermod", "groupadd"):
        subprocess.run([zig, "build", "-j2", "-Dcrash-tests", "-p", tmp + "/bin"], cwd=f"{ROOT}/z{t}", check=True)
    main(tmp, tmp + "/bin/bin")
finally:
    shutil.rmtree(tmp, ignore_errors=True)
print(f"{passed} checks passed, {failed} failed")
sys.exit(1 if failed else 0)
