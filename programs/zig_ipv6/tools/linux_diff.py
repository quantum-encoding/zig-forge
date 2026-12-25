#!/usr/bin/env python3
"""Send the same random frames to Linux and to `Host`, and compare what comes back.

    zig build answers -Doptimize=safe
    sudo unshare -n python3 -I tools/linux_diff.py [--seed N] [--cases N] [--show N]

Must run in a network namespace of its own, and refuses to run anywhere else. Frames are built
here, field by field, without scapy: random extension header chains, options, upper layers and
Neighbor Discovery messages, then cut up, reordered, overlapped, cut short or damaged. A case is
a list of frames. The answers must be equal octet for octet, fragment identifications aside,
unless `expected` below names the reason why this host is meant to be silent or to differ. The
reason is worked out from the frames, never from the answers. Exit 1 on any other difference.
"""
import argparse
import collections
import fcntl
import os
import random
import select
import struct
import subprocess
import sys

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
A = lambda t: __import__("ipaddress").IPv6Address(t).packed
HOST_MAC, PEER_MAC = bytes.fromhex("020000000001"), bytes.fromhex("020000000099")
HOST, HOST_LL, PEER, PEER_LL = map(A, ("2001:db8::1", "fe80::ff:fe00:1", "2001:db8::99", "fe80::99"))
ALL, NODE_GROUP, NIL = map(A, ("ff02::1", "ff02::1:ff00:1", "::"))
HBH, TCP, UDP, ROUTING, FRAGMENT, ICMP, NONE, DEST = 0, 6, 17, 43, 44, 58, 59, 60


def total(data):
    if len(data) % 2:
        data += b"\0"
    s = sum(struct.unpack("!%dH" % (len(data) // 2), data))
    while s >> 16:
        s = (s & 0xFFFF) + (s >> 16)
    return s


def checksum(src, dst, proto, body):
    return 0xFFFF & ~total(src + dst + struct.pack("!II", len(body), proto) + body)


class Maker:
    def __init__(self, rng):
        self.rng, self.r, self.id = rng, rng.random, 0

    def bytes(self, n):
        return self.rng.randbytes(n)

    def options(self, why):
        out, r, padding, count = b"", self.rng, 0, 0
        for _ in range(r.choice((0, 1, 1, 2, 3, 9 if self.r() < 0.2 else 2))):
            k = r.choice(("pad1", "padn", "skip", "skip", "stop", "random"))
            if k == "pad1":
                out += b"\0"
            elif k == "padn":
                n = r.choice((0, 1, 2, 4, 5, 6))
                out += bytes((1, n)) + (bytes(n) if self.r() < 0.95 else self.bytes(n))
            else:
                t = {"skip": r.choice((0x1E, 0x3E, 0x21)), "stop": r.choice((0x7E, 0xBE, 0xFE, 0x5E, 0x9E, 0xDE)),
                     "random": r.choice((2, 6, 0x0F, 0x24, 0xA5, 0xE7))}[k]
                n = r.randrange(9)
                out += bytes((t, n)) + self.bytes(n)
        fill = -(len(out) + 2) % 8
        if self.r() < 0.05:
            fill += 8
        while fill:
            n = min(fill, 8) if self.r() < 0.9 else 1
            out += b"\0" if n == 1 else bytes((1, n - 2)) + bytes(n - 2)
            fill -= n
        if self.r() < 0.03:  # an option past the end
            out = out[:-1] + b"\x1e"
        return out

    def chain(self, why):
        """[(type, octets after the Next Header octet)]"""
        r, out = self.rng, []
        for i in range(r.choice((0, 0, 0, 1, 1, 2, 3, 10 if self.r() < 0.2 else 1))):
            k = r.choice((HBH if i == 0 or self.r() < 0.1 else DEST, DEST, ROUTING, FRAGMENT if self.r() < 0.5 else DEST))
            if k in (HBH, DEST):
                o = self.options(why)
                out.append((k, bytes(((len(o) + 2) // 8 - 1,)) + o))
            elif k == ROUTING:
                n = r.randrange(3)
                left = r.choice((0, 0, 0, 1, n, 255))
                out.append((k, bytes((2 * n, r.choice((0, 1, 5, 253, 254)), left)) + bytes(4) + self.bytes(16 * n)))
            else:  # atomic; the reserved bits are to be ignored
                out.append((k, bytes((r.choice((0, 0, 9)), 0, r.choice((0, 0, 2, 6)))) + self.bytes(4)))
        return out

    def upper(self, src, dst):
        """Protocol and body. A checksum field left zero is filled in."""
        r = self.rng
        k = r.choice(("echo", "echo", "echo", "udp", "udp", "icmp", "unknown", "none", "ns", "ns", "na", "error"))
        data = self.bytes(r.choice((0, 1, 7, 8, 31, 200, 1200)))
        if k == "echo":
            return ICMP, struct.pack("!BBHI", 128, 0 if self.r() < 0.95 else 1, 0, r.getrandbits(32)) + data
        if k == "udp":
            n = 8 + len(data)
            if self.r() < 0.1:
                n = r.choice((0, 7, 8, n + 1, n - 1, 65535))
            return UDP, struct.pack("!HHHH", 4000, 4001, n, 0) + data
        if k == "icmp":
            return ICMP, bytes((r.choice((0, 5, 100, 127, 129, 138, 144, 160, 200, 255)), r.randrange(3), 0, 0)) + data
        if k == "unknown":
            return r.choice((3, 99, 200, 253, 255)), data
        if k == "none":
            return NONE, data
        if k == "error":
            inner = struct.pack("!IHBB", 6 << 28, 8, r.choice((UDP, ICMP, TCP)), 64) + dst + src + self.bytes(8)
            return ICMP, struct.pack("!BBHI", r.choice((1, 2, 3, 4)), r.randrange(4), 0, r.choice((0, 1280, 1400))) + inner + data[:31]
        target = r.choice((HOST, HOST, HOST_LL, PEER, A("2001:db8::2"), ALL))
        o = b""
        for _ in range(r.choice((0, 1, 1, 2, 3))):
            t = r.choice((1, 1, 2, 3, 5, 14, 77))
            n = 1 if self.r() < 0.8 else r.choice((0, 2, 4))
            # Only the peer's own address, so that both sides keep knowing where to answer.
            o += bytes((t, n)) + ((PEER_MAC if t in (1, 2) else self.bytes(6)) + bytes(48))[:max(n * 8, 8) - 2]
        return ICMP, bytes((135 if k == "ns" else 136, 0 if self.r() < 0.95 else 1, 0, 0)) + \
            (bytes(4) if k == "ns" else bytes((r.choice((0, 0x20, 0x40, 0x60)), 0, 0, 0))) + target + o

    def case(self):
        r = self.rng
        src, dst = r.choice(((PEER, HOST),) * 6 + ((PEER_LL, HOST_LL), (PEER, ALL), (PEER_LL, ALL), (PEER, NODE_GROUP), (NIL, NODE_GROUP)))
        proto, body = self.upper(src, dst)
        at = {ICMP: 2, UDP: 6}.get(proto)
        if at is not None and self.r() < 0.97:
            s = checksum(src, dst, proto, body)
            body = body[:at] + struct.pack("!H", s or 0xFFFF) + body[at + 2:]
        nd = proto == ICMP and body[0] in (135, 136)
        hops = 255 if nd and self.r() < 0.9 else r.choice((1, 64, 255))
        chain = self.chain(None)

        def link(parts, last):
            """Octets of the headers, each naming the next."""
            types = [t for t, _ in parts] + [last]
            return types[0], b"".join(bytes((types[i + 1],)) + p for i, (_, p) in enumerate(parts))

        def frame(first, payload, length=None):
            group = dst[0] == 0xFF
            mac = b"\x33\x33" + dst[12:] if group else HOST_MAC
            head = struct.pack("!IHBB", 6 << 28 | r.choice((0, 0, r.getrandbits(28))), len(payload) if length is None else length, first, hops)
            return mac + PEER_MAC + b"\x86\xdd" + head + src + dst + payload

        first, headers = link(chain, proto)
        if len(headers + body) <= 1460 and self.r() < 0.6 or len(body) < 8 or any(t == FRAGMENT for t, _ in chain):
            payload = (headers + body)[:1460]
            if self.r() < 0.05:
                payload = payload[:r.randrange(len(payload) + 1)]
            f = frame(first, payload, None if self.r() < 0.95 else r.choice((0, len(payload) + 1, len(payload) // 2)))
            return [f + (b"" if self.r() < 0.9 else self.bytes(r.randrange(20)))]
        # Fragments: some of the headers go in front of the Fragment header.
        cut = r.randrange(len(chain) + 1)
        while cut and chain[cut - 1][0] == DEST and self.r() < 0.5:
            cut -= 1
        inner_first, inner = link(chain[cut:], proto)
        whole = inner + body
        self.id += 1
        pieces, at = [], 0
        while at < len(whole):
            n = r.choice((8, 16, 64, 400, 1200)) if at or self.r() < 0.1 else r.choice((64, 400, 1200))
            n = min(n, len(whole) - at)
            pieces.append((at, whole[at:at + n], at + n < len(whole)))
            at += n
        if len(pieces) > 40:
            pieces = pieces[:20] + [(pieces[20][0], whole[pieces[20][0]:][:1200], pieces[20][0] + 1200 < len(whole))]
        damage = r.choice(("", "", "", "duplicate", "overlap", "change", "lose", "odd", "two ends", "far"))
        i = r.randrange(len(pieces))
        o, d, m = pieces[i]
        if damage == "duplicate":
            pieces.insert(r.randrange(len(pieces) + 1), pieces[i])
        elif damage == "overlap" and o:
            pieces.append((o - 8, bytes(8) + d, m))
        elif damage == "change":
            pieces.append((o, bytes(len(d)), m))
        elif damage == "lose":
            pieces.pop(i)
        elif damage == "odd" and len(d) > 8:
            pieces[i] = (o, d[:-1], True)
        elif damage == "two ends":
            pieces.append((o + 8 * r.randrange(3), self.bytes(8), False))
        elif damage == "far":
            pieces.append((65528, self.bytes(r.choice((7, 8, 16))), False))
        if self.r() < 0.5:
            r.shuffle(pieces)
        out = []
        for o, d, m in pieces:
            fh = struct.pack("!BHI", r.choice((0, 0, 7)), o | r.choice((0, 0, 2, 4)) | m, self.id)
            first, headers = link(chain[:cut] + [(FRAGMENT, fh)], inner_first)
            out.append(frame(first, (headers + d)[:1460]))
        return out


# ---- where this host differs on purpose (README.md, "Limits and choices") ----

def expected(frames):
    """Reasons found in the frames of a case for not doing what Linux does."""
    why, seen = set(), {}
    for f in frames:
        b = f[14:]
        if b[4:7] == bytes(3):
            why.add("payload length 0 before hop-by-hop options")
        b = b[:40 + struct.unpack("!H", b[4:6])[0]]
        nxt, at, headers = b[6], 40, 0
        fault = False
        while nxt in (HBH, ROUTING, FRAGMENT, DEST) and len(b) - at >= 8:
            if nxt == FRAGMENT:
                field, ident = struct.unpack("!HI", b[at + 2:at + 8])
                if field & 0xFFF9:
                    data = len(b) - at - 8
                    if at > 40 and (field & 0xFFF8) + data <= 65535 < at - 40 + (field & 0xFFF8) + data:
                        why.add("past the end only with the headers in front")
                    if field & 0xFFF8 and b[at] == ICMP and (fault or field & 1 and data % 8 or at - 40 + (field & 0xFFF8) + data > 65535):
                        why.add("error about an ICMPv6 fragment whose type is not seen")
                    if not field & 0xFFF8 and data % 8:
                        why.add("a first fragment with two faults")
                    seen.setdefault(ident, []).append((field & 0xFFF8, b[at + 8:], field & 1, b[at], b[:at]))
                    break
                size = 8
            else:
                size = 8 * (b[at + 1] + 1)
                check(nxt, b[at:at + size], why)
                fault = fault or nxt == HBH and at != 40 or nxt == ROUTING and b[at + 3] or any(x > 0x3F for x in b[at + 2:at + size])
                if nxt == ROUTING and b[24] == 0xFF:
                    why.add("routing header to a group")
            headers += 1
            if nxt == FRAGMENT and "fragment" in why:
                why.add("nested")
            if nxt == FRAGMENT:
                why.add("fragment")
            nxt, at = b[at], at + size
        if "fragment" in why and (nxt == ICMP and len(b) <= at or
                                  nxt in (HBH, ROUTING, DEST) and len(b) - at >= 2 and b[at] == ICMP):
            why.add("error about an ICMPv6 fragment whose type is not seen")
        if headers > 8 or at - 40 > 512:
            why.add("limit")
        if nxt == FRAGMENT and len(b) - at < 8:
            why.add("cut inside a Fragment header")
        udp(nxt, b[at:], why)
        if nxt == ICMP and len(b) - at >= 8 and b[at] in (135, 136) and len(b) - at >= 24:
            o = b[at + 24:]
            while len(o) >= 2 and o[1]:
                if o[0] in (1, 2) and o[1] != 1:
                    why.add("link-layer address of another length")
                o = o[8 * o[1]:]
        if nxt == ICMP and len(b) - at >= 8 and b[at] == 128 and b[at + 1]:
            why.add("echo request with a code")
    for pieces in seen.values():
        have = {}
        for o, d, m, n, _ in pieces:
            for i, c in enumerate(d):
                if o + i in have:
                    why.add("again")
                have[o + i] = c
        whole = bytes(have.get(i, 0) for i in range(max(have, default=-1) + 1)) if len(have) < 9000 else b""
        nxt, at, headers = pieces[0][3], 0, 0
        if nxt == HBH:
            why.add("hop-by-hop options after the Fragment header")
        first = next((d for o, d, _, _, _ in pieces if o == 0), b"")
        while nxt in (HBH, ROUTING, FRAGMENT, DEST) and len(whole) - at >= 8:
            if nxt == FRAGMENT:
                why.add("nested")
                break
            size = 8 * (whole[at + 1] + 1)
            check(nxt, whole[at:at + size], why)
            if pieces[0][4][24] == 0xFF and nxt == ROUTING:
                why.add("routing header to a group")
            if pieces[0][4][24] == 0xFF and nxt == DEST:
                why.add("option in a reassembled multicast packet")
            nxt, at, headers = whole[at], at + size, headers + 1
        udp(nxt, whole[at:], why)
        if nxt == ICMP and len(whole) - at >= 8 and whole[at] == 128 and whole[at + 1]:
            why.add("echo request with a code")
        if first and not whole_chain(pieces[0][3], first):
            why.add("headers beyond the first fragment")
        if len(have) > 8192:
            why.add("limit")
    why.discard("fragment")
    return why


def whole_chain(nxt, d):
    while nxt in (HBH, ROUTING, DEST):
        if len(d) < 8 or len(d) < 8 * (d[1] + 1):
            return False
        nxt, d = d[0], d[8 * (d[1] + 1):]
    return nxt in (FRAGMENT, NONE) or len(d) >= {ICMP: 8, UDP: 8, TCP: 20}.get(nxt, 1)


def udp(proto, d, why):
    if proto == UDP and len(d) >= 8:
        n = struct.unpack("!H", d[4:6])[0]
        if n == 0:
            why.add("UDP length 0")
        elif n < len(d):
            why.add("Linux quotes only what the UDP length covers")


def check(kind, h, why):
    if kind == ROUTING:
        return
    at, padding, options = 2, 0, 0
    while at < len(h):
        if h[at] == 0:
            size, padding = 1, padding + 1
        elif at + 1 >= len(h):
            why.add("option past the end")
            return
        else:
            size = 2 + h[at + 1]
            if at + size > len(h):
                why.add("option past the end")
            if h[at] == 1:
                padding += size
                if any(h[at + 2:at + size]):
                    why.add("padding")
            else:
                padding, options = 0, options + 1
        if padding > 7:
            why.add("padding")
        at += size
    if options > 8:
        why.add("limit")


# ---- the two sides ----

def ip(*args):
    subprocess.run(["ip", *args], check=True)


def sysctl(path, value):
    with open("/proc/sys/net/ipv6/" + path, "w") as f:
        f.write(str(value))


def linux():
    fd = os.open("/dev/net/tun", os.O_RDWR | os.O_NONBLOCK)
    fcntl.ioctl(fd, 0x400454CA, struct.pack("16sH22x", b"t0", 0x0002 | 0x1000))
    ip("link", "set", "lo", "up")
    ip("link", "set", "t0", "address", "02:00:00:00:00:01")
    for name in ("accept_ra", "accept_dad", "dad_transmits", "router_solicitations"):
        sysctl("conf/t0/" + name, 0)
    sysctl("auto_flowlabels", 0)
    sysctl("icmp/ratelimit", 0)
    sysctl("icmp/ratemask", 255)  # and no global limit for the types that matter here
    ip("link", "set", "t0", "up")
    ip("addr", "add", "2001:db8::1/64", "dev", "t0", "nodad")
    for peer in ("2001:db8::99", "fe80::99"):
        ip("neigh", "add", peer, "lladdr", "02:00:00:00:00:99", "dev", "t0", "nud", "permanent")
    while select.select([fd], [], [], 3)[0]:
        os.read(fd, 2000)
    return fd


MARK = struct.pack("!BBHI", 128, 0, 0, 0xA5A5A5A5) + b"the end of the answers"
MARK = MARK[:2] + struct.pack("!H", checksum(PEER, HOST, ICMP, MARK)) + MARK[4:]
MARK = HOST_MAC + PEER_MAC + b"\x86\xdd" + struct.pack("!IHBB", 6 << 28, len(MARK), ICMP, 64) + PEER + HOST + MARK


def ask(fd, f):
    """What Linux answers: everything before the answer to an echo request sent right after."""
    os.write(fd, f)
    os.write(fd, MARK)
    out = []
    while True:
        if not select.select([fd], [], [], 5)[0]:
            sys.exit("Linux does not answer the marker")
        g = os.read(fd, 2000)
        if g[54:55] == b"\x81" and g[58:] == MARK[58:]:
            return out
        # Not its MLD reports, nor its own questions about neighbors.
        if g[12:14] == b"\x86\xdd" and g[20] != 0 and not (g[20] == ICMP and g[54] in (133, 135)):
            out.append(g)


def mask(g):
    """Fragment identifications are random, and Linux copies the traffic class of an echo request."""
    g = g[:14] + b"\x60\0" + g[16:]
    return g[:58] + bytes(4) + g[62:] if g[20] == FRAGMENT else g


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--cases", type=int, default=20000)
    ap.add_argument("--show", type=int, default=5)
    o = ap.parse_args()
    if [x.split(":")[0].strip() for x in open("/proc/net/dev").readlines()[2:]] != ["lo"]:
        sys.exit("refusing to run: this is not a fresh network namespace")
    fd = linux()
    ours = subprocess.Popen([os.path.join(HERE, "zig-out/bin/zig-ipv6-answers")], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    maker, tally, bad = Maker(random.Random(o.seed)), collections.Counter(), 0
    for n in range(o.cases):
        frames = maker.case()
        theirs, mine = [], []
        for f in frames:
            if len(f) < 54:
                continue
            theirs += [mask(g) for g in ask(fd, f)]
            ours.stdin.write(f.hex().encode() + b"\n")
            ours.stdin.flush()
            line = ours.stdout.readline().split()
            if not line:
                sys.exit("the host died on seed %d case %d: %s" % (o.seed, n, [f.hex() for f in frames]))
            mine += [mask(bytes.fromhex(x.decode())) for x in line if x != b"-"]
        tally["frames"] += len(frames)
        if theirs == mine:
            tally["same answer" if mine else "both silent"] += 1
            continue
        why = expected(frames)
        if why:
            tally["explained"] += 1
            tally.update("  may differ: " + w for w in why)
            continue
        bad += 1
        if bad <= o.show:
            print("DIFFERENT, seed %d case %d" % (o.seed, n))
            for name, list_ in (("sent", frames), ("linux", theirs), ("host", mine)):
                for x in list_ or [b""]:
                    print("  %-6s%s" % (name, x[:14 + 160].hex() or "-"))
    ours.stdin.close()
    if ours.wait() != 0:
        sys.exit("the host ended with an error")
    for k, v in sorted(tally.items()):
        print("%8d  %s" % (v, k))
    print("%8d  unexplained" % bad)
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
