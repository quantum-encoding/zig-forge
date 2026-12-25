#!/usr/bin/env python3
"""zntp with someone on the path to its server, and with servers that point at each other.

    zig build
    sudo python3 -I tools/path_test.py <chronyd> <zig-out/bin> <new empty work dir>

Linux; root only for a raw socket on loopback, which sends the ICMP errors. chronyd has -x and
never touches this machine's clock, and zntp only runs `query`. Prints each check; exits 1 if any
fails.
"""
import os
import socket
import struct
import subprocess
import sys
import threading
import time

chronyd, bin_dir, work = map(os.path.abspath, sys.argv[1:4])
if os.listdir(work):
    raise SystemExit(f"{work} is not empty")
os.chmod(work, 0o755)
HONEST, KE, PATH = 21611, 21660, 21612
results = []
children = []


def check(name, ok, detail=""):
    results.append(bool(ok))
    print(("ok    " if ok else "FAIL  ") + name + ("" if ok else "\n" + str(detail)), flush=True)


class OnPath(threading.Thread):
    """Relays to chronyd, but first sends what `before(request)` returns, or an ICMP error."""

    def __init__(self, family, address, port):
        super().__init__(daemon=True)
        self.front = socket.socket(family, socket.SOCK_DGRAM)
        self.front.bind((address, port))
        self.raw = socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_ICMP)
        self.before = lambda request: b""
        self.icmp = False
        self.seen = 0
        self.start()

    def unreachable(self, who, length):
        """ "Port unreachable", quoting the request (RFC 792)."""
        ip = struct.pack(">BBHHHBBH4s4s", 0x45, 0, 28 + length, 0, 0, 64, 17, 0, socket.inet_aton(who[0]), socket.inet_aton("127.0.0.1"))
        body = struct.pack(">I", 0) + ip + struct.pack(">HHHH", who[1], PATH, 8 + length, 0)
        words = struct.unpack(f">{(len(body) + 4) // 2}H", b"\x03\x03\0\0" + body)
        total = sum(words)
        while total >> 16:
            total = (total & 0xFFFF) + (total >> 16)
        self.raw.sendto(b"\x03\x03" + struct.pack(">H", ~total & 0xFFFF) + body, (who[0], 0))

    def run(self):
        while True:
            request, who = self.front.recvfrom(4096)
            self.seen += 1
            if self.icmp:
                self.unreachable(who, len(request))
                time.sleep(0.05)
            forged = self.before(request)
            if forged:
                self.front.sendto(forged, who)
                time.sleep(0.05)
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as back:
                back.settimeout(1)
                back.sendto(request, ("127.0.0.1", HONEST))
                try:
                    self.front.sendto(back.recv(4096), who)
                except OSError:
                    pass


def kiss(code):
    # The request's own transmit timestamp as origin and its unique identifier: all it shows.
    return lambda q: b"\xe4\x00\x11\xe8" + bytes(8) + code + bytes(8) + q[40:48] + bytes(16) + q[48:84]


def query(name, lines, limit="6"):
    conf = f"{work}/{name}.conf"
    with open(conf, "w") as f:
        f.write("\n".join([*lines, f"trustedcerts {work}/server.pem", "driftfile none"]) + "\n")
    p = subprocess.run([f"{bin_dir}/zntp", "-c", conf, "-t", limit, "query"], capture_output=True, text=True, timeout=60)
    return p.returncode, p.stdout + p.stderr


subprocess.run(["openssl", "req", "-x509", "-newkey", "ed25519", "-nodes", "-days", "30", "-subj", "/CN=localhost", "-addext",
                "subjectAltName=DNS:localhost", "-keyout", f"{work}/server.key", "-out", f"{work}/server.pem"], check=True, capture_output=True)
with open(f"{work}/chrony.conf", "w") as f:
    f.write("\n".join(["local stratum 5", "allow 127.0.0.1", "bindaddress 127.0.0.1", f"port {HONEST}", f"ntsport {KE}",
                       f"ntsserverkey {work}/server.key", f"ntsservercert {work}/server.pem", "ntsprocesses 0", "cmdport 0", "ntsntpserver ::1",
                       "user root", f"pidfile {work}/chrony.pid"]) + "\n")
children.append(subprocess.Popen([chronyd, "-4", "-x", "-d", "-f", f"{work}/chrony.conf"], stderr=open(f"{work}/chrony.log", "w")))


try:
    for _ in range(100):
        try:
            socket.create_connection(("127.0.0.1", KE), 1).close()
            break
        except OSError:
            time.sleep(0.05)
    path = OnPath(socket.AF_INET, "127.0.0.1", PATH)
    path.icmp = True
    code, out = query("icmp", [f"server 127.0.0.1 port {PATH}"], "15")
    check("an ICMP error does not lose the answer that follows it", code == 0 and path.seen >= 3, (path.seen, out))

    # chronyd names ::1 as the server to ask, so this one is on the way to it.
    nts = f"server localhost nts ntsport {KE}"
    path = OnPath(socket.AF_INET6, "::1", HONEST)
    code, out = query("plain", [nts], "15")
    check("authenticated time through the relay", code == 0 and "1 authenticated" in out, out)
    for word in (b"NTSN", b"DENY", b"RSTR", b"RATE"):
        path.before, path.seen = kiss(word), 0
        code, out = query("kiss", [nts], "15")
        check(f"an unprotected {word.decode()} does not lose the protected answer that follows it",
              code == 0 and "1 authenticated" in out and "refuses" not in out and path.seen <= 8, (path.seen, out))
    path.before = lambda request: b""

    # Key establishment that names somebody else's server does not cost that server its vote.
    for order in (0, 1):
        lines = [nts, f"server ::1 port {HONEST}"]
        code, out = query("same", [*(lines[::-1] if order else lines), "minsources 1"], "15")
        check("one machine has one vote, that of its own name", code == 0 and "localhost is the same machine" in out
              and "1 of 2 servers agree, 0 authenticated" in out, out)
finally:
    for c in children:
        c.terminate()
        c.wait()
print(f"{sum(results)} of {len(results)} passed")
sys.exit(0 if all(results) else 1)
