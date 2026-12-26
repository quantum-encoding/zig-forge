#!/usr/bin/env python3
"""The visible multiplexer beside clients that say nothing, stop halfway, or do not read.

Run:  python3 tests/mux_callers_qa.py [path-to-zterm] [--measure]   (default: zig-out/bin/zterm)

What zterm_callers_qa.py is for `zterm server`: keys are typed at the terminal the whole
time, a second pane writes without a pause, and clients of the control socket misbehave. No
key may be drawn late, and every client that does speak gets its answer. --measure prints how
late the keys were and judges nothing, to compare two builds.

Hermetic: the multiplexer runs in a pseudo-terminal that only this program reads, so nothing
appears on any screen; temp HOME, /bin/sh panes and a private temp socket. It never connects
to a zterm it did not start, and stops only that one.
"""
import fcntl, json, os, pty, resource, select, shutil, signal, socket, struct, subprocess, sys, tempfile, termios, threading, time

args = [a for a in sys.argv[1:] if not a.startswith("--")]
MEASURE = "--measure" in sys.argv
BIN = os.path.abspath(args[0] if args else os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "zig-out", "bin", "zterm"))
TMP = tempfile.mkdtemp(prefix="zmq-", dir="/tmp")
SOCK = os.path.join(TMP, "m.sock")
hard = resource.getrlimit(resource.RLIMIT_NOFILE)[1]
resource.setrlimit(resource.RLIMIT_NOFILE, (4096 if hard == resource.RLIM_INFINITY else min(4096, hard), hard))
LATE_MS = 200
checks = failed = 0


def ok(name, good, info=""):
    global checks, failed
    if MEASURE:
        return
    checks += 1
    failed += not good
    print(("ok    " if good else "FAIL  ") + name + ("" if good else f"  [{str(info)[:400]}]"), flush=True)


# ── The multiplexer, and the terminal it draws in ───────────────────────────
master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 120, 0, 0))
mux = subprocess.Popen([BIN], stdin=slave, stdout=slave, stderr=slave, start_new_session=True,
                       preexec_fn=lambda: fcntl.ioctl(0, termios.TIOCSCTTY, 0),
                       env={"HOME": TMP, "SHELL": "/bin/sh", "PATH": "/usr/bin:/bin", "TERM": "xterm-256color", "LC_ALL": "C.UTF-8",
                            "ZTERM_SOCKET": SOCK, "BATON_HOME": os.path.join(TMP, "bh")})
os.close(slave)
drawn = bytearray()
fresh = threading.Condition()


def terminal():
    while True:
        try:
            d = os.read(master, 1 << 16)
        except OSError:
            d = b""
        with fresh:
            if d:
                drawn.extend(d)
                del drawn[:-(1 << 20)]
            fresh.notify_all()
        if not d:
            return


threading.Thread(target=terminal, daemon=True).start()


def connect(small=False):
    end = time.time() + 60
    while True:
        s = socket.socket(socket.AF_UNIX)
        if small:
            s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
        s.settimeout(60)
        try:
            s.connect(SOCK)
            return s
        except (ConnectionRefusedError, BlockingIOError, FileNotFoundError):   # the queue is full, or not there yet
            s.close()
            if time.time() > end:
                raise
            time.sleep(.005)


def rest(s):
    out = []
    try:
        while (d := s.recv(1 << 16)):
            out.append(d)
    except OSError:
        pass
    return b"".join(out).decode(errors="replace")


def ask(request):
    with connect() as s:
        s.sendall((request if isinstance(request, str) else json.dumps(request)).encode() + b"\n")
        return rest(s)


def until(what, secs=30):
    end = time.time() + secs
    while time.time() < end:
        if what():
            return True
        time.sleep(.05)
    return False


def split(command):
    """A pane that runs `command`; its number."""
    n = len(json.loads(ask("list")))
    r = json.loads(ask({"cmd": "split", "dir": "v", "run": command + "\n"}))
    ask("focus 0")
    return r.get("pane", n)


def ready(pane, word="READY"):
    return until(lambda: any(l.strip() == word for l in ask({"cmd": "capture", "pane": pane, "lines": 100}).splitlines()))


class Typist(threading.Thread):
    """Types characters that were never on the screen, and notes when each is drawn."""

    def __init__(self):
        super().__init__(daemon=True)
        self.took, self.stopping = [], False

    def run(self):
        n = 0
        while not self.stopping:
            key = chr(0x4E00 + n).encode()
            n += 1
            start = time.monotonic()
            os.write(master, key)
            with fresh:
                if not fresh.wait_for(lambda: key in drawn, 300 if MEASURE else 10):
                    print("a key was never drawn", flush=True)
                    os._exit(3)
            self.took.append(((time.monotonic() - start) * 1000, start))
            if n % 20 == 0:
                os.write(master, b"\r")
            time.sleep(.01)

    def since(self, t):
        # The key that still waits counts, too.
        last = time.monotonic()
        while not self.took or self.took[-1][1] < last:
            time.sleep(.02)
        return sorted(ms for ms, at in self.took if at + ms / 1000 >= t)


assert until(lambda: os.path.exists(SOCK) and ask("list").startswith("["))
noisy = split("while :; do echo 0123456789012345678901234567890123456789; done")
ask({"cmd": "send", "pane": 0, "text": "echo RE''ADY; exec cat >/dev/null\n"})
assert ready(0), ask("capture 0")
typist = Typist()
typist.start()
time.sleep(1)


def beside(name, what):
    start = time.monotonic()
    out = what()
    if MEASURE:
        ask("list")   # all before it have been dealt with
    t = typist.since(start)
    p = lambda q: t[min(len(t) - 1, int(len(t) * q))]
    print(f"      {name}: {len(t)} keys, median {p(.5):.1f} ms, 99% {p(.99):.1f} ms, latest {t[-1]:.1f} ms", flush=True)
    ok(f"typing goes on beside {name}", t[-1] < LATE_MS, f"{t[-1]:.0f} ms")
    return out


beside("nothing", lambda: time.sleep(3))


def silent():
    held = [connect() for _ in range(200)]
    start = time.monotonic()
    answer = ask("list")
    took = time.monotonic() - start
    time.sleep(1)
    return held, answer, took


held, answer, took = beside("200 clients that say nothing", silent)
print(f"      list was answered after {took * 1000:.0f} ms")
ok("one that asks is answered at once", answer.startswith("[") and took < LATE_MS / 1000, took)
if not MEASURE:
    held[70].sendall(b"list\n")
    ok("one of them speaks up and is answered", rest(held[70]).startswith("["))
[s.close() for s in held]


def halves():
    out = [connect() for _ in range(8 if MEASURE else 100)]
    for i, s in enumerate(out):
        s.sendall([b'{"cmd":"li', b"li", b"x" * 5000][i % 3])
    return [rest(s) for s in out]


answers = beside("half messages", halves)
ok("each is taken as it is after its pause", all(answers), [a[:40] for a in answers[:3]])


def dont_read():
    out = []
    for _ in range(2 if MEASURE else 40):
        s = connect(small=True)
        s.sendall(json.dumps({"cmd": "capture", "pane": noisy, "lines": 100000, "escapes": True}).encode() + b"\n")
        out.append(s)
    time.sleep(3)
    [s.close() for s in out]   # the old one waits for them until then


beside("clients that do not read their answer", dont_read)

if not MEASURE:
    full = split("i=0; while [ $i -lt 9000 ]; do echo $i 01234567890123456789; i=$((i+1)); done; echo RE''ADY; exec cat >/dev/null")
    assert ready(full)
    request = {"cmd": "capture", "pane": full, "lines": 100000}
    whole = ask(request)

    def slowly():
        s = connect(small=True)
        s.sendall(json.dumps(request).encode() + b"\n")
        got = b""
        while (d := s.recv(4096)):
            got += d
            time.sleep(.01)
        return got.decode()
    ok("one that reads slowly gets all of it", beside("a slow reader", slowly) == whole and len(whole) > 100000, len(whole))

    # ── Typing for others ───────────────────────────────────────────────────
    ok("a send of several lines in one line request types them all",
       ask(f"send {full} one\ntwo") == "ok\n" and until(lambda: {"one", "two"} <= {l.strip() for l in ask(f"capture {full}").splitlines()}), ask(f"capture {full}")[-200:])
    burst = [connect() for _ in range(60)]
    [s.sendall(b'{"cmd":"list"}\n') for s in burst]
    ok("60 requests at once are all answered", all(rest(s).startswith("[") for s in burst))
    sink = split("stty raw -echo; echo RE''ADY; head -c 3145728 | wc -c; exec sleep 600")
    assert ready(sink)
    r = beside("a message of 3 MiB", lambda: ask({"cmd": "send", "pane": sink, "text": "z" * (3 << 20)}))
    ok("which arrives whole", r == '{"ok":true}\n' and until(lambda: "3145728" in ask(f"capture {sink}")), (r, ask(f"capture {sink}")[-200:]))
    r = beside("a message for a program that does not read", lambda: ask({"cmd": "send", "pane": sink, "text": "w" * 300000}))
    ok("whose sender is told", '"ok":false' in r and "stopped reading after" in r, r)
    s = connect()
    s.sendall(json.dumps({"cmd": "send", "pane": sink, "text": "w" * 300000}).encode() + b"\n")
    time.sleep(.05)
    ask(f"kill {sink}")
    r = rest(s)
    ok("or that its pane is gone", "no such pane" in r, r)
    s = connect()
    try:
        s.sendall(b"y" * (9 << 20))
    except OSError:
        pass
    ok("a request without an end is refused", "larger than 8 MiB" in rest(s))

typist.stopping = True
typist.join(20)
mux.send_signal(signal.SIGHUP)
try:
    mux.wait(10)
except subprocess.TimeoutExpired:
    mux.kill()
print(f"{checks} checks, {failed} failed")
shutil.rmtree(TMP, ignore_errors=True)
sys.exit(failed != 0)
