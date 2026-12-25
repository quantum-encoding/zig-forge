#!/usr/bin/env python3
"""Record NTS exchanges with chronyd for src/nts_tests.zig.

    zig build nts-probe
    python3 -I tools/chrony_nts.py <chronyd> <nts-probe> <new empty work dir> > vectors/chrony_nts.txt

Everything runs unprivileged on loopback with throwaway certificate and keys; chronyd has -x and
never touches this machine's clock. A chronyd client establishes keys with a chronyd server and
dumps them; nts-probe builds zntp's request from them, and the server's answers are recorded:

  ke        <request> <response>      zntp's key establishment request, over Python's TLS 1.3
  ke-error  <request> <response>      the same with an unknown critical record in it
  keys      <c2s> <s2c> <cookie>      what the chronyd client negotiated
  ntp       <held> <request> <answer> a request made while still holding that many cookies
  nak       <request> <answer>        a request whose authenticator was changed
"""
import glob
import os
import socket
import ssl
import subprocess
import sys
import time

chronyd, probe, work = map(os.path.abspath, sys.argv[1:4])
if os.listdir(work):
    raise SystemExit(f"{work} is not empty")
NTP, KE = 21411, 21460
REQUEST = bytes.fromhex("80010002000080040002000f80000000")
UNKNOWN = bytes.fromhex("80010002000080040002000fbfff000080000000")

subprocess.run(["openssl", "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", "-nodes", "-days", "30",
                "-subj", "/CN=localhost", "-addext", "subjectAltName=DNS:localhost", "-keyout", f"{work}/key.pem",
                "-out", f"{work}/cert.pem"], check=True, capture_output=True)
os.chmod(f"{work}/key.pem", 0o600)
os.makedirs(f"{work}/dump", mode=0o700)


def start(name, lines):
    with open(f"{work}/{name}.conf", "w") as f:
        f.write("\n".join(lines + ["cmdport 0", f"pidfile {work}/{name}.pid"]) + "\n")
    return subprocess.Popen([chronyd, "-4", "-x", "-U", "-d", "-t", "20", "-f", f"{work}/{name}.conf"],
                            stderr=open(f"{work}/{name}.log", "w"))


def ke(message):
    context = ssl.create_default_context(cafile=f"{work}/cert.pem")
    context.minimum_version = ssl.TLSVersion.TLSv1_3
    context.set_alpn_protocols(["ntske/1"])
    with socket.create_connection(("127.0.0.1", KE), 5) as raw, context.wrap_socket(raw, server_hostname="localhost") as s:
        if s.selected_alpn_protocol() != "ntske/1":
            raise SystemExit("ALPN not accepted")
        s.sendall(message)
        out = b""
        while not out.endswith(bytes.fromhex("80000000")):
            part = s.recv(65536)
            if not part:
                break
            out += part
        return out


def ask(message):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(2)
    s.sendto(message, ("127.0.0.1", NTP))
    return s.recv(2048)


server = start("server", ["local stratum 5", "allow 127.0.0.1", "bindaddress 127.0.0.1", f"port {NTP}", f"ntsport {KE}",
                          f"ntsserverkey {work}/key.pem", f"ntsservercert {work}/cert.pem", "ntsprocesses 0"])
time.sleep(1)
client = start("client", [f"server localhost nts iburst ntsport {KE}", "port 0", "ntsaeads 15",
                          f"ntstrustedcerts {work}/cert.pem", f"ntsdumpdir {work}/dump"])
try:
    # The client writes its keys when it ends; it logs the port once it has them.
    for _ in range(100):
        if "changed port" in open(f"{work}/client.log").read():
            break
        time.sleep(0.1)
    client.terminate()
    client.wait()
    files = glob.glob(f"{work}/dump/*.nts")
    if not files:
        raise SystemExit("chronyd client got no keys, see " + work)
    lines = open(files[0]).read().split("\n")
    _, algorithm, s2c, c2s = lines[4].split()
    assert algorithm == "15"
    cookie = lines[5]
    version = subprocess.run([chronyd, "--version"], capture_output=True, text=True).stdout.split("(+")[0].strip()
    print(f"# {version}; recorded by tools/chrony_nts.py. The keys are throwaway.")
    print("ke", REQUEST.hex(), ke(REQUEST).hex())
    print("ke-error", UNKNOWN.hex(), ke(UNKNOWN).hex())
    print("keys", c2s, s2c, cookie)
    for held in (7, 5, 0):
        message = subprocess.run([probe, c2s, cookie, str(held)], check=True, capture_output=True, text=True).stdout.strip()
        print("ntp", held, message, ask(bytes.fromhex(message)).hex())
    changed = bytearray.fromhex(message)
    changed[-1] ^= 1
    print("nak", changed.hex(), ask(bytes(changed)).hex())
finally:
    for p in (client, server):
        p.terminate()
        p.wait()
