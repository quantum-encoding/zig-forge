#!/usr/bin/env python3
"""zigix_agent started with --base-url and --model, in a pseudo-terminal, on each wire.

    python3 -I tools/e2e_wires.py <zigix_agent> [<programs/zig_agent/tools/wires_e2e.py>]

The loopback providers are wires_e2e.py's. Each run types a question, and passes when the
file was read through the built-in tool, the answer reached the screen, and the session
was written to disk. A last run checks that a missing key is refused by name.
"""
import fcntl
import importlib.util
import os
import pty
import select
import struct
import subprocess
import sys
import tempfile
import termios
import time


def drive(binary, args, env, cwd, prompt, until):
    pid, fd = pty.fork()
    if pid == 0:
        os.chdir(cwd)
        os.execve(binary, [binary] + args, env)
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 100, 0, 0))
    out = bytearray()

    def pump(secs, stop=None):
        end = time.time() + secs
        while time.time() < end and not (stop and stop in out):
            if select.select([fd], [], [], 0.05)[0]:
                try:
                    out.extend(os.read(fd, 65536))
                except OSError:
                    return

    pump(0.5)
    try:
        os.write(fd, prompt.encode() + b"\r")
        pump(10, until)
        pump(0.3)
        os.write(fd, b"\x04")
    except OSError:  # it has already exited
        pass
    pump(1)
    os.close(fd)
    return os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]), bytes(out)


def main():
    binary = os.path.abspath(sys.argv[1])
    here = os.path.dirname(os.path.abspath(__file__))
    path = sys.argv[2] if len(sys.argv) > 2 else os.path.join(here, "..", "..", "zig_agent", "tools", "wires_e2e.py")
    spec = importlib.util.spec_from_file_location("wires_e2e", path)
    w = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(w)
    good = 0
    wires = (w.Messages, w.Responses, w.Interactions)
    for wire in wires:
        srv, seen, faults = w.serve(wire, "plain")
        with tempfile.TemporaryDirectory() as d:
            open(os.path.join(d, "notes.txt"), "w").write("alpha\nbeta\ngamma\n")
            env = {"K": "k", "HOME": d, "PATH": "/usr/bin:/bin", "TERM": "xterm-256color"}
            url = "http://127.0.0.1:%d%s" % (srv.server_port, wire.ending)
            code, out = drive(binary, ["--base-url", url, "--model", "gpt-6.3-astra", "--api-key-env", "K"], env, d, "What is in notes.txt?", b"gamma.")
            logs = os.path.join(d, ".local/share/zig-agent/sessions")
            saved = os.listdir(logs) if os.path.isdir(logs) else []
        srv.shutdown()
        ok = code == 0 and seen == [(1, False), (2, True)] and not faults and b"gamma." in out and len(saved) == 1
        good += ok
        print("%s %s" % ("PASS" if ok else "FAIL", wire.__name__.lower()))
        if not ok:
            print("  exit %d, requests %s, faults %s, sessions %s\n  %r" % (code, seen, faults, saved, out[-1500:]))
    with tempfile.TemporaryDirectory() as d:
        _, out = drive(binary, ["--base-url", "https://api.anthropic.com", "--model", "claude-opus-5-6"], {"HOME": d, "OPENAI_API_KEY": "x"}, d, "", b"not set")
    ok = b"ANTHROPIC_API_KEY is not set" in out
    good += ok
    print("%s missing key" % ("PASS" if ok else "FAIL"))
    if not ok:
        print("  %r" % out[-600:])
    print("%d/%d" % (good, len(wires) + 1))
    return 0 if good == len(wires) + 1 else 1


if __name__ == "__main__":
    sys.exit(main())
