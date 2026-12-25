#!/usr/bin/env python3
"""Make each system call of a move between file systems fail, and see that nothing is lost.

  audit/move-faults.py ZMV [-v] [--from DIR] [--to DIR]

Linux, any user; needs strace. The two directories must be on different file systems with
room for user attributes (/var/tmp and /dev/shm). A small tree, a file, and files that
replace others are moved, once for every system call and each of several errors, once killed
at every call, and once with every write that claims success but writes nothing, or something else. Afterwards every file must be whole, with its attribute, at the source
or at the target; a target that was there must be as it was or be the complete new file; and
success may only be claimed when all has arrived and nothing is left over. An error while
flushing must be reported and keep the source, and whatever keeps a temporary name must be
named in a message. Then a tree and a file are moved while one of the two disks goes away
before each call that uses it: what is said about each must be true, and said once. Where systemd
empties /dev/shm of a user's files at logout, stay logged in meanwhile. Works in one new
folder on each side and leaves both, some hundred MB, behind. The status is 1 if anything failed.
"""
import argparse, collections, concurrent.futures as F, os, re, subprocess as S, sys, tempfile, threading

A = argparse.ArgumentParser(); A.add_argument("zmv"); A.add_argument("-v", action="store_true")
A.add_argument("--from", dest="src", default="/var/tmp"); A.add_argument("--to", dest="dst", default="/dev/shm"); A = A.parse_args()
Z = os.path.abspath(A.zmv); SRC = tempfile.mkdtemp(prefix="move-", dir=A.src); DST = tempfile.mkdtemp(prefix="move-", dir=A.dst)
if os.stat(SRC).st_dev == os.stat(DST).st_dev: sys.exit("move-faults.py: --from and --to are on one file system")
ERRORS = ("EIO", "ENOSPC", "EPERM", "EACCES", "EINVAL", "EOPNOTSUPP", "ENOSYS", "EINTR")
# These cannot fail, or not without ending the program, or strace cannot make them.
SKIP = {"umask", "clock_gettime", "getpid", "geteuid", "execve", "exit_group", "exit", "brk", "mmap", "munmap", "mremap", "rt_sigaction", "rt_sigprocmask", "arch_prctl", "prlimit64"}
BIG = b"0123456789abcdef" * 400
OLD = b"what was there before\n"
TREE = {"a": b"first\n", "empty": b"", "big": BIG, "ro": b"read only\n", "sub/b": b"below\n", "sub/deep/c": b"further below\n"}


# Set where zmv has said that attributes were left out: then they need not be there.
warned = threading.local()


def write(p, data, tag=None):
    with open(p, "wb") as f: f.write(data)
    if tag: os.setxattr(p, "user.zcu", tag)


def make(kind, name):
    """Lay out one move. Returns its arguments, the source and the target."""
    s, d = f"{SRC}/{name}", f"{DST}/{name}"; os.mkdir(s); os.mkdir(d)
    if kind == "tree":
        os.makedirs(f"{s}/t/sub/deep"); os.mkdir(f"{s}/t/none")
        for n, data in TREE.items(): write(f"{s}/t/{n}", data, n.encode())
        os.link(f"{s}/t/a", f"{s}/t/sub/a2"); os.symlink("a", f"{s}/t/link"); os.chmod(f"{s}/t/ro", 0o444); os.setxattr(f"{s}/t/sub", "user.zcu", b"sub")
        return [f"{s}/t", f"{d}/t"], f"{s}/t", f"{d}/t"
    write(f"{s}/f", BIG, b"f")
    if kind != "file": write(f"{d}/f", OLD, b"old")
    return (["-b"] if kind == "backup" else []) + [f"{s}/f", f"{d}/f"], f"{s}/f", f"{d}/f"


def tagged(p, tag):
    try: return os.getxattr(p, "user.zcu", follow_symlinks=False) == tag
    except OSError: return False


def read(p, tag):
    """The contents of a plain file, if it has this attribute."""
    try:
        if os.path.islink(p) or not (warned.on or tagged(p, tag)): return None
        with open(p, "rb") as f: return f.read()
    except OSError: return None


def aside(p):
    """The names an original may have while it is being removed: its own, or one beside it."""
    d = os.path.dirname(p); yield p
    try: yield from (f"{d}/{n}" for n in os.listdir(d) if n.startswith(".zmv-old-"))
    except OSError: pass


def folders(root, rel):
    """Where a file below `root` can be, as each folder above it may have been set aside."""
    at = [x for x in aside(root)]
    for part in rel.split("/"): at = [y for x in at for y in aside(f"{x}/{part}")]
    return at


def leftovers(*roots):
    return [os.path.join(d, n) for r in roots for d, ds, fs in os.walk(r) for n in ds + fs if n.startswith(".zmv-")]


def verdict(kind, s, d, code, err, killed):
    """What is wrong after a move, if anything."""
    warned.on = b"are not kept" in err
    if kind == "tree":
        for n, data in TREE.items():
            if data not in [read(x, n.encode()) for x in folders(s, n)] and read(f"{d}/{n}", n.encode()) != data: return f"{n} is at neither side"
        if data_missing_link(s, d): return "the link is at neither side"
        done = all(read(f"{d}/{n}", n.encode()) == data for n, data in TREE.items()) and os.path.isdir(f"{d}/none") and \
            os.path.samefile(f"{d}/a", f"{d}/sub/a2") and (warned.on or tagged(f"{d}/sub", b"sub")) and os.stat(f"{d}/ro").st_mode & 0o777 == 0o444 if os.path.isdir(d) else False
        if os.path.lexists(d) and not done: return "an incomplete tree has the name of the target"
    else:
        there, done = any(read(x, b"f") == BIG for x in aside(s)), read(d, b"f") == BIG
        if not there and not done: return "the file is at neither side"
        if kind == "file" and os.path.lexists(d) and not done: return "an incomplete file has the name of the target"
        if kind == "over" and not done and read(d, b"old") != OLD: return "the old target is neither as it was nor replaced"
        if kind == "backup" and OLD not in (read(d, b"old"), read(d + "~", b"old")): return "the old target is lost"
        if kind == "backup" and not killed and not done and read(d, b"old") != OLD: return "the old target did not get its name back"
    if killed: return None
    rest = leftovers(os.path.dirname(s), os.path.dirname(d))
    for x in rest:
        if os.path.basename(x).encode() not in err: return f"{x} is left over, and no message names it"
    if code == 0:
        if not done: return "success, but not all has arrived"
        if os.path.lexists(s): return "success, but the source is still there"
        if rest: return f"success, but {rest[0]} is left over"
    elif code < 0: return f"ended by signal {-code}"
    elif not err: return "an error without a message"
    return None


def whole(kind, s):
    if kind != "tree": return read(s, b"f") == BIG
    return all(read(f"{s}/{n}", n.encode()) == data for n, data in TREE.items())


def data_missing_link(s, d):
    return not any(os.path.islink(x) and os.readlink(x) == "a" for x in folders(s, "link") + [f"{d}/link"])


def run(kind, name, inject):
    args, s, d = make(kind, name); log = f"{SRC}/{name}.trace"
    # strace makes only those calls fail that it also traces.
    r = S.run(["strace", "-qq", "-o", log, "-e", "trace=" + inject.split("=")[1].split(":")[0], "-e", inject, Z, *args], stdin=S.DEVNULL, capture_output=True)
    killed = inject.split(":")[1].startswith("signal")
    with open(log, errors="replace") as f: t = f.read()
    if ("SIGKILL" if killed else "INJECTED") not in t: return kind, inject, "the fault never came", r.returncode, False, ""
    left = bool(leftovers(os.path.dirname(s), os.path.dirname(d)))
    bad = verdict(kind, s, d, r.returncode, r.stderr, killed)
    if not bad and re.match(r"inject=fsync:error=(EIO|ENOSPC)", inject):
        if not r.returncode: bad = "an error while flushing is not reported"
        elif not whole(kind, s): bad = "an error while flushing, and the source is not whole any more"
    return kind, inject, bad, r.returncode, left and not killed, r.stderr.decode(errors="replace").strip()


def plan(kind):
    """Trace one move without faults, check its order, and count its calls."""
    args, s, d = make(kind, kind + "-plain"); log = f"{SRC}/{kind}.trace"
    r = S.run(["strace", "-qq", "-y", "-o", log, Z, *args], stdin=S.DEVNULL, capture_output=True)
    bad = verdict(kind, s, d, r.returncode, r.stderr, False)
    if bad or r.returncode: sys.exit(f"{kind}: goes wrong without any fault: {bad} {r.stderr.decode()}")
    lines = open(log, errors="replace").read().split("\n"); calls = collections.Counter(m.group(1) for l in lines if (m := re.match(r"(\w+)\(", l)))
    first = next((i for i, l in enumerate(lines) if ".zmv-old-" in l), None)
    placed = next((i for i, l in enumerate(lines) if re.match(r"renameat2?\(", l) and DST in l and ".zmv-" in l), None)
    if None in (first, placed): return calls, [], ["the copy has no name of its own, or the original is not set aside"]
    files = [n for n in TREE] if kind == "tree" else [""]
    synced = [l for l in lines[:placed] if l.startswith("fsync(") and DST in l]
    order = []
    if len(synced) < len(files): order.append(f"{len(synced)} flushes of the copy before it gets its name, for {len(files)} files")
    if not any(l.startswith("fsync(") and DST in l for l in lines[placed:first]): order.append("the folder is not flushed before the first original goes")
    # What each write returned, to claim it once more without writing.
    lies, seen = [], collections.Counter()
    for l in lines:
        m = re.match(r"(write|pwrite64|copy_file_range|fsetxattr)\(.* = (\d+)$", l)
        if m:
            seen[m.group(1)] += 1
            if DST not in l: continue
            lies.append(f"inject={m.group(1)}:retval={m.group(2)}:when={seen[m.group(1)]}")
            # The first byte arrives as a Z.
            if m.group(1) != "copy_file_range": lies.append(f"inject={m.group(1)}:poke_enter=@arg{3 if 'xattr' in l[:9] else 2}=5a:when={seen[m.group(1)]}")
    return calls, lies, order


bad = n = 0
def note(ok, text):
    global bad, n
    n += 1; bad += not ok
    if not ok or A.v: print("ok  " if ok else "BAD ", text, flush=True)

def lost_layout(side, name):
    """A tree and two files to move from or to the disk that will go away, and all its paths."""
    here, there = (DST, SRC) if side == "from" else (SRC, DST)
    s, d = f"{here}/{name}-s", f"{there}/{name}-d"; os.mkdir(d)
    for x in ("a/t/sub", "b"): os.makedirs(f"{s}/{x}")
    for n in ("one", "two", "sub/three"): write(f"{s}/a/t/{n}", n.encode() * 900, n.encode())
    for n in ("f", "g"): write(f"{s}/b/{n}", n.encode() * 900, n.encode())
    top = s if side == "from" else d; dev = os.stat(top).st_dev; paths = []
    for at, ds, fs in os.walk(top): paths += [at, at + "/"] + [f"{at}/{n}" for n in fs]
    if side == "to": paths += [f"{d}/{n}" for n in ("t", "f", "g")]
    up = os.path.dirname(top)
    while os.stat(up).st_dev == dev:
        paths += [up, up.rstrip("/") + "/"]
        if up == "/": break
        up = os.path.dirname(up)
    return [f"{s}/a/t", f"{s}/b/f", f"{s}/b/g"], d, [x for p in paths for x in ("-P", p)]


def lost_run(side, name, faults):
    ops, d, paths = lost_layout(side, name); log = f"{SRC}/{name}.trace"
    r = S.run(["strace", "-qq", "-o", log, *paths, *[x for f in faults for x in ("-e", "inject=" + f)], Z, *ops, d + "/"], stdin=S.DEVNULL, capture_output=True)
    err = [l for l in r.stderr.decode(errors="replace").splitlines() if not l.startswith("strace: Requested path")]
    with open(log, errors="replace") as f: calls = [m.group(1) for l in f if (m := re.match(r"(\w+)\(", l))]
    return ops, d, r.returncode, err, calls, "INJECTED" in open(log, errors="replace").read()


def lost_verdict(side, ops, d, code, err):
    warned.on = False
    def full(root, n): return all(read(f"{root}/{x}", x.encode()) == x.encode() * 900 for x in ("one", "two", "sub/three")) if n == "t" else read(root, n.encode()) == n.encode() * 900
    names = [os.path.basename(o) for o in ops]; came = [n for n in names if full(f"{d}/{n}", n)]
    for o, n in zip(ops, names):
        if n not in came and not full(o, n): return f"{n} is whole at neither side"
        if n not in came and os.path.lexists(f"{d}/{n}"): return f"an incomplete {n} has the name of the target"
    if side == "from" and leftovers(d): return "the unfinished copy stays on the disk that is still there"
    if code == 0: return None if len(came) == 3 and not any(os.path.lexists(o) for o in ops) else "success, but not all was moved"
    # An original that has another name for a moment, and cannot get its own back, is named.
    err = [l for l in err if "cannot give '.zmv-old-" not in l]
    if len(err) != 1: return f"{len(err)} lines"
    if "went away" not in err[0]: return "the lost disk is not named"
    m = re.search(r"'([^']*)' has arrived", err[0])
    if m and os.path.basename(m.group(1)) not in came: return "says that something arrived that did not"
    told = re.search(r"(\d+) files? w\w+ not moved", err[0]); rest = re.search(r"'([^']*)'(?: and the (\d+) after it)? w\w+ not moved", err[0])
    if m: kept = ops[ops.index(m.group(1)) + 1:]
    elif rest: kept = ops[ops.index(rest.group(1)):]
    else: kept = next((ops[i:] for i in range(3) if told and sum(3 if n == "t" else 1 for n in names[i:]) == int(told.group(1))), None)
    if kept is None or (kept and not told and not rest) or (not kept and (told or rest or not m)): return "does not say correctly what was not moved"
    if rest and int(rest.group(2) or 0) != len(kept) - 1: return "counts the operands that were not moved wrongly"
    for o, n in zip(ops, names):
        if o in kept and not full(o, n): return f"says that {n} is untouched, which it is not"
        # The copy may have its name on the lost disk already, but was not flushed there.
        if o in kept and n in came and side == "from": return f"says that {n} was not moved, but it has arrived"
        if o not in kept and n not in came: return f"does not say that {n} was not moved"
        if o not in kept and not (m and m.group(1) == o) and os.path.lexists(o): return f"does not say that originals of {n} remain"
    return None


def lose(side, stays):
    """Let every call on one disk fail from a certain one on, for each such call. With
    `stays` its folders can still be looked at, as Linux leaves them where it was mounted."""
    ops, d, code, err, calls, _ = lost_run(side, f"lost-{side}-{stays:d}-plain", [])
    note(code == 0 and not err and len(calls) > 50, f"lost {side}: {len(calls)} calls without a fault, exit {code} {err}")
    names = sorted(set(calls) - SKIP - {"close"} - ({"statx", "fstat", "newfstatat"} if stays else set()))
    def at(i):
        # A path on the lost disk is not found; what is open or on its way there fails.
        faults = [f"{c}:error={'ENOENT' if 'stat' in c and c != 'fstat' else 'ENXIO'}:when={calls[:i].count(c) + 1}+" for c in names]
        ops, d, code, err, _, hit = lost_run(side, f"lost-{side}-{stays:d}-{i}", faults)
        return i, (lost_verdict(side, ops, d, code, err) if hit else None), code, err
    with F.ThreadPoolExecutor(4) as pool:
        # Before the first call it is a disk that was never there.
        for i, wrong, code, err in pool.map(at, range(2 if side == "to" else 1, len(calls))):
            note(wrong is None, f"lost {side}{', folder stays,' if stays else ''} before call {i} {calls[i]}: {wrong or ''} (exit {code}) {err[:3]}")


remains = collections.Counter()
with F.ThreadPoolExecutor(4) as pool:
    for kind in ("file", "over", "backup", "tree"):
        calls, lies, order = plan(kind)
        note(not order, f"{kind}: the order of flushes and removals {'; '.join(order)}")
        jobs = [f"inject={c}:{e}:when={i}" for c, m in sorted(calls.items()) if c not in SKIP for i in range(1, m + 1) for e in [f"error={x}" for x in ERRORS] + ["signal=KILL"]] + lies
        note(lies, f"{kind}: no write of the copy was seen")
        for r in pool.map(lambda j: run(kind, f"{kind}-{j[0]}", j[1]), enumerate(jobs)):
            note(r[2] is None, f"{r[0]} {r[1]}: {r[2] or ''} (exit {r[3]}) {r[5][:200] if r[2] else ''}")
            if r[4]: remains[(kind, re.sub(r":when.*", "", r[1]))] += 1
for side in ("from", "to"):
    for stays in (False, True): lose(side, stays)
for (kind, what), k in sorted(remains.items()): print(f"left a temporary name and said so: {kind} {what} {k} times")
print(f"{n} checks, {bad} bad; files in {SRC} and {DST}")
sys.exit(bad > 0)
