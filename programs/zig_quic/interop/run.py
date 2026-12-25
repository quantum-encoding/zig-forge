#!/usr/bin/env python3
"""Interop runs on loopback against independent QUIC implementations.

    python3 -I interop/run.py --python VENV/bin/python --quicgo PATH/quicgo [--only TEXT]

Needs `zig build interop-peers -Doptimize=ReleaseSafe` first, a Python with aioquic installed,
the program in interop/quicgo built (README.md has the versions), curl with HTTP/3, and tshark.
Each run is one line: what, then ok or what went wrong. Exit 1 if any failed.
"""
import argparse, os, re, socket, struct, subprocess, sys, tempfile, threading, time

HERE = os.path.dirname(os.path.abspath(__file__))
BIN = os.path.join(os.path.dirname(HERE), "zig-out", "bin")


def certs(tmp):
    """The test certificates as PEM files, from src/test_certs.zig."""
    src = open(os.path.join(os.path.dirname(HERE), "src", "test_certs.zig")).read()
    out = {}
    for name in ("root", "leaf", "leaf_key"):
        body = re.search(r"pub const %s =\n((?:    \\\\.*\n)+)" % name, src).group(1)
        out[name] = os.path.join(tmp, name + ".pem")
        with open(out[name], "w") as f:
            f.write(re.sub(r"(?m)^    \\\\", "", body))
    return out


def free_port():
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


class Server:
    """A server process, ready once it has printed "listening"."""

    def __init__(self, make, env=None):
        self.port = free_port()
        self.p = subprocess.Popen([str(x) for x in make(self.port)], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, env=dict(os.environ, **(env or {})))
        self.lines = []
        ready = threading.Event()

        def drain():
            for line in self.p.stderr:
                self.lines.append(line.rstrip())
                if "listening" in line:
                    ready.set()

        threading.Thread(target=drain, daemon=True).start()
        if not ready.wait(10):
            raise SystemExit("server did not start: %s\n%s" % (self.p.args, "\n".join(self.lines)))

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.p.terminate()
        self.p.wait()


class Tap:
    """A UDP relay on loopback that writes what passes to a pcap file (raw IPv4)."""

    def __init__(self, target, path):
        self.front = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.front.bind(("127.0.0.1", 0))
        self.port = self.front.getsockname()[1]
        self.back = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.back.connect(("127.0.0.1", target))
        self.target, self.client = target, None
        self.f = open(path, "wb")
        self.f.write(struct.pack("<IHHiIII", 0xA1B2C3D4, 2, 4, 0, 0, 65535, 101))
        self.lock = threading.Lock()
        for a in (self.up, self.down):
            threading.Thread(target=a, daemon=True).start()

    def record(self, src, dst, data):
        udp = struct.pack("!HHHH", src, dst, 8 + len(data), 0) + data
        lo = socket.inet_aton("127.0.0.1")
        ip = struct.pack("!BBHHHBBH4s4s", 0x45, 0, 20 + len(udp), 0, 0, 64, 17, 0, lo, lo)
        t = time.time()
        with self.lock:
            if not self.f.closed:
                self.f.write(struct.pack("<IIII", int(t), int(t % 1 * 1e6), 20 + len(udp), 20 + len(udp)) + ip + udp)

    def up(self):
        while True:
            data, self.client = self.front.recvfrom(65535)
            self.record(self.client[1], self.target, data)
            self.back.send(data)

    def down(self):
        while True:
            try:
                data = self.back.recv(65535)
            except ConnectionRefusedError:
                continue
            self.record(self.target, self.client[1], data)
            self.front.sendto(data, self.client)

    def close(self):
        with self.lock:
            self.f.close()


def run(cmd, env=None, seconds=30):
    try:
        p = subprocess.run([str(c) for c in cmd], capture_output=True, text=True, timeout=seconds, env=dict(os.environ, **(env or {})))
    except subprocess.TimeoutExpired:
        return False, "timed out"
    text = (p.stdout + p.stderr).strip()
    return p.returncode == 0, text.split("\n")[-1] if text else ""


def tshark_fields(pcap, keys, front, port, fields, display):
    cmd = ["tshark", "-r", pcap, "-o", "tls.keylog_file:" + keys, "-d", "udp.port==%d,quic" % port, "-Y", display, "-T", "fields"]
    for f in fields:
        cmd += ["-e", f]
    return subprocess.run(cmd, capture_output=True, text=True).stdout


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--python", required=True)
    ap.add_argument("--quicgo", required=True)
    ap.add_argument("--only", default="")
    a = ap.parse_args()
    a.python, a.quicgo = os.path.abspath(a.python), os.path.abspath(a.quicgo)
    results = []

    def check(name, ok, detail):
        results.append(ok)
        print("%-62s %s" % (name, "ok" if ok else "FAILED: " + detail), flush=True)

    with tempfile.TemporaryDirectory() as tmp:
        c = certs(tmp)
        echo = os.path.join(BIN, "interop-echo")
        aio = [a.python, "-I", os.path.join(HERE, "aioquic_echo.py")]
        zig_client = lambda port, *rest: [echo, "client", "127.0.0.1", port, *rest]
        aio_client = lambda port, *rest: aio + ["client", "127.0.0.1", port, c["root"], *rest]
        go_client = lambda port, *rest: [a.quicgo, "echo-client", "127.0.0.1", port, c["root"], *rest]
        servers = {
            "zig_quic": lambda *x: lambda port: [echo, "server", port, *x],
            "aioquic": lambda *x: lambda port: aio + ["server", port, c["leaf"], c["leaf_key"], *x],
            "quic-go": lambda *x: lambda port: [a.quicgo, "echo-server", port, c["leaf"], c["leaf_key"], *x],
        }
        plan = []
        for client, make, other in (
            ("aioquic", aio_client, "zig_quic"),
            ("quic-go", go_client, "zig_quic"),
            ("zig_quic", zig_client, "aioquic"),
            ("zig_quic", zig_client, "quic-go"),
        ):
            plan += [
                (client, make, other, (), "5 streams of 1 MB", (5, 1000000)),
                (client, make, other, (), "150 streams of 2 kB", (150, 2000)),
                (client, make, other, ("retry",), "Retry", (3, 20000)),
            ]
        plan += [
            ("aioquic", aio_client, "zig_quic", (), "key update by the client", (5, 100000, "update")),
            ("aioquic", aio_client, "zig_quic", (), "new connection ID", (5, 100000, "cid")),
            ("aioquic", aio_client, "zig_quic", (), "new client address (NAT rebind)", (5, 100000, "rebind")),
            ("zig_quic", zig_client, "aioquic", (), "key update by the client", (5, 100000, "update")),
            ("zig_quic", zig_client, "quic-go", (), "key update by the client", (5, 1000000, "update")),
        ]
        for client, make, other, flags, what, args in plan:
            name = "%s client, %s server: %s" % (client, other, what)
            if a.only not in name:
                continue
            with Server(servers[other](*flags)) as s:
                check(name, *run(make(s.port, *args)))

        h3_aio = [a.python, "-I", os.path.join(HERE, "aioquic_h3.py")]
        h3_servers = {
            "zig_quic": lambda port: [os.path.join(BIN, "h3_server"), port, c["leaf"], c["leaf_key"]],
            "aioquic": lambda port: h3_aio + ["server", port, c["leaf"], c["leaf_key"]],
            "quic-go": lambda port: [a.quicgo, "h3-server", port, c["leaf"], c["leaf_key"]],
        }
        letters = b"abcdefghijklmnopqrstuvwxyz"
        body = os.path.join(tmp, "body")
        with open(body, "wb") as f:
            f.write(os.urandom(700000))

        def curl(port, path, *more):
            return ["curl", "-sS", "--http3-only", "--cacert", c["root"], "-m", "20", *more, "https://127.0.0.1:%d%s" % (port, path)]

        def zig_h3(port, path, *more):
            return [os.path.join(BIN, "h3_client"), c["root"], "localhost", "127.0.0.1", port, path, *more]

        def fetch(cmd, want):
            p = subprocess.run([str(x) for x in cmd], capture_output=True, timeout=30)
            if p.returncode != 0 or p.stdout != want:
                return False, "exit %d, %d bytes, %s" % (p.returncode, len(p.stdout), p.stderr.decode(errors="replace")[-200:])
            return True, ""

        million = (letters * 40000)[:1000000]
        posted = open(body, "rb").read()
        h3_plan = [
            ("HTTP/3: curl client, zig_quic server: GET 1 MB", "zig_quic", lambda p: fetch(curl(p, "/bytes/1000000"), million)),
            ("HTTP/3: curl client, zig_quic server: POST 700 kB", "zig_quic", lambda p: fetch(curl(p, "/echo", "--data-binary", "@" + body), posted)),
            ("HTTP/3: curl client, zig_quic server: HEAD", "zig_quic", lambda p: (lambda r: (r[0] and "content-length: 5" in r[1], r[1]))(run(curl(p, "/bytes/5", "-I", "-w", "%header{content-length}\ncontent-length: %header{content-length}")))),
            ("HTTP/3: curl client, zig_quic server: 200 requests, 50 at once", "zig_quic", lambda p: fetch(curl(p, "/bytes/[1000-1199]", "-Z", "--parallel-max", "50", "-o", "/dev/null", "-w", "%{http_version}%{http_code} ", "--fail-early"), b"3200 " * 200)),
            ("HTTP/3: aioquic client, zig_quic server", "zig_quic", lambda p: run(h3_aio + ["client", "127.0.0.1", p, c["root"], 20, 30000])),
            ("HTTP/3: quic-go client, zig_quic server", "zig_quic", lambda p: run([a.quicgo, "h3-client", "127.0.0.1", p, c["root"], 20, 100000])),
        ]
        for other in ("aioquic", "quic-go"):
            h3_plan += [
                ("HTTP/3: zig_quic client, %s server: GET 1 MB" % other, other, lambda p: fetch(zig_h3(p, "/bytes/1000000"), million)),
                ("HTTP/3: zig_quic client, %s server: POST 700 kB" % other, other, lambda p: fetch(zig_h3(p, "/echo", 1, body), posted)),
                ("HTTP/3: zig_quic client, %s server: 150 requests" % other, other, lambda p: fetch(zig_h3(p, "/bytes/3000", 150), (letters * 200)[:3000])),
            ]
        for name, server, go in h3_plan:
            if a.only not in name:
                continue
            with Server(h3_servers[server]) as s:
                check(name, *go(s.port))

        # Our keys and packets, read by Wireshark's own QUIC and TLS code.
        for name, server, client in (
            ("tshark decrypts zig_quic client <-> zig_quic server", "zig_quic", zig_client),
            ("tshark decrypts zig_quic client <-> quic-go server", "quic-go", zig_client),
        ):
            if a.only not in name:
                continue
            pcap, keys = os.path.join(tmp, "t.pcap"), os.path.join(tmp, "keys")
            with Server(servers[server]()) as s:
                tap = Tap(s.port, pcap)
                ok, detail = run(client(tap.port, 3, 20000, "update"), {"SSLKEYLOGFILE": keys})
                time.sleep(0.2)
                tap.close()
                if not ok:
                    check(name, ok, detail)
                    continue
                out = tshark_fields(pcap, keys, tap.port, s.port, ["quic.stream_data", "quic.decryption_failed"], "quic")
                sent = failed = 0
                for line in tshark_fields(pcap, keys, tap.port, s.port, ["quic.stream_data"], "udp.dstport==%d" % s.port).splitlines():
                    sent += sum(len(x) // 2 for x in line.split(",") if x)
                failed = sum(1 for line in out.splitlines() if line.split("\t")[1:] not in ([""], []))
                # And that the secrets are what makes it readable.
                blind = tshark_fields(pcap, os.devnull, tap.port, s.port, ["quic.stream_data"], "quic").strip()
                if blind:
                    failed = -1
                check(name, sent >= 60000 and not failed, "stream bytes %d, not decrypted %d" % (sent, failed))
    print("%d of %d ok" % (sum(results), len(results)))
    sys.exit(0 if results and all(results) else 1)


main()
