#!/usr/bin/env python3
"""End-to-end QA for `zterm server`: the JSON control protocol and baton's
runner contract (hello/list/status/send/stop), against a real PTY pool.

Run:  python3 tests/zterm_runner_qa.py [path-to-zterm]   (default ../zig-out/bin/zterm)

Hermetic: a temp HOME (so no personal shell startup file can prompt), /bin/sh
as the pane shell, a temp BATON_HOME, and a stand-in agent named `claude` on
PATH: tests/fixtures/fake_agent/claude on Linux, where /proc/<pid>/comm is the
script's name; on macOS, where a process's name is its executable's file name
(a script reads as "Python"), the same agent compiled from claude.c. Socket
paths live under a short /tmp directory because sun_path is only 104-108 bytes.

What it holds the runner to — the contract's own rules:
  * a pane at a shell prompt is NOT addressable and a send there FAILS with
    the door named; nothing is typed;
  * a send to an agent is a bracketed paste of the provenance-headed,
    scrubbed text, then ONE CR, and the receipt is `written`, never
    `consumed` (no transcript here);
  * concurrent sends to one pane are pasted and submitted one at a time;
  * a live runner door is never stolen; SIGTERM unlinks both sockets.
"""
import json, os, shutil, socket, subprocess, sys, tempfile, threading, time
HERE = os.path.dirname(os.path.abspath(__file__))
Z = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, "..", "zig-out", "bin", "zterm")
base = tempfile.mkdtemp(prefix="ztqa-", dir="/tmp")
home = os.path.join(base, "home"); os.makedirs(home)
ctl_sock, bh = f"{base}/c.sock", f"{base}/bh"
os.makedirs(f"{bh}/var", exist_ok=True)
runner_sock = f"{bh}/var/zterm.sock"
agent_dir = os.path.join(HERE, "fixtures", "fake_agent")
if sys.platform == "darwin":
    agent_dir = os.path.join(base, "agent"); os.makedirs(agent_dir)
    subprocess.run(["cc", "-O", "-o", os.path.join(agent_dir, "claude"),
                    os.path.join(HERE, "fixtures", "fake_agent", "claude.c")], check=True)
env = dict(os.environ, HOME=home, SHELL="/bin/sh", ZTERM_SOCKET=ctl_sock, BATON_HOME=bh,
           PATH=agent_dir + ":" + os.environ["PATH"])
# A pane is a login shell, and Debian's /etc/profile sets PATH anew.
open(os.path.join(home, ".profile"), "w").write(f'PATH="{agent_dir}:$PATH"\n')
env.pop("BATON_AGENT_EXES", None)
env.pop("ZTERM_RUNNER_SOCKET", None)   # the runner door is the temp BATON_HOME's
env["WEZTERM_PANE"] = "77"; env["ZTERM_PANE"] = "88"   # must NOT reach any pane
env["BATON_OWNER_SESSION"] = "whoever-started-the-server"   # nor this
for k in ("CLAUDE_CODE_SESSION_ID", "BATON_SESSION_ID"): env.pop(k, None)   # this run's own agent
srv = subprocess.Popen([Z, "server"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
fails = []
def check(name, ok, detail=""):
    print(("PASS " if ok else "FAIL ") + name + (f"  [{detail}]" if detail and not ok else ""))
    if not ok: fails.append(name)
def req(path, obj_or_line, timeout=10):
    s = socket.socket(socket.AF_UNIX); s.settimeout(timeout); s.connect(path)
    s.sendall((json.dumps(obj_or_line) if isinstance(obj_or_line, dict) else obj_or_line).encode() + b"\n")
    out = b""
    while True:
        b = s.recv(65536)
        if not b: break
        out += b
    s.close(); return out.decode()
def J(path, obj): return json.loads(req(path, obj))
def capture(p): return req(ctl_sock, {"cmd": "capture", "pane": p})
def cpu_seconds(pid):
    """User+system CPU seconds consumed by `pid` so far."""
    try:
        f = open(f"/proc/{pid}/stat").read().rsplit(")", 1)[1].split()
        return (int(f[11]) + int(f[12])) / os.sysconf("SC_CLK_TCK")
    except FileNotFoundError:  # no /proc (macOS): ps prints [[dd-]hh:]mm:ss.cc
        t = subprocess.run(["ps", "-o", "time=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
        days, _, clock = t.rpartition("-")
        secs = 0.0
        for part in clock.split(":"):
            secs = secs * 60 + float(part)
        return secs + (int(days) * 86400 if days else 0)
def wait_for(pred, t=20):
    end = time.time() + t
    while time.time() < end:
        if pred(): return True
        time.sleep(0.2)
    return False
try:
    wait_for(lambda: os.path.exists(runner_sock) and os.path.exists(ctl_sock), 10)
    # ── runner contract basics
    h = J(runner_sock, {"verb": "hello"})
    check("runner hello", h.get("ok") and h["runner"] == "zterm" and h["version"] == 2 and "send" in h["capabilities"]
          and "observe_consumption" not in h["capabilities"], h)
    check("runner unknown verb is answered, not dropped", "teleport" in J(runner_sock, {"verb": "teleport"}).get("error", ""))
    # ── control protocol: spawn with cwd + name, JSON send (the former bug)
    wd = f"{base}/wd"; os.makedirs(wd, exist_ok=True)
    sp = J(ctl_sock, {"cmd": "spawn", "cwd": wd, "name": "scribe"})
    check("spawn with cwd+name", sp.get("ok"), sp); pane = sp["pane"]
    check("spawn refuses a bad cwd", not J(ctl_sock, {"cmd": "spawn", "cwd": "/nonexistent/x"})["ok"])
    check("spawn refuses a duplicate name", not J(ctl_sock, {"cmd": "spawn", "name": "SCRIBE"})["ok"])
    # ── spawn with argv: the program IS the pane's process. Nothing is typed
    # into a shell, the arguments arrive verbatim, and its exit status is kept.
    ax = J(ctl_sock, {"cmd": "spawn", "cwd": wd, "name": "argv-exit",
                      "argv": ["/bin/sh", "-c", "printf 'argv-ok:%s|%s\\n' \"$0\" \"$PWD\"; sleep 1; exit 7", "it's $HOME"]})
    check("spawn argv answers exec:true", ax.get("ok") and ax.get("exec") is True, ax)
    arrived = lambda cap: any(f"argv-ok:it's $HOME|{d}" in cap for d in (wd, os.path.realpath(wd)))
    check("argv arrives verbatim, in the requested cwd",
          wait_for(lambda: arrived(capture(ax["pane"])), 10), capture(ax["pane"])[-300:])
    row = lambda p: [r for r in J(ctl_sock, {"cmd": "list"}) if r["pane"] == p][0]
    check("argv program's exit status is reported", wait_for(lambda: not row(ax["pane"])["alive"], 10)
          and row(ax["pane"])["exit_code"] == 7, row(ax["pane"]))
    asl = J(ctl_sock, {"cmd": "spawn", "argv": ["/bin/sleep", "30"]})
    pid = row(asl["pane"])["pid"]
    comm = subprocess.run(["ps", "-o", "comm=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    check("the pane's process is the argv program, not a shell", os.path.basename(comm) == "sleep", comm)
    check("an argv pane names its terminal", row(asl["pane"])["tty"].startswith("/dev/"), row(asl["pane"]))
    J(ctl_sock, {"cmd": "kill", "pane": asl["pane"]})
    check("argv[0] must be absolute", not J(ctl_sock, {"cmd": "spawn", "argv": ["sleep", "1"]})["ok"])
    check("argv and run are exclusive", not J(ctl_sock, {"cmd": "spawn", "argv": ["/bin/sh"], "run": "true"})["ok"])
    check("an empty argv is refused", not J(ctl_sock, {"cmd": "spawn", "argv": []})["ok"])
    check("a spawn without argv never claims exec", "exec" not in J(ctl_sock, {"cmd": "spawn", "name": "plain-shell"}))
    J(ctl_sock, {"cmd": "kill", "name": "plain-shell"})   # like every pane made for one check
    J(ctl_sock, {"cmd": "kill", "pane": ax["pane"]})
    # ── a pane addressed by its designation: ids renumber when the server
    # restarts, names do not. Every command but spawn takes `name` for `pane`.
    nm = J(ctl_sock, {"cmd": "spawn", "name": "by-name", "argv": ["/bin/sh", "-c", "echo named-pane-up; exec sleep 30"]})
    check("capture by designation", wait_for(lambda: "named-pane-up" in req(ctl_sock, {"cmd": "capture", "name": "BY-NAME"}), 10))
    vs = socket.socket(socket.AF_UNIX); vs.settimeout(5); vs.connect(ctl_sock)
    vs.sendall(json.dumps({"cmd": "view", "name": "by-name"}).encode() + b"\n")
    hello = json.loads(vs.makefile().readline()); vs.close()
    check("view (attach) by designation", hello.get("t") == "hello" and hello.get("pane") == nm["pane"], hello)
    check("an unknown designation is no such pane", "no such pane" in req(ctl_sock, {"cmd": "capture", "name": "nobody-here"}))
    check("kill by designation", J(ctl_sock, {"cmd": "kill", "name": "by-name"})["ok"]
          and not [r for r in J(ctl_sock, {"cmd": "list"}) if r["name"] == "by-name"])
    ready = lambda: J(ctl_sock, {"cmd": "send", "pane": pane, "text": "touch " + wd + "/ready", "enter": True})["ok"] and os.path.exists(wd + "/ready")
    check("JSON send+enter executes in the pane (shell booted)", wait_for(ready, 30))
    r = subprocess.run([Z, "cli", "send", str(pane), "--", "pwd", ">", wd + "/pwd.txt"], env=env, capture_output=True, text=True)
    check("`zterm cli send -- …` works against the headless server", wait_for(lambda: os.path.exists(wd + "/pwd.txt")), r.stdout + r.stderr)
    # The same directory by either name: on macOS /tmp is a symlink to
    # /private/tmp, and a shell started there reports the resolved path.
    check("pane started in the requested cwd",
          open(wd + "/pwd.txt").read().strip() in (wd, os.path.realpath(wd)) if os.path.exists(wd + "/pwd.txt") else False)
    # Each pane knows its own id (an agent's SessionStart hook registers with
    # it), and never inherits a pane identity from whatever started the server.
    J(ctl_sock, {"cmd": "send", "pane": pane, "text": f"echo \"$ZTERM_PANE|$WEZTERM_PANE\" > {wd}/ids.txt", "enter": True})
    check("pane env carries ZTERM_PANE=<own id> and no WEZTERM_PANE",
          wait_for(lambda: os.path.exists(wd + "/ids.txt") and open(wd + "/ids.txt").read().strip() == f"{pane}|"),
          open(wd + "/ids.txt").read() if os.path.exists(wd + "/ids.txt") else "no file")
    # ── owner: the agent session a pane belongs to
    rows = lambda: {r["pane"]: r for r in J(ctl_sock, {"cmd": "list"})}
    def pane_owner_env(p, tag):
        f = f"{wd}/owner-{tag}.txt"
        J(ctl_sock, {"cmd": "send", "pane": p, "text": f"echo \"[$BATON_OWNER_SESSION]\" > {f}", "enter": True})
        wait_for(lambda: os.path.exists(f) and open(f).read().endswith("\n"), 20)
        return open(f).read().strip() if os.path.exists(f) else "no file"
    check("a pane spawned without an owner has none, and inherits none", rows()[pane]["owner"] is None
          and pane_owner_env(pane, "none") == "[]", rows()[pane])
    SID = "a7a4c3bd-4764-45ac-ad58-0a89040b2a1b"
    ow = J(ctl_sock, {"cmd": "spawn", "owner": SID, "name": "owned", "cwd": wd})
    check("spawn with an owner: the reply is unchanged and list reports it",
          set(ow) == {"ok", "pane"} and rows()[ow["pane"]]["owner"] == SID, ow)
    check("the owner reaches the pane's programs", pane_owner_env(ow["pane"], "json") == f"[{SID}]")
    oa = J(ctl_sock, {"cmd": "spawn", "owner": SID, "argv": ["/bin/sh", "-c", "echo own:$BATON_OWNER_SESSION:; exec sleep 30"]})
    check("an argv pane gets it too", wait_for(lambda: f"own:{SID}:" in capture(oa["pane"]), 10))
    J(ctl_sock, {"cmd": "kill", "pane": oa["pane"]})
    J(ctl_sock, {"cmd": "title", "pane": ow["pane"], "title": "renamed"})
    check("renaming a pane keeps its owner", rows()[ow["pane"]]["owner"] == SID)
    count = len(rows())
    for bad in ("", "a b", "x" * 65, "a/b", "a@b", 7, ["a"]):
        r = J(ctl_sock, {"cmd": "spawn", "owner": bad})
        check(f"spawn refuses a bad owner ({str(bad)[:8]!r})", r["ok"] is False and "owner must be a session id" in r["error"], r)
    check("a refused owner opens no pane", len(rows()) == count)
    np = J(ctl_sock, {"cmd": "spawn", "owner": None})
    check("an owner of null is no owner", np["ok"] and rows()[np["pane"]]["owner"] is None, np)
    J(ctl_sock, {"cmd": "kill", "pane": np["pane"]})
    # The client: same words out as ever, the owner from the first valid id.
    clean = {k: v for k, v in env.items() if k != "BATON_OWNER_SESSION"}
    def cli_spawn(extra, *more):
        r = subprocess.run([Z, "cli", "spawn", *more], env={**clean, **extra}, capture_output=True, text=True)
        p = json.loads(r.stdout)["pane"]; o = rows()[p]["owner"]; J(ctl_sock, {"cmd": "kill", "pane": p})
        return r.stdout.replace(str(p), "N"), o
    WORDS = '{"ok":true,"pane":N}\n'
    for more in ((), ("--", "true"), ("ignored", "words")):
        tag = " ".join(("spawn",) + more)
        check(f"cli {tag}: no session, no owner", cli_spawn({}, *more) == (WORDS, None))
        check(f"cli {tag}: Claude Code's id first", cli_spawn({"CLAUDE_CODE_SESSION_ID": "c-1", "BATON_SESSION_ID": "b-1", "BATON_OWNER_SESSION": "o-1"}, *more) == (WORDS, "c-1"))
        check(f"cli {tag}: past an empty and an invalid id", cli_spawn({"CLAUDE_CODE_SESSION_ID": "", "BATON_SESSION_ID": "not valid", "BATON_OWNER_SESSION": "o-1"}, *more) == (WORDS, "o-1"))
        check(f"cli {tag}: an invalid id alone is no owner, not an error", cli_spawn({"BATON_SESSION_ID": "not valid"}, *more) == (WORDS, None))
    # What reaches the socket with no session is byte for byte what it was.
    def request_bytes(*more, extra={}):
        p = f"{base}/tap.sock"
        l = socket.socket(socket.AF_UNIX); l.bind(p); l.listen(1); l.settimeout(10)
        c = subprocess.Popen([Z, "cli", *more], env={**clean, **extra, "ZTERM_SOCKET": p}, stdout=subprocess.DEVNULL)
        s, _ = l.accept(); got = s.recv(65536); s.sendall(b"x\n"); s.close(); c.wait(); l.close(); os.unlink(p)
        return got
    check("cli spawn without a session sends the old line", request_bytes("spawn") == b"spawn\n")
    check("cli spawn -- without a session sends the old JSON",
          request_bytes("spawn", "--", "echo", "hi") == b'{"cmd":"spawn","run":"echo hi\\n"}\n')
    check("cli list is untouched by a session", request_bytes("list", extra={"CLAUDE_CODE_SESSION_ID": "c-1"}) == b"list\n")
    # Inheritance: a client run INSIDE an owned pane tags what it opens.
    before = set(rows())
    J(ctl_sock, {"cmd": "send", "pane": ow["pane"], "text": f"ZTERM_SOCKET={ctl_sock} {os.path.abspath(Z)} cli spawn", "enter": True})
    check("a pane opened from an owned pane has the same owner", wait_for(lambda: len(set(rows()) - before) == 1, 20)
          and rows()[(set(rows()) - before).pop()]["owner"] == SID, rows())
    for p in set(rows()) - before | {ow["pane"]}: J(ctl_sock, {"cmd": "kill", "pane": p})
    row = [x for x in J(ctl_sock, {"cmd": "list"}) if x["pane"] == pane][0]
    check("list reports live cwd, name, tty", row["cwd"] == wd and row["name"] == "scribe" and row["tty"].startswith("/dev/"), row)
    # ── runner list: a shell pane is NOT addressable
    sess = {s["designation"]: s for s in J(runner_sock, {"verb": "list"})["sessions"]}
    check("runner list names the pane by designation", "scribe" in sess and "zterm-1" in sess, list(sess))
    check("shell pane is not addressable", sess["scribe"]["addressable"] is False and sess["scribe"]["state"].startswith("shell"), sess["scribe"])
    rc = J(runner_sock, {"verb": "send", "to": "scribe", "text": "rm -rf ~", "from_node": "n", "from_agent": "a", "observe": True})
    check("send to a shell pane FAILS with the door named (never typed)", rc["receipt"] == "failed" and "zterm pane" in rc["door"], rc)
    time.sleep(0.5)
    check("…and nothing reached the shell", "rm -rf" not in capture(pane))
    # ── start the stand-in agent; now the pane is addressable
    log = wd + "/agent.log"
    J(ctl_sock, {"cmd": "send", "pane": pane, "text": f"claude {log}", "enter": True})
    check("agent in foreground makes the session live", wait_for(lambda: {s["designation"]: s for s in J(runner_sock, {"verb": "list"})["sessions"]}["scribe"]["addressable"]),
          J(runner_sock, {"verb": "list"}))
    s2 = {s["designation"]: s for s in J(runner_sock, {"verb": "list"})["sessions"]}["scribe"]
    check("live session reports harness + agent pid + generation", s2["harness"] == "claude" and s2["pid"] > 0 and s2["generation"].startswith("zterm:"), s2)
    wait_for(lambda: "fake-claude ready" in capture(pane), 10)
    body = "please review\nthe diff \x1b[201~ESC-smuggle"
    t0 = time.time()
    rc = J(runner_sock, {"verb": "send", "to": "pid:%d" % s2["pid"], "text": body, "from_node": "quantum-encoding-europe", "from_agent": "guardianshield-2", "observe": True}, )
    dt = time.time() - t0
    check("send to the agent → receipt written (not consumed)", rc.get("receipt") == "written" and rc["bytes"] > 0, rc)
    got = open(log, "rb").read() if os.path.exists(log) else b""
    check("agent received a bracketed paste with the provenance header, then CR",
          got.startswith(b"\x1b[200~[federation msg \xe2\x80\x94 quantum-encoding-europe/guardianshield-2] please review\nthe diff") and got.endswith(b"\x1b[201~\r"), got)
    check("the smuggled ESC[201~ was scrubbed (only ONE paste terminator)", got.count(b"\x1b[201~") == 1, got)
    check("submit waited on evidence, not the full ceiling", dt < 1.0, f"{dt:.2f}s")
    # Two back-to-back sends from concurrent clients stay ordered and separate.
    res = []
    th = [threading.Thread(target=lambda m=m: res.append(J(runner_sock, {"verb": "send", "to": "scribe", "text": m, "from_node": "", "from_agent": "x"}))) for m in ("first", "second")]
    [t.start() for t in th]; [t.join() for t in th]
    got = open(log, "rb").read()
    check("two concurrent sends: each pasted then submitted, never merged", all(r["receipt"] == "written" for r in res) and got.count(b"\x1b[201~\r") == 3, got[-120:])
    st = J(runner_sock, {"verb": "status"})
    check("status counts the busy agent", st["busy"] == 1 and st["sessions"] == 2, st)
    # ── a message whose agent leaves must never reach the shell behind it.
    # Each message holds a newline and a command that leaves a file: a shell
    # that read it would run the command.
    ap = J(ctl_sock, {"cmd": "spawn", "name": "leaver"})["pane"]
    def fg(): return [r["foreground"] for r in J(ctl_sock, {"cmd": "list"}) if r["pane"] == ap][0]
    def launch(kind="", n=[0]):
        n[0] += 1; lg = f"{base}/leaver{n[0]}.log"
        if fg() == "claude" and n[0] > 1: J(ctl_sock, {"cmd": "send", "pane": ap, "text": "AGENT-QUIT\r"})
        wait_for(lambda: fg() != "claude", 10)
        J(ctl_sock, {"cmd": "send", "pane": ap, "text": f"clear; claude {lg} {kind}", "enter": True})
        wait_for(lambda: fg() == "claude" and "fake-claude ready" in capture(ap), 10); time.sleep(0.2)
        return lg
    def logged(lg):   # the CR is read a moment after the receipt
        wait_for(lambda: open(lg, "rb").read().endswith(b"\r"), 5)
        return open(lg, "rb").read()
    def message(text): return J(runner_sock, {"verb": "send", "to": "leaver", "text": text, "from_node": "", "from_agent": "x"})
    def left_alone(mark):
        wait_for(lambda: fg() != "claude", 10); time.sleep(0.7)
        return not os.path.exists(mark) and "command not found" not in capture(ap) and "not found" not in capture(ap)
    for i, word in enumerate(("AGENT-QUIT", "AGENT-DEAF", "AGENT-GONE")):
        launch(); mark = f"{base}/ran{i}"; res = {}
        def one(k, text): res[k] = message(text)
        a = threading.Thread(target=one, args=("a", word)); a.start(); time.sleep(0.03)
        b = threading.Thread(target=one, args=("b", f"hello\ntouch {mark}\nbye")); b.start(); a.join(); b.join()
        check(f"{word}: the message queued behind it is reported failed", res["b"]["receipt"] == "failed" and res["b"]["error"], res)
        check(f"{word}: …and never reaches the shell", left_alone(mark), capture(ap)[-400:])
    launch(); before = time.time(); rc = message("AGENT-MUTE")
    check("an agent that leaves between the paste and the submit: failed, not written", rc["receipt"] == "failed" and "NOT submitted" in rc["error"], rc)
    launch("line"); mark = f"{base}/ran-line"; rc = message(f"hello\ntouch {mark}\nbye")
    check("an agent that reads line by line (a print-mode run) is refused", rc["receipt"] == "failed" and "line mode" in rc["error"], rc)
    check("…and nothing reaches the shell after it", left_alone(mark), capture(ap)[-400:])
    lg = launch("plain"); rc = message("one\ntwo"); got = logged(lg)
    check("without bracketed paste the message arrives as one line, submitted once",
          rc["receipt"] == "written" and got.endswith(b"one two\r") and got.count(b"\r") == 1 and b"\n" not in got, got)
    lg = launch("stall"); rc = message("one\ntwo"); wait_for(lambda: False, 4)
    got = open(lg, "rb").read()
    check("text an agent stops reading is taken back: failed, and the agent never finds it later",
          rc["receipt"] == "failed" and "taken back" in rc["error"] and b"one" not in got and b"two" not in got, (rc, got))
    for kind in ("", "nofocus"):
        lg = launch(kind); rc = message("still\nhere"); got = logged(lg)
        check(f"an agent that stays gets a multi-line message whole, in one paste {kind}".strip(), rc["receipt"] == "written"
              and got.startswith(b"\x1b[200~") and got.endswith(b"still\nhere\x1b[201~\r") and got.count(b"\x1b") == 2, (rc, got))
    J(ctl_sock, {"cmd": "kill", "pane": ap})

    # ── a pane whose shell EXITS must not spin the server. The pre-fix loop
    # kept polling the dead master, got POLLHUP every time, and burned a full
    # core forever (measured 2.99s CPU per 3s wall). Measured, not assumed:
    # the busy-loop is invisible in every functional check above.
    ex = J(ctl_sock, {"cmd": "spawn"})["pane"]
    J(ctl_sock, {"cmd": "send", "pane": ex, "text": "exit", "enter": True})
    check("an exited pane is reported dead", wait_for(lambda: not [r for r in J(ctl_sock, {"cmd": "list"}) if r["pane"] == ex][0]["alive"], 20))
    c0 = cpu_seconds(srv.pid); time.sleep(3.0); c1 = cpu_seconds(srv.pid)
    check("server stays idle after a pane's shell exits (no POLLHUP spin)", c1 - c0 < 0.5, f"{c1 - c0:.2f}s CPU in 3.0s")
    inherited = [r for r in J(ctl_sock, {"cmd": "list"}) if r["pane"] == 1][0]
    check("a pane spawned without cwd still reports one", inherited["cwd"] != "", inherited)
    # ── stop, and a pane that exits
    check("stop ends the session", J(runner_sock, {"verb": "stop", "to": "scribe"})["ok"] and "scribe" not in [s["designation"] for s in J(runner_sock, {"verb": "list"})["sessions"]])
    check("send to a stopped session fails by name", "no session called 'scribe'" in J(runner_sock, {"verb": "send", "to": "scribe", "text": "x"})["error"])
    # ── a client with no $ZTERM_SOCKET finds the service at the runner door
    # ($BATON_HOME/var/zterm.sock) before the /tmp default, and says where it looked
    no_sock = {k: v for k, v in env.items() if k != "ZTERM_SOCKET"}
    r = subprocess.run([Z, "cli", "list"], env=no_sock, capture_output=True, text=True, timeout=10)
    check("`zterm cli` with no $ZTERM_SOCKET reaches the runner door", r.returncode == 0 and r.stdout.lstrip().startswith("["), r.stderr[-200:])
    empty_bh = f"{base}/empty-bh"; os.makedirs(f"{empty_bh}/var", exist_ok=True)
    r = subprocess.run([Z, "cli", "list"], env=dict(no_sock, BATON_HOME=empty_bh), capture_output=True, text=True, timeout=10)
    check("with nothing listening, the error names every place it looked",
          r.returncode != 0 and f"{empty_bh}/var/zterm.sock" in r.stderr and "/tmp/zterm-" in r.stderr, r.stderr[-300:])
    # ── long socket path is refused loudly
    longp = base + "/" + "x" * 120 + ".sock"
    r = subprocess.run([Z, "cli", "list"], env=dict(env, ZTERM_SOCKET=longp), capture_output=True, text=True)
    check("over-long socket path is refused, not truncated", r.returncode != 0 and "longer than sun_path" in r.stderr, r.stderr[-200:])
    # ── a second server does not steal a LIVE runner door
    srv2 = subprocess.Popen([Z, "server"], env=dict(env, ZTERM_SOCKET=f"{base}/c2.sock"), stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    time.sleep(1.5); srv2.terminate(); err2 = srv2.communicate(timeout=10)[1]
    check("second server leaves the live runner door alone", "not taking the runner door" in err2 and J(runner_sock, {"verb": "hello"})["pid"] == srv.pid, err2)
    # ── a server started WITHOUT $SHELL (a systemd --user service need not
    # have one) gives panes the account's login shell from passwd.
    import pwd
    login_shell = os.path.basename(pwd.getpwuid(os.getuid()).pw_shell)
    ns_sock = f"{base}/ns.sock"
    ns_env = {k: v for k, v in env.items() if k != "SHELL"}
    ns_env["ZTERM_SOCKET"] = ns_sock
    ns = subprocess.Popen([Z, "server", "--no-runner"], env=ns_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        wait_for(lambda: os.path.exists(ns_sock), 10)
        got_fg = lambda: [r["foreground"] for r in J(ns_sock, {"cmd": "list"})][0]
        check("no $SHELL → the passwd login shell", wait_for(lambda: got_fg() == login_shell, 10), f"{got_fg()} vs {login_shell}")
    finally:
        ns.terminate(); ns.wait(timeout=10)
    # ── one control socket, one zterm. A path that still answers is never
    # taken, a stale one is, and only the zterm that bound a path removes it.
    alt = f"{base}/c3.sock"; alt_env = dict(env, ZTERM_SOCKET=alt)
    old = subprocess.Popen([Z, "server", "--no-runner"], env=alt_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    wait_for(lambda: os.path.exists(alt), 10)
    def pid_at(p): return [r["pid"] for r in json.loads(req(p, {"cmd": "list"}))]
    before = pid_at(alt)
    second = subprocess.Popen([Z, "server", "--no-runner"], env=alt_env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    try: said = second.communicate(timeout=10)[1]
    except subprocess.TimeoutExpired: second.kill(); said = "it kept running: " + second.communicate()[1]
    check("a second server refuses a control socket that still answers", second.returncode != 0 and alt in said and "already answers" in said, said[-300:])
    check("…and the first one keeps it", pid_at(alt) == before)
    # The visible multiplexer, run in a pane, inherits the server's path.
    J(alt, {"cmd": "send", "pane": 1, "text": f"{Z}; echo mux-ended", "enter": True})
    inner = lambda: "0:" in req(alt, {"cmd": "capture", "pane": 1}).strip().splitlines()[-1]
    check("`zterm` in a pane runs, and the server still answers on its own path", wait_for(inner, 10) and pid_at(alt) == before, req(alt, {"cmd": "capture", "pane": 1}))
    J(alt, {"cmd": "send", "pane": 1, "text": "\x02d"})
    wait_for(lambda: "mux-ended" in req(alt, {"cmd": "capture", "pane": 1}), 10)
    check("…also after that `zterm` quits", os.path.exists(alt) and pid_at(alt) == before)
    os.unlink(alt)   # somebody removes the path; a newer server binds it
    new = subprocess.Popen([Z, "server", "--no-runner"], env=alt_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    time.sleep(1.0)
    old.terminate(); old.wait(timeout=10); time.sleep(0.2)
    try:
        reachable = isinstance(json.loads(req(alt, {"cmd": "list"})), list)
    except OSError:
        reachable = False
    new.terminate(); new.wait(timeout=10)
    check("an older server's exit leaves a newer server's socket alone", reachable)
    dead = subprocess.Popen([Z, "server", "--no-runner"], env=alt_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    wait_for(lambda: os.path.exists(alt), 10); time.sleep(0.3); dead.kill(); dead.wait()
    check("a killed server leaves its socket file", os.path.exists(alt))
    after = subprocess.Popen([Z, "server", "--no-runner"], env=alt_env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    def answers():
        try: return bool(pid_at(alt))
        except OSError: return False
    check("…and the next server takes the stale path over", wait_for(answers, 10))
    after.terminate(); after.wait(timeout=10)
finally:
    srv.terminate()
    try: srv.wait(timeout=10)
    except Exception: srv.kill()
check("SIGTERM exits cleanly and unlinks both sockets", srv.returncode == 0 and not os.path.exists(runner_sock) and not os.path.exists(ctl_sock), f"rc={srv.returncode}")
shutil.rmtree(base, ignore_errors=True)
print("ALL ZTERM RUNNER QA PASS" if not fails else f"{len(fails)} FAILED: {fails}")
sys.exit(1 if fails else 0)
