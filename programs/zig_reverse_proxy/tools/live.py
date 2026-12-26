#!/usr/bin/env python3
"""A running edge-proxy with slow and greedy clients.   live.py <edge-proxy>"""
import json, resource, socket, subprocess, sys, tempfile, threading, time

resource.setrlimit(resource.RLIMIT_NOFILE, (4096, 4096))
B, D, bad = sys.argv[1], tempfile.mkdtemp(), 0
G = b"GET / HTTP/1.1\r\nHost: a\r\n\r\n"


def ok(what, cond, more=""):
    global bad
    bad += not cond; print("ok  " if cond else "FAIL", what, more, flush=True)


def backend(answer, port):
    l = socket.create_server(("127.0.0.1", port), backlog=512)
    def one(s):
        try: s.recv(1 << 20); answer(s)
        except OSError: pass
        s.close()
    def loop():
        while True: threading.Thread(target=one, args=(l.accept()[0],), daemon=True).start()
    threading.Thread(target=loop, daemon=True).start()


def drip(s):
    s.sendall(b"HTTP/1.1 200 OK\r\nX: ")
    while True: s.sendall(b"a"); time.sleep(.2)


backend(lambda s: s.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"), 7501)
backend(drip, 7502)
backend(lambda s: s.sendall(b"HTTP/1.1 200 OK\r\n\r\n" + b"x" * (15 << 20)), 7503)
backend(lambda s: s.sendall(b"HTTP/1.1 200 OK\r\nX: " + b"x" * (1 << 20)), 7504)
names = {"fast": 7501, "drip": 7502, "big": 7503, "head": 7504}
json.dump({"listen": {"addr": "127.0.0.1", "port": 7500}, "backends": {k: [{"host": "127.0.0.1", "port": v}] for k, v in names.items()},
           "routes": [{"path": "/" + k, "backend": k} for k in names if k != "fast"] + [{"path": "/", "backend": "fast"}]}, open(f"{D}/p.json", "w"))
p = subprocess.Popen([B, "-c", f"{D}/p.json"], stderr=subprocess.DEVNULL); time.sleep(.5)


def dial(src="127.0.0.1"):
    s = socket.create_connection(("127.0.0.1", 7500), source_address=(src, 0)); s.settimeout(45); return s


def ask(wire, src="127.0.0.1"):
    s = dial(src); out = b""
    try:
        s.sendall(wire)
        while (d := s.recv(1 << 20)): out += d
    except ConnectionError: pass
    s.close(); return out


stat = lambda k: int([l for l in open(f"/proc/{p.pid}/status") if k in l][0].split()[1])
cpu = lambda: sum(map(int, open(f"/proc/{p.pid}/stat").read().split()[13:15])) / 100

mine = [dial() for _ in range(200)]; time.sleep(.5)
def open_(s):
    s.setblocking(False)
    try: return s.recv(1) != b""
    except BlockingIOError: return True
    except OSError: return False
held = sum(map(open_, mine)); ok("one address holds 128 of 200 idle connections", held == 128, held)
t = time.time(); a = ask(G, "127.0.0.2"); ok("another address is served meanwhile", a.endswith(b"ok"), round(time.time() - t, 3))
slow = dial("127.0.0.3"); c0, t0 = cpu(), time.time(); n = 0; slow.settimeout(.001); end = None
slow.sendall(b"GET / HTTP/1.1\r\nHost: a\r\nX: ")
while time.time() - t0 < 40:
    try:
        slow.sendall(b"a") if n < 60000 else None; n += 1
        if slow.recv(100): end = time.time() - t0; break
    except TimeoutError: pass
    except OSError: end = time.time() - t0; break
ok("a header a byte at a time ends at the time limit", end is not None and 29 < end < 32, f"{end and round(end, 1)} s, {n} bytes, {cpu() - c0:.2f} s of processor")
time.sleep(4)
for s in mine: open_(s) and s.recv(999) if s.fileno() >= 0 else None
ok("and the idle ones are gone", sum(map(open_, mine)) == 0)
a = ask(b"GET /drip HTTP/1.1\r\nHost: a\r\n\r\n"); ok("a backend that drips: 504", a.startswith(b"HTTP/1.1 504"), a[:20])
a = ask(b"GET /head HTTP/1.1\r\nHost: a\r\n\r\n"); ok("a backend with a header of 1 MiB: 502", a.startswith(b"HTTP/1.1 502"), a[:20])

got = []
def big(i):
    try: got.append(ask(b"GET /big HTTP/1.1\r\nHost: a\r\n\r\n", f"127.0.1.{i % 4 + 1}"))
    except OSError as e: got.append(repr(e).encode())
ts = [threading.Thread(target=big, args=(i,)) for i in range(90)]
for t in ts: t.start()
for t in ts: t.join()
whole = sum(len(g) > 15 << 20 for g in got); busy = sum(g.startswith(b"HTTP/1.1 503") for g in got)
ok("90 answers of 15 MiB at once: whole or 503", whole + busy == 90 and whole > 0, f"{whole} whole, {busy} refused")
ok("memory at its most, with a budget of 512 MiB", stat("VmHWM") < 700000, f"{stat('VmHWM') >> 10} MiB")
ok("and it serves on", ask(G).endswith(b"ok"))
idle = dial(); p.terminate(); t = time.time()
try: ok("ends on SIGTERM with a client connected", p.wait(8) == 0, round(time.time() - t, 2))
except subprocess.TimeoutExpired: ok("ends on SIGTERM", False); p.kill()
sys.exit(bad != 0)
