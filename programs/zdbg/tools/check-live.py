#!/usr/bin/env python3
"""Runs programs under zdbg and checks what it says: check-live.py ZDBG DIRECTORY [CHECK...]

Threads that meet the same breakpoint, children of fork and vfork, exec, signals, attaching,
detaching and killing, and core files that name what is no program. Needs gcc, and permission to trace."""
import concurrent.futures, os, platform, re, resource, signal, struct, subprocess, sys, time

TESTS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tests")
zdbg, out = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
os.makedirs(out, exist_ok=True)
T, M, A, F = (os.path.join(out, x) for x in ("threads", "state", "atomic", "forks"))
subprocess.run(["gcc", "-g", "-O1", "-o", F, os.path.join(TESTS, "forks.c"), "-lpthread"], check=True)
subprocess.run(["gcc", "-g", "-O0", "-o", T, os.path.join(TESTS, "threads.c"), "-lpthread"], check=True)
subprocess.run(["gcc", "-g", "-O0", "-o", M, os.path.join(TESTS, "state.c")], check=True)
old = ["-march=armv8-a", "-mno-outline-atomics"] if platform.machine() == "aarch64" else []
subprocess.run(["gcc", "-g", "-O0", *old, "-o", A, os.path.join(TESTS, "atomic.c")], check=True)


def debug(commands, *program):
    argv = [zdbg, "-b"]
    for c in commands:
        argv += ["-e", c]
    return subprocess.run(argv + list(program), capture_output=True, text=True, timeout=60).stdout


def has(text, *wanted):
    at = 0
    for w in wanted:
        m = re.compile(w, re.M).search(text, at)
        assert m, f"no {w!r} in:\n{text}"
        at = m.end()


def threads():
    r = debug(["break work", "run"] + ["c"] * 200 + ["info breakpoints", "c"], T)
    assert len(re.findall(r"^Breakpoint 1, work", r, re.M)) == 200, r[-2000:]
    has(r, r"SIGUSR1", r"hit 200 times", r"^500 1 7 9$", r"exited with 3")


def thread_variables():
    r = debug(["break threads.c:21", "run", "c", "c", "p own", "p id", "info threads", "thread 1", "bt", "p own", "p total"], T)
    if platform.machine() == "aarch64":
        # GCC and Clang do not write where these variables are.
        return has(r, r"^The compiler did not record", r"^\*? *1 +\d+ ", r"#\d+ +0x\w+ in main ", r"^The compiler did not record")
    own, id = re.findall(r"^(\d+)$", r, re.M)[:2]
    assert int(own) == 100 * int(id), r
    has(r, r"^\*? *1 +\d+ ", r"#\d+ +0x\w+ in main ")


def steps_with_threads():
    r = debug(["break thread", "run", "delete"] + ["next"] * 120 + ["c", "c"], T)
    has(r, r"^500 1 7 9$", r"exited with 3")


def children():
    r = debug(["break child", "break main", "run", "c", "c"], T)
    has(r, r"^Breakpoint 2, main", r"SIGUSR1", r"^500 1 7 9$", r"exited with 3")
    assert "Breakpoint 1," not in r


def another_program():
    r = debug(["break main", "run", "c", "c"], T, "exec")
    has(r, r"^500 1 7 9$", r"runs another program", r"^hello$", r"exited with 0")


def killed():
    r = debug(["run", "c", "bt", "c"], T, "abort")
    has(r, r"SIGUSR1", r"SIGABRT", r"^#\d+ .* in main \(", r"killed by SIGABRT")


def attached():
    p = subprocess.Popen([T, "wait"], stdout=subprocess.DEVNULL)
    try:
        time.sleep(0.5)
        for _ in range(5):
            r = subprocess.run([zdbg, "-b", "-p", str(p.pid), "-e", "bt", "-e", "break usleep", "-e", "c", "-e", "finish", "-e", "p total", "-e", "p signals"], capture_output=True, text=True, timeout=30).stdout
            has(r, r"^#\d+ .* in main \(", r"^Breakpoint 1, .*usleep", r"in main \(", r"^500$", r"^1$")
        time.sleep(0.2)
        assert p.poll() is None, "it did not go on"
    finally:
        p.send_signal(signal.SIGKILL)
        p.wait()


def changed():
    r = debug(["break crash if", "delete", "break crash", "run", "p counter", "set counter = 1000", "p counter", "delete", "c", "bt 2", "c"], M)
    has(r, r"^42$", r"^1000$", r"SIGSEGV.*si_addr=0x8", r"^#0 +crash", r"killed by SIGSEGV")
    r = debug(["break state.c:42", "run", "p local", "set local = 5", "delete", "finish", "p &local"], M)
    has(r, r"^0$", r"^Returned 5$", r"^0x[0-9a-f]{12}")


def again():
    r = debug(["break main", "run", "run", "info breakpoints", "kill", "run", "delete", "c", "c"], M)
    assert len(re.findall(r"^Breakpoint 1, main", r, re.M)) == 3, r
    has(r, r"hit 1 time$", r"exited with 12", r"not running")


def atomic():
    r = debug(["break main", "run"] + ["next"] * 10 + ["p count", "c"], A)
    has(r, r"^9\b.*__atomic_fetch_add", r"^11\b.*exchange", r"^12\b.*printf", r"^40$", r"exited with 0")
    r = debug(["break main", "run", "stepi 60", "p count", "c"], A)
    has(r, r"^40$", r"exited with 0")


def assembler():
    """In a function whose unwind information ends in its middle."""
    if platform.machine() == "x86_64":
        r = debug(["break clone3", "run"] + ["stepi", "bt", "p own", "p total"] * 9, T)
        assert len(re.findall(r"^#\d+ .* in main \(", r, re.M)) == 9 and len(re.findall(r"^1$", r, re.M)) == 9, r
        has(r, r"^#0 +clone3")


def new_processes():
    """Children that are forked while threads run into a breakpoint live on, without it."""
    for mode, n in (("fork", "300"), ("vfork", "900")):
        r = debug(["break here", "run"] + ["c"] * 1500 + ["delete", "c"], F, mode, n)
        assert len(re.findall(r"^Breakpoint 1, here", r, re.M)) > 10, r[-1500:]
        has(r, r"^trapped 0, other 0, lost 0$", r"exited with 0")
    # The breakpoint goes while the news of a child may be waiting.
    r = debug(["break here", "run"] + ["c", "c", "delete", "break here"] * 100 + ["delete", "c"], F, "fork", "300")
    has(r, r"^trapped 0, other 0, lost 0$", r"exited with 0")


def let_go(n=60):
    """After detaching the program runs on and has got all signals."""
    def one(i):
        mode = ("spin", "fork")[i % 4 == 3]
        p = subprocess.Popen([F, mode, "1500" if mode == "spin" else "6000"], stdout=subprocess.PIPE, text=True)
        try:
            time.sleep(0.1)
            argv = [zdbg, "-b", "-p", str(p.pid), "-e", "break here"] + ["-e", "c"] * (10 + i % 7) + ["-e", "detach"]
            r = subprocess.run(argv, capture_output=True, text=True, timeout=40).stdout
            assert "Breakpoint 1, here" in r, r
            text = p.communicate(timeout=40)[0]
            assert p.returncode == 0 and text == "trapped 0, other 0, lost 0\n", (mode, p.returncode, text)
        finally:
            p.kill()
    with concurrent.futures.ThreadPoolExecutor(4) as pool:
        list(pool.map(one, range(n)))


def first_thread_gone():
    r = debug(["break here", "run"] + ["c"] * 20 + ["delete", "break nobody", "c", "p turns", "info threads", "stepi", "c", "c"], F, "leader")
    assert len(re.findall(r"^Breakpoint 1, here", r, re.M)) == 21, r
    has(r, r"^Breakpoint 2, nobody", r"^\d+$", r"nobody", r"exited with 5")
    # And another program takes its place.
    r = debug(["break nobody", "run", "break main", "c", "p turns", "delete", "c"], F, "leader-exec")
    has(r, r"^Breakpoint 1, nobody", r"runs another program", r"^Breakpoint 2, main", r"^0$", r"^trapped 0, other 0", r"exited with 0")


def core_naming(path, name):
    """A core file of one thread whose program is `path`."""
    def note(kind, d):
        return struct.pack("<III", 5, len(d), kind) + b"CORE\0\0\0\0" + d + bytes(-len(d) % 4)
    status = bytearray(336)
    struct.pack_into("<I", status, 32, 77)
    struct.pack_into("<Q", status, 112 + 16 * 8, 0x400000)
    mapped = struct.pack("<QQQQQ", 1, 4096, 0x400000, 0x401000, 0) + path.encode() + b"\0"
    notes = note(1, bytes(status)) + note(6, struct.pack("<QQQQ", 9, 0x400000, 0, 0)) + note(0x46494C45, mapped)
    head = b"\x7fELF\x02\x01\x01" + bytes(9) + struct.pack("<HHIQQQIHHHHHH", 4, 62, 1, 0, 64, 0, 0, 64, 56, 1, 0, 0, 0)
    f = os.path.join(out, name)
    open(f, "wb").write(head + struct.pack("<IIQQQQQQ", 4, 4, 120, 0, 0, len(notes), len(notes), 4) + notes)
    return f


def no_programs():
    pipe, large = os.path.join(out, "pipe"), os.path.join(out, "large")
    if not os.path.exists(pipe):
        os.mkfifo(pipe)
    with open(large, "wb") as f:
        f.truncate(5 << 30)
    limit = lambda: resource.setrlimit(resource.RLIMIT_AS, (1 << 30, 1 << 30))
    for i, p in enumerate(("/dev/zero", pipe, large, "/dev/tty", out)):
        r = subprocess.run([zdbg, "-b", "-c", core_naming(p, f"names{i}"), "-e", "bt", "-e", "info threads"], capture_output=True, text=True, timeout=10, preexec_fn=limit)
        assert r.returncode == 0, (p, r)
        has(r.stdout, r"0x0*400000")
        assert ("too large" in r.stdout) == (p == large), r.stdout


def missing():
    has(debug(["run", "p x", "bt", "step", "x/4xg 0", "break nowhere", "frob", "thread 9", "frame 7"], "/nonexistent"), r"ENOENT|[Nn]o such file", r"not running")


checks = [threads, thread_variables, steps_with_threads, children, another_program, killed, attached, changed, again, atomic, assembler, new_processes, let_go, first_thread_gone, no_programs, missing]
if len(sys.argv) > 3:
    checks = [f for f in checks if f.__name__ in sys.argv[3:]]
bad = 0
with concurrent.futures.ThreadPoolExecutor(4) as pool:
    for f, r in [(f, pool.submit(f)) for f in checks]:
        try:
            r.result()
            print("ok  ", f.__name__)
        except Exception as e:
            bad += 1
            print("FAIL", f.__name__, str(e)[-1500:])
sys.exit(bad != 0)
