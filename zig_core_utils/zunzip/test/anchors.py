#!/usr/bin/env python3
"""zunzip against Info-ZIP's unzip on archives made by Info-ZIP's zip, CPython, bsdtar and
7z, and against hostile archives made here.

    zig build anchors            or      python3 -I test/anchors.py PATH-OF-ZUNZIP

Needs zip, unzip and python3; bsdtar and 7z are used if installed. Works in a new
directory under $TMPDIR. Prints a line for each failed check and a count at the end.
"""
import os, random, re, shutil, stat, struct, subprocess, sys, tempfile, warnings, zipfile, zlib

EXE = os.path.abspath(sys.argv[1])
ENV = dict(os.environ, LC_ALL="C.UTF-8", TZ="Europe/Berlin")
ENV.pop("UNZIP", None), ENV.pop("ZIPOPT", None)
passed = failed = 0


def check(what, ok, note=""):
    global passed, failed
    if ok:
        passed += 1
    else:
        failed += 1
        print("FAIL", what, str(note)[:1500])


def run(*args, cwd=None, stdin=b"", umask=0o022):
    p = subprocess.run(args, cwd=cwd, input=stdin, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV,
                       umask=umask, timeout=600)
    return p.returncode, p.stdout, p.stderr


def tree(d, times=True):
    """Names, kinds, modes, whole seconds, contents."""
    r = {}
    for dp, ds, fs in os.walk(d):
        for n in ds + fs:
            p = os.path.join(dp, n)
            s = os.lstat(p)
            c = os.readlink(p) if stat.S_ISLNK(s.st_mode) else open(p, "rb").read() if stat.S_ISREG(s.st_mode) else None
            # Info-ZIP does not set the times of links.
            t = int(s.st_mtime) if times and not stat.S_ISLNK(s.st_mode) else 0
            r[os.path.relpath(p, d)] = (oct(s.st_mode), t, c)
    return r


def fresh(d):
    shutil.rmtree(d, ignore_errors=True)
    os.mkdir(d)
    return d


def make_tree(d):
    rnd = random.Random(1)
    os.makedirs(d + "/sub/deep er")
    os.mkdir(d + "/void")
    os.mkdir(d + "/closed")
    for name, data in {
        "text": b"the quick brown fox\n" * 500, "empty": b"", "one": b"x", "noise": rnd.randbytes(200000),
        "zeros": bytes(3000000), "sub/deep er/\u00fcn\u00ef \u4e16": b"name\n", "sub/ro": b"read only\n",
        "closed/f": b"in\n", "-dash": b"-\n", "[brackets]": b"[]\n", "back\\slash": b"\\\n",
        "x" * 200: b"long name\n",
    }.items():
        with open(os.path.join(d, name), "wb") as f:
            f.write(data)
    os.symlink("text", d + "/link")
    os.symlink("../text", d + "/sub/up")
    os.symlink("sub", d + "/dirlink")
    for p, m in {"sub/ro": 0o444, "text": 0o666, "one": 0o4755, "closed": 0o500, "void": 0o777, "noise": 0o600}.items():
        os.chmod(os.path.join(d, p), m)
    t = 1000000000
    for dp, ds, fs in os.walk(d, topdown=False):
        for n in sorted(ds + fs):
            t += 86401
            os.utime(os.path.join(dp, n), (t, t), follow_symlinks=False)


def same_as_unzip(name, archive, tmp, exact=True):
    """Extract with both, compare what is on disk and, with `exact`, what they print."""
    a, b = fresh(tmp + "/theirs"), fresh(tmp + "/ours")
    ra, rb = run("unzip", archive, cwd=a), run(EXE, archive, cwd=b)
    check(name + ": status", ra[0] == rb[0], (ra[0], rb[0], rb[2]))
    ta, tb = tree(a), tree(b)
    check(name + ": tree", ta == tb, [(k, ta.get(k, 0)[:2] if k in ta else None, tb.get(k, 0)[:2] if k in tb else None) for k in set(ta) | set(tb) if ta.get(k) != tb.get(k)])
    if exact:
        check(name + ": messages", ra[1] == rb[1], (ra[1][:400], rb[1][:400]))
        for o in ("-l", "-v", "-t", "-Z1", "-z", "-qq -l", "-qt", "-p"):
            x, y = run("unzip", *o.split(), archive), run(EXE, *o.split(), archive)
            if o == "-v":
                # Info-ZIP leaves out the sign of exactly this number.
                y = (y[0], y[1].replace(b" -100% ", b" 100% "), y[2])
            check(f"{name}: {o}", x[:2] == y[:2], (x[0], y[0], x[1][-600:], y[1][-600:]))
    for d in (a, b):
        for dp, ds, _ in os.walk(d):
            os.chmod(dp, 0o700)


def benign(tmp):
    src = tmp + "/src"
    make_tree(src)
    z = tmp + "/a.zip"

    def zipped(name, *args, files=("."), stdin=b""):
        if os.path.exists(z):
            os.unlink(z)
        r = run("zip", *args, z, *files, cwd=src, stdin=stdin)
        check(name + ": made", r[0] == 0, r)
        same_as_unzip(name, z, tmp)

    zipped("info-zip", "-r", "-y")
    zipped("info-zip -9", "-9", "-r", "-y")
    zipped("info-zip -0", "-0", "-r", "-y")
    zipped("info-zip -X", "-X", "-r", "-y")
    zipped("info-zip -D", "-D", "-r", "-y")
    zipped("info-zip zip64", "-fz", "-r", "-y")
    # A stream: sizes only after the data.
    r = run("zip", "-r", "-", ".", cwd=src)  # it cannot store links into a stream
    check("info-zip stream: made", r[0] == 0, r[2])
    open(z, "wb").write(r[1])
    same_as_unzip("info-zip stream", z, tmp)
    run("zip", "-z", z, stdin=b"a comment\nof two lines\n")
    same_as_unzip("comment", z, tmp)

    p = tmp + "/py.zip"
    with zipfile.ZipFile(p, "w", zipfile.ZIP_DEFLATED) as f:
        for dp, ds, fs in os.walk(src):
            for n in sorted(fs):
                q = os.path.join(dp, n)
                if not os.path.islink(q):
                    f.write(q, os.path.relpath(q, src))
    same_as_unzip("cpython", p, tmp)
    with zipfile.ZipFile(p, "w") as f:
        with f.open("forced", "w", force_zip64=True) as g:
            g.write(b"sixty-four")
        for lv in range(0, 10):
            f.writestr(f"level{lv}", b"abcdefgh" * 4000 + random.Random(lv).randbytes(500), 8, lv)
    same_as_unzip("cpython zip64 and levels", p, tmp)
    # Every way deflate can write a block, by zlib's strategies.
    with zipfile.ZipFile(p, "w") as f:
        pass
    q = tmp + "/strategies.zip"
    data = open(src + "/noise", "rb").read()[:70000] + b"abc" * 30000
    with open(q, "wb") as f:
        entries = []
        for s in (zlib.Z_DEFAULT_STRATEGY, zlib.Z_FILTERED, zlib.Z_HUFFMAN_ONLY, zlib.Z_RLE, zlib.Z_FIXED):
            c = zlib.compressobj(9, 8, -15, 9, s)
            raw = c.compress(data[:50000]) + c.flush(zlib.Z_SYNC_FLUSH) + c.compress(data[50000:]) + c.flush()
            entries.append(entry(f"s{s}".encode(), raw, plain=data, method=8))
        f.write(archive(entries))
    same_as_unzip("zlib strategies", q, tmp)

    many = tmp + "/many.zip"
    with zipfile.ZipFile(many, "w") as f:
        for i in range(70000):
            f.writestr(f"{i % 100}/{i}", b"")
    x, y = run("unzip", "-l", many), run(EXE, "-l", many)
    check("70000 members: -l", x[:2] == y[:2], (x[0], y[0], y[2]))
    check("70000 members: -t", run(EXE, "-tq", many)[0] == 0)

    for tool, cmd in {"bsdtar": ["bsdtar", "--format", "zip", "-cf", p, "."], "7z": ["7z", "a", "-tzip", p, "."]}.items():
        if not shutil.which(tool):
            print("SKIP", tool, "is not installed")
            continue
        os.unlink(p)
        r = run(*cmd, cwd=src)
        check(tool + ": made", r[0] == 0, r)
        same_as_unzip(tool, p, tmp, exact=False)
    return src


# ── Archives made by hand, after APPNOTE.TXT ──

def entry(name, data, plain=None, method=0, mode=0o100644, flags=0, host=3, lname=None, crc=None, size=None):
    plain = data if plain is None else plain
    return dict(name=name, data=data, crc=zlib.crc32(plain) if crc is None else crc, size=len(plain) if size is None else size,
                method=method, mode=mode, flags=flags, host=host, lname=name if lname is None else lname)


def archive(entries, share=None):
    out, cen = b"", b""
    for i, e in enumerate(entries):
        off = len(out)
        if share is not None and i in share:
            off = share[i]
        else:
            out += struct.pack("<4s5H3I2H", b"PK\3\4", 20, e["flags"], e["method"], 0, 33, e["crc"], len(e["data"]), e["size"],
                               len(e["lname"]), 0) + e["lname"] + e["data"]
        cen += struct.pack("<4s2B5H3I5H2I", b"PK\1\2", 30, e["host"], 20, e["flags"], e["method"], 0, 33, e["crc"],
                           len(e["data"]), e["size"], len(e["name"]), 0, 0, 0, 0, e["mode"] << 16, off) + e["name"]
    return out + cen + struct.pack("<4s4H2IH", b"PK\5\6", 0, 0, len(entries), len(entries), len(cen), len(out), 0)


def deflate(b):
    c = zlib.compressobj(9, 8, -15)
    return c.compress(b) + c.flush()


LINK = 0o120777


def hostile(tmp):
    outer = tmp + "/jail"
    z = tmp + "/evil.zip"

    def attempt(name, data, want, args=(), before=None, stdin=b""):
        """Extract into jail/in; nothing else in jail may change. Returns the tree of in."""
        fresh(outer)
        os.mkdir(outer + "/in")
        open(outer + "/secret", "w").write("untouched")
        if before:
            before(outer)
        rest = {k: v for k, v in tree(outer).items() if k != "in" and not k.startswith("in/")}
        open(z, "wb").write(data)
        r = run(EXE, *args, z, cwd=outer + "/in", stdin=stdin)
        after = {k: v for k, v in tree(outer).items() if k != "in" and not k.startswith("in/")}
        check(name + ": nothing outside", rest == after, set(after) ^ set(rest))
        check(name + ": status", r[0] == want, r)
        left = [k for k in tree(outer + "/in") if ".zunzip-" in k]
        check(name + ": nothing left over", not left, left)
        return tree(outer + "/in"), r

    ok = entry(b"ok", b"fine")
    for n in (b"../evil", b"a/../../evil", b"a/../b", b"..", b"a/..", b"/../evil", b"./../evil", b"a//../../evil"):
        t, r = attempt(f"traversal {n}", archive([entry(n, b"bad"), ok]), 2)
        check(f"traversal {n}: the rest", set(t) == {"ok"}, t)
    t, _ = attempt("traversal, directory", archive([entry(b"../evil/", b"", mode=0o40755), ok]), 2)
    check("traversal, directory: the rest", set(t) == {"ok"}, t)
    t, _ = attempt("backslashes of Windows", archive([entry(b"..\\evil", b"bad", host=0), ok]), 2)
    check("backslashes of Windows: the rest", set(t) == {"ok"}, t)
    t, _ = attempt("absolute", archive([entry(b"/etc/passwd", b"mine"), ok]), 1)
    check("absolute: made relative", set(t) == {"etc", "etc/passwd", "ok"}, t)
    t, _ = attempt("NUL", archive([entry(b"a\0b", b"bad"), ok]), 2)
    check("NUL: the rest", set(t) == {"ok"}, t)

    for target in (b"..", b"../secret", b"/etc/passwd", b"a/../..", b"./../x", b""):
        t, _ = attempt(f"link to {target}", archive([entry(b"l", target, mode=LINK), entry(b"l/evil", b"bad"), ok]), 2)
        check(f"link to {target}: not made", not any(v[0].startswith("0o12") for v in t.values()), t)
    # A link and then a file through it. The file makes a directory, as links come last.
    t, _ = attempt("write through a link", archive([entry(b"l", b"sub", mode=LINK), entry(b"l/f", b"x")]), 50)
    check("write through a link: a real directory", t["l"][0].startswith("0o40"), t)
    # b looks fine on paper: a/.. is where the link is. But a leads to ".".
    t, _ = attempt("links in a chain", archive([entry(b"a", b".", mode=LINK), entry(b"b", b"a/..", mode=LINK), entry(b"b/evil", b"x")]), 2)
    check("links in a chain: b is no link", not t.get("b", ("",))[0].startswith("0o12"), t)
    t, _ = attempt("links of two archives", archive([entry(b"d/evil", b"x"), ok]), 2, before=lambda o: os.symlink("..", o + "/in/d"))
    check("links of two archives: the rest", set(t) == {"d", "ok"}, t)
    t, _ = attempt("link in the place of the file", archive([entry(b"f", b"new")]), 0, args=("-o",), before=lambda o: os.symlink("../secret", o + "/in/f"))
    check("link in the place of the file: replaced", t["f"][2] == b"new", t)
    for k, m in {"fifo": 0o10644, "device": 0o20666, "socket": 0o140755}.items():
        t, _ = attempt(k, archive([entry(b"x", b"", mode=m), ok]), 2)
        check(k + ": the rest", set(t) == {"ok"}, t)
    t, _ = attempt("set-id bits", archive([entry(b"s", b"#!", mode=0o106755), ok]), 0)
    check("set-id bits: dropped", t["s"][0] == "0o100755", t)

    # Bombs.
    kernel = deflate(bytes(1 << 20))
    big = entry(b"0", kernel, plain=bytes(1 << 20), method=8)
    many = [dict(big, name=b"%d" % i) for i in range(1000)]
    t, r = attempt("bomb, shared data", archive(many, share={i: 0 for i in range(1, 1000)}), 3)
    check("bomb, shared data: nothing made", not t and b"overlap" in r[2], (t.keys(), r))
    huge = bytes(1100 << 20)
    t, r = attempt("bomb, high ratio", archive([entry(b"0", deflate(huge), plain=huge, method=8)]), 2)
    check("bomb, high ratio: nothing made", not t and b"zip bomb" in r[2], (t.keys(), r))
    del huge
    t, r = attempt("--max-size", archive([entry(b"0", b"x" * 100), ok]), 2, args=("--max-size=103",))
    check("--max-size: nothing made", not t, t)
    attempt("--max-size, enough", archive([entry(b"0", b"x" * 100), ok]), 0, args=("--max-size=104",))
    t, _ = attempt("lies about its size", archive([entry(b"0", kernel, size=10, crc=0, method=8), ok]), 2)
    check("lies about its size: the rest", set(t) == {"ok"}, t)

    # Damage. What was there stays.
    bad = entry(b"f", b"new contents", crc=1)
    t, _ = attempt("bad CRC", archive([bad, ok]), 2, args=("-o",), before=lambda o: open(o + "/in/f", "w").write("old"))
    check("bad CRC: the old file stays", t["f"][2] == b"old", t)
    t, _ = attempt("local name differs", archive([entry(b"good", b"x", lname=b"evil"), ok]), 2)
    check("local name differs: the rest", set(t) == {"ok"}, t)
    t, _ = attempt("encrypted", archive([entry(b"e", b"x" * 20, flags=1), ok]), 82)
    check("encrypted: the rest", set(t) == {"ok"}, t)
    t, _ = attempt("method 99", archive([entry(b"e", b"x" * 20, method=99), ok]), 81)
    attempt("not an archive", b"hello" * 100, 9)
    attempt("empty file", b"", 9)
    attempt("empty archive", archive([]), 1)
    data = archive([entry(b"d/f", b"x"), entry(b"d", b"y")])
    t, _ = attempt("file where a directory is", data, 2)
    t, _ = attempt("directory where a file is", archive([entry(b"d", b"y"), entry(b"d/f", b"x")]), 2)
    check("directory where a file is: the file", t["d"][2] == b"y", t)
    r = attempt("control characters", archive([entry(b"\x1b[2Jx", b"y")]), 0)[1]
    check("control characters: not on the terminal", b"\x1b" not in r[1] + r[2], r)
    # The CPython answer to the same archives, where it has one.
    for n, d in {"overlap": archive(many[:3], share={1: 0, 2: 0}), "local name": archive([entry(b"good", b"x", lname=b"evil")]),
                 "crc": archive([bad])}.items():
        open(z, "wb").write(d)
        try:
            warnings.simplefilter("ignore")
            zipfile.ZipFile(z).testzip() and 1 / 0
            verdict = "accepted"
        except (zipfile.BadZipFile, ZeroDivisionError):
            verdict = "refused"
        check(f"cpython refuses too: {n}", verdict == "refused", verdict)


def options(tmp, src):
    z = tmp + "/o.zip"
    run("zip", "-r", "-y", z, ".", cwd=src)

    def both(name, *args, before=None, stdin=b"", messages=True):
        a, b = fresh(tmp + "/theirs"), fresh(tmp + "/ours")
        for d in (a, b):
            if before:
                before(d)
        x, y = run("unzip", *args, cwd=a, stdin=stdin), run(EXE, *args, cwd=b, stdin=stdin)
        check(name + ": status", x[0] == y[0], (x, y))
        ta, tb = tree(a), tree(b)
        check(name + ": tree", ta == tb, set(ta.items()) ^ set(tb.items()) if len(ta) < 40 else "")
        if messages:
            check(name + ": messages", x[1] == y[1], (x[1], y[1]))
        for d in (a, b):
            for dp, _, _ in os.walk(d):
                os.chmod(dp, 0o700)

    def old(d):
        open(d + "/text", "w").write("old")
        os.utime(d + "/text", (900000000, 900000000))

    def new(d):
        open(d + "/text", "w").write("new")

    both("one member", z, "text")
    both("patterns", z, "sub/*", "t*t")
    both("-x", z, "-x", "sub/*", "noise")
    both("-d", z, "-d", "there")
    both("-d joined", z, "-dthere", "text")
    both("-j", "-j", z, "text", "sub/ro")
    both("-q", "-q", z)
    both("-C", "-C", z, "TEXT")
    both("no such member", z, "nothing")
    both("-o", "-o", z, "text", before=new)
    both("-n", "-n", z, "text", "one", before=old)
    both("-u, older", "-u", "-o", z, "text", "one", before=old)
    both("-u, newer", "-u", "-o", z, "text", "one", before=new)
    both("-f", "-f", "-o", z, "text", "one", before=old)
    both("-f, newer", "-f", "-o", z, before=new)
    both("ask: end of input", z, "text", "one", before=old, messages=False)
    both("ask: no", z, "text", "one", before=old, stdin=b"n\n", messages=False)
    both("ask: yes", z, "text", "one", before=old, stdin=b"y\n", messages=False)
    both("ask: rename", z, "text", before=old, stdin=b"r\nother\n", messages=False)
    both("no archive", "missing", messages=False)
    both("no suffix", tmp + "/o", "text")
    for u in (0o077, 0o002):
        x = fresh(tmp + "/ours")
        y = fresh(tmp + "/theirs")
        run(EXE, "-q", z, cwd=x, umask=u), run("unzip", "-q", z, cwd=y, umask=u)
        check(f"umask {u:o}", tree(x) == tree(y))
        for d in (x, y):
            for dp, _, _ in os.walk(d):
                os.chmod(dp, 0o700)
    with open("/dev/full", "wb") as f:
        p = subprocess.run([EXE, "-p", z], stdout=f, stderr=subprocess.PIPE, env=ENV)
        check("-p to a full disk", p.returncode == 50 and b"No space left" in p.stderr, p)


tmp = tempfile.mkdtemp(prefix="zunzip-anchors-")
try:
    src = benign(tmp)
    options(tmp, src)
    hostile(tmp)
finally:
    subprocess.run(["chmod", "-R", "u+rwx", tmp])
    shutil.rmtree(tmp, ignore_errors=True)
print(f"{passed} checks passed, {failed} failed")
sys.exit(1 if failed else 0)
