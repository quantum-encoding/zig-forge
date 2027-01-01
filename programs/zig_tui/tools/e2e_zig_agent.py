#!/usr/bin/env python3
"""One turn of zigix_agent on the real zig_agent runtime, in a pseudo-terminal.

    python3 -I tools/e2e_zig_agent.py <zigix_agent built with -Dzig-agent-lib> \\
        <programs/zig_agent/conformance> <scenario> <work-dir> "<prompt>" [--cancel-after S]

Starts the conformance fake provider (harness/fake_provider.py) on 127.0.0.1:0 with the
scenario's script.json, writes an agent_create config pointing at it, runs zigix_agent
--config in a pty, types the prompt, optionally presses Esc after S seconds, quits with
Ctrl+D, and prints which of the scenario's recorded text deltas reached the screen.
"""
import fcntl
import json
import os
import pty
import select
import signal
import struct
import subprocess
import sys
import termios
import time


def main():
    binary, conformance, scenario, work, prompt = sys.argv[1:6]
    cancel_after = float(sys.argv[7]) if len(sys.argv) > 7 and sys.argv[6] == "--cancel-after" else None
    sdir = os.path.join(conformance, "scenarios", scenario)
    os.makedirs(work, exist_ok=True)
    port_file = os.path.join(work, "port")
    if os.path.exists(port_file):
        os.replace(port_file, port_file + ".old")
    srv = subprocess.Popen([sys.executable, "-I", os.path.join(conformance, "harness", "fake_provider.py"),
                            "--script", os.path.join(sdir, "script.json"),
                            "--out", os.path.join(work, "out"), "--port-file", port_file])
    try:
        for _ in range(200):
            if os.path.exists(port_file):
                break
            time.sleep(0.05)
        port = int(open(port_file).read().strip())
        cfg = os.path.join(work, "agent.json")
        with open(cfg, "w") as f:
            json.dump({"backend": {"kind": "openai_chat", "base_url": f"http://127.0.0.1:{port}/v1"},
                       "default_model": "conf-model"}, f)
        pid, fd = pty.fork()
        if pid == 0:
            os.chdir(work)
            os.execv(binary, [binary, "--config", cfg])
        fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
        out = bytearray()

        def pump(secs):
            end = time.time() + secs
            while time.time() < end:
                r, _, _ = select.select([fd], [], [], 0.05)
                if r:
                    try:
                        out.extend(os.read(fd, 65536))
                    except OSError:
                        return

        pump(0.5)
        os.write(fd, prompt.encode() + b"\r")
        if cancel_after is not None:
            pump(cancel_after)
            os.write(fd, b"\x1b")
        pump(3.0)
        os.write(fd, b"\x04")
        pump(1.0)
        _, status = os.waitpid(pid, 0)
        text = bytes(out)
        print(f"zigix_agent exit {os.waitstatus_to_exitcode(status)}, {len(text)} bytes written")
        events = [json.loads(l) for l in open(os.path.join(sdir, "events.jsonl")) if l.strip()]
        for e in events:
            if e["type"] in ("text", "thinking", "error"):
                s = e.get("content", e.get("message", ""))
                print(f"  {e['type']:8} {s!r:40} {'on screen' if s.encode() in text else 'NOT on screen'}")
        reqs = [f for f in os.listdir(os.path.join(work, "out", "exchanges")) if f.endswith("request.json")]
        print(f"provider answered {len(reqs)} requests")
    finally:
        srv.send_signal(signal.SIGTERM)
        srv.wait(timeout=5)


if __name__ == "__main__":
    main()
