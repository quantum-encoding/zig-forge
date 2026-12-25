#!/usr/bin/env python3
"""A second set of questions for the Linux kernel, made to be awkward, without scapy.

    python3 -I tools/walk.py --seed N --cases N [--only KIND,...] OUT.vec
    zig build replay && zig-out/bin/replay OUT.vec

Where tools/oracle.py sends plausible traffic, this sends what an attacker might: addresses and
ports on the edges of overlapping prefixes and ranges, TCP segments scattered around the edges
of the window, ICMP errors with damaged quotations, packets with octets changed and checksums made
right again, and new rules in the middle of connections. The file format is oracle.py's, described
in src/replay.zig. Needs nft, ip and a user namespace, or root; it re-runs itself in a network
namespace of its own and touches no other.
"""
import argparse
import fcntl
import ipaddress
import os
import random
import socket
import struct
import subprocess
import sys
import time

if os.environ.get("ZFW_WALK_NS") != "1":
    os.environ["ZFW_WALK_NS"] = "1"
    os.execvp("unshare", ["unshare", "-n" if os.getuid() == 0 else "-Urn", sys.executable, "-I"] + sys.argv)

TCP, UDP, ICMP, ICMP6 = 6, 17, 1, 58
FIN, SYN, RST, PSH, ACK, URG = 1, 2, 4, 8, 16, 32


# ---- packets ----


def ones(data):
    if len(data) % 2:
        data += b"\0"
    s = sum(struct.unpack("!%dH" % (len(data) // 2), data))
    while s >> 16:
        s = (s & 0xFFFF) + (s >> 16)
    return s


def seal(src, dst, proto, body):
    """Put the right transport checksum in."""
    at = {TCP: 16, UDP: 6, ICMP: 2, ICMP6: 2}.get(proto)
    if at is None or len(body) < at + 2:
        return body
    b = body[:at] + b"\0\0" + body[at + 2:]
    pseudo = b"" if proto == ICMP else src + dst + struct.pack("!II", len(b), proto)
    c = 0xFFFF & ~ones(pseudo + b)
    if proto == UDP and c == 0:
        c = 0xFFFF
    return b[:at] + struct.pack("!H", c) + b[at + 2:]


def ip(src, dst, proto, body, ttl=64, ident=1, field=0):
    if len(src) == 4:
        h = struct.pack("!BBHHHBBH", 0x45, 0, 20 + len(body), ident, field, ttl, proto, 0) + src + dst
        return h[:10] + struct.pack("!H", 0xFFFF & ~ones(h)) + h[12:] + body
    return struct.pack("!IHBB", 6 << 28, len(body), proto, ttl) + src + dst + body


def whole(src, dst, proto, body, **kw):
    return ip(src, dst, proto, seal(src, dst, proto, body), **kw)


def tcp(sp, dp, flags, seq, ack=0, win=1000, data=b"", scale=None):
    opts = b"" if scale is None else bytes((3, 3, scale, 0))
    return struct.pack("!HHIIBBHHH", sp, dp, seq & 0xFFFFFFFF, ack & 0xFFFFFFFF, (5 + len(opts) // 4) << 4, flags, win, 0, 0) + opts + data


def udp(sp, dp, data=b""):
    return struct.pack("!HHHH", sp, dp, 8 + len(data), 0) + data


def echo(fam, reply, ident, data=b"ping"):
    kind = (0 if reply else 8) if fam == 4 else (129 if reply else 128)
    return struct.pack("!BBHHH", kind, 0, 0, ident, 1) + data


# ---- the kernel ----


def sh(*argv, text=None):
    r = subprocess.run(argv, input=text, text=True, capture_output=True)
    if r.returncode:
        sys.exit("%s: %s\n%s" % (" ".join(argv), r.stderr, text or ""))


class Netfilter:
    """A netlink socket: verdicts come in through NFLOG group 1, and connections can be flushed."""

    def __init__(self):
        self.s = socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, 12)
        self.s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1 << 21)
        self.s.bind((0, 0))
        for kind, data in (1, b"\1\0\0\0"), (2, struct.pack("!IBxxx", 0, 1)), (5, struct.pack("!I", 1)):
            size = {1: 1, 2: 6, 5: 4}[kind]
            self.ask(4 << 8 | 1, struct.pack("!BBH", 0, 0, 1) + struct.pack("=HH", 4 + size, kind) + data)

    def ask(self, kind, body):
        self.s.setblocking(True)
        self.s.send(struct.pack("=IHHII", 16 + len(body), kind, 5, 0, 0) + body)
        while True:
            m = self.s.recv(1 << 16)
            if struct.unpack("=H", m[4:6])[0] == 2:
                error = struct.unpack("=i", m[16:20])[0]
                if error:
                    sys.exit("netlink: error %d" % error)
                break
        self.s.setblocking(False)

    def flush(self):
        self.ask(1 << 8 | 2, struct.pack("!BBH", 0, 0, 0))

    def verdicts(self):
        out = []
        while True:
            try:
                m = self.s.recv(1 << 17)
            except BlockingIOError:
                return out
            while len(m) >= 20:
                size, kind = struct.unpack("=IH", m[:6])
                a = m[20:size] if kind == 4 << 8 else b""
                while len(a) >= 4:
                    n, k = struct.unpack("=HH", a[:4])
                    if k == 10:
                        out.append(a[4:n].rstrip(b"\0").decode())
                    a = a[(n + 3) & ~3:]
                m = m[(size + 3) & ~3:]


class Kernel:
    def __init__(self):
        self.fds = {}
        for name, d, net in ("t0", "in", 1), ("t1", "out", 2):
            fd = os.open("/dev/net/tun", os.O_RDWR | os.O_NONBLOCK)
            fcntl.ioctl(fd, 0x400454CA, struct.pack("16sH22x", name.encode(), 0x1001))
            self.fds[d] = fd
        for k, v in {"ipv4/ip_forward": 1, "ipv6/conf/all/forwarding": 1, "ipv4/conf/all/rp_filter": 0,
                     "ipv4/conf/default/rp_filter": 0, "ipv4/icmp_ratemask": 0}.items():
            with open("/proc/sys/net/" + k, "w") as f:
                f.write(str(v))
        for name, net in ("t0", 1), ("t1", 2):
            sh("ip", "link", "set", name, "mtu", "65535", "up")
            sh("ip", "addr", "add", "10.%d.0.1/16" % net, "dev", name)
            sh("ip", "-6", "addr", "add", "2001:db8:%d::1/48" % net, "dev", name, "nodad")
        sh("nft", "-f", "-", text=nft([], {"in": "drop", "out": "drop"}))  # loads connection tracking
        self.log = Netfilter()
        with open("/proc/sys/net/netfilter/nf_conntrack_tcp_loose", "w") as f:
            f.write("0")

    def judge(self, d, data):
        try:
            os.write(self.fds[d], data)
        except OSError:
            pass
        got = self.log.verdicts()
        for fd in self.fds.values():
            try:
                while True:
                    os.read(fd, 1 << 17)
            except BlockingIOError:
                pass
        if len(got) > 1:
            sys.exit("one packet, several verdicts: %r" % got)
        return got[0] if got else "drop/none"


# ---- rules ----


class Rule:
    def __init__(self, direction, verdict, proto=None, src=None, dst=None, sport=None, dport=None, family=None):
        self.direction, self.verdict, self.proto, self.family = direction, verdict, proto, family
        self.src, self.dst, self.sport, self.dport = src, dst, sport, dport  # (negated, [items])

    def zfw(self):
        s = "%s %s" % (self.verdict, self.direction)
        if self.family:
            s += " ipv%d" % self.family
        if self.proto:
            s += " " + {TCP: "tcp", UDP: "udp", ICMP: "icmp", ICMP6: "icmpv6"}.get(self.proto, "proto %d" % self.proto)
        for word, addr, port in ("from", self.src, self.sport), ("to", self.dst, self.dport):
            if addr or port:
                s += " " + word
            for name, x in ("", addr), (" port", port):
                if x:
                    s += name + (" !" if x[0] else "") + " { " + ", ".join(map(str, x[1])) + " }"
        return s

    def nft(self, i, sets):
        """nft matches one IP version at a time, so a rule about addresses becomes one of each."""
        out = []
        for fam in 4, 6:
            if self.family not in (None, fam) or (self.proto, fam) in ((ICMP, 6), (ICMP6, 4)):
                continue
            m = ["meta nfproto ipv%d" % fam]
            if self.proto:
                m.append("meta l4proto %d" % self.proto)
            for word, x in ("saddr", self.src), ("daddr", self.dst):
                if not x:
                    continue
                items = [n for n in x[1] if n.version == fam]
                if items:
                    name = "s%d" % len(sets)
                    sets.append("set %s { type ipv%d_addr; flags interval; auto-merge; elements = { %s } }" % (name, fam, ", ".join(map(str, items))))
                    m.append("%s %s %s@%s" % ("ip" if fam == 4 else "ip6", word, "!= " if x[0] else "", name))
                elif not x[0]:
                    m = None
                    break
            if m is None:
                continue
            for word, x in ("sport", self.sport), ("dport", self.dport):
                if x:
                    name = "s%d" % len(sets)
                    sets.append("set %s { type inet_service; flags interval; auto-merge; elements = { %s } }" % (name, ", ".join(x[1])))
                    m.append("th %s %s@%s" % (word, "!= " if x[0] else "", name))
            out.append(" ".join(m) + ' log prefix "%s/%d" group 1 %s' % (self.verdict, i, self.verdict))
        return out


def nft(rules, defaults):
    sets, chains = [], []
    for d in "in", "out":
        body = [line for i, r in enumerate(rules) if r.direction == d for line in r.nft(i, sets)]
        body.append('log prefix "%s/default" group 1 %s' % (defaults[d], defaults[d]))
        chains.append("chain c_%s {\n%s\n}" % (d, "\n".join(body)))
    hook = """chain f { type filter hook forward priority 0; policy drop;
ct state invalid log prefix "drop/invalid" group 1 drop
ct state established log prefix "accept/established" group 1 accept
ct state related log prefix "accept/related" group 1 accept
iifname "t0" jump c_in
iifname "t1" jump c_out
}"""
    return "flush ruleset\ntable inet z {\n%s\n}\n" % "\n".join(sets + chains + [hook])


class Case:
    loaded = None

    def __init__(self, k, name, rules, d_in="drop", d_out="accept"):
        self.k, self.lines = k, ["case " + name]
        k.log.flush()
        self.load(rules, d_in, d_out)

    def load(self, rules, d_in="drop", d_out="accept"):
        self.lines += ["rule default in " + d_in, "rule default out " + d_out] + ["rule " + r.zfw() for r in rules]
        text = nft(rules, {"in": d_in, "out": d_out})
        if Case.loaded != text:
            sh("nft", "-f", "-", text=text)
            Case.loaded = text

    def reload(self, rules, d_in, d_out):
        self.lines.append("reload")
        self.load(rules, d_in, d_out)

    def send(self, d, data, mark=None):
        now = time.monotonic_ns()
        v = self.k.judge(d, data)
        self.lines.append("pkt %s %d %s %s%s" % (d, now, data.hex(), v, " ~" + mark if mark else ""))
        return v

    def note(self, d, data):
        """A fragment before the last one, or a repeated one: no verdict to compare."""
        now = time.monotonic_ns()
        v = self.k.judge(d, data)
        assert v == "drop/none", v
        self.lines.append("pkt %s %d %s lost" % (d, now, data.hex()))


# ---- what is sent ----

SIDE = {"in": (1, 2), "out": (2, 1)}


def address(rng, fam, net, near=()):
    """An address in the network, often just inside or outside one of the prefixes `near`."""
    if near and rng.random() < 0.8:
        p = rng.choice(near)
        first = int(p.network_address)
        x = rng.choice((first, first - 1, first + p.num_addresses - 1, first + p.num_addresses, first + rng.randrange(p.num_addresses)))
    else:
        x = int(net[2]) + rng.randrange(1 << 14)
    lo, hi = int(net[2]), int(net[-2]) if fam == 4 else int(net[2]) + (1 << 79)
    return min(max(x, lo), hi).to_bytes(4 if fam == 4 else 16, "big")


NETS = {(4, n): ipaddress.ip_network("10.%d.0.0/16" % n) for n in (1, 2)}
NETS.update({(6, n): ipaddress.ip_network("2001:db8:%d::/48" % n) for n in (1, 2)})


def prefixes(rng, side):
    out = []
    for _ in range(rng.choice((1, 1, 2, 4, 8))):
        fam = rng.choice((4, 6))
        net = NETS[fam, side]
        top = net.max_prefixlen
        n = rng.choice((0, 8, net.prefixlen, rng.randint(net.prefixlen, top), rng.randint(net.prefixlen, top), top))
        base = int(net[0]) | rng.choice((0, rng.randrange(1 << 12), rng.randrange(net.num_addresses)))
        # Half of them inside or around one already there.
        same = [p for p in out if p.version == fam]
        if same and rng.random() < 0.5:
            base = int(rng.choice(same)[0]) + rng.randrange(4)
        out.append(ipaddress.ip_network((base & ((1 << top) - (1 << (top - n))), n)))
    return out


def ports(rng):
    out = []
    for _ in range(rng.choice((1, 1, 2, 5))):
        a = rng.choice((0, 1, 22, 53, 80, 1023, 1024, 65534, 65535, rng.randrange(65536)))
        b = min(65535, a + rng.choice((0, 0, 1, 10, 1000, 65535)))
        out.append("%d" % a if a == b else "%d-%d" % (a, b))
    return out


def some_rules(rng):
    rules = []
    for _ in range(rng.randint(1, 10)):
        d = rng.choice(("in", "in", "out"))
        s, t = SIDE[d]
        proto = rng.choice((None, TCP, TCP, UDP, UDP, ICMP, ICMP6, 46, 89))
        r = Rule(d, rng.choice(("accept", "drop")), proto=proto)
        if rng.random() < 0.6:
            r.src = (rng.random() < 0.25, prefixes(rng, s))
        if rng.random() < 0.5:
            r.dst = (rng.random() < 0.25, prefixes(rng, t))
        if proto in (TCP, UDP):
            if rng.random() < 0.3:
                r.sport = (rng.random() < 0.25, ports(rng))
            if rng.random() < 0.7:
                r.dport = (rng.random() < 0.25, ports(rng))
        # The compiler refuses a rule that can match no packet.
        fams = [{n.version for n in x[1]} for x in (r.src, r.dst) if x and not x[0]]
        fams.append({ICMP: {4}, ICMP6: {6}}.get(proto, {4, 6}))
        fams.append({4, 6})
        if set.intersection(*fams):
            rules.append(r)
    return rules


def opening(rng, rules):
    """The first packet of something, aimed at the edges of one of the rules."""
    r = rng.choice(rules) if rules else None
    d = r.direction if r and rng.random() < 0.9 else rng.choice(("in", "out"))
    s, t = SIDE[d]
    fam = rng.choice((4, 6))
    pick = lambda x, side: address(rng, fam, NETS[fam, side], [p for p in x[1] if p.version == fam and p.num_addresses < 1 << 90] if x else ())
    a, b = (pick(r.src, s), pick(r.dst, t)) if r else (pick(None, s), pick(None, t))

    def port(x):
        if x and rng.random() < 0.85:
            lo, _, hi = rng.choice(x[1]).partition("-")
            lo, hi = int(lo), int(hi or lo)
            return rng.choice((lo, hi, max(lo - 1, 0), min(hi + 1, 65535), rng.randint(lo, hi)))
        return rng.randrange(65536)

    sp, dp = (port(r.sport), port(r.dport)) if r else (port(None), port(None))
    proto = r.proto if r and r.proto and rng.random() < 0.9 else rng.choice((TCP, UDP, ICMP if fam == 4 else ICMP6, 89))
    if proto in (ICMP, ICMP6):
        proto = ICMP if fam == 4 else ICMP6
    body = {TCP: lambda: tcp(sp, dp, SYN, rng.getrandbits(32)), UDP: lambda: udp(sp, dp, b"x"),
            ICMP: lambda: echo(4, False, sp), ICMP6: lambda: echo(6, False, sp)}.get(proto, lambda: bytes(16))()
    return d, a, b, proto, body


def case_edges(k, rng, name):
    rules = some_rules(rng)
    c = Case(k, name, rules, rng.choice(("drop", "accept")), rng.choice(("drop", "accept")))
    for _ in range(40):
        d, a, b, proto, body = opening(rng, rules)
        k.log.flush()  # every packet starts something
        c.lines.append("forget")
        c.send(d, whole(a, b, proto, body))
    return c


def case_reload(k, rng, name):
    """New rules while connections are open: those go on, whatever is new meets the new rules."""
    rules = some_rules(rng)
    c = Case(k, name, rules, "drop", "accept")
    open_ = []
    for turn in range(3):
        for _ in range(12):
            d, a, b, proto, body = opening(rng, rules)
            if proto not in (UDP, ICMP, ICMP6):
                proto, body = UDP, udp(rng.randrange(65536), rng.randrange(65536))
            if c.send(d, whole(a, b, proto, body)).startswith("accept"):
                open_.append((d, a, b, proto, body))
        for d, a, b, proto, body in rng.sample(open_, min(len(open_), 8)):
            back = udp(*reversed(struct.unpack("!HH", body[:4]))) if proto == UDP else echo(len(a), True, struct.unpack("!H", body[4:6])[0]) if proto == ICMP else echo(6, True, struct.unpack("!H", body[4:6])[0])
            c.send("out" if d == "in" else "in", whole(b, a, proto, back))
            c.send(d, whole(a, b, proto, body))
        rules = some_rules(rng)
        c.reload(rules, rng.choice(("drop", "accept")), rng.choice(("drop", "accept")))
        open_ = [x for x in open_ if x[3] != TCP]
        # The kernel forgets nothing that was answered; what was not is asked about again.
        k.log.flush()
        c.lines.append("forget")
        open_ = []
        d, a, b, proto, body = opening(rng, rules)
        if proto == UDP and c.send(d, whole(a, b, UDP, body)).startswith("accept"):
            back = udp(*reversed(struct.unpack("!HH", body[:4])))
            c.send("out" if d == "in" else "in", whole(b, a, UDP, back))
            rules = some_rules(rng)
            c.reload(rules, "drop", "drop")
            for _ in range(2):
                c.send(d, whole(a, b, UDP, body))
                c.send("out" if d == "in" else "in", whole(b, a, UDP, back))
    return c


def case_tcp(k, rng, name):
    """A connection that is mostly sound, with every field drawn around the edge that matters."""
    c = Case(k, name, [Rule("in", "accept", proto=TCP)])
    fam = rng.choice((4, 6))
    d = rng.choice(("in", "out"))
    a, b = (address(rng, fam, NETS[fam, n]) for n in SIDE[d])
    port = rng.randrange(1, 65536)

    class Side:
        def __init__(self, addr, port, d):
            self.addr, self.port, self.d = addr, port, d
            self.nxt = rng.choice((rng.getrandbits(32), 0xFFFFFFFF - rng.randrange(2000)))
            self.scale = rng.choice((None, 0, 1, 3, 14, 15))
            self.win = rng.choice((0, 1, 500, 2000, 65535))

    x, y = Side(a, port, d), Side(b, 80, "out" if d == "in" else "in")
    wild = rng.choice((0.0, 0.1, 0.3, 0.6))

    def send(me, peer, flags, seq, ack, data=b"", scale=None, win=None):
        return c.send(me.d, whole(me.addr, peer.addr, TCP, tcp(me.port, peer.port, flags, seq, ack, me.win if win is None else win, data, scale)), "tcp").startswith("accept")

    send(x, y, SYN, x.nxt, 0, scale=x.scale)
    x.nxt += 1
    if rng.random() < 0.9:
        send(y, x, SYN | ACK, y.nxt, x.nxt, scale=y.scale)
        y.nxt += 1
        if rng.random() < 0.95:
            send(x, y, ACK, x.nxt, y.nxt)
    for _ in range(rng.randint(2, 20)):
        me, peer = rng.choice(((x, y), (y, x)))
        shift = min(peer.scale or 0, 14) if x.scale is not None and y.scale is not None else 0
        room = peer.win << shift
        flags = rng.choice((ACK, ACK, ACK | PSH, ACK, FIN | ACK, RST, RST | ACK, SYN, SYN | ACK) if rng.random() < wild else (ACK, ACK | PSH, ACK, ACK, FIN | ACK if rng.random() < 0.3 else ACK))
        n = rng.choice((0, 0, 1, 100, min(room, 600), min(room + 1, 600)))
        seq, ack = me.nxt, peer.nxt
        if rng.random() < wild:
            seq += rng.choice((-1, 1, room, room - n, room - n + 1, -room, -room - 1, -66000, 1 << 20, 1 << 31, -(1 << 20)))
        if rng.random() < wild:
            ack += rng.choice((-1, 1, -room, -66000, -70000, 1 << 20, 1 << 31, -(1 << 20)))
        if rng.random() < 0.2:
            me.win = rng.choice((0, 1, 500, 2000, 65535))
        if send(me, peer, flags, seq, ack if flags & ACK else 0, bytes(n), me.scale if flags & SYN else None) and seq == me.nxt and not flags & (RST | SYN):
            me.nxt += n + (flags & FIN)
    return c


def case_quotes(k, rng, name):
    """ICMP errors about live connections, with octets of the quotation changed."""
    c = Case(k, name, [Rule("in", "accept")])
    for _ in range(6):
        fam = rng.choice((4, 6))
        d = rng.choice(("in", "out"))
        back = "out" if d == "in" else "in"
        a, b = (address(rng, fam, NETS[fam, n]) for n in SIDE[d])
        proto = rng.choice((TCP, UDP, ICMP if fam == 4 else ICMP6))
        sp, dp = rng.randrange(1, 65536), rng.randrange(1, 65536)
        body = {TCP: tcp(sp, dp, SYN, 7), UDP: udp(sp, dp, bytes(8))}.get(proto, echo(fam, False, sp))
        reply = {TCP: tcp(dp, sp, SYN | ACK, 9, 8), UDP: udp(dp, sp, bytes(8))}.get(proto, echo(fam, True, sp))
        c.send(d, whole(a, b, proto, body))
        answered = rng.random() < 0.6
        if answered:
            c.send(back, whole(b, a, proto, reply))
        for _ in range(8):
            # About the packet that asked, from beyond; or about the answer, from this side.
            about, way, to = (whole(a, b, proto, body), back, a) if not answered or rng.random() < 0.6 else (whole(b, a, proto, reply), d, b)
            q = bytearray(about)
            h = 20 if fam == 4 else 40
            if rng.random() < 0.6:
                for _ in range(rng.choice((1, 1, 2))):
                    # Of an IPv6 quotation's fixed header only addresses and next header matter.
                    at = rng.choice((rng.randrange(h + 8), h + rng.randrange(8), h - 1, 9 if fam == 4 else 6))
                    q[at] = rng.choice((q[at] ^ (1 << rng.randrange(8)), rng.randrange(256)))
                if fam == 4 and rng.random() < 0.9:
                    q[0] = 0x45
                if fam == 4 and rng.random() < 0.9:
                    q[10:12] = b"\0\0"
                    q[10:12] = struct.pack("!H", 0xFFFF & ~ones(bytes(q[:20])))
            if fam == 4:
                kind, code = rng.choice(((3, rng.randrange(16)), (11, 0), (11, 1), (12, 0)))
            else:
                kind, code = rng.choice(((1, rng.randrange(7)), (2, 0), (3, 0), (4, rng.randrange(3))))
            router = address(rng, fam, NETS[fam, SIDE[way][0]])
            data = struct.pack("!BBHI", kind, code, 0, 1400 if kind == 2 else 0) + bytes(q)
            c.send(way, whole(router, to, ICMP if fam == 4 else ICMP6, data), "quote")
    return c


def case_octets(k, rng, name):
    """Openings with octets changed, checksums right, against rules that accept everything."""
    c = Case(k, name, [], "accept", "accept")
    for _ in range(40):
        d, a, b, proto, body = opening(rng, [])
        k.log.flush()
        c.lines.append("forget")
        b_ = bytearray(body)
        for _ in range(rng.choice((0, 1, 2))):
            b_[rng.randrange(len(b_))] = rng.randrange(256)
        n = rng.choice((len(b_), len(b_), rng.randrange(len(b_) + 1)))
        p = bytearray(whole(a, b, proto, bytes(b_[:n])))
        if len(a) == 4 and rng.random() < 0.3:
            at = rng.choice((0, 2, 3, 6, 7, 9))
            p[at] = rng.choice((p[at] ^ (1 << rng.randrange(8)), rng.randrange(256)))
            p[10:12] = b"\0\0"
            h = min(max(20, (p[0] & 15) * 4), len(p) & ~1)
            p[10:12] = struct.pack("!H", 0xFFFF & ~ones(bytes(p[:h])))
        elif len(a) == 16 and rng.random() < 0.3:
            at = rng.choice((4, 5, 6))
            p[at] = rng.randrange(256) if at == 6 else p[at] ^ (1 << rng.randrange(8))
        at = 9 if p[0] >> 4 == 4 else 6
        if len(a) == 4 and struct.unpack("!H", p[6:8])[0] & 0x3FFF:
            c.note(d, bytes(p))  # a fragment, whose datagram never becomes whole
        elif p[at] not in (33, 47, 132, 136):  # DCCP, GRE, SCTP, UDP-Lite: Linux looks inside
            c.send(d, bytes(p), "octets")
    return c


KINDS = {"edges": case_edges, "reload": case_reload, "tcp": case_tcp, "quotes": case_quotes, "octets": case_octets}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--cases", type=int, default=100)
    ap.add_argument("--only", default=",".join(KINDS))
    ap.add_argument("out")
    o = ap.parse_args()
    if [x.split(":")[0].strip() for x in open("/proc/net/dev").readlines()[2:]] != ["lo"]:
        sys.exit("refusing to run: this is not a fresh network namespace")
    rng, k = random.Random(o.seed), Kernel()
    with open(o.out, "w") as f:
        f.write("# tools/walk.py --seed %d --cases %d --only %s; Linux %s\n" % (o.seed, o.cases, o.only, os.uname().release))
        for i in range(o.cases):
            kind = rng.choice(o.only.split(","))
            f.write("\n".join(KINDS[kind](k, rng, "%s-%d-%d" % (kind, o.seed, i)).lines) + "\n")


main()
