#!/usr/bin/env python3
"""What zless does with its terminal, with time and with size: behaviour.py ZLESS

Where less is there, the screens of the first group are compared with it.
"""
import os, resource, shutil, signal, struct, subprocess, sys, tempfile, termios, threading, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from screen import Pager

Z = os.path.abspath(sys.argv[1])
LESS = shutil.which("less")
D = tempfile.mkdtemp(prefix="zless-b-")
os.chdir(D)
count = bad = 0


def is_(name, want, got):
    global count, bad
    count += 1
    if want != got:
        bad += 1
        print("FAIL: %s\n  expected %r\n  got      %r" % (name, want, got))


def write(name, data):
    with open(name, "wb" if isinstance(data, bytes) else "w") as f:
        f.write(data)


def lines(a, b):
    return ["line %d" % i for i in range(a, b)]


write("f", "\n".join(lines(1, 101)) + "\n")
write("wide", "\n".join("%d " % i + "abcdefghi " * 9 for i in range(1, 31)) + "\n")


def play(exe, args, keys, rows=8, cols=80, **k):
    p = Pager(["less"] + args, rows, cols, exe=exe, cwd=D, **k)
    out = [p.screen.marked()]
    for x in keys:
        p.resize(*x) if isinstance(x, tuple) else p.key(x)
        out.append(p.screen.marked() if p.status is None else p.status)
    p.close()
    return out


def both(name, args, keys, **k):
    if LESS:
        want = play(LESS, args, keys, **k)
        got = play(Z, args, keys, **k)
        for i, (a, b) in enumerate(zip(want, got)):
            is_("%s, step %d" % (name, i), a, b)


both("a smaller screen", ["f"], ["20g", (5, 80), "j", (12, 80), "k"])
both("a narrower screen", ["wide"], ["5g", (8, 40), "j"])
both("a wider screen", ["wide"], ["5g", (10, 200), "j"])

# ── Pipes ──
r, w = os.pipe()
os.write(w, ("\n".join(lines(1, 9)) + "\n").encode())
p = Pager(["less"], 5, 80, exe=Z, stdin=r)
os.close(r)
is_("a screen is shown before the pipe ends", lines(1, 5), p.screen.text()[:4])
p.key("j")
is_("and one can move in it", lines(2, 6), p.screen.text()[:4])
os.write(w, ("\n".join(lines(9, 40)) + "\n").encode())
p.key("20g")
is_("what comes later is read when it is wanted", lines(20, 24), p.screen.text()[:4])
os.write(p.fd, b"G")
time.sleep(.3)
os.write(p.fd, b"\x03")
p.settle()
is_("waiting for the end can be interrupted", "Interrupted  (press RETURN)", p.screen.text()[4])
p.key("\r")
os.close(w)
p.key("G")
is_("the end of a pipe", lines(36, 40) + ["(END)"], p.screen.text())
p.key("g")
is_("and back to its beginning", lines(1, 5), p.screen.text()[:4])
p.key("q")
is_("it ends with 0", 0, p.status)
p.close()

# ── Following ──
write("log", "\n".join(lines(1, 11)) + "\n")
p = Pager(["less", "log"], 5, 80, exe=Z)
p.key("F")
is_("following shows the end and says so", lines(7, 11) + ["Waiting for data... (interrupt to abort)"], p.screen.text())
with open("log", "a") as f:
    f.write("line 11\nline 12\n")
time.sleep(.5)
p.settle()
is_("new lines come by themselves", lines(9, 13), p.screen.text()[:4])
p.key("\x03")
p.key("k")
is_("an interrupt ends it", lines(8, 12) + [":"], p.screen.text())
p.key("F")
write("log", "new 1\nnew 2\n")
time.sleep(.5)
p.settle()
is_("a file written anew is shown anew", ["new 1", "new 2"], [x for x in p.screen.text()[:4] if x not in ("", "~")])
p.close()

write("log", "old\n" * 20000)
p = Pager(["less", "log"], 5, 80, exe=Z)
p.key("F")
write("log", "new\n" * 10000)
time.sleep(.5)
p.settle()
p.key("\x03")
p.key("g")
is_("nothing is left of what it was", ["new"] * 4, p.screen.text()[:4])
p.close()

# ── The terminal ──
for how, end in (("q", 0), (signal.SIGTERM, -signal.SIGTERM), (signal.SIGHUP, -signal.SIGHUP)):
    p = Pager(["less", "f"], 8, 80, exe=Z)
    during = termios.tcgetattr(p.fd)[3]
    os.kill(p.pid, how) if how != "q" else os.write(p.fd, b"q")
    after = None
    for _ in range(200):
        try:
            p.raw += os.read(p.fd, 65536)
            after = termios.tcgetattr(p.fd)[3]
        except OSError:
            break
    p.status = os.waitstatus_to_exitcode(os.waitpid(p.pid, 0)[1])
    is_("no echo while it runs", 0, during & (termios.ECHO | termios.ICANON))
    is_("the other screen is left after %s" % how, True, p.raw.rstrip().endswith(b"\x1b[?1049l"))
    is_("the status after %s" % how, end, p.status)
    os.close(p.fd)
p = Pager(["less", "f"], 8, 80, exe=Z)
p.key("5g")
before = p.screen.text()
os.kill(p.pid, signal.SIGTSTP)
time.sleep(.2)
p.settle()
is_("stopped, it gives the terminal back", (True, True), (termios.tcgetattr(p.fd)[3] & termios.ECHO != 0, p.raw.endswith(b"\x1b[?1049l")))
os.kill(p.pid, signal.SIGCONT)
time.sleep(.8)
p.settle()
is_("and takes it again", (True, before), (termios.tcgetattr(p.fd)[3] & termios.ECHO == 0, p.screen.text()))
p.close()
p = Pager([sys.executable, "-c", """import subprocess, sys, termios
subprocess.run([sys.argv[1], "f"])
f = termios.tcgetattr(0)[3]
print("echo", f & termios.ECHO != 0, "lines", f & termios.ICANON != 0)""", Z], 8, 80)
p.key("q")
is_("the settings are as before", True, "echo True lines True" in p.screen.text())
p.close()

# ── Nothing steers the terminal ──
evil = b"".join([b"\x1b]0;title\x07", b"\x1b[2J\x1b[1;1Hfake", b"\x1bP1$r\x1b\\", b"\x9b31m", b"\xc2\x9b31m", b"\x1b]52;c;QUJD\x07", b"\x1b[6n", b"\x1bc", b"\x0e\x0f\x05", b"\xe2\x80\xae(evil)"])
write("evil", evil + b"\n" + b"\x1b[31mred\x1b[0m \x1b[5n\x1b]8;;http://x\x07link\x1b]8;;\x07\n")
for args in ([], ["-R"], ["-r"], ["-S"], ["-N"]):
    p = Pager(["less", "-f", *args, "evil"], 8, 80, exe=Z)
    for k in ("j", "/evil\r", "=", "\r", "g"):
        p.key(k)
    is_("no strange sequence with %s" % args, [], p.screen.odd)
    for s in (b"title", b"52;c", b"\x1b[6n", b"\x1b[5n", b"\x1bc", b"\x9b3", b"\x1bP", b"\xe2\x80\xae", b"http://x\x07", b"\x0e", b"\x05"):
        raw = p.raw.replace(b"\x1b[?1049h", b"")
        if s in (b"title", b"52;c"):
            is_("%r is not sent as a command with %s" % (s, args), False, b"\x1b]" in raw)
        elif s != b"\x9b3" or b"\xc2\x9b" in raw:
            is_("%r is not sent with %s" % (s, args), False, s in raw)
    p.close()
name = "a\x1b[2J\x07b"
write(name, "\n".join(lines(1, 20)) + "\n")
p = Pager(["less", name], 5, 80, exe=Z)
p.key("=")
is_("nor by a file's name", ("aESC[2J^Gb", []), (p.screen.text()[4].split(" ")[0], p.screen.odd))
p.close()

# ── Size ──
with open("big", "wb") as f:
    f.truncate(3 << 40)
    f.write(b"first line\nsecond\n")
    f.seek((3 << 40) - 12)
    f.write(b"\nlast\nlines\n")
t = time.time()
p = Pager(["less", "-f", "big"], 5, 80, exe=Z)
is_("the beginning of 3 TiB", ["first line", "second"], p.screen.text()[:2])
p.key("G")
is_("and its end", ["last", "lines", "(END)"], p.screen.text()[2:])
p.key("50p")
p.key("j")
p.key("b")
with open("/proc/%d/status" % p.pid) as f:
    peak = int(next(x for x in f if x.startswith("VmHWM")).split()[1])
is_("in little memory", True, peak < 64 << 10)
is_("and time", True, time.time() - t < 20)
p.close()

lines_big = b"x" * 99 + b"\n"
src = subprocess.Popen([sys.executable, "-c", "import sys\nfor _ in range(3000): sys.stdout.buffer.write((b'x'*99+b'\\n')*1000)"], stdout=subprocess.PIPE)
p = Pager(["less"], 5, 80, exe=Z, stdin=src.stdout.fileno())
src.stdout.close()
p.key("G")
p.settle(30)
is_("300 MB through a pipe", "(END)", p.screen.text()[4])
with open("/proc/%d/status" % p.pid) as f:
    peak = int(next(x for x in f if x.startswith("VmHWM")).split()[1])
is_("are not kept in memory (%d kB)" % peak, True, peak < 64 << 10)
p.key("=")
is_("and counted", True, p.screen.text()[4].startswith("lines 2999999-3000000/3000000 byte 300000000/300000000"))
p.close()
src.wait()

# ── Without a terminal, and options ──
run = lambda *a, **k: subprocess.run([Z, *a], stdout=subprocess.PIPE, stderr=subprocess.PIPE, stdin=subprocess.DEVNULL, **k)
is_("a plain copy", (0, evil + b"\n"), (run("evil").returncode, run("evil").stdout[: len(evil) + 1]))
is_("several files", open("f", "rb").read() * 2, run("f", "f").stdout)
x = run("nofile", "f")
is_("a missing file", (1, b"zless: nofile: No such file or directory\n", open("f", "rb").read()), (x.returncode, x.stderr, x.stdout))
p = Pager(["less", "/proc/self/status"], 8, 80, exe=Z)
is_("a file that says it is empty", True, p.screen.text()[0].startswith("Name:"))
p.close()
p = Pager(["less", "/proc/self/status"], 8, 80, exe=Z)
p.key("G")
is_("and its end", True, any(x.startswith("nonvoluntary") for x in p.screen.text()))
p.close()
write("short", "a\nb\n")
p = Pager(["less", "-F", "short"], 8, 80, exe=Z)
is_("-F ends if all fits", (0, ["a", "b"]), (p.status, [x for x in p.screen.text() if x]))
is_("and stays on the screen", False, b"\x1b[?1049h" in p.raw)
p.close()
p = Pager(["less", "f"], 8, 80, exe=Z, env={"LESS": "-RFiN -j4 --zz=3 +7"})
is_("LESS is read, what is unknown in it passed over", "      7 line 7", p.screen.text()[0])
p.close()
p = Pager(["less", "f"], 8, 80, exe=Z, env={"LESS": "-PNS -kN -R"})
is_("nor the values of options it does not have", "line 1", p.screen.text()[0])
p.close()
p = Pager(["less", "+/line 5", "f"], 8, 80, exe=Z)
is_("+/PATTERN", "line 5", p.screen.text()[0])
p.close()
p = Pager(["less", "f"], 8, 80, exe=Z)
for k in ("!", "touch x\r", "|", "v", "s", "s x\r"):
    p.key(k)
is_("no key runs or writes anything", False, os.path.exists("x"))
p.close()

print("%d checks, %d failed" % (count, bad))
os.chdir("/")
shutil.rmtree(D)
sys.exit(bool(bad))
