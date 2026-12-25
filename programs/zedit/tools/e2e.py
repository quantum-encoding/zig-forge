#!/usr/bin/env python3
"""Drive zedit in a real terminal emulator and check the screen and the files.

    python3 -I tools/e2e.py zig-out/bin/zedit /path/to/tmux

tmux runs zedit on a pseudo-terminal and is the terminal: what is checked is tmux's own screen
(`capture-pane`), its cursor and its clipboard, and the files on disk. Everything happens in a
temporary directory with its own HOME. Exit 1 if any check fails.
"""
import concurrent.futures
import os
import signal
import subprocess
import sys
import tempfile
import threading
import time

ZEDIT, TMUX = (os.path.abspath(p) for p in sys.argv[1:3])
HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CHECKS = []
OPEN = threading.local()


class Session:
    def __init__(self, name, files=None, args=None, size=(80, 24)):
        self.holder = tempfile.TemporaryDirectory(prefix="zedit-e2e-", ignore_cleanup_errors=True)
        self.root = self.holder.name
        OPEN.sessions.append(self)
        self.sock = os.path.join(self.root, "tmux.sock")
        self.size = size
        self.env = {"HOME": self.root, "PATH": "/usr/bin:/bin", "TERM": "xterm-256color", "LC_ALL": "C.UTF-8"}
        for f, data in (files or {}).items():
            with open(self.path(f), "wb") as h:
                h.write(data)
        self.start(args if args is not None else list(files or {}))

    def path(self, f):
        return os.path.join(self.root, f)

    def tmux(self, *a, check=True):
        p = subprocess.run([TMUX, "-S", self.sock, "-f", "/dev/null", "-u", *a], capture_output=True, env=self.env, cwd=self.root)
        if check and p.returncode:
            raise RuntimeError(f"tmux {a}: {p.stderr.decode()}")
        return p.stdout

    def start(self, args):
        self.tmux("new-session", "-d", "-x", str(self.size[0]), "-y", str(self.size[1]), "cat")
        self.tmux("set", "-g", "status", "off")
        self.tmux("set", "-g", "set-clipboard", "on")
        self.tmux("set", "-g", "remain-on-exit", "on")
        self.tmux("respawn-pane", "-k", ZEDIT, *args)
        self.until(lambda: any(self.rows()), "something on the screen")

    def rows(self):
        return self.tmux("capture-pane", "-p").decode().split("\n")[: self.size[1]]

    def screen(self):
        return "\n".join(self.rows())

    def fmt(self, f):
        return self.tmux("display-message", "-p", f).decode().strip()

    def cursor(self):
        x, y = self.fmt("#{cursor_x} #{cursor_y}").split()
        return int(x), int(y)

    def raw(self, data):
        self.tmux("send-keys", "-H", *[f"{b:02x}" for b in data])

    def keys(self, *k):
        self.tmux("send-keys", *k)

    def text(self, s):
        # A final `;` would end tmux's command.
        self.tmux("send-keys", "-l", s[:-1] + "\\;" if s.endswith(";") else s)

    def until(self, f, what, seconds=8):
        end = time.time() + seconds
        while time.time() < end:
            if f():
                return
            time.sleep(0.03)
        raise AssertionError(f"never happened: {what}\n{self.screen()}")

    def sees(self, s):
        self.until(lambda: s in self.screen(), f"{s!r} on the screen")

    def file(self, f):
        with open(self.path(f), "rb") as h:
            return h.read()

    def dead(self):
        return self.fmt("#{pane_dead}") == "1"

    def pid(self):
        return int(self.fmt("#{pane_pid}"))

    def quit(self):
        self.keys("C-q")
        self.until(self.dead, "zedit ending")
        assert self.fmt("#{pane_dead_status}") == "0"

    def close(self):
        self.tmux("kill-server", check=False)
        self.holder.cleanup()


def check(f):
    CHECKS.append(f)
    return f


def same(got, want):
    assert got == want, f"got {got!r}\nwant {want!r}"


@check
def edit_and_save():
    s = Session("edit", {"a.txt": b"one\ntwo\n"})
    s.sees("two")
    s.keys("End")
    s.text(" more")
    s.keys("Enter")
    s.text("new \u65e5\u672c \U0001f469\u200d\U0001f680")
    s.sees("  2 new \u65e5\u672c")
    s.sees("[changed]")
    s.keys("C-s")
    s.sees("Saved 3 lines")
    same(s.file("a.txt"), "one more\nnew \u65e5\u672c \U0001f469\u200d\U0001f680\ntwo\n".encode())
    s.quit()
    same(sorted(os.listdir(s.root)), [".local", "a.txt", "tmux.sock"])
    return s


@check
def terminal_is_restored():
    s = Session("restore", {"a": b"x"})
    # A shell stays after zedit: tmux hides the cursor of a dead pane.
    s.tmux("respawn-pane", "-k", "sh")
    s.text(f"stty -a >before; {ZEDIT} a; stty -a >after")
    s.keys("Enter")
    s.sees(" a ")
    same(s.fmt("#{alternate_on} #{mouse_any_flag} #{bracket_paste_flag}"), "1 1 1")
    s.keys("C-q")
    s.until(lambda: s.fmt("#{alternate_on} #{mouse_any_flag} #{cursor_flag} #{bracket_paste_flag}") == "0 0 1 0", "the modes restored")
    s.until(lambda: os.path.exists(s.path("after")) and s.file("after"), "stty run")
    same(s.file("after"), s.file("before"))
    return s


@check
def hostile_file():
    evil = b"\x1b]0;owned\x07\x1b[2J\x1b[31mred\x9b5n\n\xc2\x9b31m\n\xe2\x80\xaeabc\n\x0e\x1b(0lqk\n\x1bc\x05\n" + bytes(range(256)) + b"\nlast\n"
    s = Session("evil", {"e": evil}, args=["--no-numbers", "e"])
    s.sees("last")
    r = s.rows()
    same(r[0], "^[]0;owned^G^[[2J^[[31mred\ufffd5n")
    same(r[1], "<9B>31m")
    same(r[2], "<202E>abc")
    same(r[3], "^N^[(0lqk")
    same(r[4], "^[c^E")
    assert s.fmt("#{pane_title}") != "owned"
    s.keys("x")
    s.keys("BSpace")
    s.keys("C-s")
    s.sees("Saved")
    same(s.file("e"), evil)
    s.quit()
    return s


@check
def kuhn_utf8():
    data = open(os.path.join(HERE, "src/vectors/UTF-8-test.txt"), "rb").read()
    s = Session("kuhn", {"k": data}, args=["--no-numbers", "k"], size=(100, 50))
    s.sees("UTF-8 decoder capability")
    seen = []
    for page in range(8):
        # A page down moves 47 lines, so the screens overlap.
        s.until(lambda: f" {min(301, 1 + page * 47)}:1/301" in s.screen(), "the page")
        seen += [x for x in s.rows()[:48] if x]
        s.keys("NPage")
    # Every byte that is not UTF-8 is one mark: the same count as CPython's decoder refuses.
    text = "\n".join(dict.fromkeys(seen))
    for line in data.split(b"\n"):
        t = line.decode("utf-8", "surrogateescape")
        if "\x00" in t or any(0x80 <= ord(c) < 0xA0 or c == "\x7f" or 0xFDD0 <= ord(c) < 0xFDF0 or ord(c) & 0xFFFE == 0xFFFE for c in t):
            continue
        want = "".join("\ufffd" if 0xDC80 <= ord(c) <= 0xDCFF else c for c in t).rstrip()
        assert want in text, f"missing: {want!r}"
    s.sees("THE END")
    s.quit()
    return s


@check
def columns_agree_with_the_terminal():
    lines = ["plain ascii", "\u65e5\u672c\u8a9e kanji", "e\u0301 a\u0308\u0301 marks", "\U0001f600 \U0001f469\u200d\U0001f680 \U0001f44d\U0001f3fd emoji",
             "\U0001f1ec\U0001f1e7\U0001f1eb\U0001f1f7 flags", "\u0915\u094d\u0937\u093f indic", "\ud55c\uae00 \u1112\u1161\u11ab hangul", "\u26a0\ufe0f sign",
             "\u0e01\u0e33 thai", "\u05e9\u05c1\u05dc\u05d5\u05dd hebrew", "a\u200bb\ufeffc hidden", "tab\tafter"]
    s = Session("cols", {"c": "".join(x + "|\n" for x in lines).encode()}, args=["--no-numbers", "c"])
    s.sees("tab")
    for y, line in enumerate(lines):
        s.keys("End")
        s.until(lambda: s.cursor()[1] == y, f"cursor on row {y}")
        x = s.cursor()[0]
        # zedit put the cursor where it thinks the line ends; tmux put the bar where it did.
        before = subprocess.run([TMUX, "-S", s.sock, "display-message", "-p", "#{cursor_character}"], capture_output=True, env=s.env).stdout.decode().rstrip("\n")
        assert before.strip() == "", f"{line!r}: cursor is on {before!r}"
        s.keys("Left")
        s.until(lambda: s.cursor() == (x - 1, y), "cursor one to the left")
        same((line, s.tmux("display-message", "-p", "#{cursor_character}").decode().rstrip("\n")), (line, "|"))
        s.keys("Down")
    s.quit()
    return s


@check
def bracketed_paste_and_clipboard():
    s = Session("paste", {"p": b"start\n"})
    s.sees("start")
    pasted = "a\n\tb \u00e9\nc: "
    s.tmux("set-buffer", pasted)
    s.tmux("paste-buffer", "-p")
    s.sees("c: start")
    s.keys("C-s")
    s.sees("Saved")
    same(s.file("p"), (pasted + "start\n").encode())
    # One undo takes the whole paste back.
    s.keys("C-z")
    s.until(lambda: "c: " not in s.screen(), "the paste undone")
    # Copy goes to the terminal's clipboard: OSC 52.
    s.keys("C-a", "C-c")
    s.until(lambda: s.tmux("show-buffer", check=False) == b"start\n", "tmux having the copied text")
    s.keys("C-s")
    s.until(lambda: s.file("p") == b"start\n", "saved")
    s.quit()
    return s


@check
def find_replace_regex():
    s = Session("replace", {"r": b"x=1\nyy = 22\nzzz=333\n"})
    s.sees("zzz")
    s.keys("C-r", "M-r")
    s.sees("(regex")
    s.text("([a-z]+) ?= ?([0-9]+)")
    s.keys("Enter")
    s.sees("Replace with")
    s.text("\\2 is \\1")
    s.keys("Enter")
    s.sees("Replace this one?")
    s.keys("a")
    s.sees("3 replaced")
    s.keys("C-s")
    s.sees("Saved")
    want = subprocess.run(["/usr/bin/sed", "-E", r"s/([a-z]+) ?= ?([0-9]+)/\2 is \1/g"], input=b"x=1\nyy = 22\nzzz=333\n", capture_output=True).stdout
    same(s.file("r"), want)
    s.keys("C-f")
    s.sees("Find")
    s.keys("C-u")
    s.text("^22")
    s.keys("Enter")
    s.sees(" 2:3/4")
    s.quit()
    return s


@check
def resize():
    s = Session("resize", {"r": b"".join(b"line %d\n" % i for i in range(1, 200))})
    s.sees("line 22")
    for w, h in ((40, 10), (120, 40), (12, 4), (80, 24)):
        s.size = (w, h)
        s.tmux("resize-window", "-x", str(w), "-y", str(h))
        if h > 5:
            s.until(lambda: f"line {h - 2}" in s.rows()[h - 3] and f"line {h - 1}" not in s.screen(), f"a screen of {h} rows")
        else:
            s.until(lambda: "line 2" in s.screen() and "line 3" not in s.screen(), "a small screen")
    s.quit()
    return s


@check
def mouse():
    s = Session("mouse", {"m": b"first line\nsecond line\n" + b"more\n" * 60}, args=["--no-numbers", "m"])
    s.sees("second")
    s.raw(b"\x1b[<0;8;2M\x1b[<0;8;2m")
    s.until(lambda: s.cursor() == (7, 1), "the cursor where it was clicked")
    s.raw(b"\x1b[<0;1;1M\x1b[<32;6;1M\x1b[<0;6;1m")
    s.keys("C-x")
    s.sees(" line")
    s.until(lambda: s.rows()[0] == " line", "the dragged text cut")
    s.raw(b"\x1b[<65;1;1M")
    s.until(lambda: s.rows()[0] == "more", "the wheel scrolling")
    s.keys("C-q")
    s.sees("Save the changes first?")
    s.keys("n")
    s.until(s.dead, "zedit ending")
    same(s.file("m")[:10], b"first line")
    return s


@check
def several_texts():
    s = Session("tabs", {"one": b"1\n", "two": b"2\n", "three": b"3\n"}, args=["one", "+2", "two", "three"])
    s.until(lambda: s.rows()[0].split() == ["one", "two", "three"], "the row of names")
    s.keys("M-.")
    s.sees(" 2:1/2")
    s.text("x")
    s.until(lambda: "*two" in s.rows()[0], "a star by the changed one")
    s.keys("C-o")
    s.sees("Open:")
    s.text("missing/dir")
    s.keys("Enter")
    s.sees("directory does not exist")
    s.keys("C-n")
    s.sees("untitled")
    s.text("fresh")
    s.keys("C-s")
    s.sees("Save as:")
    s.text("four")
    s.keys("Enter")
    s.sees("Saved 1 lines")
    same(s.file("four"), b"fresh")
    s.keys("C-q")
    s.sees("Save the changes first?")
    s.keys("y")
    s.until(s.dead, "zedit ending")
    same(s.file("two"), b"2\nx")
    return s


@check
def killed_and_recovered():
    s = Session("kill", {"k": b"saved\n"})
    s.sees("saved")
    s.text("unsaved ")
    s.sees("[changed]")
    time.sleep(1.6)
    os.kill(s.pid(), signal.SIGKILL)
    s.until(s.dead, "zedit killed")
    same(s.file("k"), b"saved\n")
    s.tmux("respawn-pane", "-k", ZEDIT, "k")
    s.sees("Unsaved text from a crash")
    s.keys("y")
    s.sees("unsaved saved")
    s.keys("C-s")
    s.sees("Saved")
    same(s.file("k"), b"unsaved saved\n")
    s.quit()
    same(os.listdir(s.path(".local/state/zedit")), [])
    # SIGTERM records at once, without waiting for the timer. A text without a name, too.
    s.tmux("respawn-pane", "-k", ZEDIT)
    s.sees("untitled")
    s.text("no name")
    s.sees("no name")
    os.kill(s.pid(), signal.SIGTERM)
    s.until(s.dead, "zedit ended")
    s.tmux("respawn-pane", "-k", ZEDIT)
    s.sees("Unsaved text from a crash")
    s.keys("y")
    s.sees("no name")
    s.keys("C-q")
    s.sees("Save the changes first?")
    s.keys("n")
    s.until(s.dead, "zedit ending")
    same(os.listdir(s.path(".local/state/zedit")), [])
    return s


@check
def changed_on_disk():
    s = Session("disk", {"d": b"mine\n"})
    s.sees("mine")
    s.text("x")
    with open(s.path("d"), "wb") as h:
        h.write(b"theirs, longer\n")
    s.sees("Changed on disk")
    s.keys("C-s")
    s.sees("Write over it?")
    s.keys("Escape")
    s.sees("Not saved")
    same(s.file("d"), b"theirs, longer\n")
    s.keys("F5")
    s.sees("theirs, longer")
    s.quit()
    return s


@check
def links_modes_and_owners():
    s = Session("links", {"real": b"r\n", "hard": b"h\n", "ro": b"p\n"}, args=[])
    os.symlink("real", s.path("sym"))
    os.link(s.path("hard"), s.path("hard2"))
    os.chmod(s.path("real"), 0o751)
    os.chmod(s.path("ro"), 0o440)
    os.setxattr(s.path("real"), "user.note", b"kept") if xattrs(s) else None
    ino = os.stat(s.path("hard")).st_ino
    for f, msg in (("sym", "Saved 1 lines"), ("hard", "in place"), ("ro", "read-only")):
        s.keys("C-o")
        s.sees("Open:")
        s.text(f)
        s.keys("Enter")
        s.sees(" 1:1/2")
        s.text("+")
        s.keys("C-s")
        s.sees(msg)
    s.keys("y")
    s.sees("Saved")
    assert os.path.islink(s.path("sym"))
    same(s.file("real"), b"+r\n")
    same(os.stat(s.path("real")).st_mode & 0o7777, 0o751)
    if xattrs(s):
        same(os.getxattr(s.path("real"), "user.note"), b"kept")
    same((s.file("hard2"), os.stat(s.path("hard")).st_ino), (b"+h\n", ino))
    same((s.file("ro"), os.stat(s.path("ro")).st_mode & 0o7777), (b"+p\n", 0o440))
    # A directory that cannot be written: in place, too.
    os.mkdir(s.path("d"))
    with open(s.path("d/f"), "wb") as h:
        h.write(b"f\n")
    os.chmod(s.path("d"), 0o555)
    s.keys("C-o")
    s.sees("Open:")
    s.text("d/f")
    s.keys("Enter")
    s.until(lambda: s.rows()[0].endswith("  f"), "the file open")
    s.text("+")
    s.keys("C-s")
    s.sees("in place")
    same(s.file("d/f"), b"+f\n")
    os.chmod(s.path("d"), 0o755)
    s.quit()
    return s


@check
def colours_and_indentation():
    code = b"const a = \"s\"; // c\nfn f() void {\n    x;\n}\n"
    s = Session("colour", {"c.zig": code}, args=["--no-numbers", "c.zig"])
    s.sees(" Zig 1:1/5")
    row = s.tmux("capture-pane", "-p", "-e").decode().split("\n")[0]
    # tmux's own account of the attributes: magenta, green, bright black.
    for want in ("\x1b[35mconst", '\x1b[32m"s"', "\x1b[90m// c"):
        assert want in row, f"{want!r} not in {row!r}"
    s.keys("Down", "End", "Enter")
    s.text("if (y) {")
    s.keys("Enter")
    s.text("z;")
    s.keys("Enter")
    s.text("}")
    s.sees("    }")
    s.keys("C-s")
    s.sees("Saved")
    want = code.replace(b"{\n", b"{\n    if (y) {\n        z;\n    }\n")
    same(s.file("c.zig"), want)
    s.keys("C-a", "Tab")
    s.sees("    const a")
    s.keys("BTab", "BTab")
    s.sees("fn f() void")
    # One undo for each press, however many lines it moved.
    s.keys("C-z", "C-z", "C-z")
    s.until(lambda: "[changed]" not in s.screen(), "the saved text again")
    s.keys("C-q")
    s.until(s.dead, "zedit ending")
    return s


def xattrs(s):
    try:
        os.setxattr(s.path("real"), "user.probe", b"1")
        return True
    except OSError:
        return False


def run(f):
    t = time.time()
    OPEN.sessions = []
    try:
        f()
        return f.__name__, None, time.time() - t
    except Exception as e:  # noqa: BLE001 - reported
        return f.__name__, f"{type(e).__name__}: {e}", time.time() - t
    finally:
        for s in OPEN.sessions:
            s.close()


def main():
    only = sys.argv[3:]
    todo = [c for c in CHECKS if not only or c.__name__ in only]
    version = subprocess.run([TMUX, "-V"], capture_output=True, text=True).stdout.strip()
    bad = 0
    with concurrent.futures.ThreadPoolExecutor(4) as pool:
        for name, err, took in pool.map(run, todo):
            print(f"{'FAIL' if err else 'ok  '} {name} ({took:.1f} s)" + (f"\n{err}" if err else ""))
            bad += err is not None
    print(f"{len(todo) - bad} of {len(todo)} passed in {version}")
    sys.exit(1 if bad else 0)


main()
