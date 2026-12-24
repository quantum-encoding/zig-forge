#!/usr/bin/env python3
"""An independent reader and writer of zsss pictures (version 2), from the text at the top of
src/stego.zig, on the `cryptography` package (45 or later, for Argon2id).

  stego_v2.py vectors                               the values src/stego.zig's test expects
  stego_v2.py read PNG PASSWORD [LAYER]             print what is hidden
  stego_v2.py write PNG OUT PASSWORD DATA [LAYER]   hide DATA
"""
import hashlib, os, struct, sys, zlib
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.argon2 import Argon2id
from cryptography.hazmat.primitives.kdf.hkdf import HKDFExpand


def root(password, samples):
    upper = bytes(s & 0xFE for s in samples)
    salt = hashlib.sha256(b"zsss stego v2 salt" + struct.pack("<Q", len(samples)) + upper).digest()
    return Argon2id(salt=salt, length=32, iterations=3, lanes=1, memory_cost=65536).derive(password)


def expand(r, use, slot):
    info = use + struct.pack("<H", 0xFFFF if slot is None else slot)
    return HKDFExpand(hashes.SHA256(), 32, info).derive(r)


def places(r, count, slot):
    """Yield the samples of a slot in the order bits go into them."""
    at = list(range(count)) if slot is None else [slot + 256 * i for i in range(count // 256)]
    stream = Cipher(algorithms.ChaCha20(expand(r, b"zsss stego v2 order", slot), bytes(16)), None).encryptor()
    for i in range(len(at)):
        left = len(at) - i
        while True:
            w = int.from_bytes(stream.update(bytes(4)), "little")
            if w < 2**32 // left * left:
                break
        j = i + w % left
        at[i], at[j] = at[j], at[i]
        yield at[i]


def read(samples, password, slot=None):
    r = root(password, samples)
    where = places(r, len(samples), slot)
    take = lambda n: bytes(int("".join(str(samples[next(where)] & 1) for _ in range(8)), 2) for _ in range(n))
    header = take(37)
    assert header[:5] == b"ZSSS\x02", "nothing here for this password"
    sealed = take(int.from_bytes(header[5:9], "little"))
    return AESGCM(expand(r, b"zsss stego v2 key", slot)).decrypt(header[9:21], sealed + header[21:], header[:9])


def write(samples, password, data, slot=None):
    r = root(password, samples)
    head, nonce = b"ZSSS\x02" + struct.pack("<I", len(data)), os.urandom(12)
    sealed = AESGCM(expand(r, b"zsss stego v2 key", slot)).encrypt(nonce, data, head)
    message = head + nonce + sealed[-16:] + sealed[:-16]
    out, where = bytearray(samples), places(r, len(samples), slot)
    for byte in message:
        for i in range(7, -1, -1):
            p = next(where)
            out[p] = out[p] & 0xFE | byte >> i & 1
    return bytes(out)


def load(path):
    """An 8-bit PNG whose rows are not filtered: samples, and what `save` needs."""
    b, pos, idat = open(path, "rb").read(), 8, b""
    while pos < len(b):
        n, kind = struct.unpack(">I4s", b[pos : pos + 8])
        if kind == b"IHDR":
            ihdr = b[pos + 8 : pos + 8 + n]
        if kind == b"IDAT":
            idat += b[pos + 8 : pos + 8 + n]
        pos += 12 + n
    width, height = struct.unpack(">II", ihdr[:8])
    row = width * {0: 1, 2: 3, 4: 2, 6: 4}[ihdr[9]] + 1
    raw = zlib.decompress(idat)
    assert all(raw[y * row] == 0 for y in range(height)), "filtered rows"
    return b"".join(raw[y * row + 1 : (y + 1) * row] for y in range(height)), ihdr, row - 1


def save(path, samples, ihdr, row):
    chunk = lambda t, d: struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d))
    raw = b"".join(b"\0" + samples[i : i + row] for i in range(0, len(samples), row))
    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))


if __name__ == "__main__":
    a = sys.argv[1:]
    if a[:1] == ["vectors"]:
        r = root(b"correct horse", bytes(i * 7 & 255 for i in range(600)))
        print(r.hex(), expand(r, b"zsss stego v2 key", 3).hex())
        print(list(places(r, 600, None))[:8], list(places(r, 256 * 600, 3))[592:])
    elif a[:1] == ["read"]:
        layer = int(a[3]) if len(a) > 3 else None
        sys.stdout.buffer.write(read(load(a[1])[0], a[2].encode(), layer))
    elif a[:1] == ["write"]:
        samples, ihdr, row = load(a[1])
        layer = int(a[5]) if len(a) > 5 else None
        save(a[2], write(samples, a[3].encode(), a[4].encode(), layer), ihdr, row)
    else:
        sys.exit(__doc__)
