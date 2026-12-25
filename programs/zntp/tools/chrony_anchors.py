#!/usr/bin/env python3
"""Record chrony's answers for the tests in src/tests.zig.

    python3 -I tools/chrony_anchors.py <chronyd> <new empty work dir> > vectors/chrony.txt

chronyd runs unprivileged with -x (or -Q), so it never touches this machine's clock, and only
on loopback. Two parts, run at the same time:

  packet   a request is sent to a chronyd server; request, answer and the clock readings
           around them are recorded.
  select   chronyd is given reference clocks with known offsets and error bounds and asked
           with -Q how wrong the clock is; "none" means it found no majority.
"""
import concurrent.futures as cf
import os
import re
import socket
import struct
import subprocess
import sys
import time

chronyd, work = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])

# name, minsources, [(offset s, distance s)]
SCENARIOS = [
    ("four-agree", 1, [(0.010, 0.05), (0.012, 0.05), (0.008, 0.05), (0.011, 0.05)]),
    ("one-liar-of-four", 1, [(0.010, 0.05), (0.012, 0.05), (0.008, 0.05), (5.0, 0.05)]),
    ("two-liars-of-five", 1, [(0.010, 0.05), (0.012, 0.05), (0.008, 0.05), (5.0, 0.05), (5.001, 0.05)]),
    ("split-two-two", 1, [(0.010, 0.05), (0.012, 0.05), (5.0, 0.05), (5.001, 0.05)]),
    ("all-disagree", 1, [(0.0, 0.05), (1.0, 0.05), (2.0, 0.05), (3.0, 0.05)]),
    ("two-disagree", 1, [(0.0, 0.05), (1.0, 0.05)]),
    ("liars-far-apart", 1, [(0.5, 0.05), (0.51, 0.05), (0.49, 0.05), (-7.0, 0.05), (9.0, 0.05)]),
    ("too-few", 3, [(0.010, 0.05), (0.012, 0.05)]),
    ("large-offset", 1, [(3600.0, 0.05), (3600.01, 0.05), (3599.99, 0.05), (0.0, 0.05)]),
]


def selection(n):
    name, need, clocks = SCENARIOS[n]
    lines = [f"minsources {need}", "cmdport 0", "port 0", f"pidfile {work}/s{n}.pid"]
    paths = [f"{work}/s{n}-{i}" for i in range(len(clocks))]
    for path, (_, dist) in zip(paths, clocks):
        lines.append(f"refclock SOCK {path} poll 0 dpoll -2 filter 4 delay {2 * dist}")
    conf = f"{work}/s{n}.conf"
    with open(conf, "w") as f:
        f.write("\n".join(lines) + "\n")
    p = subprocess.Popen([chronyd, "-Q", "-U", "-t", "12", "-f", conf], stderr=subprocess.STDOUT,
                         stdout=subprocess.PIPE, text=True)
    s = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
    while p.poll() is None:
        for path, (offset, _) in zip(paths, clocks):
            now = time.time()
            sample = struct.pack("@qi4xdiiii", int(now), int(now % 1 * 1e6), offset, 0, 0, 0, 0x534F434B)
            try:
                s.sendto(sample, path)
            except OSError:
                pass
        time.sleep(0.1)
    log = p.stdout.read()
    m = re.search(r"System clock wrong by (-?[0-9.]+) seconds", log)
    if not m and "Timeout reached" not in log and "No suitable source" not in log:
        raise SystemExit(f"{name}: unexpected chronyd output:\n{log}")
    return "select {} {} {} {}".format(name, need, ",".join(f"{o}:{d}" for o, d in clocks), m.group(1) if m else "none")


def packet():
    port = 21123
    conf = f"{work}/p.conf"
    with open(conf, "w") as f:
        f.write(f"local stratum 5\nallow 127.0.0.1\nport {port}\nbindaddress 127.0.0.1\ncmdport 0\npidfile {work}/p.pid\n")
    p = subprocess.Popen([chronyd, "-x", "-U", "-d", "-t", "4", "-f", conf], stderr=subprocess.DEVNULL)
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(0.3)
    request = bytes([0x23]) + bytes(39) + bytes.fromhex("0123456789abcdef")
    for _ in range(12):
        t1 = time.time_ns()
        s.sendto(request, ("127.0.0.1", port))
        try:
            answer = s.recv(2048)
        except OSError:
            time.sleep(0.2)
            continue
        t4 = time.time_ns()
        p.wait()
        return f"packet {request.hex()} {answer.hex()} {t1} {t4}"
    raise SystemExit("chronyd did not answer")


if os.listdir(work):
    raise SystemExit(f"{work} is not empty")
version = subprocess.run([chronyd, "--version"], capture_output=True, text=True).stdout.split("(+")[0].strip()
print(f"# {version}; recorded by tools/chrony_anchors.py")
with cf.ThreadPoolExecutor(16) as pool:
    jobs = [pool.submit(packet)] + [pool.submit(selection, n) for n in range(len(SCENARIOS))]
    for j in jobs:
        print(j.result())
