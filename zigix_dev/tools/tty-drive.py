#!/usr/bin/env python3
"""Drive zig-tui on Zigix's serial console and compare its screens with Linux.

The same key script is typed into zig-tui twice: on Linux, in a pseudo-
terminal (the oracle), and on Zigix, through the serial console of a QEMU
guest after logging in. Every byte zig-tui writes goes through one terminal
emulator (below), and the screen after each step of the script is recorded.
The two recordings must show the same screens: text, attributes, cursor.

  tty-drive.py linux <zig-tui> <out.json> [--qemu-user]
      Record on Linux. --qemu-user runs an x86_64 binary on an arm64 host
      through qemu-x86_64 (the system calls still go to Linux).
  tty-drive.py zigix <aarch64|x86_64> <disk.raw> <out.json> [--seconds N]
      Boot the image under QEMU (the cloud VM's device layout, serial on a
      local TCP socket), log in as root, start /bin/zig-tui --demo, type the
      script. The whole serial stream is written next to <out.json>.
  tty-drive.py compare <linux.json> <zigix.json>
      Exit 0 if every screen matches.

Needs Linux (pty, QEMU, UEFI firmware): on a Mac, run it in a Linux VM. Python's
standard library only.
"""

import argparse
import base64
import codecs
import fcntl
import json
import os
import select
import signal
import socket
import struct
import subprocess
import sys
import termios
import time
import unicodedata

ROWS, COLS = 24, 80

# ---------------------------------------------------------------------------
# Key script. Each step: a name, the bytes typed, then the screen is recorded
# once zig-tui has been quiet for QUIET seconds. The demo's scripted agent
# plays one recorded turn per message.

ENTER = b"\r"
ESC = b"\x1b"
RIGHT = b"\x1b[C"
CTRL_D = b"\x04"

STEPS = [
    ("start", b""),
    ("typed a prompt", b"What is 2+2?"),
    ("turn 1: thinking", ENTER),
    ("turn 2: prose and code", b"Show me some code" + ENTER),
    ("turn 3: a tool call", b"Run a tool" + ENTER),
    ("turn 4: an approval card", b"Ask me first" + ENTER),
    ("card: focus moved", RIGHT),
    ("card: answered", ENTER),
    ("turn 5: a tier change", b"Change the tier" + ENTER),
    ("Esc", ESC),
    ("Ctrl+D quits", CTRL_D),
]

QUIET = 3.0  # seconds without output that end a step
SIZE_PROBE = b"\x1b7\x1b[999;999H\x1b[6n\x1b8"  # zig-tui's cursor-report measurement
STEP_LIMIT = 90.0  # longest a step may stream

# ---------------------------------------------------------------------------
# Terminal emulator: VT100/xterm, strict. Anything it does not know is
# recorded, so a byte stream that only "looks" right still fails.


def char_width(ch):
    if unicodedata.combining(ch) or unicodedata.category(ch) in ("Mn", "Me", "Cf"):
        return 0
    return 2 if unicodedata.east_asian_width(ch) in ("W", "F") else 1


DEFAULT_ATTR = ()


class Term:
    def __init__(self, rows=ROWS, cols=COLS):
        self.rows, self.cols = rows, cols
        self.main = self._blank()
        self.alt = self._blank()
        self.grid = self.main
        self.in_alt = False
        self.r = self.c = 0
        self.wrap_pending = False
        self.attr = {}
        self.saved = None
        self.saved_main_cursor = None
        self.top, self.bottom = 0, rows - 1
        self.modes = {"autowrap": True, "cursor": True}
        self.unknown = []
        self.replies = bytearray()
        self.decoder = codecs.getincrementaldecoder("utf-8")(errors="replace")
        self.state = "ground"
        self.seq = ""

    def _blank(self):
        return [[(" ", DEFAULT_ATTR) for _ in range(self.cols)] for _ in range(self.rows)]

    def _attr_key(self):
        return tuple(sorted(self.attr.items()))

    # -- input -------------------------------------------------------------

    def feed(self, data):
        for ch in self.decoder.decode(data):
            self._char(ch)
        out = bytes(self.replies)
        self.replies.clear()
        return out

    def _char(self, ch):
        o = ord(ch)
        st = self.state
        if st == "ground":
            if o == 0x1B:
                self.state, self.seq = "esc", ""
            elif o < 0x20 or o == 0x7F:
                self._control(o)
            elif 0x80 <= o < 0xA0:
                self.unknown.append("C1 %#x" % o)
            else:
                self._print(ch)
        elif st == "esc":
            self._esc(ch)
        elif st == "esc_int":
            self.state = "ground"  # ESC ( B and friends: charset choice, ignored
        elif st == "csi":
            if 0x40 <= o <= 0x7E:
                self.state = "ground"
                self._csi(self.seq, ch)
            elif o == 0x1B:
                self.unknown.append("CSI cut by ESC: %r" % self.seq)
                self.state, self.seq = "esc", ""
            else:
                self.seq += ch
        elif st in ("osc", "dcs", "str"):
            if o == 0x07 and st == "osc":
                self.state = "ground"
            elif o == 0x1B:
                self.state = st + "_esc"
            else:
                self.seq += ch
        elif st in ("osc_esc", "dcs_esc", "str_esc"):
            self.state = "ground"  # ESC \ ends the string
            if ch != "\\":
                self.unknown.append("string not ended by ST")

    def _control(self, o):
        if o == 0x08:
            self.wrap_pending = False
            if self.c > 0:
                self.c -= 1
        elif o == 0x09:
            self.c = min(self.cols - 1, (self.c // 8 + 1) * 8)
        elif o in (0x0A, 0x0B, 0x0C):
            self.wrap_pending = False
            self._index()
        elif o == 0x0D:
            self.wrap_pending = False
            self.c = 0
        elif o in (0x07, 0x0E, 0x0F, 0x00):
            pass
        else:
            self.unknown.append("C0 %#x" % o)

    def _esc(self, ch):
        self.state = "ground"
        if ch == "[":
            self.state, self.seq = "csi", ""
        elif ch == "]":
            self.state, self.seq = "osc", ""
        elif ch == "P":
            self.state, self.seq = "dcs", ""
        elif ch in "X^_":
            self.state, self.seq = "str", ""
        elif ch in "()*+":
            self.state = "esc_int"
        elif ch == "7":
            self.saved = (self.r, self.c, dict(self.attr), self.wrap_pending)
        elif ch == "8":
            if self.saved:
                self.r, self.c, a, self.wrap_pending = self.saved
                self.attr = dict(a)
            else:
                self.r = self.c = 0
        elif ch == "D":
            self._index()
        elif ch == "E":
            self.c = 0
            self._index()
        elif ch == "M":
            self._reverse_index()
        elif ch in "=>":
            pass  # keypad modes
        elif ch == "c":
            self.__init__(self.rows, self.cols)
        else:
            self.unknown.append("ESC %r" % ch)

    def _index(self):
        if self.r == self.bottom:
            self._scroll_up(1)
        elif self.r < self.rows - 1:
            self.r += 1

    def _reverse_index(self):
        if self.r == self.top:
            self._scroll_down(1)
        elif self.r > 0:
            self.r -= 1

    def _scroll_up(self, n):
        for _ in range(n):
            del self.grid[self.top]
            self.grid.insert(self.bottom, [(" ", self._blank_attr()) for _ in range(self.cols)])

    def _scroll_down(self, n):
        for _ in range(n):
            del self.grid[self.bottom]
            self.grid.insert(self.top, [(" ", self._blank_attr()) for _ in range(self.cols)])

    def _blank_attr(self):
        # Erased cells take the background colour only.
        return tuple((k, v) for k, v in self._attr_key() if k == "bg")

    def _print(self, ch):
        w = char_width(ch)
        if w == 0:
            # A combining mark joins the character before the cursor.
            c = self.c - 1 if not self.wrap_pending else self.c
            if 0 <= c < self.cols:
                base, a = self.grid[self.r][c]
                if base == "":
                    c -= 1
                    base, a = self.grid[self.r][c]
                self.grid[self.r][c] = (base + ch, a)
            return
        if self.wrap_pending or self.c + w > self.cols:
            if self.modes["autowrap"]:
                self.c = 0
                self._index()
                self.unknown.append("autowrap at row %d" % self.r)
            else:
                self.c = self.cols - w
            self.wrap_pending = False
        a = self._attr_key()
        self._clear_wide(self.r, self.c)
        self.grid[self.r][self.c] = (ch, a)
        if w == 2:
            self._clear_wide(self.r, self.c + 1)
            self.grid[self.r][self.c + 1] = ("", a)
        if self.c + w >= self.cols:
            self.c = self.cols - 1
            self.wrap_pending = True
        else:
            self.c += w

    def _clear_wide(self, r, c):
        """Writing over half of a wide character blanks the other half."""
        if not 0 <= c < self.cols:
            return
        ch, a = self.grid[r][c]
        if ch == "" and c > 0:
            self.grid[r][c - 1] = (" ", self.grid[r][c - 1][1])
        elif c + 1 < self.cols and self.grid[r][c + 1][0] == "":
            self.grid[r][c + 1] = (" ", self.grid[r][c + 1][1])

    def _erase(self, r, c0, c1):
        a = self._blank_attr()
        for c in range(max(0, c0), min(self.cols, c1)):
            self._clear_wide(r, c)
            self.grid[r][c] = (" ", a)

    # -- CSI ---------------------------------------------------------------

    def _csi(self, body, final):
        priv = ""
        if body and body[0] in "?>=<":
            priv, body = body[0], body[1:]
        inter = ""
        while body and 0x20 <= ord(body[-1]) <= 0x2F:
            inter = body[-1] + inter
            body = body[:-1]
        raw = body.split(";") if body else []
        try:
            p = [int(x.split(":")[0]) if x.split(":")[0] else 0 for x in raw]
        except ValueError:
            self.unknown.append("CSI %r%s" % (priv + body + inter, final))
            return
        def arg(i, d):
            return p[i] if i < len(p) and p[i] else d
        self.wrap_pending = False if final not in "mnpchlqt" else self.wrap_pending
        key = priv + inter + final
        if key == "m":
            self._sgr(raw)
        elif key == "H" or key == "f":
            self.r = min(self.rows - 1, arg(0, 1) - 1)
            self.c = min(self.cols - 1, arg(1, 1) - 1)
        elif key == "A":
            self.r = max(0, self.r - arg(0, 1))
        elif key == "B":
            self.r = min(self.rows - 1, self.r + arg(0, 1))
        elif key == "C":
            self.c = min(self.cols - 1, self.c + arg(0, 1))
        elif key == "D":
            self.c = max(0, self.c - arg(0, 1))
        elif key == "G" or key == "`":
            self.c = min(self.cols - 1, arg(0, 1) - 1)
        elif key == "d":
            self.r = min(self.rows - 1, arg(0, 1) - 1)
        elif key == "J":
            m = arg(0, 0)
            if m == 0:
                self._erase(self.r, self.c, self.cols)
                for r in range(self.r + 1, self.rows):
                    self._erase(r, 0, self.cols)
            elif m == 1:
                for r in range(0, self.r):
                    self._erase(r, 0, self.cols)
                self._erase(self.r, 0, self.c + 1)
            elif m in (2, 3):
                for r in range(self.rows):
                    self._erase(r, 0, self.cols)
        elif key == "K":
            m = arg(0, 0)
            if m == 0:
                self._erase(self.r, self.c, self.cols)
            elif m == 1:
                self._erase(self.r, 0, self.c + 1)
            elif m == 2:
                self._erase(self.r, 0, self.cols)
        elif key == "X":
            self._erase(self.r, self.c, self.c + arg(0, 1))
        elif key == "r":
            top, bottom = arg(0, 1) - 1, arg(1, self.rows) - 1
            if top < bottom < self.rows:
                self.top, self.bottom = top, bottom
                self.r = self.c = 0
        elif key in ("h", "l", "?h", "?l"):
            self._modes(priv, p, final == "h")
        elif key == "n":
            if arg(0, 0) == 6:
                self.replies += b"\x1b[%d;%dR" % (self.r + 1, self.c + 1)
            elif arg(0, 0) == 5:
                self.replies += b"\x1b[0n"
        elif key == "?$p":
            pass  # DECRQM: not answered, as by a terminal without the query
        elif key == " q":
            pass  # cursor shape
        else:
            self.unknown.append("CSI %r" % (priv + body + inter + final))

    def _modes(self, priv, params, on):
        for m in params:
            if priv != "?":
                self.unknown.append("mode %d" % m)
            elif m == 1049:
                if on and not self.in_alt:
                    self.saved_main_cursor = (self.r, self.c, dict(self.attr))
                    self.alt = self._blank()
                    self.grid, self.in_alt = self.alt, True
                elif not on and self.in_alt:
                    self.grid, self.in_alt = self.main, False
                    if self.saved_main_cursor:
                        self.r, self.c, a = self.saved_main_cursor
                        self.attr = dict(a)
            elif m == 25:
                self.modes["cursor"] = on
            elif m == 7:
                self.modes["autowrap"] = on
            elif m in (1, 2004, 2026, 1000, 1002, 1006, 1004, 12):
                self.modes[str(m)] = on
            else:
                self.unknown.append("mode ?%d" % m)

    def _sgr(self, raw):
        if not raw:
            raw = ["0"]
        i = 0
        while i < len(raw):
            parts = raw[i].split(":")
            n = int(parts[0]) if parts[0] else 0
            if n == 0:
                self.attr = {}
            elif n in (1, 2, 3, 4, 5, 7, 8, 9):
                self.attr[{1: "bold", 2: "dim", 3: "italic", 4: "underline", 5: "blink", 7: "reverse", 8: "hidden", 9: "strike"}[n]] = True
            elif n == 22:
                self.attr.pop("bold", None)
                self.attr.pop("dim", None)
            elif n in (23, 24, 25, 27, 28, 29):
                self.attr.pop({23: "italic", 24: "underline", 25: "blink", 27: "reverse", 28: "hidden", 29: "strike"}[n], None)
            elif 30 <= n <= 37 or 90 <= n <= 97:
                self.attr["fg"] = str(n)
            elif 40 <= n <= 47 or 100 <= n <= 107:
                self.attr["bg"] = str(n)
            elif n == 39:
                self.attr.pop("fg", None)
            elif n == 49:
                self.attr.pop("bg", None)
            elif n in (38, 48):
                k = "fg" if n == 38 else "bg"
                if len(parts) > 1:  # colon form
                    self.attr[k] = ":".join(parts[1:])
                elif i + 1 < len(raw) and raw[i + 1] == "5":
                    self.attr[k] = "5:" + raw[i + 2]
                    i += 2
                elif i + 1 < len(raw) and raw[i + 1] == "2":
                    self.attr[k] = "2:" + ":".join(raw[i + 2:i + 5])
                    i += 4
                else:
                    self.unknown.append("SGR %r" % raw)
            else:
                self.unknown.append("SGR %d" % n)
            i += 1

    # -- output ------------------------------------------------------------

    def snapshot(self):
        legend = {}
        text, attrs = [], []
        for row in self.grid:
            t, a = "", ""
            for ch, at in row:
                if ch != "":
                    t += ch
                key = json.dumps(dict(at), sort_keys=True)
                if key not in legend:
                    legend[key] = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"[len(legend) % 52]
                a += legend[key]
            text.append(t)
            attrs.append(a)
        return {
            "text": text,
            "attrs": attrs,
            "legend": {v: k for k, v in legend.items()},
            "cursor": [self.r, self.c],
            "cursor_visible": self.modes["cursor"],
            "alt_screen": self.in_alt,
            "modes": dict(self.modes),
        }


def canonical_attrs(snap):
    """Attribute rows with the letters replaced by what they stand for."""
    out = []
    for row in snap["attrs"]:
        out.append([snap["legend"][ch] for ch in row])
    return out


# ---------------------------------------------------------------------------
# Sessions: a byte channel to the program, every byte through the emulator.


class Session:
    def __init__(self, send, recv, log):
        self._send, self._recv = send, recv
        self.term = Term()
        self.log = log
        self.stream = bytearray()

    def send(self, data):
        self._send(data)

    def pump(self, timeout):
        data = self._recv(timeout)
        if data:
            self.stream += data
            if self.log:
                self.log.write(data)
                self.log.flush()
            reply = self.term.feed(data)
            if reply:
                self._send(reply)
        return data

    def settle(self, quiet=QUIET, limit=STEP_LIMIT):
        start = last = time.monotonic()
        while True:
            now = time.monotonic()
            if now - last >= quiet or now - start >= limit:
                return now - start < limit
            data = self.pump(0.05)
            # A program measuring a terminal with no size asks for the cursor
            # position on a timer; that alone is not drawing.
            if data and data != SIZE_PROBE:
                last = time.monotonic()

    def wait_for(self, pattern, limit):
        """Pump until `pattern` (bytes) shows up after this call started."""
        mark = len(self.stream)
        end = time.monotonic() + limit
        while time.monotonic() < end:
            self.pump(0.1)
            if pattern in self.stream[mark:]:
                return True
        return False

    def run_steps(self):
        self.term.unknown.clear()  # what came before (a boot log) is not zig-tui's
        steps = []
        for name, keys in STEPS:
            mark = len(self.stream)
            if keys:
                self.send(keys)
            settled = self.settle()
            steps.append({
                "name": name,
                "keys": keys.decode("latin-1"),
                "settled": settled,
                "output": base64.b64encode(bytes(self.stream[mark:])).decode(),
                "screen": self.term.snapshot(),
            })
            print("  %-28s %6d bytes%s" % (name, len(self.stream) - mark, "" if settled else "  (still streaming at the limit)"), flush=True)
        return steps


def write_record(path, meta, steps, term):
    with open(path, "w") as f:
        json.dump({"meta": meta, "steps": steps, "unknown_sequences": term.unknown}, f, indent=1)


# ---------------------------------------------------------------------------
# Linux: zig-tui in a pseudo-terminal.


def record_linux(binary, out, qemu_user, no_size=False):
    master, slave = os.openpty()
    # no_size: the pty reports 0 rows, 0 columns, as a serial line does.
    size = (0, 0) if no_size else (ROWS, COLS)
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", size[0], size[1], 0, 0))
    before = termios.tcgetattr(slave)
    argv = ["qemu-x86_64", binary, "zig-tui", "--demo"] if qemu_user else [binary, "--demo"]
    pid = os.fork()
    if pid == 0:
        os.close(master)
        os.setsid()
        fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
        for fd in (0, 1, 2):
            os.dup2(slave, fd)
        os.environ["TERM"] = "xterm-256color"
        os.execvp(argv[0], argv)
    os.close(slave)

    def send(data):
        os.write(master, data)

    def recv(timeout):
        r, _, _ = select.select([master], [], [], timeout)
        if not r:
            return b""
        try:
            return os.read(master, 65536)
        except OSError:
            return b""

    log = open(out + ".stream", "wb")
    s = Session(send, recv, log)
    print("linux: %s" % " ".join(argv), flush=True)
    steps = s.run_steps()
    exited = False
    for _ in range(50):
        if os.waitpid(pid, os.WNOHANG)[0] == pid:
            exited = True
            break
        time.sleep(0.1)
    if not exited:
        os.kill(pid, signal.SIGKILL)
        os.waitpid(pid, 0)
    # The pair's settings, read through the master: as they were before?
    restored = termios.tcgetattr(master) == before
    meta = {"system": "linux", "binary": os.path.basename(binary), "qemu_user": qemu_user,
            "no_size": no_size, "exited": exited, "termios_restored": restored}
    write_record(out, meta, steps, s.term)
    log.close()
    os.close(master)
    return 0


# ---------------------------------------------------------------------------
# Zigix: QEMU, the serial console on a local TCP socket.


def qemu_command(arch, disk, port, cpus):
    serial = "tcp:127.0.0.1:%d,server=on,wait=on" % port
    kvm = os.access("/dev/kvm", os.W_OK)
    if arch == "aarch64":
        code = os.environ.get("AAVMF_CODE", "/usr/share/AAVMF/AAVMF_CODE.fd")
        vars_ = os.environ.get("AAVMF_VARS", "/usr/share/AAVMF/AAVMF_VARS.fd")
        accel = ["-accel", "kvm", "-cpu", "host"] if kvm and os.uname().machine == "aarch64" else ["-cpu", "cortex-a72"]
        return ["qemu-system-aarch64", "-M", "virt,gic-version=3,its=on,highmem-ecam=off"] + accel + [
            "-smp", str(cpus), "-m", "4G",
            "-drive", "if=pflash,format=raw,readonly=on,file=" + code,
            "-drive", "if=pflash,format=raw,file=%s,snapshot=on" % vars_,
            "-drive", "file=%s,format=raw,if=none,id=d0,snapshot=on" % disk,
            "-device", "nvme,drive=d0,serial=zigix",
            "-netdev", "user,id=n0", "-device", "virtio-net-device,netdev=n0",
            "-serial", serial, "-display", "none", "-no-reboot"]
    code = os.environ.get("OVMF_CODE", "/usr/share/OVMF/OVMF_CODE_4M.fd")
    vars_ = os.environ.get("OVMF_VARS", "/usr/share/OVMF/OVMF_VARS_4M.fd")
    accel = ["-accel", "kvm", "-cpu", "host"] if kvm and os.uname().machine == "x86_64" else ["-cpu", "max"]
    return ["qemu-system-x86_64", "-machine", "q35"] + accel + [
        "-smp", str(cpus), "-m", "4G",
        "-drive", "if=pflash,format=raw,readonly=on,file=" + code,
        "-drive", "if=pflash,format=raw,file=%s,snapshot=on" % vars_,
        "-drive", "file=%s,format=raw,if=none,id=d0,snapshot=on" % disk,
        "-device", "nvme,drive=d0,serial=zigix",
        "-netdev", "user,id=n0", "-device", "virtio-net-pci,netdev=n0,disable-modern=on",
        "-serial", serial, "-display", "none", "-no-reboot"]


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def run_zigix(arch, disk, out, seconds, cpus):
    port = free_port()
    cmd = qemu_command(arch, disk, port, cpus)
    print("zigix: %s" % " ".join(cmd), flush=True)
    qemu = subprocess.Popen(cmd, stdin=subprocess.DEVNULL)
    deadline = time.monotonic() + seconds
    sock = None
    try:
        while sock is None and time.monotonic() < deadline:
            try:
                sock = socket.create_connection(("127.0.0.1", port), timeout=1)
            except OSError:
                time.sleep(0.2)
                if qemu.poll() is not None:
                    print("zigix: QEMU exited (%d) before the console was up" % qemu.returncode)
                    return 2
        if sock is None:
            return 2
        sock.setblocking(False)

        def send(data):
            sock.sendall(data)

        def recv(timeout):
            r, _, _ = select.select([sock], [], [], timeout)
            if not r:
                return b""
            try:
                return sock.recv(65536)
            except BlockingIOError:
                return b""

        log = open(out + ".serial.log", "wb")
        s = Session(send, recv, log)
        left = lambda: max(1.0, deadline - time.monotonic())
        if not s.wait_for(b"login: ", left()):
            print("zigix: no login prompt")
            return 2
        s.settle(quiet=2.0, limit=30)
        t0 = time.monotonic()
        s.send(b"root\r")
        if not s.wait_for(b"zigix$ ", min(120, left())):
            print("zigix: no shell prompt after login")
            return 2
        s.settle(quiet=2.0, limit=30)
        size_set = b"\x1b[6n" in s.stream
        s.send(b"/bin/zig-tui --demo\r")
        if not s.wait_for(b"\x1b[?1049h", min(120, left())):
            print("zigix: zig-tui did not start")
            return 2
        print("zigix: logged in and started zig-tui (%.0f s after the login prompt)" % (time.monotonic() - t0), flush=True)
        steps = s.run_steps()
        back = s.wait_for(b"zigix$ ", 30) or b"zigix$ " in bytes(s.stream[-200:])
        meta = {"system": "zigix", "arch": arch, "size_from_login": size_set, "shell_prompt_after_exit": back}
        write_record(out, meta, steps, s.term)
        log.close()
        return 0
    finally:
        if sock:
            sock.close()
        qemu.kill()
        qemu.wait()


# ---------------------------------------------------------------------------
# Comparison.


def compare(linux_path, zigix_path):
    a = json.load(open(linux_path))
    b = json.load(open(zigix_path))
    failures = 0
    print("%-28s %s" % ("step", "screen"))
    for sa, sb in zip(a["steps"], b["steps"]):
        name = sa["name"]
        x, y = sa["screen"], sb["screen"]
        diffs = []
        if name == STEPS[-1][0]:
            # zig-tui has exited: the terminal must be as it was before it
            # started (main screen, cursor shown, its modes off). What the
            # main screen holds differs: a shell transcript on Zigix.
            for k in ("alt_screen", "cursor_visible"):
                if x[k] != y[k]:
                    diffs.append("%s: linux %s, zigix %s" % (k, x[k], y[k]))
            for m in ("2004", "1000", "1002", "1006", "1004", "2026"):
                if x["modes"].get(m, False) != y["modes"].get(m, False):
                    diffs.append("mode %s: linux %s, zigix %s" % (m, x["modes"].get(m), y["modes"].get(m)))
        else:
            for r, (lt, zt) in enumerate(zip(x["text"], y["text"])):
                if lt != zt:
                    diffs.append("row %2d text\n      linux: %r\n      zigix: %r" % (r, lt, zt))
            ca, cb = canonical_attrs(x), canonical_attrs(y)
            for r in range(len(ca)):
                if ca[r] != cb[r]:
                    col = next(i for i in range(len(ca[r])) if ca[r][i] != cb[r][i])
                    diffs.append("row %2d attributes from column %d: linux %s, zigix %s" % (r, col, ca[r][col], cb[r][col]))
            for k in ("cursor", "cursor_visible", "alt_screen"):
                if x[k] != y[k]:
                    diffs.append("%s: linux %s, zigix %s" % (k, x[k], y[k]))
        if not sa["settled"] or not sb["settled"]:
            diffs.append("still streaming when the step ended")
        print("%-28s %s" % (name, "same" if not diffs else "DIFFERENT"))
        for d in diffs[:12]:
            print("    " + d)
        failures += bool(diffs)
    if len(a["steps"]) != len(b["steps"]):
        print("step counts differ: linux %d, zigix %d" % (len(a["steps"]), len(b["steps"])))
        failures += 1
    for rec, label in ((a, "linux"), (b, "zigix")):
        if rec["unknown_sequences"]:
            print("%s: sequences the emulator does not know: %s" % (label, rec["unknown_sequences"][:10]))
    if b["meta"].get("system") == "zigix":
        if not b["meta"].get("shell_prompt_after_exit"):
            print("zigix: the shell prompt did not come back after zig-tui exited")
            failures += 1
    print("RESULT: %s (%d of %d steps differ)" % ("PASS" if failures == 0 else "FAIL", failures, len(a["steps"])))
    return 0 if failures == 0 else 1


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("linux")
    p.add_argument("binary")
    p.add_argument("out")
    p.add_argument("--qemu-user", action="store_true")
    p.add_argument("--no-size", action="store_true", help="the pty reports 0x0, as a serial line")
    p = sub.add_parser("zigix")
    p.add_argument("arch", choices=["aarch64", "x86_64"])
    p.add_argument("disk")
    p.add_argument("out")
    p.add_argument("--seconds", type=int, default=900)
    p.add_argument("--cpus", type=int, default=4)
    p = sub.add_parser("compare")
    p.add_argument("linux")
    p.add_argument("zigix")
    a = ap.parse_args()
    if a.cmd == "linux":
        return record_linux(a.binary, a.out, a.qemu_user, a.no_size)
    if a.cmd == "zigix":
        return run_zigix(a.arch, a.disk, a.out, a.seconds, a.cpus)
    return compare(a.linux, a.zigix)


if __name__ == "__main__":
    sys.exit(main())
