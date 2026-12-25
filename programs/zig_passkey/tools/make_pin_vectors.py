#!/usr/bin/env python3
"""PIN/UV auth protocols one and two as python-fido2 computes them. Usage: make_pin_vectors.py > pin.txt
Columns: protocol, platform's private key, authenticator's COSE_Key, platform's COSE_Key, shared secret, IV, text,
what encrypt gives, what authenticate gives for it, a token of its first 32 bytes authenticating
the text. The keys are new each time and thrown away."""
import os
from unittest import mock

from cryptography.hazmat.primitives.asymmetric import ec
from fido2 import cbor
from fido2.ctap2.pin import PinProtocolV1, PinProtocolV2

for protocol in (PinProtocolV1(), PinProtocolV2()):
    for blocks in (1, 2, 4, 4):
        peer, own, iv, text = ec.generate_private_key(ec.SECP256R1()), ec.generate_private_key(ec.SECP256R1()), os.urandom(16), os.urandom(16 * blocks)
        p = peer.public_key().public_numbers()
        key = {1: 2, 3: -25, -1: 1, -2: p.x.to_bytes(32, "big"), -3: p.y.to_bytes(32, "big")}
        with mock.patch("fido2.ctap2.pin.ec.generate_private_key", lambda curve: own):
            sent, secret = protocol.encapsulate(key)
        with mock.patch("fido2.ctap2.pin.os.urandom", lambda n: iv):
            enc = protocol.encrypt(secret, text)
        d = own.private_numbers().private_value.to_bytes(32, "big")
        columns = [d, cbor.encode(key), cbor.encode(sent), secret, iv, text, enc, protocol.authenticate(secret, enc), protocol.authenticate(secret[:32], text)]
        print(protocol.VERSION, *(c.hex() for c in columns))
