#!/usr/bin/env python3
"""Use the shell on a real pseudo-terminal, as a person would, and watch the kernel's side too:
which process group has the terminal, what state its processes are in, the terminal's modes.

    pty-test.py SHELL [name...]
"""
import fcntl, os, pty, re, select, signal, struct, subprocess, sys, tempfile, termios, time

PS1 = "PROMPT> "
UP, DOWN, RIGHT, LEFT, HOME, END, DEL = "\x1b[A", "\x1b[B", "\x1b[C", "\x1b[D", "\x1b[H", "\x1b[F", "\x1b[3~"
C = lambda c: chr(ord(c) & 31)


class Failed(Exception):
    pass


class Term:
    def __init__(self, shell, d, args=(), env=None, rows=24, cols=80):
        self.d = d
        self.buf = ""
        e = {"PATH": "/usr/bin:/bin", "HOME": d, "TERM": "xterm", "PS1": PS1, "LC_ALL": "C.UTF-8", "HISTFILE": d + "/hist", "ENV": d + "/env"}
        with open(d + "/env", "w") as f:
            f.write(f"PS1='{PS1}'\n")
        e.update(env or {})
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            # Whoever started this may ignore some, as a shell does for its background jobs.
            for n in (signal.SIGINT, signal.SIGQUIT, signal.SIGTERM, signal.SIGHUP, signal.SIGPIPE, signal.SIGTSTP, signal.SIGTTIN, signal.SIGTTOU):
                signal.signal(n, signal.SIG_DFL)
            os.chdir(d)
            os.execve(shell, [os.path.basename(shell), *args], e)
        fcntl.ioctl(self.fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))

    def pump(self, t):
        r, _, _ = select.select([self.fd], [], [], t)
        if not r:
            return False
        try:
            b = os.read(self.fd, 65536)
        except OSError:
            b = b""
        # What is on the screen matters here, not how it was drawn.
        self.buf = re.sub(r"\x1b\[[?\d;]*[A-Za-z]", "", self.buf + b.decode("utf-8", "replace"))
        self.buf = re.sub(r"(?<=\n)\r+", "", self.buf)
        return bool(b)

    def expect(self, pattern, t=15):
        """Wait for the pattern in what the terminal shows; what is up to its end is consumed."""
        end = time.monotonic() + t
        while True:
            m = re.search(pattern, self.buf)
            if m:
                self.buf = self.buf[m.end():]
                return m
            left = end - time.monotonic()
            if left <= 0 or not self.pump(left):
                if time.monotonic() >= end or not self.alive():
                    raise Failed(f"wanted {pattern!r}, have {self.buf[-400:]!r}")

    def alive(self):
        try:
            os.kill(self.pid, 0)
            return True
        except OSError:
            return False

    def send(self, s):
        os.write(self.fd, s.encode())

    def prompt(self):
        self.expect(re.escape(PS1))

    def run(self, line, want=None):
        """A command line; `want` must be in its output, before the next prompt."""
        self.send(line + "\r")
        # The line the user typed is on the screen: the output is after its end.
        self.expect(r"\r\n")
        out = ""
        m = self.expect(r"(?s)(.*?)" + re.escape(PS1))
        out = m.group(1)
        if want is not None and not re.search(want, out):
            raise Failed(f"{line!r}: wanted {want!r}, have {out!r}")
        return out

    def front(self):
        if sys.platform != "darwin":
            return os.tcgetpgrp(self.fd)
        # The master does not tell on macOS.
        return int(subprocess.run(["ps", "-o", "tpgid=", "-p", str(self.pid)], capture_output=True, text=True).stdout or 0)

    def until(self, what, f, t=10):
        end = time.monotonic() + t
        while time.monotonic() < end:
            if f():
                return
            # The shell may be waiting for its output to be taken.
            self.pump(0.02)
        raise Failed(what)

    def close(self):
        try:
            os.killpg(self.pid, signal.SIGKILL)
        except OSError:
            pass
        os.close(self.fd)
        try:
            os.waitpid(self.pid, 0)
        except OSError:
            pass

    def ended(self, t=10):
        end = time.monotonic() + t
        while time.monotonic() < end:
            self.pump(0.02)
            p, s = os.waitpid(self.pid, os.WNOHANG)
            if p:
                return os.waitstatus_to_exitcode(s)
        raise Failed("the shell did not end")


def state(pid):
    return subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()


# ---- tests ----

def t_basic(t):
    t.prompt()
    t.run("echo $((6*7))", r"^42\r\n$")
    t.run("false; echo $?", r"^1\r\n")
    t.run("echo $-", "i")


def t_continue(t):
    t.prompt()
    t.send("for i in 1 2\r")
    t.expect("> ")
    t.send("do echo n$i\r")
    t.expect("> ")
    t.send("done\r")
    t.expect(r"n1\r\nn2\r\n")
    t.prompt()
    t.send("echo 'a\r")
    t.expect("> ")
    t.send(C("C"))
    t.prompt()
    t.run("echo still $?", "still 130")


def t_edit(t):
    t.prompt()
    t.run("echo ac" + LEFT + "b", r"^abc\r")
    t.run("cho x" + HOME + "e" + END + "y", r"^xy\r")
    t.run("echo one two" + C("W") + "three", r"^one three\r")
    t.run("echo gone" + C("U") + "echo kept" + HOME + RIGHT + LEFT, r"^kept\r")
    t.run("echo a b" + C("A") + C("K") + "echo [" + C("Y") + "]", r"^\[echo a b\]\r")
    t.run("echo xz" + "\x7f" + "y" + LEFT + LEFT + DEL + "w", r"^wy\r")
    t.run("echo foo bar" + "\x1bb" + "X" + "\x1bb\x1bb" + "\x1bf" + "Y", r"^fooY Xbar\r")
    t.run("echo ab" + C("T"), r"^ba\r")
    t.run("echo \u00e9\u00e8" + LEFT + "\x7f" + "u", "^u\u00e8\r")
    t.run("echo a" + C("V") + C("A") + " | od -An -c | tr -s ' '", "a 001")


def t_history(t):
    t.prompt()
    t.run("echo first")
    t.run("echo second")
    t.run(UP + UP, r"^first\r")
    t.run(UP + UP + DOWN + "!", r"^first!\r|^second!\r")
    t.run(C("R") + "sec", r"^second")
    t.run("fc -l", r"echo second")
    t.run("fc -s second=third 'echo second'", r"third")
    t.send("exit\r")
    t.ended()
    with open(t.d + "/hist") as f:
        if "echo first\n" not in f.read():
            raise Failed("the history was not saved")


def t_history_again(t):
    with open(t.d + "/hist", "w") as f:
        f.write("echo from before\n")
    t.prompt()
    t.close()
    n = Term(t.shell, t.d)
    t.pid, t.fd, t.buf = n.pid, n.fd, ""
    t.prompt()
    t.run(UP, r"^from before\r")


def t_complete(t):
    open(t.d + "/my file.txt", "w").close()
    os.makedirs(t.d + "/direct/ory", exist_ok=True)
    open(t.d + "/direct/ory/deep", "w").close()
    t.prompt()
    t.run("readon\tLONGNAME=5")
    t.run("echo $LONGN\t", r"^5\r")
    t.run("ls my\t", r"^'?my file.txt'?\r")
    t.run("ls dir\tor\t", r"^deep\r")
    t.run("ls 'my\t", r"^'?my file.txt'?\r")
    open(t.d + "/zz1", "w").close()
    open(t.d + "/zz2", "w").close()
    t.send("ls z\t\t")
    t.expect(r"zz1 +zz2")
    t.send("1\r")
    t.expect(r"\r\nzz1\r\n")
    t.prompt()


def t_paste(t):
    t.prompt()
    t.send("\x1b[200~echo one\recho two\x1b[201~")
    time.sleep(0.2)
    t.pump(0.2)
    if re.search(r"(?m)^one", t.buf):
        raise Failed("pasted text ran before Enter")
    t.send("\r")
    t.expect(r"one\r\ntwo\r\n")
    t.prompt()


def t_interrupt(t):
    t.prompt()
    t.send("echo junk" + C("C"))
    t.prompt()
    t.run("echo $?", "^130")
    t.send("sleep 100\r")
    t.until("sleep has no terminal", lambda: t.front() != t.pid)
    t.send(C("C"))
    t.prompt()
    t.run("echo $?", "^130")
    t.send("while echo $((n += 1)); do :; done\r")
    t.expect("\n5\r\n")
    t.send(C("C"))
    t.prompt()
    t.send("for i in 1 2 3; do sleep 100; echo next; done\r")
    t.until("sleep has no terminal", lambda: t.front() != t.pid)
    t.expect("done")
    t.send(C("C"))
    if "next" in t.expect(r"(?s)(.*?)" + re.escape(PS1)).group(1):
        raise Failed("the loop went on after Ctrl-C")


def t_suspend(t):
    t.prompt()
    if t.front() != t.pid:
        raise Failed("the shell does not have the terminal")
    t.send("sleep 100\r")
    t.until("the job does not get the terminal", lambda: t.front() != t.pid)
    job = t.front()
    if os.getpgid(job) != job:
        raise Failed("the job is not a process group")
    t.send(C("Z"))
    t.expect(r"\[1\] ?\+? +Stopped.*sleep 100")
    t.prompt()
    t.until("the shell does not get the terminal back", lambda: t.front() == t.pid)
    t.until("the job is not stopped", lambda: state(job).startswith("T"))
    t.run("echo $?", r"^1[45]\d")
    t.run("jobs", r"\[1\] ?\+? +Stopped.*sleep 100")
    t.run("bg", r"sleep 100")
    t.until("the job does not go on", lambda: state(job).startswith("S"))
    t.run("jobs", r"\[1\] ?\+? +Running.*sleep 100")
    t.send("fg %1\r")
    t.until("fg does not give the terminal", lambda: t.front() == job)
    t.send(C("Z"))
    t.prompt()
    t.run("kill %1; wait %1 2>/dev/null; echo done", "done")
    t.until("kill %1 left it", lambda: state(job) == "")
    out = t.run("jobs")
    if "Running" in out or "Stopped" in out:
        raise Failed(f"jobs still has it: {out!r}")


def t_pipeline(t):
    t.prompt()
    t.send("sleep 100 | cat | cat\r")
    t.until("no terminal", lambda: t.front() != t.pid)
    g = t.front()
    ps = subprocess.run(["ps", "-A", "-o", "pid=,pgid="], capture_output=True, text=True).stdout.split("\n")
    n = sum(1 for l in ps if l.split()[1:] == [str(g)])
    if n != 3:
        raise Failed(f"{n} processes in the pipeline's group, not 3")
    t.send(C("Z"))
    t.expect("Stopped")
    t.prompt()
    t.send("fg\r")
    t.until("fg does not give the terminal", lambda: t.front() == g)
    t.send(C("C"))
    t.prompt()
    t.run("echo $?", "^130")


def t_background_read(t):
    t.prompt()
    t.run("cat &", r"\[1\]")
    t.until("cat is not stopped by SIGTTIN", lambda: "Stopped" in t.run("jobs"))
    if sys.platform == "darwin":
        # Its cat gives up with EINTR when continued, under dash too.
        t.run("kill -9 %1")
        return
    t.send("fg\r")
    t.until("no terminal", lambda: t.front() != t.pid)
    t.send("typed\r")
    t.expect(r"typed\r\ntyped\r\n")
    t.send(C("D"))
    t.prompt()


def t_two_jobs(t):
    t.prompt()
    t.run("sleep 101 & sleep 102 &")
    out = t.run("jobs")
    if not re.search(r"\[1\] ?- +Running.*sleep 101", out) or not re.search(r"\[2\] ?\+ +Running.*sleep 102", out):
        raise Failed(f"jobs: {out!r}")
    t.run("kill %-; sleep 0.2; echo", "")
    t.run("jobs", r"\[2\]")
    t.run("kill %?102; wait; echo ok", "ok")


def t_done_notice(t):
    t.prompt()
    t.run("sleep 0.2 &")
    time.sleep(0.5)
    t.send("\r")
    t.expect(r"\[1\] ?\+? +Done.*sleep 0.2")
    t.prompt()


def t_exit_stopped(t):
    t.prompt()
    t.send("sleep 100\r")
    t.until("no terminal", lambda: t.front() != t.pid)
    t.send(C("Z"))
    t.prompt()
    t.run("exit", "stopped jobs")
    t.run("echo here", "here")
    t.run("exit", "stopped jobs")
    t.send("exit\r")
    t.ended()


def t_eof(t):
    t.prompt()
    t.run("(exit 5)")
    t.send(C("D"))
    if t.ended() != 5:
        raise Failed("the exit status is not the last command's")


def t_modes(t):
    """A program killed in raw mode must not leave the shell in it, and jobs find a cooked one."""
    t.prompt()
    t.run("stty -a | tr ';' '\\n' | grep -c -w -e '-icanon'", "^0")
    t.run("sh -c 'stty raw -echo; kill -s KILL $$'", "")
    t.run("stty -a | tr ' ' '\\n' | grep -c -e '^-icanon' -e '^-echo;*$'", "^0")


def t_resize(t):
    t.prompt()
    fcntl.ioctl(t.fd, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 30, 0, 0))
    os.kill(t.pid, signal.SIGWINCH)
    t.send("echo >out " + "x" * 60 + LEFT * 60 + "y\r")
    t.until("the edited line did not run", lambda: os.path.exists(t.d + "/out") and open(t.d + "/out").read() == "y" + "x" * 60 + "\n")


def t_hup(t):
    t.prompt()
    t.run("trap 'echo bye >out' EXIT HUP; echo set", "set")
    os.kill(t.pid, signal.SIGHUP)
    t.prompt()
    t.run("cat out", "bye")


def t_trap_at_prompt(t):
    t.prompt()
    t.run("trap 'echo usr' USR1")
    t.send("echo half")
    t.expect("half")
    os.kill(t.pid, signal.SIGUSR1)
    t.expect("usr")
    t.send("way\r")
    t.expect(r"\r\nhalfway\r\n")
    t.prompt()


def t_notify(t):
    t.prompt()
    t.run("set -b; sleep 1 &")
    t.send("echo typ")
    t.expect(r"\[1\] ?\+? +Done.*sleep 1", 20)
    t.send("ing\r")
    t.expect(r"\r\ntyping\r\n")


def t_dead_owner(t):
    """The terminal's group is gone, and the shell's own has no one to bring it to the front."""
    t.prompt()
    t.send("exit\r")
    t.ended()
    os.close(t.fd)
    t.buf = ""
    t.pid, t.fd = pty.fork()
    if t.pid == 0:
        try:
            p = os.fork()
            if p == 0:
                os.setpgid(0, 0)
                signal.pthread_sigmask(signal.SIG_BLOCK, [signal.SIGTTOU])
                os.tcsetpgrp(0, os.getpid())
                os._exit(0)
            os.waitpid(p, 0)
            subprocess.run([t.shell, "-m", "-c", "echo began"])
        finally:
            os._exit(0)
    t.expect("began", 5)


def main():
    shell = os.path.abspath(sys.argv[1])
    tests = [(n[2:], f) for n, f in globals().items() if n.startswith("t_") and (len(sys.argv) < 3 or n[2:] in sys.argv[2:])]
    bad = 0
    for name, f in tests:
        with tempfile.TemporaryDirectory(prefix="pty-", ignore_cleanup_errors=True) as d:
            d = os.path.realpath(d)
            t = Term(shell, d)
            t.shell = shell
            try:
                f(t)
                print("ok    ", name)
            except (Failed, OSError) as e:
                bad += 1
                print("FAILED", name, "-", e)
            finally:
                t.close()
    print(f"{len(tests) - bad} of {len(tests)} passed")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
