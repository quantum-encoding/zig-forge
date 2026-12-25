#!/usr/bin/env python3
"""zlogd started as root, with other users sending and process numbers that come round again.

    zig build -Doptimize=safe
    unshare --map-auto --map-root-user -pf --mount-proc python3 -I tools/root_test.py zig-out/bin

Linux, no real root: in a user namespace with subordinate ids (/etc/subuid) and its own process
numbers, which the test sets through /proc/sys/kernel/ns_last_pid.
"""
import json
import os
import socket
import subprocess
import sys
import tempfile
import time

BIN = os.path.abspath(sys.argv[1])
LOG, USER = 990, 1234
passed = 0


def check(ok, what, detail=""):
    global passed
    if not ok:
        raise SystemExit(f"FAIL {what}\n{detail}")
    passed += 1
    print(f"ok   {what}", flush=True)


def spawn_as(pid, uid, *send):
    """A process with this number and user that sends datagrams, one per line on its stdin."""
    with open("/proc/sys/kernel/ns_last_pid", "w") as f:
        f.write(str(pid - 1))
    code = ("import socket, sys\ns = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM); s.connect(sys.argv[1])\n"
            "for line in sys.stdin: s.send(line.rstrip('\\n').encode()); print(flush=True)")
    p = subprocess.Popen([sys.executable, "-I", "-c", code, f"{D}/dev-log"], user=uid, group=uid, extra_groups=[],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    check(p.pid == pid, f"process {pid} of uid {uid}", p.pid)
    return p


def say(p, line):
    p.stdin.write(line + "\n")
    p.stdin.flush()
    p.stdout.readline()


def register(pid, unit):
    c = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    c.connect(f"{D}/output")
    c.sendall(f"ZLOGD1 unit={unit} pid={pid}\nregistered {pid}\n".encode())
    find(f"registered {pid}", source="output")
    return c


def find(message, prefix=False, **want):
    end = time.time() + 10
    while time.time() < end:
        out = subprocess.run([f"{BIN}/zlog", "-o", "json", "--dir", f"{D}/log"], capture_output=True, text=True).stdout
        for e in map(json.loads, out.splitlines()):
            if (e["message"] == message or prefix and str(e["message"]).startswith(message)) and all(e.get(k) == v for k, v in want.items()):
                return e
        time.sleep(0.02)
    raise SystemExit(f"FAIL {message!r} was not logged")


def refused(what, d):
    before = os.lstat(d), sorted(os.listdir(d))
    p = subprocess.run([f"{BIN}/zlogd", "--dir", d, "--user", f"{LOG}:{LOG}", "--socket", f"{D}/none", "--kmsg", "none"],
                       capture_output=True, text=True, timeout=10)
    after = os.lstat(d), sorted(os.listdir(d))
    check(p.returncode == 1 and [(s.st_uid, s.st_mode, n) for s, n in (before, after)][0] == (after[0].st_uid, after[0].st_mode, after[1]),
          f"refuses {what} and leaves it alone", p)


with tempfile.TemporaryDirectory(prefix="zlogd-root-") as D:
    os.chmod(D, 0o755)
    for name, owner, mode in (("roots", 0, 0o755), ("users", USER, 0o755), ("open", LOG, 0o770), ("sticky", LOG, 0o1757), ("real", LOG, 0o750)):
        os.mkdir(f"{D}/{name}")
        os.chown(f"{D}/{name}", owner, LOG)
        os.chmod(f"{D}/{name}", mode)
    refused("a directory of root's", f"{D}/roots")
    refused("a directory of another user's", f"{D}/users")
    refused("a directory its group can write", f"{D}/open")
    refused("a directory everybody can write", f"{D}/sticky")
    os.symlink("real", f"{D}/link")
    refused("a symbolic link", f"{D}/link")
    r, w = os.pipe()
    z = subprocess.Popen([f"{BIN}/zlogd", "--dir", f"{D}/log", "--user", f"{LOG}:{LOG}", "--socket", f"{D}/dev-log",
                          "--output-socket", f"{D}/output", "--kmsg", "none", "--ready-fd", str(w)], pass_fds=(w,))
    os.close(w)
    check(os.read(r, 1) == b"\n", "starts as root")
    status = dict(x.split(":", 1) for x in open(f"/proc/{z.pid}/status").read().splitlines())
    check(status["Uid"].split() == [str(LOG)] * 4 and status["Gid"].split() == [str(LOG)] * 4 and not status["Groups"].split()
          and int(status["CapPrm"], 16) == 0 and status["NoNewPrivs"].strip() == "1", "and gives it up", status)

    # Loosened by hand, as an administrator might: the kernel's word still decides.
    os.chmod(f"{D}/output", 0o666)
    code = ("import socket, sys\ns = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM); s.connect(sys.argv[1])\n"
            "s.sendall(b'ZLOGD1 unit=fake pid=%d\\nhello\\n'); sys.exit(s.recv(1) != b'')" % z.pid)
    p = subprocess.run([sys.executable, "-I", "-c", code, f"{D}/output"], user=USER, group=USER, extra_groups=[], capture_output=True, text=True, timeout=10)
    find_note = find(f"uid {USER} (pid ", prefix=True)
    check("tried to register a service" in find_note["message"], "only root and who started it may register services", p)

    web = spawn_as(5000, USER)
    held = register(5000, "web")  # stays open, as when a child of the service keeps its output
    say(web, "<14>a: from the service")
    check(find("from the service")["unit"] == "web", "a registered process's datagrams carry its unit")
    second = register(5000, "web")
    second.close()
    time.sleep(0.2)
    say(web, "<14>a: still the service")
    check(find("still the service").get("unit") == "web", "also after one of its two connections has closed")
    for i in range(50):
        web.stdin.write(f"<14>a: last words {i}\n")
    web.stdin.close()
    web.wait()
    other = spawn_as(5000, USER + 1)
    say(other, "<14>a: from someone else")
    e = find("from someone else")
    check(e["pid"] == 5000 and e["uid"] == USER + 1 and "unit" not in e, "a later process with the same number does not", e)
    check(all(find(f"last words {i}").get("unit") == "web" for i in (0, 49)), "what the service sent before it ended does")
    again = register(5000, "next")
    say(other, "<14>a: registered again")
    check(find("registered again").get("unit") == "next", "until that one is registered too")
    again.close()
    time.sleep(0.2)
    say(other, "<14>a: closed again")
    check("unit" not in find("closed again"), "and its name goes with it, while the first connection is still open")
    late = register(4999, "gone")  # no such process
    other.stdin.close()
    other.wait()
    other = spawn_as(4999, USER + 1)
    say(other, "<14>a: not gone")
    check("unit" not in find("not gone"), "nor does one that started after its number was registered")
    other.stdin.close()
    other.wait()
    z.terminate()
    check(z.wait(10) == 0, "stops")
print(f"{passed} checks passed")
