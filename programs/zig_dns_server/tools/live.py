#!/usr/bin/env python3
"""A running dns-server, attacked over its sockets.   live.py <dns-server> <zone file of example.com>"""
import resource, socket, struct, subprocess, sys, time
import dns.message, dns.flags, dns.query

resource.setrlimit(resource.RLIMIT_NOFILE, (4096, 4096))
PORT, H = 25353, "127.0.0.1"
p = subprocess.Popen([sys.argv[1], "-b", H, "-p", str(PORT), "-z", sys.argv[2]], stderr=subprocess.DEVNULL)
bad = 0


def ok(what, cond, more=""):
    global bad
    bad += not cond
    print("ok  " if cond else "FAIL", what, more, flush=True)


def udp(wire, wait=.5):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(wait); s.sendto(wire, (H, PORT))
    try: return s.recv(65535)
    except TimeoutError: return None


def tcp(src=H):
    s = socket.create_connection((H, PORT), source_address=(src, 0)); s.settimeout(20); return s


def alive(): return udp(Q) is not None and p.poll() is None


name = lambda s: b"".join(bytes([len(l)]) + l.encode() for l in s.split(".") if l) + b"\0"
q = lambda n, t, fl=0x100, ar=0, extra=b"": struct.pack(">6H", 7, fl, 1, 0, 0, ar) + name(n) + struct.pack(">HH", t, 1) + extra
Q = q("www.example.com", 1)
F = struct.pack(">H", len(Q)) + Q
time.sleep(.5)

long = (b"\x3f" + b"a" * 63) * 3 + b"\x3d" + b"a" * 61 + b"\0"
ptr = struct.pack(">H", 0xC000 | len(Q))
for what, kind, data in (("SOA", 6, ptr + ptr + b"\0" * 20), ("MX", 15, b"\0\x0a" + ptr)):
    udp(q("www.example.com", 1, ar=2, extra=long + struct.pack(">HHIH", 16, 1, 0, 0) + b"\0" + struct.pack(">HHIH", kind, 1, 0, len(data)) + data))
    ok(f"long names in an {what}, and it still answers", alive())
ok("an answer gets no answer", udp(q("www.example.com", 1, 0x8100)) is None)
ok("an empty and an 11-byte packet get none", udp(b"") is None and udp(Q[:11]) is None)

# RFC 7766: many at once on one connection.
s = tcp(); s.sendall(F * 200); s.shutdown(socket.SHUT_WR); got = b""
while (d := s.recv(65536)): got += d
n = 0
while got: got = got[2 + struct.unpack(">H", got[:2])[0]:]; n += 1
ok("200 queries sent at once over TCP", n == 200, n)

# One client, and many, that hold what they can get.
mine = [tcp() for _ in range(60)]; time.sleep(.3)
def open_(s):
    s.setblocking(False)
    try: return s.recv(1) != b""
    except BlockingIOError: return True
    except OSError: return False
held = sum(map(open_, mine)); ok("one address holds 32 of 60 connections", held == 32, held)
other = tcp("127.0.0.2"); other.sendall(F); ok("another address is served meanwhile", len(other.recv(999)) > 12)
ok("UDP is served meanwhile", alive())
end = time.time() + 14; at = 0
slow = tcp("127.0.0.3"); began = time.time(); closed = None
while time.time() < end:
    try:
        slow.send(F[at % len(F):][:1]) if at < 20 else None; at += 1
        slow.settimeout(.6)
        if slow.recv(1) == b"": closed = time.time() - began; break
    except TimeoutError: pass
    except OSError: closed = time.time() - began; break
ok("a byte at a time is cut off by the time limit", closed is not None and closed < 12, closed and round(closed, 1))
ok("and the idle ones are gone", sum(map(open_, mine)) == 0)

time.sleep(1.1)
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(.5); s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1 << 21)
big = q("example.com", 16, ar=1, extra=b"\0" + struct.pack(">HHIH", 41, 4096, 0, 0)); began = time.time(); sent = out = whole = 0
while time.time() - began < 3:
    s.sendto(big, (H, PORT)); sent += len(big); time.sleep(.0002)
try:
    while True: a = s.recv(9999); out += len(a); whole += not a[2] & 2
except TimeoutError: pass
ok("3 s of a flood from one network: at most 400 whole answers", 0 < whole <= 400, f"{whole} whole, {sent} bytes in, {out} out")
rss = [l for l in open(f"/proc/{p.pid}/status") if "VmHWM" in l][0].split()[1]
ok("memory at its most", int(rss) < 100000, rss + " kB")
p.terminate()
try: ok("ends on SIGTERM", p.wait(5) == 0)
except subprocess.TimeoutExpired: ok("ends on SIGTERM", False); p.kill()
sys.exit(bad != 0)
