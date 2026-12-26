#!/usr/bin/env python3
"""zterm server beside clients that say nothing, stop halfway, or do not read.

Run:  python3 tests/zterm_callers_qa.py [path-to-zterm] [--measure]   (default: zig-out/bin/zterm)

One session is in use the whole time: keys are typed into it and their echo is waited for,
while another pane writes without a pause and a second client watches that. Beside it come
200 clients that connect and say nothing, half messages, bytes that drip in, clients that
ask for much and read little, attaches that stop reading, and keys for a program that never
reads. No key's echo may be late, every client that does speak gets its answer, and what old
clients rely on stays. --measure prints how late the echoes were and judges only the rest,
to compare two builds.

Hermetic, like the other harnesses: a temp HOME, /bin/sh panes, private temp sockets and no
runner door. It never connects to a zterm it did not start, and stops only that one.
"""
import json, os, resource, select, shutil, signal, socket, subprocess, sys, tempfile, threading, time

args = [a for a in sys.argv[1:] if not a.startswith("--")]
MEASURE = "--measure" in sys.argv
BIN = os.path.abspath(args[0] if args else os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "zig-out", "bin", "zterm"))
TMP = tempfile.mkdtemp(prefix="zcq-", dir="/tmp")
hard = resource.getrlimit(resource.RLIMIT_NOFILE)[1]
resource.setrlimit(resource.RLIMIT_NOFILE, (4096 if hard == resource.RLIM_INFINITY else min(4096, hard), hard))
LATE_MS = 150   # an echo is late after this
checks = failed = 0


def ok(name, good, info=""):
    global checks, failed
    checks += 1
    failed += not good
    print(("ok    " if good else "FAIL  ") + name + ("" if good else f"  [{str(info)[:400]}]"), flush=True)


class Server:
    def __init__(self, limit=None):
        self.path = os.path.join(TMP, f"s{time.monotonic_ns() % 10**9}.sock")
        env = {"HOME": TMP, "SHELL": "/bin/sh", "PATH": "/usr/bin:/bin", "TERM": "xterm-256color",
               "ZTERM_SOCKET": self.path, "BATON_HOME": os.path.join(TMP, "bh")}
        self.log = open(os.path.join(TMP, "log"), "ab")
        self.p = subprocess.Popen([BIN, "server", "--no-runner"], env=env, stdin=subprocess.DEVNULL, stdout=self.log, stderr=self.log,
                                  preexec_fn=(lambda: resource.setrlimit(resource.RLIMIT_NOFILE, (limit, limit))) if limit else None)
        end = time.time() + 15
        while not os.path.exists(self.path) or not self.ask({"cmd": "list"}):
            if time.time() > end:
                raise SystemExit("the server did not start: " + open(self.log.name).read()[-500:])
            time.sleep(.05)

    def connect(self, small=False, patience=60):
        end = time.time() + patience
        while True:
            s = socket.socket(socket.AF_UNIX)
            if small:
                s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
            s.settimeout(60)
            try:
                s.connect(self.path)
                return s
            except (ConnectionRefusedError, BlockingIOError):   # the kernel's queue is full
                s.close()
                if time.time() > end:
                    raise
                time.sleep(.005)

    def ask(self, request):
        """The whole answer; empty if there was none."""
        try:
            with self.connect() as s:
                s.sendall((request if isinstance(request, str) else json.dumps(request)).encode() + b"\n")
                return rest(s)
        except OSError:
            return ""

    def cmd(self, **k):
        try:
            return json.loads(self.ask(k))
        except ValueError:
            return {}

    def run(self, *argv):
        return self.cmd(cmd="spawn", argv=["/bin/sh", "-c", *argv], rows=24, cols=80).get("pane", 0)

    def stop(self):
        self.p.send_signal(signal.SIGTERM)
        try:
            self.p.wait(30)
            return True
        except subprocess.TimeoutExpired:
            self.p.kill()
            return False


def rest(s):
    out = []
    try:
        while (d := s.recv(1 << 16)):
            out.append(d)
    except OSError:
        pass
    return b"".join(out).decode(errors="replace")


def rss():
    """What the server holds in memory, in MiB."""
    try:
        with open(f"/proc/{srv.p.pid}/status") as f:
            kib = next(l.split()[1] for l in f if l.startswith("VmRSS"))
    except FileNotFoundError:   # macOS
        kib = subprocess.run(["ps", "-o", "rss=", "-p", str(srv.p.pid)], capture_output=True, text=True, check=True).stdout
    return int(kib) >> 10


def closed(s):
    """Whether the server has hung up."""
    try:
        s.settimeout(0)
        return s.recv(1) == b""
    except (BlockingIOError, socket.timeout):
        return False
    except OSError:
        return True


class Typist(threading.Thread):
    """Types into a pane and notes how long each key takes to show."""

    def __init__(self, srv):
        super().__init__(daemon=True)
        self.pane = srv.run("exec cat >/dev/null")
        self.s = srv.connect()
        self.s.settimeout(300 if MEASURE else 8)
        self.s.sendall(json.dumps({"cmd": "view", "pane": self.pane, "rows": 24, "cols": 80}).encode() + b"\n")
        self.f = self.s.makefile("rb")
        self.took, self.stopping = [], False
        for line in self.f:   # hello, then the first frame
            if json.loads(line)["t"] == "frame":
                break

    def run(self):
        n = 0
        line = ""
        while not self.stopping:
            n += 1
            # Each line is another word than the ones before, so what is waited for was
            # never on the screen.
            line = (line or f"{n}.") + "abcdefghij"[n % 10]
            start = time.monotonic()
            self.s.sendall(json.dumps({"input": "text", "data": line if len(line.split(".")[1]) == 1 else line[-1]}).encode() + b"\n")
            while True:
                try:
                    raw = self.f.readline()
                except OSError:
                    raw = b""
                if not raw:
                    print("the echo of", repr(line), "never came; the pane shows", srv.ask({"cmd": "capture", "pane": self.pane}).split("\n")[-6:], flush=True)
                    os._exit(3)
                m = json.loads(raw)
                if m["t"] == "frame" and any("".join(sp["text"] for sp in l["spans"]).rstrip().endswith(line) for l in m["lines"]):
                    break
            self.took.append(((time.monotonic() - start) * 1000, start))
            if len(line) > 60:
                self.s.sendall(b'{"input":"text","data":"\\r"}\n')
                line = ""
            time.sleep(.01)

    def since(self, t):
        # The key that is still waiting counts, too: it is why nothing newer is here.
        time.sleep(.05)
        end = time.time() + (300 if MEASURE else 40)
        while time.time() < end and self.took[-1][1] < t:
            time.sleep(.05)
        last = time.monotonic()
        while time.time() < end and self.took[-1][1] < last:
            time.sleep(.05)
        return sorted(ms for ms, at in self.took if at + ms / 1000 >= t)


srv = Server()
noisy = srv.run("while :; do echo 0123456789012345678901234567890123456789; done")
watcher = srv.connect()
watcher.sendall(json.dumps({"cmd": "view", "pane": noisy, "watch": True}).encode() + b"\n")
threading.Thread(target=lambda: rest(watcher), daemon=True).start()
typist = Typist(srv)
typist.start()
time.sleep(1)


def beside(name, what):
    """Run `what` and say how late the echoes were meanwhile."""
    start = time.monotonic()
    out = what()
    if MEASURE:
        srv.ask({"cmd": "list"})   # all before it have been dealt with
    t = typist.since(start)
    p = lambda q: t[min(len(t) - 1, int(len(t) * q))]
    print(f"      {name}: {len(t)} keys, median {p(.5):.2f} ms, 99% {p(.99):.1f} ms, latest {t[-1]:.1f} ms", flush=True)
    if not MEASURE:
        ok(f"typing goes on beside {name}", t[-1] < LATE_MS, f"{t[-1]:.0f} ms")
    return out


beside("nothing", lambda: time.sleep(3))

# ── Clients that say nothing ────────────────────────────────────────────────


def say_nothing(n):
    out = []
    end = time.time() + 30
    while len(out) < n and time.time() < end:
        s = socket.socket(socket.AF_UNIX)
        try:
            s.settimeout(30)
            s.connect(srv.path)
            out.append(s)
        except OSError:
            s.close()
            time.sleep(.005)   # macOS refuses while its queue is full
    return out


def silent():
    held = say_nothing(200)
    start = time.monotonic()
    answer = srv.ask({"cmd": "list"})
    took = time.monotonic() - start
    time.sleep(1)
    return held, answer, took


held, answer, took = beside("200 clients that say nothing", silent)
print(f"      list was answered after {took * 1000:.0f} ms")
if not MEASURE:
    ok("all 200 get in", len(held) == 200, len(held))
    ok("one that asks is answered at once", answer.startswith("[") and took < LATE_MS / 1000, took)
    ok("they may take their time", not any(closed(s) for s in held))
    s = held[50]
    s.settimeout(30)
    s.sendall(b'{"cmd":"list"}\n')
    ok("one of them speaks up and is answered", rest(s).startswith("["))
    time.sleep(5)
    ok("the others are let go in the end", all(closed(s) for s in held if s is not held[50]))
[s.close() for s in held]

if not MEASURE:
    held = say_nothing(300)
    time.sleep(.2)
    gone = [closed(s) for s in held]
    ok("of too many, the oldest go first", any(gone) and gone == sorted(gone, reverse=True) and gone.count(False) >= 200, gone.count(True))
    good = [srv.ask({"cmd": "list"}).startswith("[") for _ in range(30)]
    ok("and 30 that ask still get in", all(good), good.count(False))
    [s.close() for s in held]

    def flood():
        stop = time.time() + 3
        while time.time() < stop:
            [s.close() for s in say_nothing(20)]
    floods = [threading.Thread(target=flood) for _ in range(4)]

    def asked():
        [t.start() for t in floods]
        n = good = refused = 0
        while any(t.is_alive() for t in floods):
            n += 1
            try:
                with srv.connect(patience=0) as s:
                    s.sendall(b'{"cmd":"list"}\n')
                    good += rest(s).startswith("[")
            except (ConnectionRefusedError, BlockingIOError):   # the queue is the kernel's (macOS: 128)
                refused += 1
                time.sleep(.005)
        return n, good, refused
    n, good, refused = beside("four that connect and hang up without end", asked)
    ok("whoever gets through is answered", good and good + refused == n, (n, good, refused))

# ── Half messages ───────────────────────────────────────────────────────────


def halves():
    out = []
    for i in range(20 if MEASURE else 100):
        s = srv.connect()
        s.sendall([b'{"cmd":"li', b"attach ", b"x" * 5000, b'{"cmd":"view","pane"'][i % 4])
        out.append(s)
    start = time.monotonic()
    answers = [rest(s) for s in out]
    return answers, time.monotonic() - start


answers, took = beside("half messages", halves)
if not MEASURE:
    ok("each is taken as it is after its pause", all(answers) and .4 < took < 3, (took, [a[:40] for a in answers[:4]]))


def drip():
    s = srv.connect()
    try:
        for b in b"x" * (8 if MEASURE else 14):
            s.sendall(bytes([b]))
            time.sleep(.3)
        return closed(s)
    except OSError:
        return True


beside("one that sends a byte now and then", drip)


def unfinished(n, secs, beside=None):
    """`n` requests of 7 MiB that never end: all of it as fast as it goes, then a byte now
    and then. How much the server grew, how many it kept, and what `beside` returned."""
    before, most = rss(), 0
    left = {srv.connect(): 7 << 20 for _ in range(n)}
    held = list(left)
    [s.setblocking(False) for s in held]
    out = []
    other = threading.Thread(target=lambda: out.append(beside()))
    look, end = 0, time.monotonic() + secs
    while time.monotonic() < end or other.is_alive():
        for s in list(left):
            try:
                left[s] -= s.send(b"x" * min(65536, max(1, left[s])))
            except BlockingIOError:
                pass
            except OSError:
                del left[s]
        if time.monotonic() > look:
            look = time.monotonic() + .1
            most = max(most, rss() - before)
        if all(n <= 0 for n in left.values()):
            if beside and not other.ident:
                other.start()
            time.sleep(.05)
    [s.close() for s in held]
    return most, len(left), out


def large_message():
    sink = srv.run("stty raw -echo; echo ready; head -c 7340032 | wc -c; sleep 600")
    end = time.time() + 10
    while "ready" not in srv.ask({"cmd": "capture", "pane": sink}) and time.time() < end:
        time.sleep(.05)
    return srv.cmd(cmd="send", pane=sink, text="z" * (7 << 20)).get("bytes")


if not MEASURE:
    most, still, _ = beside("40 large requests that never end", lambda: unfinished(40, 4))
    print(f"      the server grew by {most} MiB, {still} of them stayed")
    ok("together they hold no more than they may", most < 200, most)
    ok("some are let go, not all", 0 < still < 40, still)
    ok("a large message arrives whole after them", large_message() == 7 << 20)
    _, still, got = beside("a large message and three such requests", lambda: unfinished(3, 1, large_message))
    ok("which fit together", got == [7 << 20] and still == 3, (got, still))
if not MEASURE:
    s = srv.connect()
    for part in (b'{"cm', b'd":"li', b'st"}', b"\n"):
        s.sendall(part)
        time.sleep(.3)
    ok("a request in pieces is one request", rest(s).startswith("["))
    s = srv.connect()
    s.sendall(b"list")
    ok("a hand-typed line needs no newline", '"pane"' in rest(s))
    s = srv.connect()
    s.sendall(b"list")
    s.shutdown(socket.SHUT_WR)
    start = time.monotonic()
    ok("nor a wait when the sender is done", '"pane"' in rest(s) and time.monotonic() - start < .3)
    s = srv.connect()
    time.sleep(1.5)
    s.sendall(b'{"cmd":"list"}\n')
    ok("one that thinks first is answered", rest(s).startswith("["))
    s = srv.connect()
    try:
        s.sendall(b"y" * (9 << 20))
    except OSError:
        pass
    ok("a request without an end is refused", "larger than 8 MiB" in rest(s) or closed(s))
    big = "z" * (3 << 20)
    sink = srv.run("stty raw -echo; echo ready; head -c 3145728 | wc -c; sleep 60")
    end = time.time() + 10
    while "ready" not in srv.ask({"cmd": "capture", "pane": sink}) and time.time() < end:
        time.sleep(.05)
    r = beside("a message of 3 MiB", lambda: srv.cmd(cmd="send", pane=sink, text=big))
    ok("which arrives whole", r.get("bytes") == len(big), r)

# ── Clients that do not read ────────────────────────────────────────────────
full = srv.run("i=0; while [ $i -lt 9000 ]; do echo \"$i 0123456789012345678901234567890123456789012345678901234567890\"; i=$((i+1)); done; echo ALL-THERE; sleep 600")
end = time.time() + 60
while "ALL-THERE" not in srv.ask({"cmd": "capture", "pane": full}) and time.time() < end:
    time.sleep(.2)
capture = {"cmd": "capture", "pane": full, "lines": 100000}
whole = srv.ask(capture)
print(f"      a capture is {len(whole) >> 10} KiB")


def dont_read():
    out = []
    for _ in range(3 if MEASURE else 40):
        s = srv.connect(small=True)
        s.sendall(json.dumps(capture).encode() + b"\n")
        out.append(s)
    time.sleep(1)
    return out


held = beside("clients that do not read their answer", dont_read)
if not MEASURE:
    time.sleep(2)
    ok("they are let go", all(len(rest(s)) < len(whole) for s in held))
    s = srv.connect(small=True)
    s.sendall(json.dumps(capture).encode() + b"\n")

    def slowly():
        got = b""
        while (d := s.recv(8192)):
            got += d
            time.sleep(.01)
        return got.decode()
    ok("one that reads slowly gets all of it", beside("a slow reader", slowly) == whole)
[s.close() for s in held]


def stuck_attach():
    out = []
    for _ in range(3 if MEASURE else 10):
        s = srv.connect(small=True)
        s.sendall(f"attach {noisy}\n".encode())
        out.append(s)
        time.sleep(.3)
    time.sleep(1)
    return out


held = beside("attaches that stop reading", stuck_attach)
if not MEASURE:
    time.sleep(1)
    n = [p for p in json.loads(srv.ask({"cmd": "list"})) if p["pane"] == noisy][0]["viewers"]
    ok("they are let go", n == 0, n)
    counted = srv.run("read x; i=0; while [ $i -lt 60000 ]; do echo \"n$i\"; i=$((i+1)); done; echo ATTACH-END; sleep 600")
    s = srv.connect()
    s.sendall(f"attach {counted}\n".encode())
    time.sleep(.3)
    s.sendall(b"\r")

    def attached():
        got = b""
        while b"ATTACH-END" not in got and (d := s.recv(16384)):
            got += d
            time.sleep(.003)
        return got.decode(errors="replace").split()
    got = [w for w in beside("an attach that is slower than its pane", attached) if w[0] == "n" and w[1:].isdigit()]
    ok("which misses nothing", got == [f"n{i}" for i in range(60000)], (len(got), got[-1:]))
[s.close() for s in held]


def many_histories():
    s = srv.connect(small=True)
    s.settimeout(.5)
    s.sendall(json.dumps({"cmd": "view", "pane": full, "watch": True}).encode() + b"\n")
    try:
        for _ in range(3000):
            s.sendall(b'{"history":{"from":-5000,"count":5000}}\n')
    except OSError:
        pass
    held = rss()
    s.close()
    return held


if not MEASURE:
    held = many_histories()
    ok("a viewer that asks and does not read does not fill the memory", held < 600, f"{held} MiB")

# ── A program that does not read what is typed ──────────────────────────────
deaf = srv.run("stty raw -echo; echo ready; sleep 600")
end = time.time() + 10
while "ready" not in srv.ask({"cmd": "capture", "pane": deaf}) and time.time() < end:
    time.sleep(.05)


def keys_for_the_deaf():
    s = srv.connect()
    s.sendall(json.dumps({"cmd": "view", "pane": deaf, "watch": False}).encode() + b"\n")
    s.sendall(json.dumps({"input": "text", "data": "q" * 200000}).encode() + b"\n")
    s.sendall(b'{"input":"text","data":"k"}\n' * (20 if MEASURE else 400))
    time.sleep(1.5)
    s.close()


start = time.monotonic()
keys_for_the_deaf()
t = typist.since(start)
print(f"      keys for a program that does not read: latest {t[-1]:.1f} ms")
if not MEASURE:
    ok("nobody waits for a program that does not read", t[-1] < LATE_MS, f"{t[-1]:.0f} ms")
    r = srv.cmd(cmd="send", pane=deaf, text="w" * 300000)
    ok("a sender is told how much of it went in", not r.get("ok") and "stopped reading after" in r.get("error", ""), r)
    lazy = srv.run("stty raw -echo; echo ready; while :; do dd bs=512 count=1 2>/dev/null | wc -c; sleep .05; done")
    time.sleep(.5)
    r = beside("20 KB for a program that reads 10 KB a second", lambda: srv.cmd(cmd="send", pane=lazy, text="w" * 20000))
    ok("which arrive", r.get("bytes") == 20000, r)

typist.stopping = True
typist.join(20)
if not MEASURE:
    start = time.monotonic()
    held = say_nothing(20)
    ok("it stops at once, whoever is there", srv.stop() and time.monotonic() - start < 5, time.monotonic() - start)

    # ── Few descriptors, and silent clients hold them ───────────────────────
    srv = Server(80)
    held = say_nothing(150)
    time.sleep(.3)
    r = [srv.cmd(cmd="spawn") for _ in range(20)]
    ok("silent clients take no pane's descriptors", all(x.get("ok") for x in r), [x for x in r if not x.get("ok")][:2])
    ok("list is answered", len(json.loads(srv.ask({"cmd": "list"}) or "[]")) == 21)
    v = srv.connect()
    v.sendall(json.dumps({"cmd": "view", "pane": 1}).encode() + b"\n")
    ok("a viewer gets in", '"hello"' in v.recv(65536).decode(errors="replace"))
    [s.close() for s in held + [v]]
srv.stop()

print(f"{checks} checks, {failed} failed")
if failed:
    print(open(os.path.join(TMP, "log")).read()[-1500:])
shutil.rmtree(TMP, ignore_errors=True)
sys.exit(failed != 0)
