#!/usr/bin/env python3
"""aioquic's side of the echo runs (interop/run.py).

    aioquic_echo.py server PORT CERT KEY [retry]
    aioquic_echo.py client HOST PORT CA STREAMS SIZE [update|rebind|cid]
"""
import asyncio, os, socket, sys
from aioquic.asyncio import connect, serve
from aioquic.asyncio.protocol import QuicConnectionProtocol
from aioquic.quic.configuration import QuicConfiguration
from aioquic.quic.events import ConnectionTerminated, StreamDataReceived, StreamReset


def keylog():
    path = os.environ.get("SSLKEYLOGFILE")
    return open(path, "a") if path else None


class Echo(QuicConnectionProtocol):
    def quic_event_received(self, event):
        if isinstance(event, StreamDataReceived):
            self._quic.send_stream_data(event.stream_id, event.data, event.end_stream)
            self.transmit()
        elif isinstance(event, ConnectionTerminated):
            print("closed", hex(event.error_code), event.reason_phrase, file=sys.stderr, flush=True)


class Client(QuicConnectionProtocol):
    def __init__(self, *a, **k):
        super().__init__(*a, **k)
        self.got, self.ended, self.finished = {}, 0, asyncio.Event()
        self.want, self.failed = 0, None

    def quic_event_received(self, event):
        if isinstance(event, StreamDataReceived):
            self.got.setdefault(event.stream_id, bytearray()).extend(event.data)
            if event.end_stream:
                self.ended += 1
                if self.ended == self.want:
                    self.finished.set()
        elif isinstance(event, (StreamReset, ConnectionTerminated)) and not self.finished.is_set():
            self.failed = event
            self.finished.set()


async def client(host, port, ca, count, size, mode):
    c = QuicConfiguration(is_client=True, alpn_protocols=["echo"], server_name=host, secrets_log_file=keylog())
    c.load_verify_locations(ca)
    async with connect(host, port, configuration=c, create_protocol=Client) as p:
        p.want = count
        sent = {}
        for i in range(count):
            data = os.urandom(size)
            sid = p._quic.get_next_available_stream_id()
            sent[sid] = data
            p._quic.send_stream_data(sid, data, True)
            p.transmit()
            if i == 0 and mode:
                await asyncio.sleep(0.1)
                if mode == "update":
                    p.request_key_update()
                elif mode == "cid":
                    p.change_connection_id()
                elif mode == "rebind":
                    # A NAT that forgot us: same connection, new source port.
                    loop = asyncio.get_running_loop()
                    old = p._transport
                    family = old.get_extra_info("socket").family
                    sock = socket.socket(family, socket.SOCK_DGRAM)
                    sock.bind(("", 0))
                    await loop.create_datagram_endpoint(lambda: p, sock=sock)
                    loop.call_later(0.01, old.close)
        await asyncio.wait_for(p.finished.wait(), 20)
        if p.failed:
            sys.exit("failed: %r" % (p.failed,))
        for sid, data in sent.items():
            if bytes(p.got.get(sid, b"")) != data:
                sys.exit("stream %d differs" % sid)
    print("ok: %d streams of %d bytes" % (count, size))


async def server(port, cert, key, retry):
    c = QuicConfiguration(is_client=False, alpn_protocols=["echo"], secrets_log_file=keylog())
    c.load_cert_chain(cert, key)
    await serve("::", port, configuration=c, create_protocol=Echo, retry=retry)
    print("listening", file=sys.stderr, flush=True)
    await asyncio.Future()


a = sys.argv
if a[1] == "server":
    asyncio.run(server(int(a[2]), a[3], a[4], len(a) > 5))
else:
    asyncio.run(client(a[2], int(a[3]), a[4], int(a[5]), int(a[6]), a[7] if len(a) > 7 else None))
