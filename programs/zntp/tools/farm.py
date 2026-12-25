#!/usr/bin/env python3
"""Time servers on loopback for the virtual machine checks.

    python3 -I tools/farm.py <chronyd> <work dir> <seconds>

chronyd (unprivileged, -x: it never touches this machine's clock) serves the right time on
UDP ports 21201 to 21203; port 21204 is a server that is an hour wrong. A QEMU guest with
user-mode networking reaches them at 10.0.2.2.
"""
import os
import socket
import struct
import subprocess
import sys
import time

chronyd, work, seconds = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2]), int(sys.argv[3])
children = []
for port in (21201, 21202, 21203):
    conf = f"{work}/farm{port}.conf"
    with open(conf, "w") as f:
        f.write(f"local stratum 5\nallow 127.0.0.1\nport {port}\nbindaddress 127.0.0.1\ncmdport 0\npidfile {work}/farm{port}.pid\n")
    children.append(subprocess.Popen([chronyd, "-x", "-U", "-d", "-t", str(seconds), "-f", conf], stderr=subprocess.DEVNULL))
liar = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
liar.bind(("127.0.0.1", 21204))
liar.settimeout(0.5)
end = time.time() + seconds
while time.time() < end:
    try:
        q, who = liar.recvfrom(2048)
    except OSError:
        continue
    if len(q) < 48:
        continue
    now = int((time.time() + 3600 + 2208988800) * 2**32) & (2**64 - 1)
    head = struct.pack(">BBbbII4s", 0x24, 1, 6, -20, 0, 0, b"LIAR")
    liar.sendto(head + struct.pack(">Q", now - (1 << 32)) + q[40:48] + struct.pack(">QQ", now, now), who)
for c in children:
    c.wait()
