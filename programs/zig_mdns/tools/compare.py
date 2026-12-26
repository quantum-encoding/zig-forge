#!/usr/bin/env python3
"""Invented messages, read by the library and by a second reading of the RFCs in Python.

    python3 -I tools/compare.py zig-out/bin/mdns-read SECONDS SEED

Written from RFC 1035 4.1, 3597, 6762 18 and the types' own RFCs, not from the Zig source. Prints
the first message that is understood in two ways, and exits with 1.
"""
import random
import subprocess
import sys
import time

# Bytes in front of the names in the data, how many names, bytes behind (None: any number).
SHAPES = {2: (0, 1, 0), 5: (0, 1, 0), 12: (0, 1, 0), 39: (0, 1, 0), 15: (2, 1, 0), 18: (2, 1, 0), 21: (2, 1, 0), 36: (2, 1, 0),
          17: (0, 2, 0), 26: (2, 2, 0), 33: (6, 1, 0), 6: (0, 2, 20), 47: (0, 1, None)}
TYPES = [1, 28, 16, 255, 41, 13, 99, 250, 0, 24, 249, 65535] + list(SHAPES)


class Bad(Exception):
    pass


def u(b):
    return int.from_bytes(b, "big")


def name(m, at, end):
    """The name at `at` without compression, and where the next thing begins."""
    out, after, limit, jumps = b"", None, at, 0
    while True:
        if at >= end or jumps >= 16:
            raise Bad
        n = m[at]
        if n >= 192:
            if at + 2 > end:
                raise Bad
            to = u(m[at:at + 2]) & 0x3fff
            if to >= limit:
                raise Bad
            after = after or at + 2
            at = limit = to
            jumps += 1
        elif n >= 64 or at + 1 + n > end:
            raise Bad
        else:
            out += m[at:at + 1 + n]
            at += 1 + n
            if len(out) > 255:
                raise Bad
            if n == 0:
                return out, after or at


def data(m, kind, at, end):
    raw = m[at:end]
    if kind in (1, 28):
        if len(raw) != (4 if kind == 1 else 16):
            raise Bad
    if kind not in SHAPES:
        return raw
    before, count, behind = SHAPES[kind]
    if len(raw) < before:
        raise Bad
    out, at = raw[:before], at + before
    for _ in range(count):
        n, at = name(m, at, end)
        out += n
    if behind is not None and end - at != behind:
        raise Bad
    out += m[at:end]
    if len(out) > 2 * 255 + 34:
        raise Bad  # more than the library has room for
    return out


def read(m):
    if len(m) < 12 or len(m) > 8972:
        raise Bad
    flags = u(m[2:4])
    counts = [u(m[i:i + 2]) for i in (4, 6, 8, 10)]
    out = [f"{u(m[:2]):x} {flags >> 15} {flags >> 11 & 15} {flags >> 9 & 1} {flags & 15}"]
    at = 12
    for _ in range(counts[0]):
        n, at = name(m, at, len(m))
        if at + 4 > len(m):
            raise Bad
        c = u(m[at + 2:at + 4])
        out.append(f"?{n.hex()},{u(m[at:at + 2])},{c & 0x7fff},{c >> 15}")
        at += 4
    for section in range(3):
        for _ in range(counts[section + 1]):
            n, at = name(m, at, len(m))
            if at + 10 > len(m):
                raise Bad
            kind, c, ttl, size = u(m[at:at + 2]), u(m[at + 2:at + 4]), u(m[at + 4:at + 8]), u(m[at + 8:at + 10])
            at += 10
            if at + size > len(m):
                raise Bad
            try:
                d = data(m, kind, at, at + size)
                out.append(f"{section}{n.hex()},{kind},{c if pseudo(kind) else c & 0x7fff},{0 if pseudo(kind) else c >> 15},{ttl},{d.hex()}")
            except Bad:
                pass
            at += size
    return " ".join(out)


def pseudo(kind):
    # SIG, OPT, TKEY, TSIG, and the question types 251 to 255; 0 is none.
    return kind in (0, 24, 41, 249, 250) or 251 <= kind <= 255


def make(r):
    out, starts = bytearray(12), []

    def put_name():
        earlier = list(starts)
        for _ in range(r.choice((0, 1, 2, 3, 4, 40 if r.randrange(20) == 0 else 3))):
            if earlier and r.randrange(4) == 0:
                break
            starts.append(len(out))
            label = r.choice((b"_http", b"_tcp", b"local", b"box", b"\xff\0", b"a" * r.randrange(1, 64)))
            out.append(len(label))
            out.extend(label)
        else:
            if r.randrange(3) or not earlier:
                out.append(0)
                return
        to = r.choice(earlier) if r.randrange(40) else r.randrange(len(out) + 4)
        out.extend((0xc000 | to & 0x3fff).to_bytes(2, "big"))

    counts = [r.choice((0, 1, 1, 2, 5)) for _ in range(4)]
    for _ in range(counts[0]):
        put_name()
        out.extend(r.choice(TYPES).to_bytes(2, "big") + r.choice((1, 0x8001, 255, r.randrange(65536))).to_bytes(2, "big"))
    for _ in range(sum(counts[1:])):
        put_name()
        kind = r.choice(TYPES)
        out.extend(kind.to_bytes(2, "big") + r.choice((1, 0x8001, 255, r.randrange(65536))).to_bytes(2, "big") + r.randbytes(4))
        at = len(out)
        out.extend(b"\0\0")
        if kind in SHAPES and r.randrange(10):
            before, count, behind = SHAPES[kind]
            out.extend(r.randbytes(before))
            for _ in range(count):
                put_name()
            out.extend(r.randbytes(r.randrange(9) if behind is None else behind))
        else:
            out.extend(r.randbytes({1: 4, 28: 16}.get(kind, r.randrange(30)) + (r.randrange(9) == 0)))
        size = len(out) - at - 2
        if r.randrange(60) == 0:
            size = max(0, size + r.randrange(-3, 4))
        out[at:at + 2] = size.to_bytes(2, "big")
    out[:4] = r.randbytes(4)
    if r.randrange(30) == 0:
        counts[r.randrange(4)] += r.choice((1, 65000))
    for i, c in enumerate(counts):
        out[4 + 2 * i:6 + 2 * i] = min(c, 65535).to_bytes(2, "big")
    if r.randrange(5) == 0:
        for _ in range(r.randrange(4)):
            out[r.randrange(len(out))] = r.randrange(256)
        if r.randrange(3) == 0:
            del out[r.randrange(len(out)):]
    return bytes(out)


def main():
    seconds, r = float(sys.argv[2]), random.Random(int(sys.argv[3]))
    p = subprocess.Popen([sys.argv[1]], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    end, count, bad = time.monotonic() + seconds, 0, 0
    while time.monotonic() < end:
        for _ in range(200):
            m = make(r)
            p.stdin.write(m.hex().encode() + b"\n")
            p.stdin.flush()
            got = p.stdout.readline().decode().rstrip("\n")
            try:
                want = read(m)
            except Bad:
                want = "malformed"
                bad += 1
            if got != want:
                print(f"{m.hex()}\nlibrary {got}\nPython  {want}")
                return 1
            count += 1
    print(f"{count} messages understood alike, {bad} of them malformed")
    return 0


sys.exit(main())
