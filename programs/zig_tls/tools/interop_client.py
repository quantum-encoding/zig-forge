#!/usr/bin/env python3
"""zig_tls's client against other people's TLS servers, on loopback.

    zig build && python3 -I tools/interop_client.py <work-dir>

Drives zig-out/bin/zig-tls-client against OpenSSL's s_server, Go's crypto/tls and Python's ssl
with a small PKI made by `openssl` in <work-dir>: RSA, P-256, P-384 and Ed25519 servers, HelloRetryRequest,
ALPN, exported keys compared with the server's own, key updates, and servers that must be refused.
Prints every case and the count; exits 1 if any fails.
"""
import concurrent.futures
import os
import re
import socket
import ssl
import subprocess
import sys
import threading
import time

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CLIENT = os.path.join(HERE, "zig-out", "bin", "zig-tls-client")
WORK = os.path.abspath(sys.argv[1])
os.makedirs(WORK, exist_ok=True)
SUITES = {"aes128": "TLS_AES_128_GCM_SHA256", "aes256": "TLS_AES_256_GCM_SHA384", "chacha20": "TLS_CHACHA20_POLY1305_SHA256"}
LABEL = "EXPORTER-network-time-security"
results = []


def sh(*cmd, timeout=20):
    p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, timeout=timeout, cwd=WORK)
    return p.returncode, p.stdout.decode("utf-8", "replace")


def need(*cmd):
    code, out = sh(*cmd)
    if code:
        sys.exit(" ".join(cmd) + "\n" + out)


def check(name, ok, detail=""):
    results.append(bool(ok))
    print("%s  %s%s" % ("ok  " if ok else "FAIL", name, "" if ok else "\n" + detail[-1500:]), flush=True)


KEYS = {
    "rsa": ("RSA", "rsa_keygen_bits:2048"),
    "p256": ("EC", "ec_paramgen_curve:P-256"),
    "p384": ("EC", "ec_paramgen_curve:P-384"),
    "ed25519": ("ED25519", None),
}


def make_key(name, kind):
    alg, opt = KEYS[kind]
    need("openssl", "genpkey", "-algorithm", alg, *(["-pkeyopt", opt] if opt else []), "-out", name + ".key")


def issue(name, kind, ca, *ext, start="20250101000000Z", end="20400101000000Z"):
    make_key(name, kind)
    with open(os.path.join(WORK, name + ".ext"), "w") as f:
        f.write("[x]\n" + "\n".join(ext) + "\n")
    need("openssl", "req", "-new", "-key", name + ".key", "-subj", "/CN=" + name, "-out", name + ".csr")
    signer = ["-key", name + ".key"] if ca is None else ["-CA", ca + ".pem", "-CAkey", ca + ".key"]
    need("openssl", "x509", "-req", "-in", name + ".csr", *signer, "-not_before", start, "-not_after", end,
         "-extfile", name + ".ext", "-extensions", "x", "-out", name + ".pem")


CA = "basicConstraints=critical,CA:TRUE"
SAN = "subjectAltName=DNS:srv.test,DNS:localhost"
issue("root", "rsa", None, CA)
issue("stranger", "p256", None, CA)
issue("mid", "p384", "root", CA)
for kind in KEYS:
    issue("srv-" + kind, kind, "mid", SAN)
issue("srv-expired", "p256", "mid", SAN, end="20250601000000Z")
issue("srv-stranger", "p256", "stranger", SAN)
issue("srv-self", "p256", None, SAN)


def port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def wait_for(p):
    for _ in range(100):
        try:
            socket.create_connection(("127.0.0.1", p), 1).close()
            return
        except OSError:
            time.sleep(0.05)


class OpenSSL:
    def __init__(self, cert, *args, chain="mid"):
        self.port = port()
        self.log = open(os.path.join(WORK, "s_server.%d.log" % self.port), "w+")
        self.p = subprocess.Popen(["openssl", "s_server", "-accept", "127.0.0.1:%d" % self.port, "-cert", cert + ".pem", "-key", cert + ".key",
                                   *(["-cert_chain", chain + ".pem"] if chain else []), "-keymatexport", LABEL, "-keymatexportlen", "32", *args],
                                  cwd=WORK, stdin=subprocess.PIPE, stdout=self.log, stderr=self.log)
        wait_for(self.port)

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.p.terminate()
        self.p.wait()
        self.log.close()

    def text(self):
        self.log.flush()
        return open(self.log.name, errors="replace").read()


def client(p, name="srv.test", *args, roots="root.pem"):
    return sh(CLIENT, "127.0.0.1", str(p), name, roots, *args)[1]


def openssl_cases():
    for kind in KEYS:
        with OpenSSL("srv-" + kind, "-www") as s:
            out = client(s.port, "srv.test", "--export", LABEL, "--send", "GET / HTTP/1.0")
            check("openssl server with a %s certificate, two-step chain" % kind, out.startswith("ok ") and "200 ok" in out and "closed" in out, out)
    with OpenSSL("srv-p256") as s:
        c = subprocess.Popen([CLIENT, "127.0.0.1", str(s.port), "srv.test", "root.pem", "--export", LABEL], cwd=WORK, stdout=subprocess.PIPE)
        time.sleep(1)
        s.p.stdin.write(b"Q\n")
        s.p.stdin.flush()
        out = c.communicate(timeout=20)[0].decode()
        ours = re.search(r"exported ([0-9a-f]{64})", out)
        theirs = re.search(r"Keying material: ([0-9A-F]{64})", s.text())
        check("openssl exports the same key", ours and theirs and ours[1].upper() == theirs[1], out + s.text())
    for suite, full in SUITES.items():
        for group in ("X25519", "P-256", "P-384"):
            with OpenSSL("srv-p256", "-www", "-ciphersuites", full, "-groups", group) as s:
                out = client(s.port, "srv.test", "--send", "GET / HTTP/1.0")
                check("openssl %s %s%s" % (suite, group, "" if group == "X25519" else ", after a HelloRetryRequest"),
                      "retried=%s" % str(group != "X25519").lower() in out and "200 ok" in out, out)
    with OpenSSL("srv-p256", "-www", "-alpn", "h2,ntske/1") as s:
        out = client(s.port, "srv.test", "--alpn", "ntske/1", "--send", "GET / HTTP/1.0")
        check("openssl ALPN", "alpn=ntske/1" in out, out)
        out = client(s.port, "srv.test", "--alpn", "other")
        check("openssl ALPN mismatch: the server's alert 120", "error PeerAlert alert 120" in out, out)
    with OpenSSL("srv-p256", "-www") as s:
        out = client(s.port, "srv.test", "--alpn", "ntske/1")
        check("openssl without ALPN is refused", "error NoApplicationProtocol" in out, out)
        out = client(s.port, "wrong.test")
        check("wrong name refused", "error CertificateNameMismatch" in out, out)
        out = client(s.port, "srv.test", roots="stranger.pem")
        check("unknown root refused", "error UnknownCa" in out, out)
        out = client(s.port, "srv.test", "--now", "2500000000")
        check("refused by a clock past the certificate", "error CertificateExpired" in out, out)
    with OpenSSL("srv-expired") as s:
        check("expired certificate refused", "error CertificateExpired" in client(s.port))
    with OpenSSL("srv-stranger", chain=None) as s:
        check("untrusted issuer refused", "error UnknownCa" in client(s.port))
    with OpenSSL("srv-self", chain=None) as s:
        check("self-signed certificate refused", "error UnknownCa" in client(s.port))
        check("and accepted as its own root", client(s.port, "srv.test", "--send", "Q", roots="srv-self.pem").startswith("ok "))
    with OpenSSL("srv-p256", chain=None) as s:
        check("missing intermediate refused", "error UnknownCa" in client(s.port))
    with OpenSSL("srv-p256", "-tls1_2") as s:
        out = client(s.port)
        check("TLS 1.2 server: no connection", "error PeerAlert alert 70" in out, out)
    with OpenSSL("srv-p256", "-www", "-verify", "1") as s:
        out = client(s.port, "srv.test", "--send", "GET / HTTP/1.0")
        check("openssl asks for a client certificate and gets none", "200 ok" in out, out)


def python_cases():
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(os.path.join(WORK, "bundle-ed.pem"), os.path.join(WORK, "srv-ed25519.key"))
    ctx.set_alpn_protocols(["h2"])
    updates = []
    ctx._msg_callback = lambda _c, direction, _v, _t, kind, _d: updates.append(direction) if getattr(kind, "name", "") == "KEY_UPDATE" else None
    with socket.create_server(("127.0.0.1", 0)) as listener:
        big = os.urandom(300_000)
        problems = []

        def serve():
            try:
                raw, _ = listener.accept()
                with ctx.wrap_socket(raw, server_side=True) as t:
                    got = b""
                    while not got.endswith(b"\r\n\r\n"):
                        got += t.recv(1000)
                    t.sendall(got[:5].hex().encode() + b"|" + big.hex().encode())
                    t.unwrap()
            except OSError as e:
                problems.append(repr(e))

        thread = threading.Thread(target=serve)
        thread.start()
        out = client(listener.getsockname()[1], "srv.test", "--alpn", "h2", "--key-update", "--send", "hello")
        thread.join(20)
        check("python: key updates both ways, 600 kB received, clean close",
              b"hello".hex() + "|" + big.hex() + "\nclosed" in out and "read" in updates and "write" in updates and not problems, out[:300] + str(updates) + str(problems))


GO = r"""package main

import (
	"crypto/tls"
	"fmt"
	"io"
	"net"
	"os"
)

func main() {
	cert, err := tls.LoadX509KeyPair(os.Args[1], os.Args[2])
	if err != nil {
		panic(err)
	}
	cfg := &tls.Config{Certificates: []tls.Certificate{cert}, MinVersion: tls.VersionTLS13, NextProtos: []string{"h2"}}
	if os.Args[3] == "p384" {
		cfg.CurvePreferences = []tls.CurveID{tls.CurveP384}
	}
	l, _ := net.Listen("tcp", "127.0.0.1:0")
	fmt.Println(l.Addr().(*net.TCPAddr).Port)
	raw, _ := l.Accept()
	c := tls.Server(raw, cfg)
	buf := make([]byte, 5)
	if _, err := io.ReadFull(c, buf); err != nil {
		fmt.Println("error", err)
		return
	}
	st := c.ConnectionState()
	key, _ := st.ExportKeyingMaterial("EXPORTER-network-time-security", []byte{}, 32)
	fmt.Printf("%s %x %s\n", buf, key, st.ServerName)
	c.Write([]byte("from go"))
	c.Close()
}
"""


def go_cases():
    src = os.path.join(WORK, "goserver")
    os.makedirs(src, exist_ok=True)
    with open(os.path.join(src, "main.go"), "w") as f:
        f.write(GO)
    env = dict(os.environ, GOCACHE=os.path.join(WORK, "gocache"), GOFLAGS="-p=2", GO111MODULE="off")
    p = subprocess.run(["go", "build", "-o", os.path.join(WORK, "goserver.bin"), "main.go"], cwd=src, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if p.returncode:
        return check("go build", False, p.stdout.decode())
    for kind, bundle in (("rsa", "bundle-rsa.pem"), ("ed25519", "bundle-ed.pem")):
        for curve in ("default", "p384"):
            s = subprocess.Popen([os.path.join(WORK, "goserver.bin"), bundle, "srv-%s.key" % kind, curve], cwd=WORK, stdout=subprocess.PIPE)
            p = int(s.stdout.readline())
            out = client(p, "srv.test", "--alpn", "h2", "--export", LABEL, "--send", "hello")
            said = s.communicate(timeout=20)[0].decode()
            ours = re.search(r"exported ([0-9a-f]{64})", out)
            check("go %s server, %s curve: data, name, the same exported key" % (kind, curve),
                  ours and "hello %s srv.test" % ours[1] in said and "from go\nclosed" in out and "retried=%s" % str(curve == "p384").lower() in out, out + said)


for name, kind in (("bundle-ed", "ed25519"), ("bundle-rsa", "rsa")):
    with open(os.path.join(WORK, name + ".pem"), "w") as f:
        f.write(open(os.path.join(WORK, "srv-%s.pem" % kind)).read() + open(os.path.join(WORK, "mid.pem")).read())
for tool in (("openssl", "version"), ("go", "version")):
    print(sh(*tool)[1].splitlines()[0])
print("Python %s, %s" % (sys.version.split()[0], ssl.OPENSSL_VERSION))
with concurrent.futures.ThreadPoolExecutor(3) as pool:
    for f in [pool.submit(c) for c in (openssl_cases, python_cases, go_cases)]:
        f.result()
print("%d of %d passed" % (sum(results), len(results)))
sys.exit(0 if all(results) else 1)
