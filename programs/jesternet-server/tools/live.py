#!/usr/bin/env python3
"""A running jesternet-server, attacked.   live.py <jesternet-server> <seconds> [seed] [port]     needs nginx and h11

The log it starts with is written here, by a second implementation of the format.
"""
import atexit, hashlib, json, os, random, signal, socket, struct, subprocess, sys, tempfile, time, zlib
import h11

B, SECONDS, SEED = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]) if len(sys.argv) > 3 else 1
D = tempfile.mkdtemp(); os.chmod(D, 0o755); bad = 0; P = int(sys.argv[4]) if len(sys.argv) > 4 else 7600
TOKEN = b"jnpat_jak_d4554b81_" + b"75abc1df" * 8
GONE = b"jnpat_jak_d4554b82_" + b"75abc1df" * 8


def ok(what, cond, more=""):
    global bad
    bad += not cond; print("ok  " if cond else "FAIL", what, more, flush=True)


text = lambda s: struct.pack("<H", len(s)) + s
entry = lambda op, p: struct.pack("<BII", op, len(p), zlib.crc32(p)) + p
token = lambda raw, until=0: entry(0x17, b"\1" + text(b"jak_d4554b81") + text(b"jak") + hashlib.sha256(raw).digest() + text(b"l") + b"\3" + struct.pack("<qqq", 1, 0, until) + text(b"*") + b"\0")
event = lambda n: entry(0x14, b"\1\1" + text(b"jak/x") + text(b"event %d" % n) + text(b'{"n":%d}' % n) + struct.pack("<q", 1779369255678))
OLD = b"jnpat_jak_d4554b83_" + b"75abc1df" * 8
LOG = b"WAL1" + struct.pack("<I", 1) + token(TOKEN) + token(GONE) + entry(0x18, hashlib.sha256(GONE).digest()) + token(OLD, 5) + b"".join(map(event, range(70)))


def start(log=None, *more):
    os.makedirs(D + "/d", exist_ok=True)
    if log is not None: open(D + "/d/wal.log", "wb").write(log)
    p = subprocess.Popen([B, "--host", "127.0.0.1", "--port", str(P), "--data-dir", D + "/d", *more], stderr=open(D + "/err", "wb"))
    atexit.register(p.kill)
    for _ in range(100):
        time.sleep(.02)
        if p.poll() is not None: return p
        try: socket.create_connection(("127.0.0.1", P)).close(); return p
        except OSError: pass


def ask(wire, port=P, wait=15):
    s = socket.create_connection(("127.0.0.1", port)); s.settimeout(wait); out = b""
    try:
        s.sendall(wire)
        while (d := s.recv(1 << 16)): out += d
    except ConnectionError: pass
    s.close(); return out


def get(path, raw=TOKEN, method=b"GET", body=b""):
    a = ask(method + b" " + path + b" HTTP/1.1\r\nHost: a\r\nConnection: close\r\nAuthorization: Bearer " + raw + (b"\r\nContent-Length: %d" % len(body) if body else b"") + b"\r\n\r\n" + body)
    return int(a[9:12]), a.split(b"\r\n\r\n", 1)[1]


p = start(LOG)
if p is None or p.poll() is not None: sys.exit(f"port {P} is taken")
code, body = get(b"/api/notifications/recent?limit=50"); rows = json.loads(body)
ok("the log is read: 50 newest events of 70", code == 200 and [r["data"]["n"] for r in rows] == list(range(69, 19, -1)))
ok("a revoked, an expired and an unknown token: 401", {get(b"/api/notifications/recent", t)[0] for t in (GONE, OLD, TOKEN[:-1] + b"0")} == {401})
ok("seen up to a number that is not there yet", get(b"/api/notifications/seen", method=b"POST", body=b'{"upTo": 18446744073709551615}')[0] == 204)
q = subprocess.run([B, "--host", "127.0.0.1", "--port", str(P + 9), "--data-dir", D + "/d"], stderr=subprocess.PIPE, timeout=5)
ok("a second server on the same log ends", q.returncode == 1, q.stderr.strip()[:60])
q = subprocess.run([B, "--host", "127.0.0.1", "--port", str(P), "--data-dir", D + "/d2"], stderr=subprocess.PIPE, timeout=5)
ok("a second server on the same port", q.returncode == 1, q.stderr.strip()[-60:])
q = subprocess.run([B, "--host", "localhos", "--data-dir", D + "/d3"], stderr=subprocess.PIPE, timeout=5); ok("a host that is no address", q.returncode == 2)
p.kill(); p.wait(); size = os.path.getsize(D + "/d/wal.log")
open(D + "/d/wal.log", "ab").write(event(70)[:-1] + b"")
p = start()
ok("after kill -9 and half an entry: seen is kept, the half is cut off", all(r["seen"] for r in json.loads(get(b"/api/notifications/recent")[1])) and os.path.getsize(D + "/d/wal.log") == size)
p.kill(); p.wait()
hurt = bytearray(LOG); hurt[8 + len(token(TOKEN)) + len(token(GONE)) + 20] ^= 1
p = start(bytes(hurt)); ok("a damaged revocation: no start, and the file as it was", p.poll() == 1 and open(D + "/d/wal.log", "rb").read() == hurt)
if p.poll() is None: p.kill()

p = start(LOG); held = [socket.create_connection(("127.0.0.1", P)) for _ in range(64)]; t = time.time(); a = b""
while time.time() - t < 20 and not a:
    try: a = ask(b"GET /healthz HTTP/1.0\r\n\r\n")
    except OSError: pass
    time.sleep(.2)
ok("64 silent connections are gone after 10 s", a.endswith(b"ok\n") and 9 < time.time() - t < 12, round(time.time() - t, 1))
s = socket.create_connection(("127.0.0.1", P)); s.sendall(b"POST /api/notifications/seen HTTP/1.1\r\nHost: a\r\nAuthorization: Bearer " + TOKEN + b"\r\nContent-Length: 200\r\n\r\n"); t = time.time()
try:
    while time.time() - t < 40:
        s.settimeout(.5)
        try:
            s.sendall(b" ")
            if s.recv(100) == b"": break
        except TimeoutError: pass
except OSError: pass
ok("a body a byte at a time ends after 30 s", 29 < time.time() - t < 33, round(time.time() - t, 1))
rss = lambda: int([l for l in open(f"/proc/{p.pid}/status") if "VmRSS" in l][0].split()[1])
def burst(n):
    for _ in range(n): ask(b"GET /healthz HTTP/1.0\r\n\r\n")
burst(500); r0 = rss(); burst(5000); ok("5000 connections leave no memory behind", rss() - r0 < 1000, f"{r0} to {rss()} KiB")
s = socket.create_connection(("127.0.0.1", P)); time.sleep(.3); t = time.time(); p.terminate(); p.wait(10); ok("ends on SIGTERM with a client connected", p.returncode == 0 and time.time() - t < 2, round(time.time() - t, 2))

# Requests in pieces, through nginx and straight, with h11 as the partner.
open(D + "/n", "w").write(f"daemon off; pid {D}/p; error_log {D}/e; events {{}} http {{ access_log off; client_body_temp_path {D}/b; upstream u {{ server 127.0.0.1:{P}; keepalive 1; }} server {{ listen 127.0.0.1:{P + 1}; location / {{ proxy_pass http://u; proxy_http_version 1.1; proxy_set_header Connection \"\"; }} }} }}")
p = start(LOG); n = subprocess.Popen(["/usr/sbin/nginx", "-c", D + "/n"], stderr=subprocess.DEVNULL); atexit.register(n.terminate); time.sleep(.5)
r = random.Random(SEED); CLEAN = b"GET /healthz HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n"


def make():
    body = r.choice([b"", b"", b"x", b"GET /api/tokens HTTP/1.1\r\nHost: a\r\n\r\n", b'{"upTo": 3}', b" " * 300])
    head = [r.choice([b"GET", b"POST", b"DELETE", b"OPTIONS", b"HEAD", b"PUT", b"PATCH", b"get", b"FOO"]) + b" " + r.choice([b"/", b"/healthz", b"/api/tokens", b"/api/notifications/seen", b"/api/notifications/recent", b"/a b", b"*", b"http://a/"]) + r.choice([b" HTTP/1.1"] * 9 + [b" HTTP/1.0", b" HTTP/1.2", b""])]
    lines = [b"Host: a", b"Authorization: Bearer " + TOKEN]
    how = r.randrange(4)
    if how == 1: lines.append(b"Content-Length: %d" % len(body))
    if how == 2: lines.append(b"Transfer-Encoding: chunked"); body = b"".join(b"%x\r\n%s\r\n" % (len(c), c) for c in (body[:5], body[5:]) if c) + b"0\r\n\r\n"
    if how == 3: body = b""
    odd = [b"Content-Length: 0", b"Content-Length: 5", b"Content-Length : 5", b"Content-Length: +5", b"Transfer-Encoding: chunked", b"Transfer-Encoding : chunked", b"Transfer-Encoding: x", b"Transfer-Encoding: chunked, identity", b"Expect: 100-continue", b"Expect: x", b"Host: b", b" folded", b"X\rContent-Length: 5", b"X: a\nContent-Length: 5", b"noc", b"Connection: close", b"Connection: keep-alive", b"Content-Encoding: gzip"]
    for _ in range(r.choice([0, 0, 1, 1, 2])): lines.insert(r.randrange(len(lines) + 1), r.choice(odd))
    return b"\r\n".join(head + lines) + b"\r\n\r\n" + body


def requests(wire):
    """How many requests h11 finds in it, and how many before the first it refuses."""
    c = h11.Connection(h11.SERVER); c.receive_data(wire); k = 0
    while True:
        try: e = c.next_event()
        except h11.RemoteProtocolError: return k
        if isinstance(e, h11.EndOfMessage):
            k += 1
            if c.their_state is not h11.DONE: return k
            try: c.send(h11.Response(status_code=200, headers=[("Content-Length", "0")])); c.send(h11.EndOfMessage()); c.start_next_cycle()
            except h11.LocalProtocolError: return k
        elif e in (h11.NEED_DATA, h11.PAUSED) or isinstance(e, h11.ConnectionClosed): return k


def answers(raw):
    k = 0
    while raw.startswith(b"HTTP/1.1 "):
        head, _, raw = raw.partition(b"\r\n\r\n")
        if head[9:12] == b"100": continue
        k += 1; m = [l for l in head.lower().split(b"\r\n") if l.startswith(b"content-length:")]
        size = int(m[0][15:]) if m else 0; raw = raw if raw.startswith(b"HTTP/1.1 ") or not size else raw[size:]
    return k


end = time.time() + SECONDS; straight = through = two = wrong = 0
while time.time() < end and wrong < 5:
    wire = make(); straight += 1
    try: a = answers(ask(wire + CLEAN))
    except TimeoutError: wrong += 1; print("WRONG straight: no end", wire); continue
    want = requests(wire + CLEAN); two += a == 2
    # One more than h11 takes is the refusal.
    if a > want + 1 or (a == 2 and want < 2 and not ask(wire + CLEAN).count(b" 400 ")): wrong += 1; print("WRONG straight", a, want, wire)
    # nginx waits for a body that is shorter than it was said to be.
    try: ask(wire, P + 1, .05)
    except TimeoutError: pass
    b = ask(CLEAN, P + 1); through += 1
    if not b.endswith(b"\r\n\r\nok\n"): wrong += 1; print("WRONG through nginx", b[:200], wire)
ok("no body becomes a request", wrong == 0 and two > 0, f"{straight} straight, {two} with the clean one answered as well; {through} through nginx")
ok("and it runs", p.poll() is None); n.terminate(); p.terminate()
sys.exit(bad != 0)
