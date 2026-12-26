#!/usr/bin/env python3
"""Modules that are small for what they ask: bombs.py DIR writes them, to be
timed with `wasm validate` and `wasm run`."""
import sys
D = sys.argv[1]
SIZE = 64 << 20

def u(n):
    o = b""
    while True:
        o += bytes([n & 127 | (128 if n > 127 else 0)])
        n >>= 7
        if not n:
            return o

def sec(i, *parts):
    b = b"".join(parts)
    return bytes([i]) + u(len(b)) + b

def mod(name, *sections):
    b = b"\0asm\1\0\0\0" + b"".join(sections)
    assert len(b) <= SIZE, (name, len(b))
    open(f"{D}/{name}.wasm", "wb").write(b)

def func(body, decls=b"\0"):
    b = decls + body + b"\x0b"
    return u(len(b)) + b

T = sec(1, b"\1\x60\0\0")
def many(name, f, *before):
    n = (SIZE - 2_000_000) // (len(f) + 1)
    n = min(n, 1_000_000)
    mod(name, *before, T, sec(3, u(n), b"\0" * n), sec(10, u(n), f * n))

BODY = 7_600_000
mod("nested", T, sec(3, b"\x08" + b"\0" * 8), sec(10, b"\x08", func(b"\2\x40" * (BODY // 3) + b"\x0b" * (BODY // 3)) * 8))
table = b"\x41\0\x0e" + u(65520) + b"\0" * 65521
mod("br_table", T, sec(3, b"\x08" + b"\0" * 8), sec(10, b"\x08", func(table * (BODY // len(table))) * 8))
many("functions", func(b""))
many("locals", func(b"\x20\xc0\x84\x03\x1a" * 50, u(25000) + b"\2\x7f" * 25000))
n = 10_000
wide = b"\x60\0" + u(1000) + b"\x7f" * 1000
mod("wide_types", sec(1, u(60000), wide * 60000))
body = func(b"\2\1\0\x0b\0" * (BODY // 5))
mod("wide_blocks", sec(1, b"\2\x60\0\0", wide), sec(3, b"\x08" + b"\0" * 8), sec(10, b"\x08", body * 8))
near = func((b"\2\1\0\x0b\0" + b"\1" * 195) * (BODY // 200))
mod("wide_blocks_allowed", sec(1, b"\2\x60\0\0", wide), sec(3, b"\x08" + b"\0" * 8), sec(10, b"\x08", near * 8))
mod("elements", sec(1, b"\1\x60\0\0"), sec(3, b"\1\0"), sec(9, b"\1\5\x70", u(21_000_000), b"\xd0\x70\x0b" * 21_000_000), sec(10, b"\1", func(b"")))
mod("exports", T, sec(3, b"\1\0"), sec(7, u(1_000_000), b"".join(b"\7%07d\0\0" % i for i in range(1_000_000))), sec(10, b"\1", func(b"")))
mod("custom", sec(0, b"\0") * 1_000_000)
