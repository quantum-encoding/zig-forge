#!/usr/bin/env python3
"""zzip's archives read by Info-ZIP's unzip and by CPython, and compared with those that
Info-ZIP's zip makes of the same files.

    zig build anchors            or      python3 -I test/anchors.py PATH-OF-ZZIP [--big]

Needs zip, unzip and python3. With --big it tests files of about 4 GiB
instead: sparse ones, but one archive takes 4.3 GB below $TMPDIR. Works in a new directory there.
"""
import concurrent.futures, os, random, shutil, stat, struct, subprocess, sys, tempfile, zipfile

EXE = os.path.abspath(sys.argv[1])
BIG = "--big" in sys.argv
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
    p = subprocess.run(args, cwd=cwd, input=stdin, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ENV, umask=umask)
    return p.returncode, p.stdout, p.stderr


def tree(d):
    r = {}
    for dp, ds, fs in os.walk(d):
        for n in ds + fs:
            p = os.path.join(dp, n)
            s = os.lstat(p)
            c = os.readlink(p) if stat.S_ISLNK(s.st_mode) else open(p, "rb").read() if stat.S_ISREG(s.st_mode) else None
            r[os.path.relpath(p, d)] = (oct(s.st_mode), 0 if stat.S_ISLNK(s.st_mode) else int(s.st_mtime), c)
    return r


def fresh(d):
    if os.path.isdir(d):
        subprocess.run(["chmod", "-R", "u+rwx", d])
        shutil.rmtree(d)
    os.mkdir(d)
    return d


def make_tree(d):
    rnd = random.Random(2)
    os.makedirs(d + "/sub/deep er")
    os.mkdir(d + "/void")
    for name, data in {
        "text": b"the quick brown fox\n" * 500, "empty": b"", "one": b"x", "noise": rnd.randbytes(200000),
        "zeros": bytes(3000000), "sub/deep er/\u00fcn\u00ef \u4e16": b"name\n", "sub/ro": b"read only\n",
        "words": b" ".join(rnd.choice([b"alpha", b"beta", b"gamma", b"delta"]) for _ in range(90000)),
        "[brackets]": b"[]\n", "back\\slash": b"\\\n", "edge": rnd.randbytes(65536), "x" * 200: b"long name\n",
    }.items():
        with open(os.path.join(d, name), "wb") as f:
            f.write(data)
    os.symlink("text", d + "/link")
    os.symlink("../text", d + "/sub/up")
    for p, m in {"sub/ro": 0o444, "text": 0o666, "one": 0o755, "void": 0o777, "noise": 0o600}.items():
        os.chmod(os.path.join(d, p), m)
    t = 1000000000
    for dp, ds, fs in os.walk(d, topdown=False):
        for n in sorted(ds + fs):
            t += 86401
            os.utime(os.path.join(dp, n), (t, t), follow_symlinks=False)


def fields(path):
    """What an archive says of its members, apart from what depends on the compressor."""
    r = {}
    for i in zipfile.ZipFile(path).infolist():
        r[i.filename] = (i.date_time, i.compress_type, i.file_size, i.CRC, hex(i.external_attr), i.create_system, i.create_version,
                         i.extract_version, i.flag_bits & ~6, i.extra)
    return r


def sound(name, z):
    r = run("unzip", "-tq", z)
    check(name + ": unzip -t", r[0] == 0, r)
    check(name + ": cpython", zipfile.ZipFile(z).testzip() is None)


def compare(name, tmp, src, *args, files=(".",), stdin=b"", start=None, exact=True):
    """The same command for both programs; `start` is an archive to begin with."""
    a, b = tmp + "/theirs.zip", tmp + "/ours.zip"
    for z in (a, b):
        if os.path.exists(z):
            os.unlink(z)
        if start:
            shutil.copy(start, z)
    x = run("zip", *args, a, *files, cwd=src, stdin=stdin)
    y = run(EXE, *args, b, *files, cwd=src, stdin=stdin)
    check(name + ": status", x[0] == y[0], (x, y))
    if not os.path.exists(a) or not os.path.exists(b):
        check(name + ": made", os.path.exists(a) == os.path.exists(b), (x, y))
        return
    sound(name, b)
    p, q = fields(a), fields(b)
    for k in ("noise", "edge"):
        # Random bytes. Info-ZIP keeps the larger, compressed form; zzip stores them.
        if k in p and k in q and p[k][1] == 8 and q[k][1] == 0:
            p[k] = p[k][:1] + q[k][1:2] + p[k][2:7] + q[k][7:8] + p[k][8:]
    if exact:
        check(name + ": members", p == q, [(k, p.get(k), q.get(k)) for k in set(p) | set(q) if p.get(k) != q.get(k)][:3])
    u, v = fresh(tmp + "/x"), fresh(tmp + "/y")
    r = run("unzip", "-q", a, cwd=u), run("unzip", "-q", b, cwd=v)
    check(name + ": extracted", tree(u) == tree(v), r)
    ls = lambda o: sorted(l.split(b" (")[0] for l in o[1].splitlines() if b"ing: " in l and b"warning" not in l)
    check(name + ": messages", ls(x) == ls(y), (ls(x), ls(y)))


def main(tmp):
    src = tmp + "/src"
    make_tree(src)
    for o in ("-ry", "-r", "-ry9", "-ry1", "-ry0", "-ryX", "-ryD", "-rj"):
        if o == "-rj":
            compare(o, tmp, src, o, files=("text", "sub/ro", "void"))
        else:
            compare(o, tmp, src, o)
    compare("names given", tmp, src, files=("./text", "sub", "sub/ro", "one"))
    compare("absolute names", tmp, src, files=(src + "/text", src + "/sub/ro"))
    compare("-x", tmp, src, "-r", files=(".", "-x", "sub/*", "t*"))
    compare("-i", tmp, src, "-r", files=(".", "-i", "sub/*", "t*"))
    compare("-@", tmp, src, "-@", files=(), stdin=b"text\nsub/ro\n")
    compare("nothing found", tmp, src, files=("missing",))
    b = tmp + "/ours.zip"
    z = tmp + "/start.zip"

    run("zip", "-qry", z, ".", cwd=src)
    with open(src + "/text", "w") as f:
        f.write("changed")
    compare("replace one", tmp, src, files=("text",), start=z)
    compare("-u", tmp, src, "-ru", start=z)
    open(src + "/added", "w").write("new")
    compare("-u with a new one", tmp, src, "-ru", start=z)
    compare("-f", tmp, src, "-rf", start=z)
    compare("-d", tmp, src, "-d", files=("sub/*", "text"), start=z)
    compare("-d, nothing", tmp, src, "-d", files=("missing",), start=z)
    r = run("zip", "-z", z, stdin=b"a comment\n")
    compare("comment stays", tmp, src, files=("text",), start=z)
    check("comment stays: text", zipfile.ZipFile(b).comment == zipfile.ZipFile(z).comment != b"")
    # Members made by others: after a stream, by CPython with ZIP64, in a method that neither program has.
    s = tmp + "/stream.zip"
    open(s, "wb").write(run("zip", "-rq", "-", ".", cwd=src)[1])
    compare("add to a stream", tmp, src, files=("one",), start=s, exact=False)
    with zipfile.ZipFile(s, "w") as f:
        with f.open("forced", "w", force_zip64=True) as g:
            g.write(b"sixty-four")
        f.writestr("bz", b"q" * 5000, 12)
        f.writestr("xz", b"q" * 5000, 14)
    shutil.copy(s, b)
    check("others' members", run(EXE, b, "one", cwd=src)[0] == 0)
    f = zipfile.ZipFile(b)
    check("others' members: contents", (f.read("forced"), f.read("bz"), f.read("xz"), f.read("one")) == (b"sixty-four", b"q" * 5000, b"q" * 5000, b"x"))
    # Encrypted ones, whose password check depends on flag 3.
    for n, how in {"file": [s], "stream": ["-"]}.items():
        if os.path.exists(s):
            os.unlink(s)
        r = run("zip", "-q", "-P", "secret", *how, "words", cwd=src)
        if n == "stream":
            open(s, "wb").write(r[1])
        shutil.copy(s, b)
        check(f"encrypted, {n}", run(EXE, b, "one", cwd=src)[0] == 0)
        r = run("unzip", "-P", "secret", "-p", b, "words")
        check(f"encrypted, {n}: contents", r[1] == open(src + "/words", "rb").read(), r[2])
    # A self-extractor keeps its front, and still works for others.
    front = b"#!/bin/sh\nexit 0\n" * 100
    open(b, "wb").write(front + open(z, "rb").read())
    check("something in front", run(EXE, b, "one", cwd=src)[0] == 0)
    check("something in front: stays", open(b, "rb").read().startswith(front))
    sound("something in front", b)

    # Standard output and input.
    def out(name, *args, stdin=b"", cwd=src):
        r = run(EXE, *args, stdin=stdin, cwd=cwd)
        check(name + ": status", r[0] == 0, r[2])
        open(b, "wb").write(r[1])
        sound(name, b)
        # A reader that never goes back must manage too.
        if shutil.which("bsdtar"):
            r = run("bsdtar", "-tf", "-", stdin=r[1])
            check(name + ": bsdtar from a pipe", r[0] == 0, r)
        return zipfile.ZipFile(b)

    f = out("to a pipe", "-ry", "-", ".")
    check("to a pipe: contents", f.read("zeros") == bytes(3000000) and f.read("noise") == open(src + "/noise", "rb").read())
    f = out("to a pipe, stored", "-ry0", "-", ".")
    # Nobody could see where stored data ends if only what follows it said so.
    check("to a pipe, stored: sizes in front", all(i.flag_bits & 8 == 0 for i in f.infolist()))
    out("to a pipe, zip64", "-ry", "--force-zip64", "-", ".")
    f = out("from a pipe to a pipe", "-", "-", stdin=b"in" * 1000)
    check("from a pipe to a pipe: contents", f.read("-") == b"in" * 1000)
    os.unlink(b)
    check("from a pipe", run(EXE, b, "-", stdin=b"in" * 1000)[0] == 0)
    sound("from a pipe", b)
    os.unlink(b)
    check("--force-zip64", run(EXE, "-ryq", "--force-zip64", b, ".", cwd=src)[0] == 0)
    sound("--force-zip64", b)
    raw = open(b, "rb").read()
    check("--force-zip64: records", b"PK\6\6" in raw and b"PK\6\7" in raw)
    v = fresh(tmp + "/x")
    check("--force-zip64: extracted", run("unzip", "-q", b, cwd=v)[0] == 0 and tree(v) == tree(src))

    # Failures leave the old archive as it was, and nothing beside it.
    d = fresh(tmp + "/dir")
    shutil.copy(z, d + "/a.zip")
    was = open(d + "/a.zip", "rb").read()
    open(tmp + "/small.py", "w").write("import os, resource, signal, sys\nsignal.signal(signal.SIGXFSZ, signal.SIG_IGN)\n"
                                       "resource.setrlimit(resource.RLIMIT_FSIZE, (102400, 102400))\nos.execv(sys.argv[1], sys.argv[1:])\n")
    p = subprocess.run([sys.executable, "-I", tmp + "/small.py", EXE, "-0", d + "/a.zip", "zeros"], cwd=src, env=ENV,
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    check("no room", p.returncode == 15 and b"cannot write" in p.stderr, p)
    check("no room: the old archive", open(d + "/a.zip", "rb").read() == was and os.listdir(d) == ["a.zip"], os.listdir(d))
    p = subprocess.Popen([EXE, d + "/a.zip", "-"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=ENV)
    p.stdin.write(b"x" * 100000)
    p.stdin.flush()
    while len(os.listdir(d)) < 2:
        pass
    p.terminate()
    check("a signal", p.wait() == -15)
    check("a signal: the old archive", open(d + "/a.zip", "rb").read() == was and os.listdir(d) == ["a.zip"], os.listdir(d))
    for n, data in {"no archive": b"hello" * 50, "cut short": was[:-30], "junk after it": was + b"junk"}.items():
        open(d + "/a.zip", "wb").write(data)
        r = run(EXE, d + "/a.zip", "text", cwd=src)
        check(n + " is refused", r[0] == 3 and open(d + "/a.zip", "rb").read() == data, r)
    # The archive in the directory it is made of; a link to it; the mode it had.
    d = fresh(tmp + "/dir")
    open(d + "/f", "w").write("f")
    for _ in range(2):
        r = run(EXE, "-r", "a.zip", ".", cwd=d)
        check("not itself", r[0] == 0 and zipfile.ZipFile(d + "/a.zip").namelist() == ["f"], zipfile.ZipFile(d + "/a.zip").namelist())
    os.chmod(d + "/a.zip", 0o640)
    os.symlink("a.zip", d + "/l.zip")
    run(EXE, "l.zip", "f", cwd=d)
    check("through a link", os.path.islink(d + "/l.zip") and stat.S_IMODE(os.stat(d + "/a.zip").st_mode) == 0o640)
    # Names that lead out are made to stay.
    r = run(EXE, "up.zip", "../src/one", cwd=d)
    check("..", r[0] == 0 and zipfile.ZipFile(d + "/up.zip").namelist() == ["src/one"], r)
    r = run(EXE, "-j", "two.zip", "f", "../src/sub/ro", "../src/text", "../dir/f", cwd=d)
    check("the same file twice", r[0] == 0 and zipfile.ZipFile(d + "/two.zip").namelist() == ["f", "ro", "text"], r)
    os.mkdir(d + "/other")
    open(d + "/other/f", "w").write("g")
    r = run(EXE, "-j", "three.zip", "f", "other/f", cwd=d)
    check("two files of one name", r[0] == 16 and not os.path.exists(d + "/three.zip"), r)
    os.symlink("..", d + "/other/loop")
    r = run(EXE, "-r", "loop.zip", "other", cwd=d)
    check("a loop of links", r[0] == 18 and b"contains itself" in r[2], r)
    os.mkfifo(d + "/fifo")
    r = run(EXE, "fifo.zip", "fifo", "f", cwd=d)
    check("a fifo", r[0] == 18 and zipfile.ZipFile(d + "/fifo.zip").namelist() == ["f"], r)
    r = run(EXE, "missing.zip", "f", "gone", cwd=d)
    check("a missing file", r[0] == 18 and zipfile.ZipFile(d + "/missing.zip").namelist() == ["f"], r)
    r = run(EXE, "-q", "proc.zip", "/proc/self/status", cwd=d)
    check("/proc", r[0] == 0 and b"Name:" in zipfile.ZipFile(d + "/proc.zip").read("proc/self/status"), r)

    many = fresh(tmp + "/many")
    for i in range(66000):
        open(f"{many}/{i}", "w").close()
    if os.path.exists(b):
        os.unlink(b)
    r = run(EXE, "-rq", b, ".", cwd=many)
    check("66000 members", r[0] == 0 and len(zipfile.ZipFile(b).infolist()) == 66000, r)
    check("66000 members: unzip", run("unzip", "-tq", b)[0] == 0)
    shutil.rmtree(many)


def big(tmp):
    """One file of 4 GiB, a little less or more, and a small one after it."""
    def one(name, size, option):
        d = f"{tmp}/{name}"
        os.mkdir(d)
        with open(d + "/large", "wb") as f:
            f.truncate(size)
            f.seek(size - 4)
            f.write(b"last")
        open(d + "/after", "w").write("after it")
        r = run(EXE, option, "-q", "a.zip", "large", "after", cwd=d)
        check(name + ": status", r[0] == 0, r)
        z = zipfile.ZipFile(d + "/a.zip")
        check(name + ": size", z.getinfo("large").file_size == size)
        check(name + ": after", z.read("after") == b"after it")
        with z.open("large") as f:
            if option == "-0":
                f.seek(size - 4)
            n = 0
            while b := f.read(1 << 22):
                n, end = n + len(b), b[-4:]
            # Read to its end, so CPython has compared the CRC as well.
            check(name + ": contents", end == b"last" and (option == "-0" or n == size))
        if name not in INFO_ZIP_CANNOT:
            r = run("unzip", "-tq", "a.zip", "after", cwd=d)
            check(name + ": unzip", r[0] == 0, r)
        shutil.rmtree(d)

    # Of 4 GiB - 1, as many bytes as mean "see the ZIP64 field", unzip 6.0 loses the offset of the
    # next member. CPython and zunzip find it; for libarchive's archive of that size it fails, too.
    INFO_ZIP_CANNOT = {"stored, 4 GiB - 1"}
    jobs = [("deflated, 4 GiB - 1", (1 << 32) - 1, "-1"), ("deflated, 4 GiB", 1 << 32, "-1"), ("deflated, 5 GiB", 5 << 30, "-1"),
            ("stored, 4 GiB - 1", (1 << 32) - 1, "-0")]
    with concurrent.futures.ThreadPoolExecutor(4) as ex:
        list(ex.map(lambda j: one(*j), jobs))


tmp = tempfile.mkdtemp(prefix="zzip-anchors-")
try:
    big(tmp) if BIG else main(tmp)
finally:
    subprocess.run(["chmod", "-R", "u+rwx", tmp])
    shutil.rmtree(tmp, ignore_errors=True)
print(f"{passed} checks passed, {failed} failed")
sys.exit(1 if failed else 0)
