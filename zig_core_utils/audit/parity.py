#!/usr/bin/env python3
"""Compare each utility with the real GNU (or other reference) tool on Linux.

  sudo audit/parity.py --bin DIR [--tools zcat,zls] [--jobs 4] [--json FILE] [--work DIR] [-v]

Runs only as root on a disposable machine that has the file /etc/zcu-test-vm,
because the cases delete, overwrite and chmod things. Every case runs in a fresh
directory, first with the reference tool (twice, to reject cases whose reference
result is not repeatable) and then with ours at the same path. Compared: stdout,
exit status, and the resulting tree (names, types, modes, owners, link counts,
contents, and any timestamp the tool set). Standard error is compared separately.

Several people can use one machine: each run works in its own folder, /w-USER by
default (or --work, or ZCU_WORK), and refuses a folder another run is using. Cases
that change the whole machine still need it to themselves. A case may write files
of up to 5 GB, so that a runaway tool cannot fill the disk.

Whatever a case has started ends with it, in other sessions too. At the end the run
looks for processes of its own once more, and fails if there are any.

Case files: audit/cases/<tool>.t
  # comment            !ref NAME       reference tool (default: name without z)
  !setup ... !end      shell run before every following case, in a shell of its own
  !define ... !end     functions for the cases that follow, in the shell of the case
  !none REASON         no reference tool exists; cases are not run
  $T args              a case: one bash command, $T is the tool under test
  [flag,flag] $T args  root: run as root; sorted: compare sorted stdout;
                       nostdout / nostderr / nofs: ignore that part;
                       utf8: LC_ALL=C.UTF-8 instead of C;
                       huge: no limit on file size (for sparse files)
  $W                   the folder the case's own folder is in
  $AUDIT               the folder of this program; $AUDIT/screen.py runs a tool on
                       a terminal, sends keys and prints the screen after each
"""
import argparse, concurrent.futures as cf, ctypes, fcntl, hashlib, json, os, re, resource, shutil
import signal, stat, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
WORK = os.environ.get("ZCU_WORK") or "/w-" + (os.environ.get("SUDO_USER") or "root")
UID = GID = 1000
LIMIT = 8 << 20
MARK = b"=\n"


def parse(path):
    tool = os.path.basename(path)[:-2]
    ref, setup, define, cases, none, block = tool[1:], "", "", [], None, None
    for ln, line in enumerate(open(path), 1):
        s = line.rstrip("\n")
        if block is not None:
            if s == "!end":
                text, block = "\n".join(block), None
                if defining:
                    define = text + "\n"
                else:
                    setup = text
            else:
                block.append(s)
        elif not s.strip() or s.startswith("#"):
            continue
        elif s in ("!setup", "!define"):
            block, defining = [], s == "!define"
        elif s.startswith("!ref "):
            ref = s[5:].strip()
        elif s.startswith("!none "):
            none = s[6:]
        else:
            m = re.match(r"\[([a-z0-9,]+)\] (.*)", s)
            fl, cmd = (set(m[1].split(",")), m[2]) if m else (set(), s)
            cases.append({"line": ln, "cmd": cmd, "flags": fl, "setup": setup, "define": define})
    return tool, ref, cases, none


def snapshot(d, start):
    out = {}
    def add(p, rel):
        st = os.lstat(p)
        m = st.st_mode
        e = [stat.filemode(m), st.st_uid, st.st_gid]
        if not stat.S_ISDIR(m):
            e.append("n%d" % st.st_nlink)
        if stat.S_ISREG(m):
            h = hashlib.sha1()
            if st.st_size <= 64 << 20:
                h.update(open(p, "rb").read())
            e += [st.st_size, h.hexdigest()[:12]]
        elif stat.S_ISLNK(m):
            e.append(os.readlink(p))
        elif stat.S_ISCHR(m) or stat.S_ISBLK(m):
            e.append(st.st_rdev)
        if not stat.S_ISLNK(m) and st.st_mtime < start - 3600 or st.st_mtime > start + 3600:
            e.append("mt%d" % st.st_mtime_ns)
        out[rel] = e
        if stat.S_ISDIR(m):
            for n in sorted(os.listdir(os.fsencode(p))):
                n = os.fsdecode(n)
                add(os.path.join(p, n), rel + "/" + n)
    try:
        add(d, ".")
    except OSError as e:
        out["snapshot"] = [e.strerror]
    return out


def claim(work):
    """Make `work` this run's folder, or stop when another run has it."""
    global WORK
    WORK = os.path.abspath(work)
    # Everything below the folder is deleted freely, so it must be one of ours.
    if not re.fullmatch(r"/w[\w.-]*", WORK):
        sys.exit(f"parity.py: the work folder must be like /w-name, not {WORK}")
    os.makedirs(WORK + "/home", exist_ok=True)
    f = open(WORK + "/.lock", "w")
    try:
        fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        sys.exit(f"parity.py: another run is using {WORK}; give this one --work /w-other")
    return f


def wipe(d):
    """Remove a slot; root needs no permission bits for it."""
    shutil.rmtree(d, ignore_errors=True)


LIBC = ctypes.CDLL(None, use_errno=True)


def children():
    """The direct children of this process."""
    me, found = os.getpid(), []
    for n in filter(str.isdigit, os.listdir("/proc")):
        try:
            with open(f"/proc/{n}/stat", "rb") as f:
                if int(f.read().rpartition(b")")[2].split()[1]) == me:
                    found.append(int(n))
        except (OSError, IndexError):
            pass
    return found


def guard(report, limit):
    """Called in a new process: go on in a child of it, and stay behind as its guardian.
    Orphans become children of the guardian, in whatever session or group they are. When
    the child has ended or its time is up, all that is left is killed."""
    LIBC.prctl(36, 1, 0, 0, 0)  # PR_SET_CHILD_SUBREAPER
    signal.pthread_sigmask(signal.SIG_BLOCK, [signal.SIGCHLD])
    pid = os.fork()
    if pid == 0:
        signal.pthread_sigmask(signal.SIG_UNBLOCK, [signal.SIGCHLD])
        # Under nohup these are ignored, and GNU's more never ends without its terminal.
        for n in (signal.SIGHUP, signal.SIGINT, signal.SIGQUIT, signal.SIGTERM):
            signal.signal(n, signal.SIG_DFL)
        os.setsid()
        return
    try:
        # Among them the pipe on which subprocess waits for the start.
        os.closerange(3, report)
        os.closerange(report + 1, 65536)
        rc, until = None, time.monotonic() + limit
        while rc is None:
            while True:
                try:
                    p, st = os.waitpid(-1, os.WNOHANG)
                except ChildProcessError:
                    break
                if p == 0:
                    break
                if p == pid:
                    rc = os.waitstatus_to_exitcode(st)
            left = until - time.monotonic()
            if rc is None and left <= 0:
                rc = "timeout"
            elif rc is None:
                signal.sigtimedwait([signal.SIGCHLD], left)
        # The children of what is killed come here in turn.
        until = time.monotonic() + 10
        while (c := children()) and time.monotonic() < until:
            for p in c:
                try:
                    os.kill(p, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            for p in c:
                os.waitpid(p, os.WNOHANG)
            time.sleep(0.001)
        os.write(report, str(rc).encode())
    finally:
        os._exit(0)


def shell(cmd, d, env, pre, limit, out, err):
    """Run a command and everything it starts. Its exit status, or "timeout"."""
    r, w = os.pipe()
    def begin():
        guard(w, limit)
        pre()
    try:
        p = subprocess.Popen(["bash", "-c", cmd], cwd=d, env=env, preexec_fn=begin, pass_fds=(w,),
                             stdin=subprocess.DEVNULL, stdout=out, stderr=err, start_new_session=True)
        os.close(w)
        w = None
        p.wait()
        rc = os.read(r, 64).decode()
        if not rc:
            sys.exit("parity.py: the guardian of a case died")
        return rc if rc == "timeout" else int(rc)
    finally:
        os.close(r)
        if w is not None:
            os.close(w)


def leftovers():
    """Processes that carry this run's work folder in their environment."""
    found = []
    for n in filter(str.isdigit, os.listdir("/proc")):
        try:
            with open(f"/proc/{n}/environ", "rb") as f:
                if b"W=" + WORK.encode() in f.read().split(b"\0"):
                    with open(f"/proc/{n}/cmdline", "rb") as c:
                        found.append(n + " " + c.read().replace(b"\0", b" ").decode(errors="replace")[:80])
        except OSError:
            pass
    return found


def once(slot, case, exe, name):
    d = f"{WORK}/{slot}"
    wipe(d)
    os.mkdir(d, 0o755)
    root = "root" in case["flags"]
    if not root:
        os.chown(d, UID, GID)
    env = {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "W": WORK, "AUDIT": HERE, "HOME": WORK + "/home", "TZ": "UTC0",
           "LC_ALL": "C.UTF-8" if "utf8" in case["flags"] else "C", "T": exe, "LOGNAME": "t", "USER": "t", "SHELL": "/bin/sh"}

    def pre():
        os.umask(0o022)
        resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
        if "huge" not in case["flags"]:
            resource.setrlimit(resource.RLIMIT_FSIZE, (5 * 10**9, 5 * 10**9))
        if not root:
            os.setgroups([GID, 27, 100])
            os.setgid(GID)
            os.setuid(UID)
    start = time.time()
    # Standard output is a file that already holds MARK. A tool that writes at an
    # absolute offset instead of the shared one destroys it, as it would for
    # `{ echo a; tool; } > log`.
    with tempfile.TemporaryFile() as fo, tempfile.TemporaryFile() as fe:
        fo.write(MARK); fo.flush(); fo.seek(len(MARK))
        if case["setup"]:
            shell(case["setup"], d, env, pre, 60, fe, fe)
            fe.seek(0); fe.truncate()
        rc = shell(case["define"] + case["cmd"], d, env, pre, 20, fo, fe)
        pos = os.lseek(fo.fileno(), 0, os.SEEK_CUR)
        end = os.lseek(fo.fileno(), 0, os.SEEK_END)
        fo.seek(0); fe.seek(0)
        o, e = fo.read(LIMIT), fe.read(LIMIT)
    clobber = not o.startswith(MARK) or pos != end
    if o.startswith(MARK):
        o = o[len(MARK):]
    fs = {} if "nofs" in case["flags"] else snapshot(d, start)
    wipe(d)
    ref = name[1:]
    def norm(b):
        b = b.replace(exe.encode(), ref.encode())
        return re.sub(rb"\b" + name.encode() + rb"\b", ref.encode(), b)
    o, e = norm(o), norm(e)
    if "nostderr" in case["flags"]:
        e = b""
    if "nostdout" in case["flags"]:
        o = b""
    if "sorted" in case["flags"]:
        o = b"\n".join(sorted(o.split(b"\n")))
    return {"rc": rc, "out": o, "err": e, "fs": fs, "clobber": clobber}


def judge(r, z):
    bad = []
    if r["rc"] != z["rc"]:
        if isinstance(z["rc"], int) and z["rc"] >= 128 and z["rc"] != 141:
            bad.append("crash")
        bad.append("timeout" if z["rc"] == "timeout" else "exit")
    if r["out"] != z["out"]:
        bad.append("stdout")
    if z["clobber"] and not r["clobber"]:
        bad.append("clobber")
    if r["fs"] != z["fs"]:
        bad.append("tree")
    if r["err"] != z["err"]:
        bad.append("stderr")
    return bad


def short(b):
    return b[:300].decode(errors="backslashreplace")


def machine(exe):
    """Whether this machine runs the program itself: "real", or "emulated"."""
    with open(exe, "rb") as f:
        head = f.read(20)
    arch = {62: "x86_64", 183: "aarch64"}.get(int.from_bytes(head[18:20], "little")) if head[:4] == b"\x7fELF" else None
    return "real" if arch in (None, os.uname().machine) else "emulated"


def main():
    sys.setrecursionlimit(20000)
    p = argparse.ArgumentParser()
    p.add_argument("--bin", required=True)
    p.add_argument("--tools")
    p.add_argument("--jobs", type=int, default=4)
    p.add_argument("--json")
    p.add_argument("--work", default=WORK)
    p.add_argument("-v", action="store_true")
    a = p.parse_args()
    if os.geteuid() != 0 or not os.path.exists("/etc/zcu-test-vm"):
        sys.exit("parity.py: needs root on a disposable test machine (/etc/zcu-test-vm)")
    lock = claim(a.work)  # held until the program ends
    names = a.tools.split(",") if a.tools else sorted(f[:-2] for f in os.listdir(HERE + "/cases") if f.endswith(".t"))
    jobs, summary = [], {}
    for n in names:
        tool, ref, cases, none = parse(f"{HERE}/cases/{n}.t")
        exe, refexe = f"{os.path.abspath(a.bin)}/{tool}", shutil.which(ref)
        s = summary[tool] = {"ref": ref, "cases": len(cases), "pass": 0, "stderr_only": 0, "fail": 0,
                             "unrepeatable": 0, "failures": []}
        if none:
            s["status"] = "no reference: " + none
        elif not os.path.exists(exe):
            s["status"] = "not built"
        elif not refexe:
            s["status"] = "reference not installed"
        else:
            s["status"] = "run"
            s["machine"] = machine(exe)
            jobs += [(tool, exe, refexe if ref in ("[", "pkill") else os.path.realpath(refexe), c) for c in cases]

    import queue
    slots = queue.Queue()
    for i in range(a.jobs):
        slots.put(f"s{i}")

    def work(j):
        tool, exe, refexe, c = j
        sl = slots.get()
        try:
            r1 = once(sl, c, refexe, tool)
            r2 = once(sl, c, refexe, tool)
            if r1 != r2:
                return j, None, r1, r2
            z = once(sl, c, exe, tool)
            return j, judge(r1, z), r1, z
        finally:
            slots.put(sl)
    with cf.ThreadPoolExecutor(a.jobs) as ex:
        for (tool, _, _, c), bad, r, z in ex.map(work, jobs):
            s = summary[tool]
            if bad is None:
                s["unrepeatable"] += 1
                s["failures"].append({"line": c["line"], "cmd": c["cmd"], "kind": ["unrepeatable"]})
                continue
            if not bad:
                s["pass"] += 1
                continue
            s["stderr_only" if bad == ["stderr"] else "fail"] += 1
            f = {"line": c["line"], "cmd": c["cmd"], "kind": bad}
            if "exit" in bad or "timeout" in bad or "crash" in bad:
                f["rc"] = [r["rc"], z["rc"]]
            if "stdout" in bad:
                f["stdout"] = [short(r["out"]), short(z["out"])]
            if "stderr" in bad or "crash" in bad:
                f["stderr"] = [short(r["err"]), short(z["err"])]
            if "tree" in bad:
                ks = [k for k in sorted(set(r["fs"]) | set(z["fs"])) if r["fs"].get(k) != z["fs"].get(k)][:4]
                f["tree"] = {k: [r["fs"].get(k), z["fs"].get(k)] for k in ks}
            s["failures"].append(f)
    for t, s in summary.items():
        extra = "" if s["status"] == "run" else " " + s["status"]
        print(f"{t:12} pass {s['pass']:3}/{s['cases']:<3} stderr-only {s['stderr_only']:3} fail {s['fail']:3}"
              f" unrepeatable {s['unrepeatable']}{extra}")
        if a.v:
            for f in s["failures"]:
                print("   " + json.dumps(f, ensure_ascii=False))
    if a.json:
        json.dump(summary, open(a.json, "w"), indent=1)
    if left := leftovers():
        sys.exit("parity.py: still running from this run:\n  " + "\n  ".join(left))


if __name__ == "__main__":
    main()
