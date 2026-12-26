#!/usr/bin/env python3
"""The protocol a second time, from its description in src/secure.zig, wire.zig and kv.zig.

    other_client.py vector               print the bytes that a test in src/tests.zig expects
    other_client.py ADDR:PORT KEYFILE    set, get, cas and delete on a running node that leads

Needs the package `cryptography`; nothing of it comes from this repository.
"""
import hashlib
import hmac
import os
import socket
import struct
import sys

from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
from cryptography.hazmat.primitives.hashes import SHA256
from cryptography.hazmat.primitives.kdf.hkdf import HKDF


def hello(role, node, private):
    return b"KVNET001" + struct.pack("<BQ", role, node) + private.public_key().public_bytes_raw()


class Channel:
    def __init__(self, shared, private, caller, answerer, calling):
        theirs = X25519PublicKey.from_public_bytes((answerer if calling else caller)[17:])
        secret = private.exchange(theirs) + caller + answerer
        keys = [ChaCha20Poly1305(HKDF(SHA256(), 32, shared, info).derive(secret)) for info in (b"caller to answerer", b"answerer to caller")]
        self.out, self.back = keys if calling else keys[::-1]
        self.sent = self.got = 0

    def seal(self, message):
        length = struct.pack("<I", len(message) + 16)
        self.sent += 1
        return length + self.out.encrypt(struct.pack("<IQ", 0, self.sent - 1), message, length)

    def open(self, length, sealed):
        self.got += 1
        return self.back.decrypt(struct.pack("<IQ", 0, self.got - 1), sealed, length)


def vector():
    a, b = (X25519PrivateKey.from_private_bytes(bytes([n]) * 32) for n in (1, 2))
    ha, hb = hello(1, 1, a), hello(1, 2, b)
    caller, answerer = Channel(b"\5" * 32, a, ha, hb, True), Channel(b"\5" * 32, b, ha, hb, False)
    print("hello   ", ha.hex())
    print("caller  ", caller.seal(b"one").hex())
    print("caller  ", caller.seal(b"two").hex())
    print("answerer", answerer.seal(b"").hex())
    print("file key", hmac.new(b"distributed_kv key 1", b"01234567890123456789012345678901", hashlib.sha256).hexdigest())


class Client:
    def __init__(self, address, key):
        host, port = address.rsplit(":", 1)
        self.s = socket.create_connection((host, int(port)), 5)
        private = X25519PrivateKey.from_private_bytes(os.urandom(32))
        mine = hello(2, 0, private)
        self.s.sendall(mine)
        self.c = Channel(key, private, mine, self.read(49), True)
        self.asked = 0

    def read(self, n):
        out = b""
        while len(out) < n:
            piece = self.s.recv(n - len(out))
            if not piece:
                raise EOFError
            out += piece
        return out

    def ask(self, kind, session=0, number=0, rest=b""):
        self.asked += 1
        self.s.sendall(self.c.seal(struct.pack("<QBQQ", self.asked, kind, session, number) + rest))
        length = self.read(4)
        m = self.c.open(length, self.read(struct.unpack("<I", length)[0]))
        which, status, version, _, _, _, body = struct.unpack_from("<QBQQBQB", m)
        assert which == self.asked
        return status, version, body, m[struct.calcsize("<QBQQBQB"):]


def key(k):
    return struct.pack("<H", len(k)) + k


def main():
    if sys.argv[1] == "vector":
        return vector()
    with open(sys.argv[2], "rb") as f:
        shared = hmac.new(b"distributed_kv key 1", f.read().strip(b" \t\r\n"), hashlib.sha256).digest()
    c = Client(sys.argv[1], shared)
    status, session, _, _ = c.ask(1)
    assert status == 0, "this node doesn't lead"
    put = (2, session, 1, struct.pack("<Q", 0) + key(b"other") + b"value")
    first = c.ask(*put)
    assert first[0] == 0 and c.ask(*put)[:2] == first[:2], "sent twice, carried out once"
    assert c.ask(5, rest=key(b"other")) == (0, first[1], 1, b"value")
    status, version, _, _ = c.ask(4, session, 2, struct.pack("<QQ", first[1], 0) + key(b"other") + b"new")
    assert status == 0 and version > first[1]
    assert c.ask(4, session, 3, struct.pack("<QQ", first[1], 0) + key(b"other") + b"no")[:2] == (2, version)
    assert c.ask(6, rest=struct.pack("<I", 9) + key(b"") + key(b"oth"))[2:] == (2, key(b"other"))
    assert c.ask(3, session, 4, key(b"other"))[0] == 0
    assert c.ask(5, rest=key(b"other"))[0] == 1
    print("all as described")


main()
