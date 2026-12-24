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
named in a message. Where systemd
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
for (kind, what), k in sorted(remains.items()): print(f"left a temporary name and said so: {kind} {what} {k} times")
print(f"{n} checks, {bad} bad; files in {SRC} and {DST}")
sys.exit(bad > 0)
