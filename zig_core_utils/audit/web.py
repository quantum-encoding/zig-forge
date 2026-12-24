#!/usr/bin/env python3
"""Run a bash command next to a small web server on this host, for the cases of zcurl.

  web.py COMMAND      $U is http://127.0.0.1:PORT, $P the port, $Q a second server's URL,
                      $V the first one's on the IPv6 address ::1; $S one for https
                      as localhost, $X one for https on ::1; the file $C is their
                      certificate, which names localhost and ::1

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


def secure(folder):
    """Servers with a certificate for localhost and ::1 that nothing else trusts."""
    cert, key = folder + "/cert.pem", folder + "/key.pem"
    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=localhost", "-addext",
                    "subjectAltName=DNS:localhost,IP:::1", "-keyout", key, "-out", cert], check=True, stderr=subprocess.DEVNULL)
    c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    c.load_cert_chain(cert, key)

    class Secure:
        def get_request(self):
            s, a = super().get_request()
            return c.wrap_socket(s, server_side=True, do_handshake_on_connect=False), a

        def handle_error(self, request, client_address):
            pass

    class Secure4(Secure, Server):
        pass

    class Secure6(Secure, Server6):
        pass

    return Secure4(("127.0.0.1", 0), Web), Secure6(("::1", 0), Web), cert


if __name__ == "__main__":
    one, two = Server(("127.0.0.1", 0), Web), Server(("127.0.0.1", 0), Web)
    six = Server6(("::1", 0), Web)
    folder = tempfile.TemporaryDirectory()
    tls, tls6, cert = secure(folder.name)
    for s in (one, two, six, tls, tls6):
        threading.Thread(target=s.serve_forever, daemon=True).start()
    p, q = one.server_address[1], two.server_address[1]
    env = dict(os.environ, U=f"http://127.0.0.1:{p}", P=str(p), Q=f"http://127.0.0.1:{q}",
               V=f"http://[::1]:{six.server_address[1]}",
               S=f"https://localhost:{tls.server_address[1]}", X=f"https://[::1]:{tls6.server_address[1]}", C=cert)
    r = subprocess.run(["bash", "-c", sys.argv[1]], env=env).returncode
    sys.stdout.flush()
    folder.cleanup()
    os._exit(r if r >= 0 else 128 - r)
