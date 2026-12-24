#!/usr/bin/env python3
"""Run a bash command next to a small web server on this host, for the cases of zcurl.

  web.py COMMAND      $U is http://127.0.0.1:PORT, $P the port, $Q a second server's URL,
                      $V the first one's on the IPv6 address ::1; $S one for https
                      as localhost and $X on ::1; the authority of their certificate
                      is in the file $C. $EXPIRED, $FORGED and $STRANGER are like $S
                      with certificates that nobody should accept: see certificates()

/a, /empty, /nul     a page, nothing, binary data
/echo                what was asked: method, path, headers, body
/sum                 the length and the checksum of what was sent
/form                the form that was sent, with its random boundary replaced
/status/N            status N with a body
/to/N?URL            status N with that Location
/hops/N              N redirects, then /echo
/busy/N/NAME         503 the first N times it is asked with that name, then a page
/short, /cut         a body shorter than announced; chunks without the last one
/gzip, /badgzip      compressed if the client asks; compressed and damaged
/deflate, /br        compressed always; a coding no one asked for
/early/N?URL         status N, with that Location, as soon as the headers are there
/slow                a second between two lines
/drop, /junk         no answer at all; one that is not HTTP
"""
import gzip, os, socket, socketserver, ssl, subprocess, sys, tempfile, threading, time, zlib

seen = {}
PAGE = b"a page\nof two lines\n"
# Headers that say which client it is, or how it keeps its connections.
OWN = {"host", "user-agent", "connection", "accept-encoding"}


class Web(socketserver.StreamRequestHandler):
    def answer(self, status, body=b"", *more, length=None, reason="Fine"):
        h = [f"HTTP/1.1 {status} {reason}"] + list(more)
        if length is not False:
            h.append(f"Content-Length: {len(body) if length is None else length}")
        self.wfile.write("\r\n".join(h + ["", ""]).encode() + (b"" if self.method == "HEAD" else body))

    def handle(self):
        try:
            while self.one():
                pass
        except (OSError, ValueError):
            pass

    def one(self):
        line = self.rfile.readline().decode("latin-1").split()
        if len(line) != 3:
            return False
        self.method, path = line[:2]
        head = []
        while (l := self.rfile.readline().decode("latin-1").rstrip("\r\n")):
            head.append((l.split(":", 1)[0].lower(), l.split(":", 1)[1].strip()))
        heads = dict(head)
        if path.startswith("/early/"):
            to = path.partition("?")[2]
            self.answer(int(path[7:10]), b"too early\n", "Connection: close", *(["Location: " + to] if to else []))
            return False
        body = self.rfile.read(int(heads.get("content-length", 0)))
        way, _, query = path.partition("?")
        part = way.split("/")[1:] + ["", ""]
        kind = part[0]
        if kind == "a":
            self.answer(200, PAGE, "Content-Type: text/plain", "X-Twice: 1", "X-Twice: 2")
        elif kind == "empty":
            self.answer(200)
        elif kind == "nul":
            self.answer(200, b"a\0b")
        elif kind == "echo":
            text = "\n".join([f"{self.method} {path}"] + sorted(f"{k}: {v}" for k, v in head if k not in OWN)
                             + ["agent " + ("yes" if heads.get("user-agent") else "no")])
            self.answer(200, text.encode() + b"\n" + body + b"\n")
        elif kind == "sum":
            self.answer(200, f"{self.method} {len(body)} {zlib.crc32(body):08x} {heads.get('content-type')}\n".encode())
        elif kind == "form":
            kind, _, line = heads.get("content-type", "").partition("; boundary=")
            self.answer(200, kind.encode() + b"\n" + (body.replace(line.encode(), b"LINE") if line else body))
        elif kind == "agent":
            self.answer(200, heads.get("user-agent", "none").encode() + b"\n")
        elif kind == "status":
            self.answer(int(part[1]), b"" if part[1] in ("204", "304") else b"status " + part[1].encode() + b"\n",
                        length=False if part[1] in ("204", "304") else None)
        elif kind == "to":
            self.answer(int(part[1]), b"gone\n", "Location: " + query)
        elif kind == "hops":
            n = int(part[1])
            self.answer(302, b"", "Location: " + (f"/hops/{n - 1}" if n > 1 else "/echo"))
        elif kind == "busy":
            seen[path] = seen.get(path, 0) + 1
            if seen[path] <= int(part[1]):
                self.answer(503, b"busy\n", *(["Retry-After: 2"] if query == "after" else []))
            else:
                self.answer(200, b"free\n")
        elif kind == "short":
            self.answer(200, b"only this", length=100)
            return False
        elif kind == "cut":
            self.answer(200, b"5\r\nhello\r\n", "Transfer-Encoding: chunked", length=False)
            return False
        elif kind in ("gzip", "badgzip"):
            if "gzip" in heads.get("accept-encoding", "") or kind == "badgzip":
                z = gzip.compress(PAGE, mtime=0)
                if kind == "badgzip":
                    z = z[:-6] + bytes([z[-6] ^ 1]) + z[-5:]
                self.answer(200, z, "Content-Encoding: gzip")
            else:
                self.answer(200, PAGE)
        elif kind == "deflate":
            self.answer(200, zlib.compress(PAGE), "Content-Encoding: deflate")
        elif kind == "br":
            self.answer(200, b"\x0b\x02\x80abc\n\x03", "Content-Encoding: br")
        elif kind == "slow":
            self.answer(200, b"one\n", length=8)
            time.sleep(1)
            self.wfile.write(b"two\n")
        elif kind == "drop":
            return False
        elif kind == "junk":
            self.wfile.write(b"hello, this is not a web server\r\n\r\n")
            return False
        else:
            self.answer(404, b"nothing here\n")
        return True


class Server(socketserver.ThreadingTCPServer):
    # Lets an answer out before the connection is reset.
    def get_request(self):
        s, a = self.socket.accept()
        s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        return s, a

    daemon_threads = True
    allow_reuse_address = True


class Server6(Server):
    address_family = socket.AF_INET6


def certificates(folder):
    """An authority, ca.pem, and what it signed; each NAME.pem has the key NAME.key.

    good, for localhost and ::1; expired; server, a certificate of a server that signed
    "forged" as if it were an authority; and stranger, signed by an authority of its own.
    """
    def openssl(*a):
        subprocess.run(["openssl", *a], check=True, cwd=folder, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def make(name, by, subject="localhost", more="subjectAltName=DNS:localhost,IP:::1\nbasicConstraints=critical,CA:FALSE", when=None):
        openssl("req", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=" + subject, "-keyout", name + ".key", "-out", name + ".csr")
        with open(f"{folder}/{name}.ext", "w") as f:
            f.write(more + "\n")
        if when:
            # Only "ca" sets both dates with OpenSSL and with macOS's LibreSSL.
            with open(folder + "/ca.conf", "w") as f:
                f.write("[ca]\ndefault_ca=a\n[a]\ndatabase=index\nserial=serial\nnew_certs_dir=.\ndefault_md=sha256\npolicy=p\n[p]\ncommonName=supplied\n")
            open(folder + "/index", "w").close()
            with open(folder + "/serial", "w") as f:
                f.write("1000\n")
            return openssl("ca", "-batch", "-notext", "-config", "ca.conf", "-cert", by + ".pem", "-keyfile", by + ".key", "-in", name + ".csr",
                           "-startdate", when[0], "-enddate", when[1], "-extfile", name + ".ext", "-out", name + ".pem")
        signer = ["-CA", by + ".pem", "-CAkey", by + ".key", "-set_serial", str(abs(hash(name)) % 10**9 + 1)] if by else ["-signkey", name + ".key"]
        openssl("x509", "-req", "-in", name + ".csr", *signer, "-days", "2", "-extfile", name + ".ext", "-out", name + ".pem")

    authority = "basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign"
    make("ca", None, "An authority", authority)
    make("other", None, "Another authority", authority)
    make("good", "ca")
    make("expired", "ca", when=("200101000000Z", "210101000000Z"))
    make("server", "ca", "server.example", "subjectAltName=DNS:server.example\nbasicConstraints=critical,CA:FALSE")
    make("forged", "server")
    make("stranger", "other")
    # The one who forged sends the certificate that is to vouch for it along.
    with open(folder + "/forged.pem", "a") as f:
        f.write(open(folder + "/server.pem").read())


def secure(folder, name, base=Server, host="127.0.0.1"):
    """A server for https with one of the certificates."""
    c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    c.load_cert_chain(f"{folder}/{name}.pem", f"{folder}/{name}.key")

    class Secure(base):
        def get_request(self):
            s, a = super().get_request()
            return c.wrap_socket(s, server_side=True, do_handshake_on_connect=False), a

        def handle_error(self, request, client_address):
            pass

    return Secure((host, 0), Web)


if __name__ == "__main__":
    one, two = Server(("127.0.0.1", 0), Web), Server(("127.0.0.1", 0), Web)
    six = Server6(("::1", 0), Web)
    folder = tempfile.TemporaryDirectory()
    certificates(folder.name)
    tls, tls6 = secure(folder.name, "good"), secure(folder.name, "good", Server6, "::1")
    bad = {n: secure(folder.name, n) for n in ("expired", "forged", "stranger")}
    for s in (one, two, six, tls, tls6, *bad.values()):
        threading.Thread(target=s.serve_forever, daemon=True).start()
    p, q = one.server_address[1], two.server_address[1]
    env = dict(os.environ, U=f"http://127.0.0.1:{p}", P=str(p), Q=f"http://127.0.0.1:{q}",
               V=f"http://[::1]:{six.server_address[1]}",
               S=f"https://localhost:{tls.server_address[1]}", X=f"https://[::1]:{tls6.server_address[1]}", C=folder.name + "/ca.pem",
               **{n.upper(): f"https://localhost:{s.server_address[1]}" for n, s in bad.items()})
    r = subprocess.run(["bash", "-c", sys.argv[1]], env=env).returncode
    sys.stdout.flush()
    folder.cleanup()
    os._exit(r if r >= 0 else 128 - r)
