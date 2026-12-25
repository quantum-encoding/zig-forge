#!/usr/bin/env python3
"""zterm server against a low descriptor limit.

Run:  python3 tests/zterm_fd_qa.py [path-to-zterm]      (default: zig-out/bin/zterm)

A service manager may start the server with a soft limit of 256 (launchd does). Checked:
the server raises it, its panes get the old one back, and when the hard limit is reached
every connection still gets an answer: a refusal in words for what needs a descriptor for
good, and service as usual for list, capture, send and kill. Closed panes and viewers give
all their descriptors back.

Hermetic, like the other harnesses: a temp HOME, /bin/sh panes, private temp sockets and
no runner door. It never connects to a zterm it did not start.
"""
import json
import os
import resource
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time

BIN = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else os.path.join(
    os.path.dirname(os.path.abspath(__file__)), "..", "zig-out", "bin", "zterm"))
TMP = tempfile.mkdtemp(prefix="zfd-")
checks = failed = 0
# This program opens many connections itself; the servers get limits of their own.
resource.setrlimit(resource.RLIMIT_NOFILE, (min(4096, resource.getrlimit(resource.RLIMIT_NOFILE)[1] % 2**62), resource.getrlimit(resource.RLIMIT_NOFILE)[1]))
# What the kernel lets wait for a server that is busy: kern.ipc.somaxconn is 128 on macOS.
BURST = 100 if sys.platform == "darwin" else 600


def ok(name, good, info=""):
    global checks, failed
    checks += 1
    failed += not good
    print(("ok    " if good else "FAIL  ") + name + ("" if good else f"  [{info}]"), flush=True)


class Server:
    def __init__(self, soft, hard=None):
        self.path = os.path.join(TMP, f"s{time.monotonic_ns() % 10**9}.sock")
        env = {"HOME": TMP, "SHELL": "/bin/sh", "PATH": "/usr/bin:/bin", "TERM": "xterm-256color",
               "ZTERM_SOCKET": self.path, "BATON_HOME": os.path.join(TMP, "bh")}
        self.env = env

        def limit():
            resource.setrlimit(resource.RLIMIT_NOFILE, (soft, hard or resource.getrlimit(resource.RLIMIT_NOFILE)[1]))
        self.log = open(os.path.join(TMP, "log"), "ab")
        self.p = subprocess.Popen([BIN, "server", "--no-runner"], env=env, preexec_fn=limit,
                                  stdin=subprocess.DEVNULL, stdout=self.log, stderr=self.log)
        for _ in range(100):
            if self.ask("list"):
                return
            time.sleep(.1)
        raise SystemExit("the server did not start: " + open(self.log.name).read()[-500:])

    def open(self, request):
        s = socket.socket(socket.AF_UNIX)
        s.settimeout(20)
        s.connect(self.path)
        s.sendall((request if isinstance(request, str) else json.dumps(request)).encode() + b"\n")
        return s

    def ask(self, request):
        """The whole answer; empty if the connection was dropped without one."""
        try:
            s = self.open(request)
            out = b""
            while (d := s.recv(65536)):
                out += d
            s.close()
            return out.decode(errors="replace")
        except (OSError, socket.timeout):
            return ""

    def cmd(self, **k):
        try:
            return json.loads(self.ask(k))
        except ValueError:
            return {}

    def panes(self):
        try:
            return json.loads(self.ask({"cmd": "list"}))
        except ValueError:
            return []

    def fds(self):
        if os.path.isdir("/proc/self/fd"):
            return len(os.listdir(f"/proc/{self.p.pid}/fd"))
        out = subprocess.run(["lsof", "-n", "-P", "-a", "-p", str(self.p.pid), "-d", "0-99999", "-Ff"], capture_output=True, text=True).stdout
        return sum(l.startswith("f") for l in out.splitlines())

    def settled(self, want):
        for _ in range(60):
            n = self.fds()
            if n <= want:
                return n
            time.sleep(.1)
        return n

    def stop(self):
        self.p.send_signal(signal.SIGTERM)
        self.p.wait(30)


def screen(srv, pane, wanted, secs=20):
    end = time.time() + secs
    while time.time() < end:
        t = srv.ask({"cmd": "capture", "pane": pane})
        if wanted in t:
            return t
        time.sleep(.05)
    return t


def first(sock):
    """The first line a stream sends, or what came before it closed."""
    out = b""
    try:
        while b"\n" not in out and (d := sock.recv(65536)):
            out += d
    except (OSError, socket.timeout):
        pass
    return out.decode(errors="replace")


# ── The limit is raised, and the panes do not see that ──────────────────────
srv = Server(64)
want = 90
got = [srv.cmd(cmd="spawn") for _ in range(want)]
ok(f"{want} panes from a soft limit of 64", all(r.get("ok") for r in got), [r for r in got if not r.get("ok")][:2])
ok("all are listed", len(srv.panes()) == want + 1, len(srv.panes()))
if got[-1].get("ok"):
    pane = got[-1]["pane"]
    srv.cmd(cmd="send", pane=pane, text='echo "soft:$(ulimit -Sn):"', enter=True)
    t = screen(srv, pane, "soft:64:")
    ok("a pane has the old limit", "soft:64:" in t, t.strip()[-200:])
r = srv.cmd(cmd="spawn", argv=["/bin/sh", "-c", 'echo "soft:$(ulimit -Sn):"; sleep 60'])
ok("so has a program of its own", "soft:64:" in screen(srv, r.get("pane", 0), "soft:64:"))
srv.stop()

# ── A hard limit that is reached ────────────────────────────────────────────
srv = Server(80, 80)
start = srv.fds()
ids, refusal = [], None
for _ in range(120):
    r = srv.cmd(cmd="spawn")
    if not r.get("ok"):
        refusal = r
        break
    ids.append(r["pane"])
ok("panes are refused at some point", refusal is not None and len(ids) >= 40, len(ids))
ok("in words", "too many" in (refusal or {}).get("error", ""), refusal)
for i in range(60):
    if len(srv.panes()) != len(ids) + 1:
        break
ok("60 lists are all answered in full", i == 59 and len(srv.panes()) == len(ids) + 1, i)
ok("so is the hand-typed list", srv.ask("list").count('"pane"') == len(ids) + 1)
r = srv.cmd(cmd="spawn", cwd="/")
ok("a folder is not blamed for it", "too many" in r.get("error", ""), r)
if ids:
    srv.cmd(cmd="send", pane=ids[0], text="echo o''k", enter=True)
    ok("a pane still takes input", "ok" in screen(srv, ids[0], "\nok"))
held = []
for _ in range(40):
    held.append(srv.open({"cmd": "view", "pane": ids[0], "watch": True}))
hellos = [first(s) for s in held]
ok("each of 40 viewers gets an answer", all(hellos), [bool(h) for h in hellos].count(False))
ok("a refused one is told why", all('"hello"' in h or "too many" in h for h in hellos), [h for h in hellos if '"hello"' not in h][:1])
raw = [srv.open(f"attach {ids[0]}") for _ in range(30)]
seen = [first(s) for s in raw]
ok("each of 30 attaches gets an answer", all(seen), [bool(h) for h in seen].count(False))
ok("list is answered beside all these", len(srv.panes()) == len(ids) + 1)
burst = [srv.open({"cmd": "list"}) for _ in range(BURST)]
ok(f"{BURST} connections at once are all answered", all(first(s) for s in burst))
for s in held + raw + burst:
    s.close()
cli = subprocess.run([BIN, "cli", "spawn"], env=srv.env, capture_output=True, text=True)
ok("zterm cli shows the refusal", "too many" in cli.stdout, (cli.returncode, cli.stdout, cli.stderr[-200:]))
ok("kill is answered", all(srv.cmd(cmd="kill", pane=i).get("ok") for i in ids))
r = srv.cmd(cmd="spawn")
ok("then there is room again", r.get("ok"), r)
srv.cmd(cmd="kill", pane=r.get("pane", 0))
n = srv.settled(start)
ok("nothing is left open", n <= start, (start, n))

# ── Nothing leaks ───────────────────────────────────────────────────────────
for round_ in range(6):
    new = [srv.cmd(cmd="spawn").get("pane") for _ in range(20)]
    views = [srv.open({"cmd": "view", "pane": p}) for p in new if p]
    [first(v) for v in views]
    raws = [srv.open(f"attach {p}") for p in new[:5] if p]
    for i, v in enumerate(views):
        if i % 2:
            v.close()
    for p in new:
        srv.cmd(cmd="kill", pane=p)
    for v in views + raws:
        v.close()
n = srv.settled(start)
ok("nor after 120 panes with viewers", n <= start, (start, n))
silent = [socket.socket(socket.AF_UNIX) for _ in range(5)]
for s in silent:
    s.connect(srv.path)
    s.close()
srv.panes()
ok("nor after clients that say nothing", srv.settled(start) <= start, srv.fds())
srv.stop()

# ── The CLI does not take silence for success ───────────────────────────────
path = os.path.join(TMP, "mute.sock")
mute = socket.socket(socket.AF_UNIX)
mute.bind(path)
mute.listen(1)
q = subprocess.Popen([BIN, "cli", "list"], env=dict(srv.env, ZTERM_SOCKET=path), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
c, _ = mute.accept()
c.recv(100)
c.close()
out, err = q.communicate(timeout=20)
ok("an empty answer is an error of zterm cli", q.returncode != 0 and "without an answer" in err, (q.returncode, out, err[-200:]))

print(f"{checks} checks, {failed} failed")
shutil.rmtree(TMP, ignore_errors=True)
sys.exit(failed != 0)
