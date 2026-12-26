#!/usr/bin/env python3
"""Compares zdbg with gdb: the variables of all frames in core files, and steps.

    compare-gdb.py ZDBG DIRECTORY [variables|steps|places [PART-OF-NAME]]

Compiles tests/state.c, sample.c and sample.cpp in many ways into DIRECTORY, lets gdb write
core files at many places, and has both debuggers print every variable of every frame.
Values are written by the same rules on both sides: gdb supplies what they consist of.
"""
import concurrent.futures, os, re, subprocess, sys, threading

HERE = os.path.dirname(os.path.abspath(__file__))
TESTS = os.path.join(HERE, "..", "tests")

DUMP = r'''
import gdb
def esc(b):
    o = ""
    for c in b:
        o += {92: "\\\\", 10: "\\n", 9: "\\t", 13: "\\r", 7: "\\a", 8: "\\b", 11: "\\v", 12: "\\f", 27: "\\033", 34: '\\"'}.get(c) or (chr(c) if 32 <= c < 127 else "\\%03o" % c)
    return o
def number(x):
    return "F" + repr(float(x))
def show(v, depth=0):
    try:
        t = v.type.strip_typedefs()
        c = t.code
        if v.is_optimized_out and c not in (gdb.TYPE_CODE_STRUCT, gdb.TYPE_CODE_UNION, gdb.TYPE_CODE_ARRAY): return "<optimized out>"
        if c in (gdb.TYPE_CODE_STRUCT, gdb.TYPE_CODE_UNION):
            out = []
            for f in t.fields():
                if not hasattr(f, "bitpos"): continue
                x = show(v[f], depth + 1)
                out.append(("<%s> = " % f.name if f.is_base_class else f.name + " = " if f.name else "") + x)
            return "{" + ", ".join(out) + "}"
        if c == gdb.TYPE_CODE_ARRAY:
            e = t.target().strip_typedefs()
            lo, hi = t.range()
            n = hi - lo + 1
            if e.sizeof == 1 and e.code == gdb.TYPE_CODE_INT:
                b = bytes(int(v[i]) & 255 for i in range(lo, lo + min(n, 200)))
                return '"' + esc(b.rstrip(b"\0")) + '"' + ("..." if n > 200 else "")
            out, i = [], 0
            # Before its prologue a function has arrays of any length.
            while i < n and len(out) < 5000:
                x = show(v[lo + i], depth + 1)
                k = 1
                while i + k < n and k < 400 and show(v[lo + i + k], depth + 1) == x: k += 1
                if k < 10 or e.code == gdb.TYPE_CODE_ARRAY: k = 1
                out.append(x + (" <repeats %d times>" % k if k > 1 else ""))
                i += k
            return "{" + ", ".join(out) + "}"
        if c in (gdb.TYPE_CODE_PTR, gdb.TYPE_CODE_REF, gdb.TYPE_CODE_RVALUE_REF):
            if c != gdb.TYPE_CODE_PTR: return "@0x%x" % int(v.address if False else v.referenced_value().address)
            if "synthetic" in v.format_string(): return "<synthetic pointer>"
            a = int(v) & (2**64 - 1)
            o = "0x%x" % a
            k = t.target().strip_typedefs()
            if a and k.code == gdb.TYPE_CODE_FUNC:
                m = re.search(r"<.*>", v.format_string())
                if m: o += " " + m.group(0)
            if a and k.sizeof == 1 and k.code == gdb.TYPE_CODE_INT:
                b = b""
                try:
                    while len(b) < 200:
                        x = bytes(gdb.selected_inferior().read_memory(a + len(b), 1))
                        if x == b"\0": break
                        b += x
                    else: return o + ' "' + esc(b) + '"...'
                    return o + ' "' + esc(b) + '"'
                except gdb.MemoryError: return o + (' "' + esc(b) + '"' if b else "")
            return o
        if c == gdb.TYPE_CODE_FLT: return "nan" if "invalid" in v.format_string() else number(v.format_string())
        if c == gdb.TYPE_CODE_INT and t.sizeof == 1:
            n = int(v)
            return "%d '%s'" % (n, esc(bytes([n & 255])).replace('\\"', '"').replace("'", "\\'"))
        return v.format_string()
    except gdb.error as e:
        s = str(e)
        if "optimized out" in s: return "<optimized out>"
        if "Cannot access" in s: return "<cannot read memory>"
        if "entry" in s or "vector element" in s: return "<optimized out>"
        return "<%s>" % s
import re
def dump():
    f = gdb.newest_frame()
    i = 0
    while f is not None and i < 60:
        if f.type() == gdb.TAILCALL_FRAME:
            f = f.older(); i += 1
            continue
        print("@%d %s" % (i, f.name() or "??"))
        f.select()
        try: b = f.block()
        except RuntimeError: b = None
        while b is not None and not b.is_global and not b.is_static:
            for s in b:
                if s.is_variable or s.is_argument or s.is_constant:
                    try: v = show(s.value(f))
                    except Exception as e: v = "<%s>" % e
                    print("%s = %s" % (s.name, v))
            if b.function: break
            b = b.superblock
        f = f.older(); i += 1
'''


def run(argv, **k):
    return subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=300, env={"PATH": os.environ["PATH"], "HOME": os.environ["HOME"], "DEBUGINFOD_URLS": ""}, **k).stdout.decode("latin-1")


def builds(out):
    list_ = []
    for source, function in (("state.c", "crash"), ("sample.c", "main"), ("sample.cpp", "main")):
        for cc in ("gcc", "clang"):
            if source.endswith("pp"):
                cc = {"gcc": "g++", "clang": "clang++"}[cc]
            for o in ("-O0", "-O1", "-O2", "-Os"):
                for d in ("-gdwarf-4", "-gdwarf-5") if o in ("-O0", "-O2") else ("-gdwarf-5",):
                    exe = os.path.join(out, "-".join([source, cc, o[1:], d[7:]]))
                    list_.append((exe, [cc, o, d, "-o", exe, os.path.join(TESTS, source), "-lpthread", "-lm"], function))
    return list_


def compile_(b):
    p = subprocess.run(b[1], capture_output=True, text=True)
    if p.returncode:
        print("not built:", b[0], p.stderr.splitlines()[:1])
        return None
    return b


LOCK, KINDS = threading.Lock(), {}
CORES = int(os.environ.get("CORES", 4))
NUMBER = re.compile(r"(?<![\w.\"'\\])-?(?:\d+\.\d+(?:e[+-]?\d+)?|\d+e[+-]?\d+|nan|inf)(?![\w\"])")


def rows(text, mark):
    frames, now = [], None
    for l in text.splitlines():
        if l.startswith(mark):
            now = [l, []]
            frames.append(now)
        elif now is not None and " = " in l:
            now[1].append(l.strip())
    return frames


def digits(m):
    x = float(m.group(0))
    # Of a float the digits differ; denormal numbers have only a few.
    return "F" + ("%.4e" if abs(x) > 1e-37 else "%.1e") % x


GONE = re.compile(r"\{(?:(?:<\w*> = |\w+ = )?<optimized out>(?: <repeats \d+ times>)?(?:, )?)+\}")


def floats(s):
    """Without the differences in how things are written."""
    s = re.sub(r"<[^={]*>+ = ", "<> = ", s)
    s = re.sub(r"(<\w+)\([^>]*\)>", r"\1>", s)
    s = re.sub(r"(= |\{|, )F(?=[-\dni])", r"\1", s)
    s = NUMBER.sub(digits, s)
    s = re.sub(r"F(-?\d)\.0+e\+00", r"\1", s)
    while GONE.search(s):
        s = GONE.sub("<optimized out>", s)
    return s


def equal(gdb, zdbg):
    """zdbg stops after 200 elements."""
    if zdbg.endswith(", ...}"):
        return gdb.startswith(zdbg[:-4])
    return gdb == zdbg


def variables(b, zdbg):
    exe, _, function = b
    cores = []
    commands = ["set pagination off", "set confirm off", "break " + function, "break main", "run"]
    for i in range(CORES):
        core = "%s.core%d" % (exe, i)
        cores.append(core)
        commands += ["gcore " + core, "step 7" if i % 2 else "stepi 23"]
    argv = ["gdb", "-nx", "-q", "-batch"]
    for c in commands:
        argv += ["-ex", c]
    run(argv + [exe])
    same = total = 0
    wrong = []
    for core in cores:
        if not os.path.exists(core):
            continue
        g = rows(run(["gdb", "-nx", "-q", "-batch", "-ex", "set backtrace past-main on", "-ex", "python exec(open(%r).read())" % DUMPFILE, "-ex", "python dump()", exe, core]), "@")
        z = run([zdbg, "-b", "-c", core, "-e", "bt full", "-e", "quit", exe])
        # Arguments are in the line of the frame and shortened there: ask for them.
        n = len(re.findall(r"^#\d", z, re.M))
        ask = [zdbg, "-b", "-c", core]
        for i in range(n):
            ask += ["-e", "frame %d" % i, "-e", "info locals", "-e", "info args"]
        z = rows(run(ask + [exe]), "#")
        if len(g) != len(z):
            wrong.append("%s: %d frames, gdb has %d" % (core, len(z), len(g)))
        for a, c in zip(g, z):
            have = [floats(x) for x in c[1]]
            for x in a[1]:
                total += 1
                x = floats(x)
                y = next((y for y in have if equal(x, y)), None)
                if y is not None:
                    have.remove(y)
                    same += 1
                else:
                    name = x.split(" = ")[0] + " = "
                    wrong.append("%s %s\n    gdb  %s\n    zdbg %s" % (os.path.basename(core), a[0], x[:300], [y[:300] for y in have if y.startswith(name)]))
        os.unlink(core)
    return exe, same, total, wrong


def steps(b, zdbg):
    exe, _, function = b
    same = total = 0
    wrong = []
    for how, n in (("step", 120), ("next", 120), ("finish", 6), ("stepi", 60)):
        g = ["gdb", "-nx", "-q", "-batch", "-ex", "set pagination off", "-ex", "set backtrace past-main on", "-ex", "unset env LINES", "-ex", "unset env COLUMNS", "-ex", "break " + function, "-ex", "run > /dev/null", "-ex", "frame"]
        z = [zdbg, "-b", "-e", "break " + function, "-e", "run", "-e", "frame"]
        for _ in range(n):
            g += ["-ex", how, "-ex", 'python f = gdb.selected_frame(); print("@", f.name(), f.find_sal().line)']
            z += ["-e", how, "-e", "frame"]
        a = re.findall(r"^@ (\S+) (\d+)", run(g + [exe]), re.M)
        c = re.findall(r"^#0 +(?:0x\w+ in )?([^ (]+)\+?\d* \(.*?(?::(\d+))?$", run(z + [exe]), re.M)[1:]
        a = [(x.split("(")[0].replace("None", "??").replace("__GI_", ""), int(y)) for x, y in a]
        c = [(x.split("+")[0], int(y or 0)) for x, y in c]
        k = min(len(a), len(c))
        # Names for the jump tables of the linker are gdb's own. zdbg says when the compiler
        # gives no line for code, gdb has the line before.
        for i in range(k):
            if a[i][0].endswith("@plt") or how == "stepi" and c[i] == (a[i][0], 0): c[i] = a[i]
        i = next((i for i in range(k) if a[i] != c[i]), k)
        same += i
        total += max(len(a), i)
        with LOCK:
            old = KINDS.get(how, (0, 0, 0, 0))
            KINDS[how] = (old[0] + (i == len(a)), old[1] + 1, old[2] + i, old[3] + len(a))
        if i < len(a):
            wrong.append("%s %s: %d of %d, then gdb %s zdbg %s" % (os.path.basename(exe), how, i, len(a), a[max(i - 1, 0):i + 3], c[max(i - 1, 0):i + 3]))
    return exe, same, total, wrong


def gdb_places(exe, wanted, before=()):
    """Where gdb puts the breakpoints: a set of addresses for each place."""
    argv = ["gdb", "-nx", "-q", "-batch", "-ex", "set breakpoint pending off", "-ex", "set pagination off"]
    for c in before:
        argv += ["-ex", c]
    for x in wanted:
        argv += ["-ex", "echo @@%s\\n" % x, "-ex", "python show(%r)" % x]
    script = """
def show(x):
    try: b = gdb.Breakpoint(x)
    except gdb.error: return
    text = gdb.execute("info breakpoints %d" % b.number, to_string=True)
    print(" ".join(sorted(re.findall(r"0x[0-9a-f]{16}", text))))
"""
    argv[4:4] = ["-ex", "python import re\nexec(%r)" % script]
    found, now = {}, None
    for l in run(argv + [exe]).splitlines():
        if l.startswith("@@"):
            now = l[2:]
        elif now and re.fullmatch(r"(0x[0-9a-f]{16} ?)+", l):
            found[now] = {int(a, 16) for a in l.split()}
            now = None
    return found


def places(b, zdbg):
    exe, argv, function = b
    source = next(x for x in argv if "tests/" in x)
    name = os.path.basename(source)
    text = open(source).read()
    wanted = ["%s:%d" % (name, n + 1) for n in range(text.count("\n"))]
    wanted += sorted(set(re.findall(r"^(?!typedef)\w[\w *]*?(\w+)\([^;]*$", text, re.M)))
    g = gdb_places(exe, wanted, ("break main", "run > /dev/null"))
    ask = [zdbg, "-b", "-e", "break main", "-e", "run"]
    for w in wanted:
        ask += ["-e", "break " + w, "-e", "whatis " + w.replace(".", "_").replace(":", "_")]
    z, i = {}, -1
    for l in run(ask + [exe]).split("Breakpoint 1, main")[1].splitlines():
        if re.match(r"Breakpoint \d+ at ", l):
            i += 1
            z[wanted[i]] = {int(a, 16) for a in re.findall(r"0x[0-9a-f]+", l)}
    same, wrong = 0, []
    for w in wanted:
        a, c = g.get(w, set()), z.get(w, set())
        same += a == c
        if a != c:
            wrong.append("%s: gdb %s zdbg %s" % (w, " ".join(map(hex, sorted(a))), " ".join(map(hex, sorted(c)))))
    return exe, same, len(wanted), wrong


if __name__ == "__main__":
    zdbg, out = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
    what = sys.argv[3] if len(sys.argv) > 3 else "variables"
    part = sys.argv[4] if len(sys.argv) > 4 else ""
    os.makedirs(out, exist_ok=True)
    DUMPFILE = os.path.join(out, "dump.py")
    open(DUMPFILE, "w").write(DUMP)
    with concurrent.futures.ThreadPoolExecutor(os.cpu_count()) as pool:
        all_ = [b for b in pool.map(compile_, [b for b in builds(out) if part in os.path.basename(b[0])]) if b]
        same = total = 0
        for exe, s, t, wrong in pool.map(lambda b: {"variables": variables, "steps": steps, "places": places}[what](b, zdbg), all_):
            same += s
            total += t
            print("%s: %d of %d" % (os.path.basename(exe), s, t), flush=True)
            for w in wrong[: int(os.environ.get("SHOW", 3))]:
                print("  " + w)
    for how, k in KINDS.items():
        print("%s: the same to the end in %d of %d builds, %d of %d steps before the first difference" % (how, *k))
    print("%s: %d of %d the same" % (what, same, total))
