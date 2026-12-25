#!/usr/bin/env python3
"""zlogd and zlog as programs, with senders zlogd's author did not write. Linux, no root needed.

    zig build -Doptimize=safe && python3 -I tools/live_test.py zig-out/bin

logger(1) and glibc's syslog(3) send; the kernel supplies credentials; CPython's json reads what
`zlog -o json` prints and tools/check_log.py reads the files without zlogd's code. Everything
lives in a temporary directory; the system's own log is not touched.
"""
import array
import json
import os
import re
import select
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time

BIN = os.path.abspath(sys.argv[1])
TOOLS = os.path.dirname(os.path.abspath(__file__))
passed = 0


def check(ok, what, detail=""):
    global passed
    if not ok:
        sys.exit(f"FAIL {what}\n{detail}")
    passed += 1
    print(f"ok   {what}", flush=True)


class Daemon:
    def __init__(self, d, *extra, fds=()):
        self.d = d
        r, w = os.pipe()
        self.p = subprocess.Popen([f"{BIN}/zlogd", "--dir", f"{d}/log", "--socket", f"{d}/dev-log",
                                   "--output-socket", f"{d}/output", "--kmsg", "none", "--ready-fd", str(w), *extra],
                                  pass_fds=(w, *fds), stderr=subprocess.PIPE, text=True)
        os.close(w)
        ready = os.read(r, 1)
        os.close(r)
        self.ok = ready == b"\n"

    def stop(self, sig=signal.SIGTERM):
        self.p.send_signal(sig)
        return self.p.wait(30)


def zlog(d, *args, rc=0):
    p = subprocess.run([f"{BIN}/zlog", *args, "--dir", f"{d}/log"], capture_output=True, text=True, timeout=30)
    if p.returncode != rc:
        sys.exit(f"zlog {args}: exit {p.returncode}\n{p.stdout[-2000:]}{p.stderr}")
    return p.stdout


def entries(d, *args):
    return [json.loads(line) for line in zlog(d, "-o", "json", *args).splitlines()]


def wait_for(d, n, *args, only=lambda e: True):
    end = time.time() + 30
    while time.time() < end:
        got = [e for e in entries(d, *args) if only(e)]
        if len(got) >= n:
            return got
        time.sleep(0.02)
    sys.exit(f"FAIL waited for {n} entries {args}, have {len(got)}")


def logger(d, *args):
    subprocess.run(["logger", "-u", f"{d}/dev-log", *args], check=True)


def main(d):
    path = f"{d}/dev-log"
    z = Daemon(d)
    check(z.ok, "starts and reports ready")

    modes = {n: oct(os.stat(f"{d}/{n}").st_mode & 0o777) for n in ("log", "log/user", "log/0000000000000001.zlog", "log/user/0000000000000001.zlog", "log/lock", "dev-log", "output")}
    check(list(modes.values()) == ["0o750", "0o750", "0o640", "0o640", "0o600", "0o666", "0o600"], "file modes: the group reads, nobody else", modes)

    # -- identity --
    p = subprocess.Popen(["logger", "-u", path, "-t", "sshd", "--id=1", "-p", "auth.err", "failed login"])
    p.wait()
    e = wait_for(d, 1, "-t", "sshd")[0]
    check((e["pid"], e["uid"], e["gid"]) == (p.pid, os.getuid(), os.getgid()), "the kernel's pid, uid and gid", e)
    check(e["claimed"]["pid"] == "1" and "unit" not in e, "the sender's own claims are kept apart", e)
    check((e["facility"], e["severity"], e["message"]) == ("auth", "err", "failed login"), "priority and text")
    check(entries(d, "-u", "sshd") == [], "a claimed name does not match --unit")

    logger(d, "--rfc5424", "-t", "app", "--msgid", "ID47", "--sd-id", "zoo@32473", "--sd-param", 'say="a \\"b\\""', "structured")
    e = wait_for(d, 1, "-t", "app")[0]
    check(["zoo@32473 say", 'a "b"'] in e["structured"] and e["claimed"]["msgid"] == "ID47", "RFC 5424 from logger", e)

    glibc = ("import syslog; syslog.openlog('glibc', syslog.LOG_PID, syslog.LOG_DAEMON);"
             "syslog.syslog(syslog.LOG_CRIT, 'first\\n<0>Jan  1 00:00:00 kernel: forged second line');"
             "syslog.syslog(syslog.LOG_ERR, 'uml \\u00e4\\u202e\\x1b[2J')")
    subprocess.run(["bwrap", "--ro-bind", "/", "/", "--dev", "/dev", "--bind", d, "/tmp", "--symlink", "/tmp/dev-log",
                    "/dev/log", sys.executable, "-I", "-c", glibc], check=True)
    got = wait_for(d, 2, "-t", "glibc")
    check(got[0]["message"] == "first\n<0>Jan  1 00:00:00 kernel: forged second line", "glibc syslog(3): a newline is data", got)
    text = zlog(d, "-t", "glibc").splitlines()
    check(len(text) == 2 and "first\\n<0>Jan" in text[0], "and one line of text output", text)
    check("ä" in text[1] and "\\u{202e}\\x1b[2J" in text[1], "terminal control and text reordering are escaped", text)

    # -- hostile datagrams --
    s = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
    s.connect(path)
    before = len(os.listdir(f"/proc/{z.p.pid}/fd")) if os.access(f"/proc/{z.p.pid}/fd", os.R_OK) else None
    with open("/dev/null") as f:
        for _ in range(50):
            s.sendmsg([b"<14>fds: here are some descriptors"], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", [f.fileno()] * 20))])
    got = wait_for(d, 50, "-t", "fds")
    check(all(e["pid"] == os.getpid() for e in got), "datagrams carrying descriptors are stored with the right sender")
    s.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 1 << 20)
    s.send(b"<14>big: " + b"x" * 100_000)
    e = wait_for(d, 1, "-t", "big")[0]
    check(e["truncated"] and len(e["message"]) == 32768, "an oversized datagram is cut and flagged")
    s.send(b"\xff\x00\xfe not a syslog message")
    s.send(b"")
    e = wait_for(d, 1, only=lambda e: e.get("unparsed") and "tag" not in e.get("claimed", {}) and isinstance(e["message"], list))[0]
    check(bytes(e["message"]) == b"\xff\x00\xfe not a syslog message", "bytes that are not text survive", e)
    # Non-root processes that are not dumpable hide /proc/PID/fd, which is itself the point.
    check(before is None, "zlogd cannot be inspected or attached to by its own user")

    # -- service output --
    c = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    c.connect(f"{d}/output")
    script = ("import os, sys; sys.stdin.readline(); os.write(1, b'out\\n'); os.write(2, b'<3>bad\\n'); os.write(1, b'unfinished')")
    child = subprocess.Popen([sys.executable, "-I", "-c", script], stdin=subprocess.PIPE, stdout=c, stderr=c)
    c.sendall(f"ZLOGD1 unit=web pid={child.pid}\n".encode())
    s.send(b"<14>sync: x")
    wait_for(d, 1, "-t", "sync")
    child.communicate(b"\n")
    c.close()
    got = wait_for(d, 3, "-u", "web")
    check([(e["message"], e["severity"]) for e in got] == [("out", "info"), ("bad", "err"), ("unfinished", "info")], "service output by unit", got)
    check(all(e["source"] == "output" and e["pid"] == child.pid for e in got), "with the pid init registered")
    c = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    c.connect(f"{d}/output")
    c.sendall(b"GET / HTTP/1.0\n")
    check(c.recv(1) == b"", "a connection without a registration is closed")
    c.close()

    # -- one writer, one socket --
    other = Daemon(d)
    check(not other.ok and "another daemon" in other.p.communicate()[1], "a second daemon does not take over the socket")

    # -- follow --
    f = subprocess.Popen([f"{BIN}/zlog", "--dir", f"{d}/log", "-f", "-n", "0", "-t", "follow"], stdout=subprocess.PIPE, text=True)
    # Until it has started, entries count as old: keep sending until it prints one.
    sent = 0
    while not select.select([f.stdout], [], [], 0.05)[0] and sent < 600:
        s.send(f"<14>follow: {sent}".encode())
        sent += 1
    for _ in range(3):
        s.send(f"<14>follow: {sent}".encode())
        sent += 1
    got = [int(f.stdout.readline().rsplit(" ", 1)[1])]
    while got[-1] != sent - 1:
        got.append(int(f.stdout.readline().rsplit(" ", 1)[1]))
    f.kill()
    check(got == list(range(got[0], sent)) and len(got) >= 4, "follow prints new entries, each once and in order", got)

    # -- kill -9, restart --
    n = len(entries(d))
    check(z.stop(signal.SIGKILL) == -9, "killed")
    check(len(entries(d)) == n, "a kill loses nothing already received")
    newest = sorted(x for x in os.listdir(f"{d}/log") if x.endswith(".zlog"))[-1]
    with open(f"{d}/log/{newest}", "ab") as fh:
        fh.write(b"zRec" + b"\x40" * 100)
    z = Daemon(d)
    check(z.ok, "starts again over the dead socket and a torn write")
    got = entries(d)
    check(len(got) == n + 2 and "104 bytes of an unfinished write" in got[-1]["message"], "and says what it removed", got[-2:])

    # -- rate limit --
    z.stop()
    z = Daemon(d, "--rate", "10", "--burst", "50")
    t0 = time.time()
    for i in range(500):
        s = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
        s.connect(path)
        s.send(b"<14>flood: %d" % i)
        s.close()
    check(z.stop() == 0, "stops on SIGTERM")
    kept = len(entries(d, "-t", "flood"))
    check(50 <= kept <= 60 + 10 * (time.time() - t0), f"a flood of 500 is cut to {kept}")
    got = entries(d, "-u", "zlogd")
    check(any(e["message"] == f"{500 - kept} messages from uid {os.getuid()} were dropped by the rate limit" for e in got), "and says how many were dropped", got[-3:])

    # -- inherited pipes, held open by init as well --
    r, w = os.pipe()
    z = Daemon(d, "--service", f"piped={r}", fds=(r,))
    os.write(w, b"one\n<4>two\nno newline yet")
    wait_for(d, 2, "-u", "piped")
    check(z.stop() == 0, "stops although a service's pipe is still open")
    got = [(e["message"], e["severity"]) for e in entries(d, "-u", "piped")]
    check(got == [("one", "info"), ("two", "warning"), ("no newline yet", "info")], "service output over an inherited pipe", got)
    z = Daemon(d, "--service", f"piped={r}", fds=(r,))
    check(z.stop() == 0, "and with nothing in the pipe")
    os.close(r)
    os.close(w)

    # -- follow while files are rotated --
    z = Daemon(d, "--segment-size", "131072", "--user-size", "100000000", "--rate", "1000000", "--burst", "1000000")
    s = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
    s.connect(path)
    s.send(b"<14>rot: start")
    wait_for(d, 1, "-t", "rot")
    f = subprocess.Popen([f"{BIN}/zlog", "--dir", f"{d}/log", "-f", "-t", "rot"], stdout=subprocess.PIPE, text=True)
    f.stdout.readline()
    files = len(os.listdir(f"{d}/log/user"))
    writer = threading.Thread(target=lambda: [s.send(b"<14>rot: %d %s" % (i, b"y" * 700)) for i in range(2000)])
    writer.start()
    got = [int(f.stdout.readline().split(": ")[1].split()[0]) for _ in range(2000)]
    writer.join()
    f.kill()
    made = len(os.listdir(f"{d}/log/user")) - files
    check(got == list(range(2000)) and made > 8, f"follow misses and repeats nothing across {made} new files")
    z.stop()

    # -- filters --
    everything = entries(d)
    check(entries(d, "-p", "err") == [e for e in everything if e["severity"] in ("emerg", "alert", "crit", "err")], "filter by priority")
    mid = everything[len(everything) // 2]["time"]
    # zlog takes microseconds (RFC 5424), so compare at that precision.
    cut = mid[:26] + "Z"
    check(entries(d, "--since", cut) == [e for e in everything if e["time"][:26] >= cut[:26]], "filter by time")
    check(entries(d, "-n", "7") == everything[-7:], "the last N")
    check(entries(d, "-b", "0") == everything and len(zlog(d, "boots").splitlines()) == 1, "filter by boot")
    boot = open("/proc/sys/kernel/random/boot_id").read().strip().replace("-", "")
    check({e["boot"] for e in everything} == {boot}, "the kernel's boot id")

    # -- the files, read without zlogd's code --
    for stream, part in (("system", "log"), ("user", "log/user")):
        p = subprocess.run([sys.executable, "-I", f"{TOOLS}/check_log.py", f"{d}/{part}"], capture_output=True, text=True)
        check(p.returncode == 0, f"check_log.py accepts every byte of {part}", p.stderr)
        raw = [json.loads(x) for x in p.stdout.splitlines()]
        mine = [e for e in everything if e["stream"] == stream]
        check(len(raw) > 5 and [r["seq"] for r in raw] == [int(e["seq"]) for e in mine], "and finds the same entries")
        messages = [dict((f[0], f[2]) for f in r["fields"])["message"] for r in raw]
        check(all(m == e["message"] for m, e in zip(messages, mine) if isinstance(e["message"], str)), "with the same messages")
        ordinary = [e for e in mine if e["source"] == "syslog" and "unit" not in e]
        check(bool(ordinary) == (stream == "user"), "what an ordinary user sends is kept apart")
    check([int(e["monotonic_ns"]) for e in everything] == sorted(int(e["monotonic_ns"]) for e in everything), "both together in order")

    # -- tamper evidence --
    out = zlog(d, "verify")
    check(out.count(" 0 problems") == 2 and out.count("no key") == 2, "verify", out)
    heads = zlog(d, "head").split()
    check(len(heads) == 2 and heads[1].startswith("user/"), "a head for each", heads)
    for i, head in enumerate(heads):
        check("has the expected chain value" in zlog(d, "verify", "--expect", head), "verify against a recorded head")
        wrong = re.sub(r":(.)", lambda m: ":" + ("1" if m[1] == "0" else "0"), head)
        check("not the one whose chain value" in zlog(d, "verify", "--expect", heads[1 - i], "--expect", wrong, rc=1), "a different head is refused")

    # -- limits by the day --
    z = Daemon(d, "--user-size", "1048576", "--user-daily", "131072", "--rate", "1000000", "--burst", "1000000")
    s = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
    s.connect(path)
    for i in range(3000):
        s.send(b"<14>much: %d %s" % (i, b"z" * 1000))
    c = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    c.connect(f"{d}/output")
    c.sendall(b"ZLOGD1 unit=other pid=0\nstill heard\n")
    c.close()
    wait_for(d, 1, "-u", "other")
    z.stop()
    kept = len(entries(d, "-t", "much"))
    check(100 < kept < 128, f"of 3 MB from one user {kept} KB are kept")
    check(any(e["message"] == f"{3000 - kept} messages from uid {os.getuid()} were dropped by the daily limit" for e in entries(d, "-u", "zlogd")), "and it says so")
    print(f"{passed} checks passed")


with tempfile.TemporaryDirectory(prefix="zlogd-live-") as tmp:
    main(tmp)
