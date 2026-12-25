#!/usr/bin/env python3
"""The zluks command itself: prompts on a real terminal, exit status, what it refuses to touch.

    python3 -I tools/cli_test.py <empty work dir> <zluks>

Needs nothing but Python on Linux or macOS. Exit 1 if any check fails.
"""
import os
import pty
import re
import select
import subprocess
import sys
import termios
import time

work, zluks = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
if os.listdir(work):
    sys.exit(f"{work} is not empty")
os.chdir(work)
COST = ["--pbkdf", "argon2id", "--memory", "64", "--time", "4", "--threads", "1"]
SIZE = 17 * 1024 * 1024
failed = 0


def check(name, ok, detail=""):
    global failed
    failed += not ok
    print(f"{'ok   ' if ok else 'FAIL '} {name}" + ("" if ok else f"  {detail}"))


def run(*args, **kw):
    return subprocess.run([zluks, *args], capture_output=True, stdin=subprocess.DEVNULL, timeout=50, **kw)


def write(path, data):
    with open(path, "wb") as f:
        f.write(data)


def read(path):
    with open(path, "rb") as f:
        return f.read()


def on_terminal(args, answers):
    """Run on a pty. Send each answer after its prompt. Returns status, screen, and the terminal's
    echo flag at each prompt and at the end."""
    master, slave = pty.openpty()
    p = subprocess.Popen([zluks, *args], stdin=slave, stdout=slave, stderr=slave, start_new_session=True)
    screen, echo, seen = b"", [], 0
    end = time.monotonic() + 30
    answers = list(answers)
    while time.monotonic() < end:
        if select.select([master], [], [], .05)[0]:
            screen += os.read(master, 4096)
        elif p.poll() is not None:
            break
        prompts = len(re.findall(rb"(?:hrase|gain): ", screen))
        if prompts > seen and answers:
            seen = prompts
            echo.append(bool(termios.tcgetattr(slave)[3] & termios.ECHO))
            os.write(master, answers.pop(0))
    status = p.wait(timeout=5)
    echo.append(bool(termios.tcgetattr(slave)[3] & termios.ECHO))
    os.close(master)
    os.close(slave)
    return status, screen, echo


write("k", b"key one")
write("k2", b"key two")
write("bad", b"wrong")

# Prompts
s, screen, echo = on_terminal(["format", "t.img", "--size", str(SIZE), *COST], [b"Pa55phrase\r", b"Pa55phrase\r"])
check("format asks twice without echo and restores the terminal", s == 0 and echo == [False, False, True], (s, screen, echo))
check("a typed passphrase never reaches the screen", b"Pa55" not in screen, screen)
s, screen, echo = on_terminal(["test", "t.img"], [b"Pa55phrasX\x7fe\r"])
check("backspace edits the passphrase", s == 0, screen)
s, screen, echo = on_terminal(["test", "t.img"], [b"junk\x15Pa55phrase\r"])
check("ctrl-u starts over", s == 0, screen)
s, screen, echo = on_terminal(["test", "t.img"], [b"nope\r"])
check("a wrong passphrase is exit status 2, terminal restored", s == 2 and echo == [False, True], (s, echo))
s, screen, echo = on_terminal(["test", "t.img"], [b"Pa55\x03"])
check("ctrl-c cancels and restores the terminal", s == 1 and echo == [False, True] and b"Pa55" not in screen, (s, screen, echo))
s, screen, echo = on_terminal(["test", "t.img"], [b"x" * 513 + b"\r"])
check("513 bytes are refused, not cut", s == 1 and echo[-1], (s, screen))
s, screen, echo = on_terminal(["format", "u.img", "--size", str(SIZE), *COST], [b"one\r", b"two\r"])
check("two different passphrases create nothing", s == 1 and not os.path.exists("u.img"), (s, screen))
check("without a terminal or key file it fails", run("test", "t.img").returncode == 1)

# Exit status, permissions
r = run("format", "a.img", "--size", str(SIZE), "--key-file", "k", *COST)
check("format with a key file", r.returncode == 0, r.stderr)
check("images are private to their owner", os.stat("a.img").st_mode & 0o777 == 0o600)
check("the right key file is exit status 0", run("test", "a.img", "--key-file", "k").returncode == 0)
check("a wrong key file is exit status 2", run("test", "a.img", "--key-file", "bad").returncode == 2)
r = run("dump", "a.img")
check("dump works and prints no salt or digest", r.returncode == 0 and b"both copies good" in r.stdout and b"salt" not in r.stdout)

# Data
plain = os.urandom(300001)
write("in", plain)
check("write at an odd offset", run("write", "a.img", "--key-file", "k", "--input", "in", "--offset", "4097").returncode == 0)
r = run("read", "a.img", "--key-file", "k", "--offset", "4097", "--length", str(len(plain)))
check("read it back", r.returncode == 0 and r.stdout == plain, r.stderr)
before = read("a.img")
write("big", bytes(2 << 20))
check("input that does not fit changes nothing", run("write", "a.img", "--key-file", "k", "--input", "big").returncode == 1 and read("a.img") == before)
s, screen, _ = on_terminal(["read", "a.img", "--key-file", "k"], [])
check("decrypted data is not written to a terminal", s == 1 and b"terminal" in screen, screen[:80])

# What format refuses to destroy
check("format refuses an image that is not empty", run("format", "a.img", "--key-file", "k", *COST).returncode == 1 and read("a.img") == before)
detached = ["--header", "h.img", "--key-file", "k", "--keyslots-size", str(64 << 20), *COST]
write("h.img", bytes(40 << 20) + b"precious" + bytes(30 << 20))
r = run("format", "data.img", *detached)
check("format sees content anywhere in the area it overwrites", r.returncode == 1 and b"not empty" in r.stderr and read("h.img")[40 << 20:][:8] == b"precious", r.stderr)
write("z.img", bytes(SIZE))
r = run("format", "z.img", "--key-file", "k", "--data-offset", str(2**64 - 4096), *COST)
check("an impossible data offset is an error", r.returncode == 1 and b"panic" not in r.stderr and read("z.img") == bytes(SIZE), r.stderr[:200])
r = run("format", "z.img", "--key-file", "k", "--keyslots-size", str(2**64 - 4096), *COST)
check("an impossible key slot size is an error", r.returncode == 1 and b"panic" not in r.stderr and read("z.img") == bytes(SIZE), r.stderr[:200])

# Another filesystem on top of an old volume: only the second header copy is left
foreign = b"XFSB" + os.urandom(4092) + before[4096:]
for args in (["add-key", "--key-file", "k", "--new-key-file", "k2", *COST], ["remove-key", "--slot", "0", "--force"], ["repair"]):
    write("f.img", foreign)
    r = run(args[0], "f.img", *args[1:])
    check(f"{args[0]} does not overwrite a foreign start of the image", r.returncode == 1 and read("f.img") == foreign, r.stderr)
r = run("repair", "f.img", "--force")
check("repair --force does", r.returncode == 0 and b"both copies good" in run("dump", "f.img").stdout, r.stderr)
for name, start in (("zeroed", bytes(4096)), ("damaged", before[:100] + b"\xff" + before[101:4096])):
    write("g.img", start + before[4096:])
    r = run("repair", "g.img")
    check(f"repair restores a {name} first copy", r.returncode == 0 and b"both copies good" in run("dump", "g.img").stdout, r.stderr)

# Not image files
os.mkfifo("fifo")
os.mkdir("dir")
for path in ("fifo", "dir", "/dev/null"):
    r = run("dump", path)
    check(f"{path} is refused", r.returncode == 1 and b"regular file" in r.stderr, r.stderr)
sys.exit(1 if failed else 0)
