"""A terminal in memory with a program behind it: what the program shows after each key."""
import fcntl, os, pty, re, select, signal, struct, termios, time, unicodedata

SEQUENCE = re.compile(rb"\x1b(?:\[([?>=]?[0-9;:]*)([@-~])|[()].|[=>78M]|\](.*?)(?:\x07|\x1b\\))", re.S)


def width(c):
    if unicodedata.combining(c) or c in "\u200b\u200d":
        return 0
    return 2 if unicodedata.east_asian_width(c) in "WF" else 1


class Screen:
    def __init__(self, rows, cols):
        self.odd = []  # sequences nobody should send
        self.resize(rows, cols)

    def resize(self, rows, cols):
        self.rows, self.cols = rows, cols
        self.cells = [[(" ", "")] * cols for _ in range(rows)]
        self.y = self.x = 0
        self.attr, self.rest = set(), b""

    def scroll(self):
        self.cells.pop(0)
        self.cells.append([(" ", "")] * self.cols)

    def down(self):
        if self.y == self.rows - 1:
            self.scroll()
        else:
            self.y += 1

    def feed(self, data):
        data, i = self.rest + data, 0
        self.rest = b""
        while i < len(data):
            c = data[i]
            if c == 27:
                m = SEQUENCE.match(data, i)
                if not m:
                    if len(data) - i < 64:
                        self.rest = data[i:]
                        return
                    self.odd.append(data[i:i + 8])
                    i += 1
                    continue
                self.sequence(m)
                i = m.end()
                continue
            i += 1
            if c == 10:
                self.down()
            elif c == 13:
                self.x = 0
            elif c == 8:
                self.x = max(self.x - 1, 0)
            elif c == 9:
                self.x = min(self.x // 8 * 8 + 8, self.cols - 1)
            elif c < 32 or c == 127:
                if c not in (7, 0, 14, 15):
                    self.odd.append(bytes([c]))
            else:
                n = 1 if c < 0x80 else 2 if c < 0xe0 else 3 if c < 0xf0 else 4
                if i - 1 + n > len(data):
                    self.rest = data[i - 1:]
                    return
                try:
                    s = data[i - 1:i - 1 + n].decode()
                    i += n - 1
                except UnicodeDecodeError:
                    s = "\ufffd"
                    self.odd.append(bytes([c]))
                self.put(s)

    def put(self, s):
        w = width(s)
        if w == 0:
            x = max(self.x - 1, 0)
            while x > 0 and self.cells[self.y][x][0] == "":
                x -= 1
            old = self.cells[self.y][x]
            self.cells[self.y][x] = (old[0] + s, old[1])
            return
        if self.x + w > self.cols:
            self.x = 0
            self.down()
        a = "".join(sorted(self.attr))
        self.cells[self.y][self.x] = (s, a)
        if w == 2:
            self.cells[self.y][self.x + 1] = ("", a)
        self.x += w

    def sequence(self, m):
        if m[3] is not None:
            if not m[3].startswith(b"8;"):
                self.odd.append(m[0])
            return
        if m[2] is None:
            if m[0][1:] == b"M":
                if self.y == 0:
                    self.cells.insert(0, [(" ", "")] * self.cols)
                    self.cells.pop()
                else:
                    self.y -= 1
            return
        p, k = m[1].decode(), m[2].decode()
        n = [int(v) if v.isdigit() else 0 for v in re.split("[;:]", p.lstrip("?>="))]
        blank = (" ", "")
        if k == "K":
            a, b = {0: (self.x, self.cols), 1: (0, self.x + 1), 2: (0, self.cols)}[n[0]]
            self.cells[self.y][a:b] = [blank] * (b - a)
        elif k == "J":
            if n[0] == 0:
                self.cells[self.y][self.x:] = [blank] * (self.cols - self.x)
            for r in range(self.y + 1 if n[0] == 0 else 0, self.rows):
                self.cells[r] = [blank] * self.cols
        elif k == "H":
            self.y = min(max(n[0], 1), self.rows) - 1
            self.x = min(max(n[1] if len(n) > 1 else 1, 1), self.cols) - 1
        elif k in "ABCD":
            d = max(n[0], 1)
            if k in "AB":
                self.y = min(max(self.y + (-d if k == "A" else d), 0), self.rows - 1)
            else:
                self.x = min(max(self.x + (-d if k == "D" else d), 0), self.cols - 1)
        elif k == "L":
            for _ in range(max(n[0], 1)):
                self.cells.insert(self.y, [blank] * self.cols)
                self.cells.pop()
        elif k == "m":
            names = {1: "b", 4: "u", 7: "s"}
            off = {22: "b", 24: "u", 27: "s"}
            for v in n:
                if v == 0:
                    self.attr = set()
                elif v in names:
                    self.attr.add(names[v])
                elif v in off:
                    self.attr.discard(off[v])
                elif 30 <= v < 50 or 90 <= v < 108:
                    self.attr = {a for a in self.attr if not a.startswith("c")} | ({"c%d" % v} if v not in (39, 49) else set())
        elif k not in "hlt":
            self.odd.append(m[0])

    def text(self):
        return ["".join(c for c, _ in r).rstrip() for r in self.cells]

    def marked(self):
        """The text with {attributes| } around what has any."""
        out = []
        for r in self.cells:
            s, now = "", ""
            for c, a in r:
                if a != now:
                    s += ("|}" if now else "") + ("{" + a + "|" if a else "")
                    now = a
                s += c
            out.append((s + ("|}" if now else "")).rstrip())
        return out


class Pager:
    def __init__(self, args, rows=10, cols=40, env=None, cwd=None, stdin=None, exe=None):
        self.screen = Screen(rows, cols)
        base = {"TERM": "xterm", "HOME": "/nonexistent", "LESSHISTFILE": "-", "LC_ALL": "C.UTF-8", "PATH": "/usr/bin"}
        base.update(env or {})
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            try:
                fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("4H", rows, cols, 0, 0))
                if cwd:
                    os.chdir(cwd)
                if stdin is not None:
                    os.dup2(stdin, 0)
                os.closerange(3, 64)
                os.execvpe(exe or args[0], args, base)
            finally:
                os._exit(127)
        self.status, self.raw = None, b""
        self.settle()

    def idle(self):
        """Whether the program sleeps and waits for something."""
        try:
            with open("/proc/%d/stat" % self.pid) as f:
                return f.read().rsplit(")", 1)[1].split()[0] in "ST"
        except OSError:
            return True

    def settle(self, limit=10.0):
        """Take output until the program waits and has nothing more to say."""
        end, calm = time.time() + limit, 0
        while calm < 3 and time.time() < end:
            if select.select([self.fd], [], [], 0.008)[0]:
                try:
                    b = os.read(self.fd, 65536)
                except OSError:
                    b = b""
                if not b:
                    self.status = os.waitstatus_to_exitcode(os.waitpid(self.pid, 0)[1])
                    return
                self.raw += b
                self.screen.feed(b)
                calm = 0
            else:
                calm = calm + 1 if self.idle() else 0

    def key(self, k):
        if self.status is None:
            os.write(self.fd, k.encode() if isinstance(k, str) else k)
            self.settle()
        return self.screen

    def resize(self, rows, cols):
        self.screen.resize(rows, cols)
        fcntl.ioctl(self.fd, termios.TIOCSWINSZ, struct.pack("4H", rows, cols, 0, 0))
        self.settle()

    def close(self):
        if self.status is None:
            try:
                os.kill(self.pid, signal.SIGKILL)
            except OSError:
                pass
            os.waitpid(self.pid, 0)
        os.close(self.fd)
