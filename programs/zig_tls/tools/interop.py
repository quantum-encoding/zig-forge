#!/usr/bin/env python3
"""Real handshakes between zig_tls and other people's TLS clients, on loopback.

    zig build && python3 -I tools/interop.py <work-dir>

Drives zig-out/bin/zig-tls-server with OpenSSL's s_client, curl, Go's crypto/tls and Python's
ssl. Each client verifies the certificate against the self-signed test certificate, so a pass
means the certificate, the CertificateVerify signature and both Finished messages were checked
by code that is not ours. Prints every case and the count; exits 1 if any fails. Keys and
sessions are made in <work-dir> with `openssl`.
"""
import concurrent.futures
import os
import socket
import ssl
import subprocess
import sys

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SERVER = os.path.join(HERE, "zig-out", "bin", "zig-tls-server")
WORK = os.path.abspath(sys.argv[1])
os.makedirs(WORK, exist_ok=True)
SUITES = {"aes128": "TLS_AES_128_GCM_SHA256", "aes256": "TLS_AES_256_GCM_SHA384", "chacha20": "TLS_CHACHA20_POLY1305_SHA256"}
GET = b"GET / HTTP/1.0\r\n\r\n"
results = []


def sh(*cmd, data=b"", timeout=20):
    p = subprocess.run(cmd, input=data, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout, cwd=WORK)
    return p.returncode, p.stdout.decode("utf-8", "replace")


def check(name, ok, detail=""):
    results.append(ok)
    print("%s  %s%s" % ("ok  " if ok else "FAIL", name, "" if ok else "\n" + detail[-1500:]), flush=True)


def make_cert(name, *key_args, san):
    crt, key = os.path.join(WORK, name + ".crt"), os.path.join(WORK, name + ".key")
    code, out = sh("openssl", "req", "-x509", "-nodes", *key_args, "-keyout", key, "-out", crt, "-days", "30",
                   "-subj", "/CN=" + name, "-addext", "subjectAltName=" + san)
    if code:
        sys.exit(out)
    return crt, key


class Server:
    def __init__(self, *args):
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            self.port = s.getsockname()[1]
        self.p = subprocess.Popen([SERVER, "--port", str(self.port), *args], stderr=subprocess.PIPE, stdout=subprocess.DEVNULL)
        self.p.stderr.readline()  # "listening on"

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.p.terminate()
        self.p.wait()


ed = make_cert("ed.test", "-newkey", "ed25519", san="DNS:ed.test,DNS:localhost")
ec = make_cert("ec.test", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256", san="DNS:ec.test,DNS:*.wild.test")
CREDS = ("--cert", ed[0], "--key", ed[1], "--cert", ec[0], "--key", ec[1])
with open(os.path.join(WORK, "roots.pem"), "w") as f:
    f.write(open(ed[0]).read() + open(ec[0]).read())
ROOTS = os.path.join(WORK, "roots.pem")


def s_client(port, name, *args, data=GET):
    return sh("openssl", "s_client", "-connect", "127.0.0.1:%d" % port, "-servername", name, "-verify_hostname", name,
              "-CAfile", ROOTS, "-verify_return_error", "-ign_eof", *args, data=data)


def openssl_cases():
    for suite, full in SUITES.items():
        for group, theirs in (("x25519", "X25519"), ("p256", "P-256")):
            for name in ("ed.test", "a.wild.test"):
                with Server(*CREDS, "--suite", suite, "--group", group) as s:
                    code, out = s_client(s.port, name, "-groups", theirs)
                    check("openssl %s %s %s" % (suite, group, name),
                          code == 0 and "Cipher is " + full in out and "suite=" in out and "sni=" + name in out, out)
    with Server(*CREDS, "--tickets", "--alpn", "h2", "--alpn", "http/1.1") as s:
        # OpenSSL sends an X25519 share first; a server that only takes P-256 must ask again.
        with Server(*CREDS, "--group", "p256") as retry:
            code, out = s_client(retry.port, "ed.test", "-groups", "X25519:P-256", "-msg")
            check("openssl HelloRetryRequest", code == 0 and out.count("ClientHello") == 2 and "group=secp256r1" in out, out)
        session = os.path.join(WORK, "session.pem")
        code, out = s_client(s.port, "ed.test", "-sess_out", session)
        check("openssl first connection with tickets", code == 0 and "resumed=false" in out, out)
        code, out = s_client(s.port, "ed.test", "-sess_in", session)
        check("openssl resumption", code == 0 and "Reused, TLSv1.3" in out and "resumed=true" in out, out)
        code, out = s_client(s.port, "a.wild.test", "-sess_in", session)
        check("openssl no resumption under another name", "Reused" not in out and "resumed=false" in out, out)
        code, out = s_client(s.port, "ed.test", "-alpn", "http/1.1,h2")
        check("openssl ALPN, server's order", code == 0 and "ALPN protocol: h2" in out, out)
        code, out = s_client(s.port, "ed.test", "-alpn", "spdy/3")
        check("openssl ALPN mismatch: alert 120", code != 0 and "alert number 120" in out, out)
        code, out = s_client(s.port, "ed.test", "-tls1_2")
        check("openssl TLS 1.2 refused: alert 70", code != 0 and "alert number 70" in out, out)
        code, out = s_client(s.port, "ed.test", "-ciphersuites", "TLS_AES_128_CCM_SHA256")
        check("openssl no common suite: alert 40", code != 0 and "alert number 40" in out, out)
        code, out = s_client(s.port, "ed.test", "-groups", "P-384")
        check("openssl no common group: alert 40", code != 0 and "alert number 40" in out, out)
        code, out = s_client(s.port, "ed.test", "-sigalgs", "RSA-PSS+SHA256")
        check("openssl no common signature scheme: alert 40", code != 0 and "alert number 40" in out, out)
    with Server(*CREDS, "--strict-sni") as s:
        code, out = s_client(s.port, "nobody.test")
        check("openssl strict SNI: alert 112", code != 0 and "alert number 112" in out, out)


def curl_cases():
    with Server(*CREDS) as s:
        for name in ("ed.test", "b.wild.test"):
            code, out = sh("curl", "-sS", "--http1.1", "--tlsv1.3", "--cacert", ROOTS, "--resolve", "%s:%d:127.0.0.1" % (name, s.port),
                           "https://%s:%d/" % (name, s.port))
            check("curl " + name, code == 0 and "sni=" + name in out, out)
        code, out = sh("curl", "-sS", "--tls-max", "1.2", "--cacert", ROOTS, "https://localhost:%d/" % s.port)
        check("curl TLS 1.2 refused", code == 35, out)


def python_cases():
    ctx = ssl.create_default_context(cafile=ROOTS)
    ctx.set_alpn_protocols(["http/1.1"])
    with Server(*CREDS, "--tickets", "--alpn", "http/1.1") as s:
        session = None
        for round_ in ("full handshake", "resumption"):
            with socket.create_connection(("127.0.0.1", s.port), 10) as raw:
                with ctx.wrap_socket(raw, server_hostname="ed.test", session=session) as t:
                    big = os.urandom(300_000)
                    t.sendall(b"x" + big)
                    got = b""
                    while len(got) < len(big) + 1:
                        got += t.recv(65536)
                    session = t.session
                    check("python %s, 300 kB echoed" % round_, got[1:] == big and t.version() == "TLSv1.3"
                          and t.selected_alpn_protocol() == "http/1.1" and t.session_reused == (round_ == "resumption"))
    # The server asks for a key update at once and replaces its own key every 2 records.
    updates = {"read": 0, "write": 0}

    def on_message(_conn, direction, _version, _content, kind, _data):
        if getattr(kind, "name", "") == "KEY_UPDATE":
            updates[direction] += 1

    ctx = ssl.create_default_context(cafile=ROOTS)
    ctx._msg_callback = on_message
    with Server(*CREDS, "--key-update", "--rekey-after", "2") as s:
        with socket.create_connection(("127.0.0.1", s.port), 10) as raw:
            with ctx.wrap_socket(raw, server_hostname="ed.test") as t:
                same = True
                for i in range(9):
                    t.sendall(b"round %d" % i)
                    same = same and t.recv(100) == b"round %d" % i
        check("python key updates both ways %s" % updates, same and updates["read"] >= 4 and updates["write"] >= 1)


GO = r"""package main

import (
	"bytes"
	"crypto/tls"
	"crypto/x509"
	"fmt"
	"io"
	"os"
)

func main() {
	addr, name, roots := os.Args[1], os.Args[2], x509.NewCertPool()
	pem, _ := os.ReadFile(os.Args[3])
	roots.AppendCertsFromPEM(pem)
	cfg := &tls.Config{ServerName: name, RootCAs: roots, MinVersion: tls.VersionTLS13, NextProtos: []string{"h2"},
		ClientSessionCache: tls.NewLRUClientSessionCache(4)}
	for i := 0; i < 2; i++ {
		c, err := tls.Dial("tcp", addr, cfg)
		if err != nil {
			fmt.Println(err)
			os.Exit(1)
		}
		msg := bytes.Repeat([]byte("zig"), 50000)
		go c.Write(msg)
		got := make([]byte, len(msg))
		if _, err := io.ReadFull(c, got); err != nil || !bytes.Equal(got, msg) {
			fmt.Println("echo failed", err)
			os.Exit(1)
		}
		st := c.ConnectionState()
		fmt.Printf("resumed=%v alpn=%s suite=%s\n", st.DidResume, st.NegotiatedProtocol, tls.CipherSuiteName(st.CipherSuite))
		// Close waits for the server's answer to nothing; a clean EOF shows its close_notify.
		c.CloseWrite()
		if n, err := c.Read(got); n != 0 || err != io.EOF {
			fmt.Println("no clean close", err)
			os.Exit(1)
		}
		c.Close()
	}
}
"""


def go_cases():
    src = os.path.join(WORK, "goclient")
    os.makedirs(src, exist_ok=True)
    with open(os.path.join(src, "main.go"), "w") as f:
        f.write(GO)
    env = dict(os.environ, GOCACHE=os.path.join(WORK, "gocache"), GOFLAGS="-p=4", GO111MODULE="off")
    p = subprocess.run(["go", "build", "-o", os.path.join(WORK, "goclient.bin"), "main.go"], cwd=src, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if p.returncode:
        return check("go build", False, p.stdout.decode())
    for suite in SUITES:
        for name in ("ed.test", "ec.test"):
            with Server(*CREDS, "--tickets", "--alpn", "h2", "--suite", suite) as s:
                code, out = sh(os.path.join(WORK, "goclient.bin"), "127.0.0.1:%d" % s.port, name, ROOTS)
                check("go %s %s, then resumed" % (suite, name),
                      code == 0 and "resumed=false alpn=h2 suite=" + SUITES[suite] in out and "resumed=true" in out, out)


for tool in (("openssl", "version"), ("curl", "--version"), ("go", "version")):
    print(sh(*tool)[1].splitlines()[0])
print("Python %s, %s" % (sys.version.split()[0], ssl.OPENSSL_VERSION))
with concurrent.futures.ThreadPoolExecutor(4) as pool:
    for f in [pool.submit(c) for c in (openssl_cases, curl_cases, python_cases, go_cases)]:
        f.result()
print("%d of %d passed" % (sum(results), len(results)))
sys.exit(0 if all(results) else 1)
