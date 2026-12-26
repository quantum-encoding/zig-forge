#!/usr/bin/env python3
"""What edge-proxy makes of a request, against h11's reading of both sides.

  h11_partner.py <edge-proxy> <seconds> [seed]     needs h11

What the proxy writes has to be one request for h11, with nothing left over. Where h11 takes what
the client wrote, its method, target, own headers and body have to be the same.
"""
import collections, json, os, random, socket, subprocess, sys, tempfile, threading, time
import h11
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import requests as gen

B, SECONDS, SEED = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]) if len(sys.argv) > 3 else 1
D = tempfile.mkdtemp(); P = 7400 + SEED % 100 * 2
got = []


def backend():
    l = socket.create_server(("127.0.0.1", P + 1))
    while True:
        s, _ = l.accept(); s.settimeout(.02); data = b""
        # As much as comes, not as much as it says.
        try:
            while (d := s.recv(1 << 20)): data += d
        except TimeoutError: pass
        got.append(data); s.sendall(b"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"); s.close()


def read(wire):
    c = h11.Connection(h11.SERVER, max_incomplete_event_size=1 << 20); c.receive_data(wire); head, body = None, b""
    while True:
        e = c.next_event()
        if e is h11.NEED_DATA: raise h11.RemoteProtocolError("cut")
        if isinstance(e, h11.Request): head = e
        elif isinstance(e, h11.Data): body += e.data
        elif isinstance(e, h11.EndOfMessage): return head, body, c.trailing_data[0]


json.dump({"listen": {"addr": "127.0.0.1", "port": P}, "backends": {"a": [{"host": "127.0.0.1", "port": P + 1}]}, "routes": [{"path": "/", "backend": "a"}, {"path": "*", "backend": "a"}]}, open(f"{D}/p.json", "w"))
threading.Thread(target=backend, daemon=True).start()
p = subprocess.Popen([B, "-c", f"{D}/p.json"], stderr=subprocess.DEVNULL); time.sleep(.5)
r = random.Random(SEED); seen = collections.Counter(); bad = n = 0; end = time.time() + SECONDS
try:
    while time.time() < end and bad < 5:
        n += 1; wire = gen.make(r, n); got.clear()
        s = socket.create_connection(("127.0.0.1", P)); s.settimeout(10); a = b""
        try:
            s.sendall(wire); s.shutdown(socket.SHUT_WR)
            while (d := s.recv(65536)): a += d
        except ConnectionError: pass
        s.close()
        try: want = read(wire)
        except (h11.RemoteProtocolError, UnicodeError): want = None
        why = None
        if len(got) > 1: why = "two connections"
        elif not got:
            seen["both refuse" if want is None else "only the proxy refuses: " + a[9:12].decode()] += 1
            continue
        else:
            try: head, body, rest = read(got[0])
            except h11.RemoteProtocolError as e: why = f"h11 refuses what the proxy wrote: {e}"
            else:
                names = [k for k, _ in head.headers]
                if rest or names.count(b"host") != 1 or b"transfer-encoding" in names or names.count(b"content-length") > 1: why = "more than one reading"
                elif want is None: seen["only the proxy takes"] += 1; seen["  " + (wire if len(wire) < 200 else b"long").decode("latin1").__repr__()] += 0
                else:
                    own = lambda h: [(k, v) for k, v in h.headers if k in (b"x-n", b"x")]
                    target = want[0].target[len(b"http://b"):] if want[0].target.startswith(b"http://b") else want[0].target
                    if (head.method, head.target, own(head), body) != (want[0].method, target, own(want[0]), want[1]): why = "another reading than h11's"
                    else: seen["the same"] += 1
        if why: bad += 1; print("WRONG", why, wire, got, sep="\n  ")
finally: p.terminate()
print(n, "requests")
for k, v in seen.most_common(): print(f"  {v} {k}")
sys.exit(bad != 0)
