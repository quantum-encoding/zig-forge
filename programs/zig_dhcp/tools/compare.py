#!/usr/bin/env python3
"""Invented messages, read by the library and by a second reading of the RFCs in Python.

    python3 -I tools/compare.py zig-out/bin/dhcp-read SECONDS SEED

Written from RFC 2131 4.1, 2132, 3396, 3397, 3442, 8415 and 3646 and the limits in README.md, not
from the Zig source. Prints the first message that is understood in two ways, and exits with 1.
"""
import ipaddress
import random
import re
import subprocess
import sys
import time

LABEL = re.compile(rb"[A-Za-z0-9_]([A-Za-z0-9_-]{0,61}[A-Za-z0-9_])?")


class Bad(Exception):
    pass


def u(b):
    return int.from_bytes(b, "big")


def text_name(b):
    b = b.rstrip(b"\0")
    b = b[:-1] if b.endswith(b".") else b
    return b.decode() if 0 < len(b) <= 253 and all(LABEL.fullmatch(l) for l in b.split(b".")) else None


def names(d, compressed, room):
    out, at = [], 0
    while at < len(d):
        labels, p, after, low, size = [], at, None, at, 1
        while True:
            if p >= len(d):
                raise Bad
            n = d[p]
            if n == 0:
                p += 1
                break
            if n < 64:
                if p + 1 + n > len(d):
                    raise Bad
                labels.append(d[p + 1:p + 1 + n])
                size += n + 1
                if size > 255:
                    raise Bad
                p += 1 + n
            elif n >= 192 and compressed:
                if p + 2 > len(d):
                    raise Bad
                to = u(d[p:p + 2]) & 0x3fff
                if to >= low:
                    raise Bad
                after = after or p + 2
                low = p = to
            else:
                raise Bad
        at = after or p
        if labels and all(LABEL.fullmatch(l) for l in labels) and len(out) < room:
            out.append(b".".join(labels).decode())
    return out


def host4(a):
    return a[0] not in (0, 127) and a[0] < 224


def dotted(a):
    return ".".join(map(str, a))


def options4(b):
    out, at = [], 0
    while at < len(b) and b[at] != 255:
        if b[at] == 0:
            at += 1
            continue
        if at + 2 > len(b) or at + 2 + b[at + 1] > len(b):
            raise Bad
        out.append((b[at], b[at + 2:at + 2 + b[at + 1]]))
        at += 2 + b[at + 1]
    return out


TYPES = "discover offer request decline ack nak release inform".split()


def read4(b):
    if len(b) < 240 or b[0] not in (1, 2) or b[2] > 16 or b[236:240] != b"\x63\x82\x53\x63":
        raise Bad
    pieces = options4(b[240:])

    def value(code):
        v = [d for c, d in pieces if c == code]
        return b"".join(v) if v else None

    def fixed(code, n):
        v = value(code)
        if v is not None and len(v) != n:
            raise Bad
        return v

    def lenient(code, n):
        v = value(code)
        return v if v is not None and len(v) == n else None
    over = fixed(52, 1)
    if over is not None:
        if over[0] not in (1, 2, 3):
            raise Bad
        first = list(pieces)
        if over[0] & 1:
            first += options4(b[108:236])
        if over[0] & 2:
            first += options4(b[44:108])
        pieces = first
    t = fixed(53, 1)
    if t is None or not 1 <= t[0] <= 8:
        raise Bad
    head = f"{TYPES[t[0] - 1]} {u(b[4:8]):x}"
    try:
        me = b[16:20]
        lease = fixed(51, 4)
        if not host4(me) or me == bytes((192, 0, 2, 1)) or lease is None or u(lease) < 60:
            raise Bad
        mask = fixed(1, 4)
        if mask is None:
            size = 8 if me[0] < 128 else 16 if me[0] < 192 else 24
        else:
            bits = f"{u(mask):032b}"
            size = bits.count("1")
            if "01" in bits:
                raise Bad
        net = ipaddress.ip_network((me, size), strict=False)
        if size < 8 or (size < 31 and ipaddress.ip_address(me) in (net.network_address, net.broadcast_address)):
            raise Bad
    except Bad:
        return head + " unusable"
    s = u(lease)
    if s == 0xffffffff:
        t1 = t2 = 2**64 - 1
    else:
        t1, t2 = s * 1000 // 2, s * 1000 // 8 * 7
        a, c = lenient(58, 4), lenient(59, 4)
        if a and c and 30 <= u(a) < u(c) < s:
            t1, t2 = u(a) * 1000, u(c) * 1000
    out = [head, f"{dotted(me)}/{size}", str(s), str(t1), str(t2)]

    def addresses(code, key):
        v = value(code) or b""
        if len(v) % 4 == 0:
            got = [v[i:i + 4] for i in range(0, len(v), 4)]
            out.extend(f"{key}={dotted(a)}" for a in [a for a in got if host4(a)][:4])
    routes, v = None, value(121)
    if v:
        routes, at = [], 0
        while at < len(v):
            n = (v[at] + 7) // 8
            if v[at] > 32 or at + 5 + n > len(v):
                routes = None
                break
            to = ipaddress.ip_network(((v[at + 1:at + 1 + n] + b"\0" * 4)[:4], v[at]), strict=False)
            routes.append((to, v[at + 1 + n:at + 5 + n]))
            at += 5 + n
        if routes is not None and len(routes) > 32:
            routes = None
    if routes is None:
        addresses(3, "router")
    else:
        kept = [(n, a) for n, a in routes if (host4(a) or a == b"\0" * 4) and (n.prefixlen == 0 or (n.prefixlen >= 4 and host4(n.network_address.packed)))]
        out += [f"route={n},{dotted(a)}" for n, a in kept[:16]]
    addresses(6, "dns")
    addresses(42, "ntp")
    for code, key in ((15, "domain"), (12, "host")):
        n = text_name(value(code) or b"")
        if n:
            out.append(f"{key}={n}")
    try:
        out += [f"search={n}" for n in names(value(119) or b"", True, 6)]
    except Bad:
        pass
    m = lenient(26, 2)
    if m and u(m) >= 576:
        out.append(f"mtu={u(m)}")
    return " ".join(out)


def options6(b):
    out, at = [], 0
    while at < len(b):
        n = u(b[at + 2:at + 4])
        if at + 4 > len(b) or at + 4 + n > len(b):
            raise Bad
        out.append((u(b[at:at + 2]), b[at + 4:at + 4 + n]))
        at += 4 + n
    return out


TYPES6 = "solicit advertise request confirm renew rebind reply release decline reconfigure information_request".split()


def read6(b):
    if len(b) < 4 or not 1 <= b[0] <= 11:
        raise Bad
    o = options6(b[4:])
    out = [f"{TYPES6[b[0] - 1]} {u(b[1:4]):x}"]
    for code in (1, 2):
        v = [d for c, d in o if c == code]
        if len(v) > 1 or (v and not 3 <= len(v[0]) <= 130):
            return " ".join(out + ["bad-duid"])
        out += [f"duid={d.hex()}" for d in v]
    for code, d in o:
        if code not in (3, 25):
            continue
        try:
            if len(d) < 12:
                raise Bad
            inner = options6(d[12:])
        except Bad:
            return " ".join(out + ["bad-ia"])
        out.append(f"{'address' if code == 3 else 'prefix'}={d[:4].hex()},{u(d[4:8])},{u(d[8:12])}")
        for c, x in inner:
            if c != (5 if code == 3 else 26):
                continue
            try:
                size = 24 if code == 3 else 25
                if len(x) < size:
                    raise Bad
                status = [y for k, y in options6(x[size:]) if k == 13]
                if len(status) > 1 or (status and len(status[0]) < 2) or (code == 25 and x[8] > 128):
                    raise Bad
            except Bad:
                return " ".join(out + ["bad-item"])
            a, n, times = (x[:16], 128, x[16:24]) if code == 3 else (x[9:25], x[8], x[:8])
            out.append(f"item={a.hex()}/{n},{u(times[:4])},{u(times[4:])},{u(status[0][:2]) if status else 0}")
    v = [d for c, d in o if c == 23]
    if len(v) == 1 and len(v[0]) % 16 == 0:
        good = []
        for i in range(0, len(v[0]), 16):
            a = ipaddress.IPv6Address(v[0][i:i + 16])
            if not (a.is_multicast or a.is_loopback or a == ipaddress.IPv6Address(0) or a.ipv4_mapped is not None):
                good.append(f"dns={a.packed.hex()}")
        out += good[:4]
    v = [d for c, d in o if c == 24]
    if len(v) == 1:
        try:
            out += [f"search={n}" for n in names(v[0], False, 6)]
        except Bad:
            pass
    return " ".join(out)


def blob(r, n):
    k = r.randrange(4)
    if k == 0:
        return r.randbytes(n)
    if k == 1:
        return bytes(r.choice((0, 1, 2, 3, 255, 192, 32, 24, 97, 46, 45)) for _ in range(n))
    if k == 2:
        return (bytes((192, 0, 2, r.randrange(256))) * (n // 4 + 1))[:n]
    return bytes(r.choice(b"abz.-_09") for _ in range(n))


def wire_names(r):
    out = b""
    for _ in range(r.randrange(1, 9)):
        for _ in range(r.randrange(5)):
            l = blob(r, r.choice((1, 2, 3, 8, 63))) if r.randrange(4) == 0 else r.choice((b"a", b"example", b"net", b"x-y", b"_t"))
            out += bytes((len(l),)) + l
        out += bytes((192 + r.randrange(2) * (r.randrange(30) == 0), r.randrange(max(1, min(255, len(out)))))) if r.randrange(2) else b"\0"
    return out


def value4(r, code):
    k = r.randrange(6)
    if k == 0:
        return blob(r, r.randrange(20))
    if code == 119:
        return wire_names(r)
    if code == 121:
        out = b""
        for _ in range(r.randrange(1, 6) if r.randrange(9) else r.randrange(40)):
            n = r.randrange(34)
            out += bytes((n,)) + blob(r, (n + 7) // 8) + r.choice((bytes(4), blob(r, 4)))
        return out
    if code == 1:
        return ((2**32 - 1) << r.randrange(33) & (2**32 - 1)).to_bytes(4, "big")
    if code in (51, 58, 59):
        return r.choice((29, 30, 31, 59, 60, 61, 100, 3600, 2**32 - 1, r.randrange(2**32))).to_bytes(4, "big")
    if code == 26:
        return r.choice((0, 575, 576, 1500, 65535)).to_bytes(2, "big")
    if code in (12, 15):
        return r.choice((b"a.example", b"x\0", b"x.\0\0", b"-a", b"a-", b"a..b", b"a" * r.randrange(60, 66), b"ab." * 84 + r.choice((b"", b"a", b"ab")), b"$(x)"))
    if code in (52, 53):
        return bytes((r.randrange(10),))
    return blob(r, 4 * r.randrange(8))


def area(r, room):
    out = b""
    for _ in range(r.randrange(10)):
        c = r.choice((0, 1, 3, 6, 12, 15, 26, 42, 51, 53, 54, 58, 59, 119, 121, 121, 119, 255))
        if c in (0, 255) and r.randrange(3):
            continue
        v = value4(r, c)[:510]
        if c in (0, 255):
            out += bytes((c,))
        elif len(v) > 255 or (v and r.randrange(6) == 0):
            cut = 255 if len(v) > 255 else r.randrange(len(v))
            out += bytes((c, cut)) + v[:cut] + bytes((c, len(v) - cut)) + v[cut:]
        else:
            out += bytes((c, len(v))) + v
        if len(out) > room:
            break
    return (out + r.choice((b"", b"\xff")))[:room]


def make4(r):
    h = bytearray(r.randbytes(240))
    h[:4] = bytes((r.choice((1, 2, 2, 2)), 1, 6, 0))
    h[16:20] = r.choice((bytes((192, 0, 2, r.randrange(256))), bytes((10, 1, 2, 3)), r.randbytes(4)))
    h[44:108] = area(r, 64).ljust(64, b"\0")
    h[108:236] = area(r, 128).ljust(128, b"\0")
    h[236:240] = b"\x63\x82\x53\x63"
    o = bytes((53, 1, r.randrange(1, 9))) if r.randrange(9) else b""
    if r.randrange(9):
        o += b"\x33\x04" + value4(r, 51)[:4].ljust(4, b"\0")
    if r.randrange(3) == 0:
        o += bytes((52, 1, r.randrange(5)))
    return bytes(h) + o + area(r, 900)


def option6(r, code, d):
    n = len(d) if r.randrange(60) else r.randrange(300)
    return code.to_bytes(2, "big") + n.to_bytes(2, "big") + d


def make6(r):
    def lifetimes():
        return b"".join(r.choice((0, 1, 60, 3600, 2**32 - 1)).to_bytes(4, "big") for _ in range(2))

    def status():
        return option6(r, 13, r.choice((b"", b"\0", r.randrange(8).to_bytes(2, "big") + b"text"))) if r.randrange(4) == 0 else b""
    o = b""
    for _ in range(r.randrange(8)):
        c = r.choice((1, 2, 3, 3, 25, 25, 13, 23, 24, 7))
        if c in (1, 2):
            d = r.randbytes(r.choice((2, 3, 10, 14, 130, 131)))
        elif c in (3, 25):
            d = r.randbytes(12) if r.randrange(9) else r.randbytes(r.randrange(12))
            for _ in range(r.randrange(3)):
                a = r.choice((bytes(16), r.randbytes(16)))
                d += option6(r, 5, (a + lifetimes() + status())[r.randrange(20) == 0:]) if r.randrange(9) < (8 if c == 3 else 1) else option6(r, 26, lifetimes() + bytes((r.choice((0, 48, 56, 128, 129)),)) + a + status())
        elif c == 23:
            d = b"".join(r.choice((r.randbytes(16), bytes(15) + b"\1", bytes(16), bytes(10) + b"\xff\xff\1\2\3\4", b"\xfe\x80" + bytes(14), b"\xff" * 16)) for _ in range(r.randrange(7)))[r.randrange(9) == 0:]
        elif c == 24:
            d = wire_names(r) if r.randrange(3) == 0 else b"".join(b"\1a\7example" + b"\0" for _ in range(r.randrange(9)))
        else:
            d = r.randbytes(r.randrange(5))
        o += option6(r, c, d)
    return bytes((r.randrange(1, 13),)) + r.randbytes(3) + o


def main():
    seconds, r = float(sys.argv[2]), random.Random(int(sys.argv[3]))
    p = subprocess.Popen([sys.argv[1]], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    end, count, kinds = time.monotonic() + seconds, 0, {}
    while time.monotonic() < end:
        batch = []
        for _ in range(100):
            v = r.choice("46")
            m = bytearray(make4(r) if v == "4" else make6(r))
            if r.randrange(6) == 0:
                for _ in range(r.randrange(3)):
                    m[r.randrange(len(m))] = r.randrange(256)
                m = m[:r.randrange(len(m) + 1)] if r.randrange(3) == 0 else m
            batch.append((v, bytes(m)))
        p.stdin.write(b"".join(v.encode() + m.hex().encode() + b"\n" for v, m in batch))
        p.stdin.flush()
        for v, m in batch:
            got = p.stdout.readline().decode().rstrip("\n")
            try:
                want = read4(m) if v == "4" else read6(m)
            except Bad:
                want = "malformed"
            if got != want:
                print(f"{v} {m.hex()}\nlibrary {got}\nPython  {want}")
                return 1
            kind = v + (" " + want.split()[-1] if want.split()[-1] in ("malformed", "unusable") or want.split()[-1].startswith("bad") else " read")
            kinds[kind] = kinds.get(kind, 0) + 1
        count += len(batch)
    print(f"{count} messages understood alike: {kinds}")
    return 0


sys.exit(main())
