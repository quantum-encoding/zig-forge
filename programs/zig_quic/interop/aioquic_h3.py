#!/usr/bin/env python3
"""aioquic's side of the HTTP/3 runs (interop/run.py). aioquic compresses fields with ls-qpack.

    aioquic_h3.py server PORT CERT KEY
    aioquic_h3.py client HOST PORT CA REQUESTS SIZE

The server answers as examples/h3_server.zig does; the client posts SIZE random bytes to
/echo and gets /bytes/SIZE, REQUESTS times at once, twice over.
"""
import asyncio, os, sys
from aioquic.asyncio import connect, serve
from aioquic.asyncio.protocol import QuicConnectionProtocol
from aioquic.h3.connection import H3Connection
from aioquic.h3.events import DataReceived, HeadersReceived
from aioquic.quic.configuration import QuicConfiguration
from aioquic.quic.events import ConnectionTerminated, ProtocolNegotiated, StreamReset


def letters(n):
    return (b"abcdefghijklmnopqrstuvwxyz" * (n // 26 + 1))[:n]


class Base(QuicConnectionProtocol):
    def __init__(self, *a, **k):
        super().__init__(*a, **k)
        self.h, self.streams = None, {}

    def quic_event_received(self, event):
        if isinstance(event, ProtocolNegotiated):
            self.h = H3Connection(self._quic)
        if isinstance(event, (StreamReset, ConnectionTerminated)):
            self.broken(event)
        if self.h:
            for e in self.h.handle_event(event):
                s = self.streams.setdefault(e.stream_id, {"headers": [], "body": bytearray()})
                if isinstance(e, HeadersReceived):
                    s["headers"].append(dict(e.headers))
                if isinstance(e, DataReceived):
                    s["body"] += e.data
                if e.stream_ended:
                    self.ended(e.stream_id, s)

    def broken(self, event):
        pass


class Server(Base):
    def ended(self, sid, s):
        path, status, body = s["headers"][0][b":path"].decode(), b"200", b""
        if path.startswith("/bytes/"):
            body = letters(int(path[7:]))
        elif path == "/echo":
            body = bytes(s["body"])
        else:
            status = b"404"
        self.h.send_headers(sid, [(b":status", b"103"), (b"link", b"</x>")])
        self.h.send_headers(sid, [(b":status", status), (b"server", b"aioquic"), (b"content-length", str(len(body)).encode())])
        self.h.send_data(sid, body, False)
        self.h.send_headers(sid, [(b"x-trailer", b"yes")], True)
        self.transmit()


class Client(Base):
    def __init__(self, *a, **k):
        super().__init__(*a, **k)
        self.waiting = {}

    def ended(self, sid, s):
        self.waiting.pop(sid).set_result(s)

    def broken(self, event):
        for f in self.waiting.values():
            if not f.done():
                f.set_exception(Exception(repr(event)))

    def ask(self, host, method, path, body):
        sid = self._quic.get_next_available_stream_id()
        self.waiting[sid] = asyncio.get_running_loop().create_future()
        fields = [(b":method", method), (b":scheme", b"https"), (b":authority", host.encode()), (b":path", path.encode()), (b"user-agent", b"aioquic"), (b"x-long", b"v" * 60)]
        self.h.send_headers(sid, fields, body is None)
        if body is not None:
            self.h.send_data(sid, body, True)
        return self.waiting[sid]


async def client(host, port, ca, count, size):
    c = QuicConfiguration(is_client=True, alpn_protocols=["h3"], server_name=host)
    c.load_verify_locations(ca)
    async with connect(host, port, configuration=c, create_protocol=Client) as p:
        for _ in range(2):
            data = os.urandom(size)
            futures = [(p.ask(host, b"GET", "/bytes/%d" % size, None), letters(size)) for _ in range(count)]
            futures += [(p.ask(host, b"POST", "/echo", data), data) for _ in range(count)]
            p.transmit()
            for f, want in futures:
                s = await asyncio.wait_for(f, 20)
                if s["headers"][-1].get(b":status") != b"200" or bytes(s["body"]) != want:
                    sys.exit("wrong answer: %r, %d bytes" % (s["headers"], len(s["body"])))
    print("ok: %d requests of %d bytes" % (4 * count, size))


async def server(port, cert, key):
    c = QuicConfiguration(is_client=False, alpn_protocols=["h3"])
    c.load_cert_chain(cert, key)
    await serve("::", port, configuration=c, create_protocol=Server)
    print("listening", file=sys.stderr, flush=True)
    await asyncio.Future()


a = sys.argv
if a[1] == "server":
    asyncio.run(server(int(a[2]), a[3], a[4]))
else:
    asyncio.run(client(a[2], int(a[3]), a[4], int(a[5]), int(a[6])))
