#!/usr/bin/env python3
"""zfw between two real Linux network stacks, in private namespaces.

    python3 -I tools/tap_demo.py zig-out/bin/zfw

        client namespace --- zout [ zfw run ] zin --- server namespace

Everything runs under `unshare -Urn`: no privileges, and nothing here can see or change this
machine's own interfaces or firewall. Exit status 0 when every check held.
"""
import ctypes
import os
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time

ZFW = os.path.abspath(sys.argv[1])
if os.environ.get("ZFW_DEMO_NS") != "1":
    os.environ["ZFW_DEMO_NS"] = "1"
    os.environ["ZFW_HOST_NET"] = os.readlink("/proc/self/ns/net")
    os.execvp("unshare", ["unshare", "-Urn", "--kill-child", "--fork", sys.executable, "-I"] + sys.argv)
assert os.readlink("/proc/self/ns/net") != os.environ["ZFW_HOST_NET"], "not in a private namespace"

RULES = """
default in drop
accept in tcp to port 80 label "web"
accept in tcp to port 22 limit 1/hour burst 2 per source label "ssh"
accept in udp to port 53
accept in icmp type echo-request
accept in icmpv6
"""
work = tempfile.mkdtemp(prefix="zfw-demo-")
SOCK = os.path.join(work, "ctl")
rules_file = os.path.join(work, "rules")
failed = 0


def check(what, ok):
    global failed
    failed += not ok
    print(("ok    " if ok else "FAIL  ") + what, flush=True)


def write_rules(text):
    with open(rules_file, "w") as f:
        f.write(text)


def sh(cmd, ns=None):
    argv = ["nsenter", "-t", str(ns.pid), "-n"] if ns else []
    r = subprocess.run(argv + cmd.split(), capture_output=True, text=True)
    return r.returncode, r.stdout + r.stderr


def zfw(*args):
    r = subprocess.run([ZFW, *args], capture_output=True, text=True)
    return r.returncode, r.stdout + r.stderr


# os.setns came with Python 3.12.
setns = getattr(os, "setns", None) or ctypes.CDLL(None).setns


class In:
    """Run a block with this thread inside another network namespace."""

    def __init__(self, ns):
        self.ns = ns

    def __enter__(self):
        self.home = os.open("/proc/thread-self/ns/net", os.O_RDONLY)
        fd = os.open("/proc/%d/ns/net" % self.ns.pid, os.O_RDONLY)
        setns(fd, 0)
        os.close(fd)

    def __exit__(self, *_):
        setns(self.home, 0)
        os.close(self.home)


def sock(ns, *args):
    with In(ns):  # a socket stays in the namespace it was made in
        return socket.socket(*args)


write_rules(RULES)
client, server = (subprocess.Popen(["unshare", "-n", "sleep", "300"]) for _ in range(2))
time.sleep(0.3)
filt = subprocess.Popen([ZFW, "run", "zout", "zin", SOCK, rules_file])
for _ in range(50):
    if os.path.exists(SOCK):
        break
    time.sleep(0.05)
for dev, ns, n in ("zout", client, 1), ("zin", server, 2):
    assert sh("ip link set %s netns %d" % (dev, ns.pid))[0] == 0
    for c in ("ip link set lo up", "ip link set %s up" % dev, "ip addr add 10.9.0.%d/24 dev %s" % (n, dev),
              "ip -6 addr add 2001:db8:9::%d/64 dev %s nodad" % (n, dev)):
        assert sh(c, ns)[0] == 0, c


def serve(port, family=socket.AF_INET):
    s = sock(server, family, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("", port))
    s.listen(64)

    def one(c):
        try:
            while True:
                want = c.recv(8)
                if not want:
                    return
                n = struct.unpack(">Q", want)[0]
                while n:
                    n -= c.send(b"z" * min(n, 65536))
        except OSError:
            pass

    def loop():
        while True:
            threading.Thread(target=one, args=(s.accept()[0],), daemon=True).start()

    threading.Thread(target=loop, daemon=True).start()


for port in 80, 22, 9999:
    serve(port)


def connect(port, host="10.9.0.2", timeout=1.0, frm=client):
    s = sock(frm, socket.AF_INET6 if ":" in host else socket.AF_INET, socket.SOCK_STREAM)
    s.settimeout(timeout)
    try:
        s.connect((host, port))
        return s
    except OSError:
        s.close()
        return None


def fetch(s, n):
    try:
        s.sendall(struct.pack(">Q", n))
        got = 0
        while got < n:
            d = s.recv(1 << 20)
            if not d:
                return False
            got += len(d)
        return True
    except OSError:
        return False


# --- what the rules say ---
web = connect(80)
check("port 80 is open", web is not None)
check("50 MB arrive through the filter", web and fetch(web, 50_000_000))
check("port 9999 has a listener but is closed", connect(9999) is None)
check("ping", sh("ping -c1 -W1 10.9.0.2", client)[0] == 0)
check("ping in fragments (4000 bytes)", sh("ping -c1 -W1 -s4000 10.9.0.2", client)[0] == 0)
check("ping over IPv6, neighbour discovery included", sh("ping -6 -c1 -W2 2001:db8:9::2", client)[0] == 0)
back = sock(client, socket.AF_INET, socket.SOCK_STREAM)
back.bind(("", 7000))
back.listen(1)
check("the server may call out", connect(7000, "10.9.0.1", frm=server) is not None)

# --- UDP both ways, fragmented, and an ICMP error about it ---
d = sock(server, socket.AF_INET, socket.SOCK_DGRAM)
d.bind(("", 53))
d.settimeout(1)
q = sock(client, socket.AF_INET, socket.SOCK_DGRAM)
q.settimeout(1)
q.sendto(b"q" * 5000, ("10.9.0.2", 53))
data, peer = d.recvfrom(9000)
d.sendto(data[::-1], peer)
check("a 5000 byte datagram and its answer", len(q.recv(9000)) == 5000)
d.close()
q.connect(("10.9.0.2", 53))
q.send(b"anyone?")
try:
    q.recv(10)
    refused = False
except ConnectionRefusedError:
    refused = True
except OSError:
    refused = False
check("port unreachable comes back as a related error", refused)

# --- the limit ---
tries = [connect(22, timeout=0.4) is not None for _ in range(4)]
check("two SSH connections an hour, then silence", tries == [True, True, False, False])

# --- replacing the rules ---
write_rules(RULES + "accept in tcp to prt 9999\n")
code, text = zfw("load", SOCK, rules_file)
check("a broken rule file is refused, with the place", code == 1 and "rules:8:18" in text)
check("and changes nothing", connect(9999) is None and fetch(web, 1000))
write_rules(RULES + "accept in tcp to port 9999\n")
check("a good one is loaded", zfw("load", SOCK, rules_file)[0] == 0)
check("the new port is open", connect(9999) is not None)
check("the old connection goes on", fetch(web, 1_000_000))

# --- a SYN flood from invented addresses ---
raw = sock(client, socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_RAW)


def ones(b):
    s = sum(struct.unpack(">%dH" % (len(b) // 2), b))
    while s >> 16:
        s = (s & 0xFFFF) + (s >> 16)
    return ~s & 0xFFFF


N = 60000
with In(server):  # keep its kernel from answering, so that every connection stays half open
    with open("/proc/sys/net/ipv4/tcp_syncookies", "w") as f:
        f.write("1")
sent = 0
start = time.time()
for i in range(N):
    src = struct.pack(">I", 0xC6330000 + i)
    dst = bytes([10, 9, 0, 2])
    tcp = struct.pack(">HHIIBBHHH", 1024 + i % 60000, 80, i, 0, 0x50, 2, 1000, 0, 0)
    pseudo = src + dst + struct.pack(">BBH", 0, 6, 20)
    tcp = tcp[:16] + struct.pack(">H", ones(pseudo + tcp)) + tcp[18:]
    ip = struct.pack(">BBHHHBBH4s4s", 0x45, 0, 40, 0, 0, 64, 6, 0, src, dst)
    try:
        raw.sendto(ip + tcp, ("10.9.0.2", 0))
        sent += 1
    except OSError:
        pass
took = time.time() - start
status = zfw("list", SOCK, "status")[1]
evicted = int(status.split(" evicted")[0].split()[-1])
print("      %d SYNs in %.1f s: %s" % (sent, took, status.splitlines()[0]))
check("the flood filled the table and was evicted from it", evicted > 10000)
check("an established connection lives through it", fetch(web, 1_000_000))
fresh = connect(80, timeout=5)
check("a new connection still gets in", fresh is not None and fetch(fresh, 1000))

# --- explain and list, on the running filter ---
code, text = zfw("explain", SOCK, "in", "zout", "tcp", "10.9.0.77:5", "10.9.0.2:23")
check("explain: refused, rule by rule", code == 1 and "verdict     drop: no rule matched" in text and text.count("destination port does not match") == 3)
print("      | " + text.strip().replace("\n", "\n      | "))
check("list shows the connection", "ESTABLISHED/ESTABLISHED" in zfw("list", SOCK, "connections")[1])
check("list shows the counters", "connections started" in zfw("list", SOCK, "rules")[1])

# --- taking a service away ---
write_rules("default in drop\naccept in icmpv6\n")
check("rules without port 80 load", zfw("load", SOCK, rules_file)[0] == 0)
web.settimeout(1)
check("its established connection is cut", not fetch(web, 100_000))

filt.terminate()
check("zfw stops when told", filt.wait(5) == 0)
for p in client, server:
    p.kill()
print("%d checks failed" % failed if failed else "all checks held")
sys.stdout.flush()
os._exit(1 if failed else 0)
