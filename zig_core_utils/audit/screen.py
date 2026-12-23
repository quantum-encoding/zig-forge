#!/usr/bin/env python3
"""screen.py ROWS COLS KEYS COMMAND...: run a pager on a terminal and print what was on it.

KEYS are sent one at a time, each once the program has been quiet for a moment. After
each, the screen is printed. ^X in KEYS is a control character, \\r is Enter."""
import fcntl, os, pty, re, select, struct, sys, termios

rows, cols, keys = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
keys = re.sub(r"\^(.)", lambda m: chr(ord(m[1]) & 31), keys).replace("\\r", "\r").replace("\\e", "\x1b")
pid, fd = pty.fork()
if pid == 0:
    os.environ["TERM"] = "xterm"
    # The size is set before the program starts to look.
    fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("4H", rows, cols, 0, 0))
    os.execvp(sys.argv[4], sys.argv[4:])
screen = [[" "] * cols for _ in range(rows)]
y = x = 0
standout = False


def show(data):
    global y, x, standout
    i = 0
    while i < len(data):
        m = re.match(r"\x1b(\[[?0-9;]*[A-Za-z]|[()].|[=>78M])", data[i:])
        if m:
            s = m[1]
            i += m.end()
            n = [int(v) if v else 0 for v in s[1:-1].split(";")] if re.fullmatch(r"\[[0-9;]*.", s) else []
            if s[-1] == "K" and s[0] == "[":
                a, b = (x, cols) if n[0] == 0 else (0, x + 1) if n[0] == 1 else (0, cols)
                screen[y][a:b] = [" "] * (b - a)
            elif s[-1] == "J" and s[0] == "[":
                if n[0] == 0:
                    screen[y][x:] = [" "] * (cols - x)
                for r in range(y + 1 if n[0] == 0 else 0, rows):
                    screen[r] = [" "] * cols
            elif s[-1] == "H" and s[0] == "[":
                y, x = max(n[0], 1) - 1, (max(n[1], 1) if len(n) > 1 else 1) - 1
            elif s[-1] in "ABCD" and s[0] == "[":
                d = max(n[0], 1)
                y, x = {"A": (max(y - d, 0), x), "B": (min(y + d, rows - 1), x), "C": (y, min(x + d, cols - 1)), "D": (y, max(x - d, 0))}[s[-1]]
            elif s == "M":
                if y > 0:
                    y -= 1
                else:
                    screen.insert(0, [" "] * cols)
                    screen.pop()
            continue
        c = data[i]
        i += 1
        if c == "\n":
            y += 1
        elif c == "\r":
            x = 0
        elif c == "\b":
            x = max(x - 1, 0)
        elif c == "\t":
            x = min(x // 8 * 8 + 8, cols - 1)
        elif c == "\a":
            print("(bell)")
        elif c >= " ":
            if x == cols:
                x = 0
                y += 1
            if y == rows:
                screen.pop(0)
                screen.append([" "] * cols)
                y -= 1
            screen[y][x] = c
            x += 1
        if y == rows:
            screen.pop(0)
            screen.append([" "] * cols)
            y -= 1


def quiet():
    """Take what the program writes until it pauses. False once it has ended."""
    data = b""
    wait = 1.0
    while select.select([fd], [], [], wait)[0]:
        try:
            b = os.read(fd, 65536)
        except OSError:
            b = b""
        if not b:
            finish(data)
            return False
        data += b
        wait = 0.4
    finish(data)
    return True


def finish(data):
    show(data.decode("utf-8", "replace"))
    lines = ["".join(r).rstrip() for r in screen]
    while lines and not lines[-1]:
        lines.pop()
    print("\n".join(lines))


alive = quiet()
for k in keys:
    if not alive:
        break
    print("-- %r" % k)
    os.write(fd, k.encode())
    alive = quiet()
if alive:
    print("-- still running")
    os.close(fd)
    os.waitpid(pid, 0)
else:
    print("status", os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))
