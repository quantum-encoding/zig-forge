#!/usr/bin/env python3
"""zntp against a live chronyd with NTS, from the TLS handshake to authenticated time.

    zig build install ke-probe
    python3 -I tools/chrony_nts_query.py <chronyd> <zig-out/bin> <new empty work dir>

Everything runs unprivileged on loopback; chronyd has -x and never touches this machine's clock.
Checks that chronyd derived the same two keys zntp exported (chronyd seals them in the cookies it
hands out, under a key it writes to its dump directory), that `zntp query` gets time it calls
authenticated, and that it gets none when the certificate, the name or the port is wrong, or when
the server forgets the keys, and that answers changed on their way count for nothing. Prints each check; exits 1 if any fails.
"""
import os
import re
import socket
import subprocess
import sys
import threading
import time

chronyd, bin_dir, work = map(os.path.abspath, sys.argv[1:4])
if os.listdir(work):
    raise SystemExit(f"{work} is not empty")
zntp, probe = f"{bin_dir}/zntp", f"{bin_dir}/ke-probe"
NTP, KE = 21511, 21560
results = []


def check(name, ok, detail=""):
    results.append(bool(ok))
    print(("ok    " if ok else "FAIL  ") + name + ("" if ok else "\n" + str(detail)), flush=True)


for name, host in (("server", "localhost"), ("other", "stranger")):
    subprocess.run(["openssl", "req", "-x509", "-newkey", "ed25519", "-nodes", "-days", "30", "-subj", f"/CN={host}", "-addext",
                    f"subjectAltName=DNS:{host}", "-keyout", f"{work}/{name}.key", "-out", f"{work}/{name}.pem"], check=True, capture_output=True)
    os.chmod(f"{work}/{name}.key", 0o600)


class OnPath(threading.Thread):
    """Where chronyd sends its clients for the time: relays, and changes answers if told to.
    With `deny` it says instead that the server refuses to serve, after which zntp drops its keys."""

    def __init__(self):
        super().__init__(daemon=True)
        self.front = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
        self.front.bind(("::1", NTP))
        self.shift = 0
        self.deny = False
        self.shortest = 10**6
        self.relayed = 0
        self.start()

    def run(self):
        while True:
            request, who = self.front.recvfrom(4096)
            self.shortest = min(self.shortest, len(request))
            if self.deny:
                self.relayed += 1
                header = b"\xe4\x00\x06\xe8" + bytes(8) + b"DENY" + bytes(8) + request[40:48] + bytes(16)
                self.front.sendto(header + request[48:84], who)  # with its unique identifier
                continue
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as back:
                back.settimeout(1)
                back.sendto(request, ("127.0.0.1", NTP))
                try:
                    answer = bytearray(back.recv(4096))
                except OSError:
                    continue
            for at in (32, 40):  # receive and transmit timestamps, whole seconds
                answer[at:at + 4] = ((int.from_bytes(answer[at:at + 4], "big") + self.shift) % 2**32).to_bytes(4, "big")
            self.relayed += 1
            self.front.sendto(answer, who)


def start(*settings):
    os.makedirs(f"{work}/dump", mode=0o700, exist_ok=True)
    with open(f"{work}/chrony.conf", "w") as f:
        f.write("\n".join(["local stratum 5", "allow 127.0.0.1", "bindaddress 127.0.0.1", f"port {NTP}", f"ntsport {KE}",
                           f"ntsserverkey {work}/server.key", f"ntsservercert {work}/server.pem", "ntsprocesses 0", f"ntsdumpdir {work}/dump",
                           "ntsrotate 3600", "cmdport 0", f"pidfile {work}/chrony.{time.time_ns()}.pid", *settings]) + "\n")
    p = subprocess.Popen([chronyd, "-4", "-x", "-U", "-d", "-f", f"{work}/chrony.conf"], stderr=open(f"{work}/chrony.log", "a"))
    for _ in range(100):
        try:
            socket.create_connection(("127.0.0.1", KE), 1).close()
            return p
        except OSError:
            time.sleep(0.05)
    raise SystemExit(open(f"{work}/chrony.log").read())


def query(line, *settings, limit="4"):
    with open(f"{work}/zntp.conf", "w") as f:
        f.write("\n".join([line, "driftfile none", *settings]) + "\n")
    p = subprocess.run([zntp, "-c", f"{work}/zntp.conf", "-t", limit, "query"], capture_output=True, text=True, timeout=60)
    return p.returncode, p.stdout + p.stderr


NTS = f"server localhost nts ntsport {KE}"
TRUST = f"trustedcerts {work}/server.pem"
server = start()
try:
    made = subprocess.run([probe, "ke", "127.0.0.1", str(KE), "localhost", f"{work}/server.pem"], capture_output=True, text=True)
    c2s, s2c, cookie = made.stdout.split()
    # chronyd saves its keys when it ends.
    server.terminate()
    server.wait()
    lines = open(f"{work}/dump/ntskeys").read().split("\n")
    key = next(l.split() for l in lines[1:] if l.lower().startswith(cookie[:8]))
    opened = subprocess.run([probe, "open", key[1], key[2], cookie], capture_output=True, text=True)
    check("chronyd derived the same C2S and S2C keys", opened.stdout.split() == [c2s, s2c], (made, opened))

    server = start()
    code, out = query(NTS, TRUST, limit="15")
    m = re.search(r"by ([0-9.]+) s, error at most ([0-9.]+) s, 1 of 1 servers agree, 1 authenticated", out)
    check("zntp query gets authenticated time from chronyd", code == 0 and m and float(m[1]) < 0.1, out)
    print("      " + out.strip())

    code, out = query(NTS, f"trustedcerts {work}/other.pem")
    check("no time from an untrusted certificate", code == 3 and "UnknownCa" in out and "agree," not in out, out)
    code, out = query(f"server 127.0.0.1 nts ntsport {KE}", TRUST)
    check("no time under a name the certificate does not have", code == 3 and "CertificateNameMismatch" in out, out)
    code, out = query(f"server localhost nts ntsport {KE + 1}", TRUST)
    check("no time, and no plain NTP instead, without key establishment", code == 3 and "ConnectionFailed" in out, out)

    server.terminate()
    server.wait()
    server = start("ntsntpserver ::1")
    path = OnPath()
    code, out = query(NTS, TRUST, limit="15")
    check("the server chronyd names is asked instead", code == 0 and "1 authenticated" in out and path.relayed >= 3, (out, path.relayed))
    path.shift, path.relayed = 100, 0
    code, out = query(NTS, TRUST, limit="8")
    check("no time from answers changed on their way", code == 3 and path.relayed >= 3 and "agree," not in out, (out, path.relayed))

    path.shift, path.relayed, path.deny = 0, 0, True
    with open(f"{work}/zntp.conf", "w") as f:
        f.write("\n".join([NTS, TRUST, "driftfile none"]) + "\n")
    p = subprocess.Popen([zntp, "-c", f"{work}/zntp.conf", "-t", "75", "query"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    while path.relayed == 0 and p.poll() is None:
        time.sleep(0.01)
    server.kill()
    server.wait()
    time.sleep(25)
    path.deny = False
    server = start("ntsntpserver ::1")
    out = p.communicate(timeout=90)[0]
    check("time again after the server was away for a while", p.returncode == 0 and "1 authenticated" in out, out)
    check("no request in the clear, also without keys", path.shortest > 48, path.shortest)
    server.terminate()
    server.wait()
    server = start()

    # Requests of the first burst are spaced by two seconds; swap the server's keys after the second.
    with open(f"{work}/zntp.conf", "w") as f:
        f.write("\n".join([NTS, TRUST, "driftfile none"]) + "\n")
    p = subprocess.Popen([zntp, "-c", f"{work}/zntp.conf", "-t", "40", "query"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    time.sleep(3)
    server.kill()
    server.wait()
    os.rename(f"{work}/dump/ntskeys", f"{work}/dump/ntskeys.old") if os.path.exists(f"{work}/dump/ntskeys") else None
    before = open(f"{work}/chrony.log").read()
    server = start()
    out = p.communicate(timeout=60)[0]
    check("new keys after the server lost the old ones (NTS NAK)", p.returncode == 0 and "1 authenticated" in out, out + before[-500:])
finally:
    server.terminate()
    server.wait()
print(f"{sum(results)} of {len(results)} passed")
sys.exit(0 if all(results) else 1)
