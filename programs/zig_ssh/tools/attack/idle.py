"""idle.py PORT PID [PINGS]: a peer without a login that has the server answer and never reads. Prints the server's memory."""
import socket, sys
from peer import *
port, pid, pings = int(sys.argv[1]), sys.argv[2], int(sys.argv[3]) if len(sys.argv) > 3 else 400
rss = lambda: next(int(l.split()[1]) for l in open(f"/proc/{pid}/status") if l.startswith("VmRSS"))
p = Peer(port); p.version(); p.kex_a(); p.kex_b(); p.kex_c(); p.kex_d(); before = rss(); sent = 0
p.sock.settimeout(3)
try:
    for sent in range(pings): p.send(bytes([192]) + s(b"x" * 32000))
    end = "still open"
except (OSError, Closed) as e: end = type(e).__name__
print(f"{end} after {sent + 1} pings; memory {before} KiB before, {rss()} KiB after")
