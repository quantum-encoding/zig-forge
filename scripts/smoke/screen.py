"""Runs a terminal program in an 80x24 pty: screen.py KEYS WANT COMMAND…

KEYS (Python escapes; `~` waits half a second, the keys between two arrive together) are typed
once it has drawn. Fails unless WANT
was on the way to the screen and the program then ended by itself with exit code 0."""
import fcntl, os, pty, select, signal, struct, sys, termios, time

keys, want, command = sys.argv[1].encode().decode("unicode_escape"), sys.argv[2].encode(), sys.argv[3:]
pid, fd = pty.fork()
if pid == 0:
    os.environ["TERM"] = "xterm-256color"
    os.execv(command[0], command)
fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
out = b""


def read(seconds):
    global out
    end = time.time() + seconds
    while (left := end - time.time()) > 0:
        if select.select([fd], [], [], left)[0]:
            try:
                data = os.read(fd, 65536)
            except OSError:
                return False
            if not data:
                return False
            out += data
    return True


read(1.5)
for i, part in enumerate(keys.split("~")):
    if i:
        read(0.5)
    os.write(fd, part.encode("latin-1"))
alive = read(3)
if alive and os.waitpid(pid, os.WNOHANG)[0] == 0:
    os.kill(pid, signal.SIGKILL)
    sys.exit("still running after the keys; last output: %r" % out[-300:])
try:
    code = os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
except ChildProcessError:
    code = 0
if code != 0 or want not in out:
    sys.exit("exit code %d, wanted %r in: %r" % (code, want, out[-600:]))
