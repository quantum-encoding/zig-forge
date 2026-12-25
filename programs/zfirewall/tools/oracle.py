#!/usr/bin/env python3
"""Ask the Linux kernel's packet filter what it does, and write the answers down.

    python3 tools/oracle.py --seed N --cases N [--only KIND,...] OUT.vec

Needs scapy (any Python that can import it), nft, ip and unprivileged user namespaces. It
re-runs itself under `unshare -Urn`, so every rule and interface it makes lives in a private
network namespace; this machine's own firewall is never read or changed.

Inside, the kernel is a router between two TUN devices: t0 is the outside, t1 the inside.
A packet written to t0 is inbound, one written to t1 is outbound. Each random case has a rule
set, written once for zfirewall and once, by this file, for nftables; the packets are built by
scapy. nftables logs its verdict for each packet through NFLOG, synchronously, and OUT.vec
records packet, time and verdict. `replay` (src/replay.zig) then runs the same packets through
zfirewall and compares.

A packet zfirewall refuses on purpose though the kernel passes it carries ~CLASS, the reason
it must give. Those are decided here, when the packet is built, never from zfirewall's answer.
"""
import argparse
import fcntl
import os
import random
import socket
import struct
import subprocess
import sys
import time
import warnings

warnings.filterwarnings("ignore")

if os.environ.get("ZFW_ORACLE_NS") != "1":
    os.environ["ZFW_ORACLE_NS"] = "1"
    os.execvp("unshare", ["unshare", "-Urn", sys.executable] + sys.argv)

import logging  # noqa: E402

logging.getLogger("scapy").setLevel(logging.ERROR)
from scapy.all import (  # noqa: E402
    ICMP, IP, TCP, UDP, AH, ICMPv6DestUnreach, ICMPv6EchoReply, ICMPv6EchoRequest,
    ICMPv6ND_NA, ICMPv6ND_NS, ICMPv6ND_RA, ICMPv6PacketTooBig, ICMPv6TimeExceeded, IPv6,
    IPv6ExtHdrDestOpt, IPv6ExtHdrFragment, IPv6ExtHdrHopByHop, IPv6ExtHdrRouting,
    IPOption_LSRR, IPOption_NOP, IPOption_RR, IPOption_SSRR, IPOption_Router_Alert, PadN, Raw,
    fragment, fragment6, in6_chksum, raw,
)


def sh(*argv, text=None):
    r = subprocess.run(argv, input=text, text=True, capture_output=True)
    if r.returncode:
        sys.exit("%s: %s\n%s" % (" ".join(argv), r.stderr, text or ""))
    return r.stdout


# ---- the kernel side ----


def tun(name):
    fd = os.open("/dev/net/tun", os.O_RDWR | os.O_NONBLOCK)
    fcntl.ioctl(fd, 0x400454CA, struct.pack("16sH22s", name.encode(), 0x1001, b""))  # TUN|NO_PI
    return fd


class Nflog:
    def __init__(self):
        self.s = socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, 12)
        self.s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1 << 20)
        self.s.bind((0, 0))
        self.config(1, b"\x01")  # bind group 1
        self.config(2, struct.pack(">IBx", 0, 2))  # copy packets
        self.config(5, struct.pack(">I", 1))  # deliver at once
        self.s.setblocking(False)

    def config(self, kind, data):
        attr = struct.pack("=HH", 4 + len(data), kind) + data + b"\0" * (-len(data) % 4)
        body = struct.pack(">BBH", 0, 0, 1) + attr
        self.s.send(struct.pack("=IHHII", 16 + len(body), 4 << 8 | 1, 5, 0, 0) + body)
        err = struct.unpack("=i", self.s.recv(4096)[16:20])[0]
        if err:
            sys.exit("nflog: error %d" % err)

    def verdicts(self):
        out = []
        while True:
            try:
                m = self.s.recv(1 << 17)
            except BlockingIOError:
                return out
            at = 0
            while at + 20 <= len(m):
                length, kind = struct.unpack("=IH", m[at:at + 6])
                if kind == 4 << 8:
                    a = at + 20
                    while a + 4 <= at + length:
                        alen, akind = struct.unpack("=HH", m[a:a + 4])
                        if akind & 0x7FFF == 10:  # NFULA_PREFIX
                            out.append(m[a + 4:a + alen].split(b"\0")[0].decode())
                        a += (alen + 3) & ~3
                at += (length + 3) & ~3


def setup():
    fds = {"in": tun("t0"), "out": tun("t1")}
    for k, v in {
        "net/ipv4/ip_forward": 1, "net/ipv6/conf/all/forwarding": 1,
        "net/ipv4/conf/all/rp_filter": 0, "net/ipv4/conf/default/rp_filter": 0,
        "net/netfilter/nf_conntrack_tcp_loose": 0, "net/netfilter/nf_conntrack_checksum": 1,
    }.items():
        with open("/proc/sys/" + k, "w") as f:
            f.write(str(v))
    for i, dev in enumerate(("t0", "t1"), 1):
        sh("ip", "link", "set", dev, "mtu", "65535", "up")
        sh("ip", "addr", "add", "10.%d.0.1/16" % i, "dev", dev)
        sh("ip", "-6", "addr", "add", "2001:db8:%d::1/48" % i, "dev", dev, "nodad")
    return fds


def drain(fd):
    n = 0
    while True:
        try:
            os.read(fd, 1 << 17)
            n += 1
        except BlockingIOError:
            return n


# ---- rules, written twice ----


def lst(items):
    return items[0] if len(items) == 1 else "{ " + ", ".join(items) + " }"


class Rule:
    """One rule as data; zfw() and nft() are two independent renderings of it."""

    def __init__(self, direction="in", verdict="accept", iface=None, family=None, proto=None, type=None,
                 src=None, dst=None, sport=None, dport=None, limit=None):
        self.__dict__.update({k: v for k, v in locals().items() if k != "self"})

    def zfw(self):
        s = "%s %s" % (self.verdict, self.direction)
        if self.iface:
            s += " on " + self.iface
        if self.family:
            s += " ipv%d" % self.family
        if self.proto:
            s += " " + (self.proto if self.proto in ("tcp", "udp", "icmp", "icmpv6") else "proto " + self.proto)
        if self.type is not None:
            s += " type %d" % self.type
        for word, addr, port in ("from", self.src, self.sport), ("to", self.dst, self.dport):
            if addr or port:
                s += " " + word
            if addr:
                s += (" ! " if addr[0] else " ") + lst(addr[2])
            if port:
                s += " port" + (" ! " if port[0] else " ") + lst(port[1])
        if self.limit:
            n, unit, burst, per_source = self.limit
            s += " limit %d/%s burst %d" % (n, unit, burst) + (" per source" if per_source else "")
        return s

    def nft(self, i):
        m = []
        if self.iface:
            m.append('%s "%s"' % ("iifname", self.iface))
        if self.family:
            m.append("meta nfproto ipv%d" % self.family)
        if self.proto:
            m.append("meta l4proto " + {"icmpv6": "58", "icmp": "1", "tcp": "6", "udp": "17"}.get(self.proto, self.proto))
        if self.type is not None:
            m.append("%s type %d" % (self.proto, self.type))
        for word, addr in ("saddr", self.src), ("daddr", self.dst):
            if addr:
                neg, fam, items = addr
                if neg:  # a negated list says nothing about the other IP version
                    m.append("@NEG %s %s" % (word, fam) + " " + lst(items))
                else:
                    m.append("%s %s %s" % ("ip" if fam == 4 else "ip6", word, lst(items)))
        for word, port in ("sport", self.sport), ("dport", self.dport):
            if port:
                m.append("%s %s%s %s" % (self.proto, word, " !=" if port[0] else "", lst(port[1])))
        tail = ""
        if self.limit:
            n, unit, burst, per_source = self.limit
            tail = "limit rate %d/%s burst %d packets " % (n, unit, burst)
        tail += 'log prefix "%s/%d" group 1 %s' % (self.verdict, i, self.verdict)
        # Expand each negated address into two rules: the other IP version, and this one outside.
        variants = [[]]
        for part in m:
            if part.startswith("@NEG"):
                _, word, fam, rest = part.split(" ", 3)
                here, there = ("ip", "ipv6") if fam == "4" else ("ip6", "ipv4")
                variants = [v + [x] for v in variants for x in
                            ("meta nfproto %s" % there, "%s %s != %s" % (here, word, rest))]
            else:
                variants = [v + [part] for v in variants]
        def possible(v):  # nft refuses to load a rule that names both IP versions
            four = any(x.startswith("ip ") or x == "meta nfproto ipv4" for x in v)
            six = any(x.startswith("ip6 ") or x == "meta nfproto ipv6" for x in v)
            return not (four and six)

        return [" ".join(v + [tail]) for v in variants if possible(v)]


def nft_rules(rules, defaults):
    out = ["flush ruleset", "table inet z {"]
    for d in ("in", "out"):
        out.append(" chain c_%s {" % d)
        for i, r in enumerate(rules):
            if r.direction != d:
                continue
            if r.limit and r.limit[3]:
                fam = r.family or 4
                n, unit, burst, _ = r.limit
                lines = r.nft(i)
                assert len(lines) == 1
                key = "ip saddr" if fam == 4 else "ip6 saddr and ffff:ffff:ffff:ffff::"
                out.append("  " + lines[0].replace(
                    "limit rate", "meter m%d { %s limit rate" % (i, key)).replace("packets ", "packets } "))
            else:
                out += ["  " + line for line in r.nft(i)]
        out.append('  log prefix "%s/default" group 1 %s' % (defaults[d], defaults[d]))
        out.append(" }")
    out += [
        " chain f {", "  type filter hook forward priority 0; policy drop;",
        '  ct state invalid log prefix "drop/invalid" group 1 drop',
        '  ct state established log prefix "accept/established" group 1 accept',
        '  ct state related log prefix "accept/related" group 1 accept',
        '  iifname "t0" jump c_in', '  iifname "t1" jump c_out', " }", "}",
    ]
    return "\n".join(out) + "\n"


# ---- cases ----


class Case:
    def __init__(self, k, rng, name, rules, d_in="drop", d_out="accept"):
        self.k, self.rng, self.name = k, rng, name
        self.lines = ["case " + name, "rule default in " + d_in, "rule default out " + d_out]
        self.lines += ["rule " + r.zfw() for r in rules]
        sh("nft", "-f", "-", text=nft_rules(rules, {"in": d_in, "out": d_out}))
        self.n = 0

    def send(self, direction, pkt, cls=None, held=False):
        data = raw(pkt)
        now = time.monotonic_ns()
        try:
            os.write(self.k.fds[direction], data)
        except OSError:
            pass  # the device itself refuses it: never reached the filter
        got = self.k.log.verdicts()
        drain(self.k.fds["in"])
        drain(self.k.fds["out"])
        if len(got) > 1:
            sys.exit("%s: one packet, %d verdicts: %r" % (self.name, len(got), got))
        v = got[0] if got else ("held" if held is True else held or "drop/none")
        self.lines.append("pkt %s %d %s %s%s" % (direction, now, data.hex(), v, " ~" + cls if cls else ""))
        self.n += 1
        return v

    def datagram(self, direction, pieces, cls=None):
        for p in pieces[:-1]:
            self.send(direction, p, held=True)
        return self.send(direction, pieces[-1], cls=cls)


class Kernel:
    def __init__(self):
        self.fds = setup()
        self.log = Nflog()
        self.host = 1

    def pair(self, fam):
        """A fresh outside host and inside host, so no case sees another's connections."""
        self.host += 1
        h = self.host
        assert h < 60000
        if fam == 4:
            return "10.1.%d.%d" % (1 + h // 250, 2 + h % 250), "10.2.%d.%d" % (1 + h // 250, 2 + h % 250)
        return "2001:db8:1:%x::%x" % (h, h), "2001:db8:2:%x::%x" % (h, h)


def ip(fam, src, dst, **kw):
    if fam == 4:
        return IP(src=src, dst=dst, id=kw.get("id", 1), ttl=kw.get("ttl", 64))
    return IPv6(src=src, dst=dst, hlim=kw.get("ttl", 64))


# Protocols the kernel, too, tracks by address alone.
PROTO_OTHER = ["46", "89", "50", "115"]


def case_rules(k, rng, name):
    """Random rule sets against packets that start connections, from small pools so they hit."""
    ports = [22, 53, 80, 443, 8080, 1000, 1001, 2000]
    out4 = ["10.1.0.%d" % i for i in range(2, 8)] + ["10.1.128.%d" % i for i in range(2, 5)]
    in4 = ["10.2.0.%d" % i for i in range(2, 6)]
    out6 = ["2001:db8:1:%x::%x" % (a, b) for a in (0, 1, 0x8000) for b in (2, 3)]
    in6 = ["2001:db8:2::%x" % b for b in range(2, 5)]

    def addrs(fam, side):
        base = (out4 if side == "o" else in4) if fam == 4 else (out6 if side == "o" else in6)
        n = rng.choice([1, 1, 2, 3])
        if fam == 4:
            nets = ["10.%d.0.0/16", "10.%d.0.0/17", "10.%d.128.0/17", "10.%d.0.0/29", "10.%d.0.4/30", "10.%d.0.2/31"]
            nets = [x % (1 if side == "o" else 2) for x in nets]
        else:
            s = 1 if side == "o" else 2
            nets = ["2001:db8:%d::/48" % s, "2001:db8:%d::/64" % s, "2001:db8:%d:8000::/49" % s, "2001:db8:%d::2/127" % s]
        picked = []
        for x in rng.sample(base + nets, n):
            # nft refuses overlapping intervals inside one set; keep lists to single hosts.
            if n == 1 or "/" not in x:
                picked.append(x)
        return (rng.random() < 0.2, fam, picked) if picked else None

    def port_list():
        n = rng.choice([1, 1, 2, 3])
        items = []
        for p in sorted(rng.sample(ports, n)):
            items.append(str(p))
        if n == 1 and rng.random() < 0.4:
            a = rng.choice([1, 50, 80, 1000])
            items = ["%d-%d" % (a, a + rng.choice([1, 100, 7000]))]
        return (rng.random() < 0.15, items)

    rules = []
    for _ in range(rng.randint(1, 12)):
        d = rng.choice(["in", "in", "out"])
        proto = rng.choice([None, "tcp", "tcp", "udp", "udp", "icmp", "icmpv6", rng.choice(PROTO_OTHER)])
        fam = {"icmp": 4, "icmpv6": 6}.get(proto) or rng.choice([None, 4, 6])
        afam = fam or rng.choice([4, 6])
        s, t = ("o", "i") if d == "in" else ("i", "o")
        r = Rule(d, rng.choice(["accept", "drop"]), proto=proto, family=fam if rng.random() < 0.5 else None,
                 iface=rng.choice([None, None, None, "t0", "t1", "eth9"]))
        if rng.random() < 0.6:
            r.src = addrs(afam, s)
        if rng.random() < 0.5:
            r.dst = addrs(afam, t)
        if proto in ("tcp", "udp"):
            if rng.random() < 0.2:
                r.sport = port_list()
            if rng.random() < 0.8:
                r.dport = port_list()
        if proto == "icmp" and rng.random() < 0.6:
            r.type = rng.choice([8, 13, 8])
        if proto == "icmpv6" and rng.random() < 0.6:
            r.type = rng.choice([128, 128, 135, 136, 134])
        rules.append(r)
    c = Case(k, rng, name, rules, rng.choice(["drop", "drop", "drop", "accept"]), rng.choice(["accept", "accept", "drop"]))
    seen = set()
    for _ in range(40):
        fam = rng.choice([4, 4, 6])
        d = rng.choice(["in", "in", "out"])
        a, b = rng.choice(out4 if fam == 4 else out6), rng.choice(in4 if fam == 4 else in6)
        if d == "out":
            a, b = b, a
        what = rng.choice(["tcp", "tcp", "udp", "udp", "icmp", "other", "nd"])
        # The address pools repeat between cases, so the source port or identifier must not:
        # a leftover connection would answer instead of the rules.
        k.host += 1
        uniq = 1024 + k.host if rng.random() < 0.7 else rng.choice(ports)
        dport = rng.choice(ports)
        key = (fam, frozenset((a, b)), what, uniq, dport if what in ("tcp", "udp") else 0) if what != "other" else (fam, frozenset((a, b)))
        if uniq in ports or what == "other":
            if key in k.used:
                continue
            k.used.add(key)
            if what in ("tcp", "udp"):
                k.used.add((fam, frozenset((a, b)), what, dport, uniq))
        if key in seen:
            continue
        seen.add(key)
        base = ip(fam, a, b)
        if what == "tcp":
            p = base / TCP(sport=uniq, dport=dport, flags=rng.choice(["S", "S", "S", "SEC", "SP"]), seq=rng.getrandbits(32))
        elif what == "udp":
            p = base / UDP(sport=uniq, dport=dport) / Raw(b"x" * rng.randint(0, 40))
        elif what == "icmp":
            if fam == 4:
                p = base / ICMP(type=rng.choice([8, 8, 8, 13, 0, 14, 17, 40]), id=uniq)
            else:
                p = base / rng.choice([ICMPv6EchoRequest, ICMPv6EchoRequest, ICMPv6EchoReply])(id=uniq)
        elif what == "nd":
            if fam == 4:
                continue
            p = ip(6, a, b, ttl=255) / rng.choice([ICMPv6ND_NS(tgt=b), ICMPv6ND_NA(tgt=a), ICMPv6ND_RA()])
        else:
            n = int(rng.choice(PROTO_OTHER))
            p = base
            if fam == 4:
                p.proto = n
            else:
                p.nh = n
            p = p / Raw(bytes(rng.getrandbits(8) for _ in range(24)))
        # Address mask requests are gone since RFC 6918.
        c.send(d, p, cls="icmp_unexpected" if what == "icmp" and fam == 4 and p[ICMP].type == 17 else None)
    return c


class Endpoint:
    def __init__(self, rng, addr, port):
        self.addr, self.port = addr, port
        self.isn = rng.choice([rng.getrandbits(32), 0xFFFFFFFF - rng.randint(0, 3000)])
        self.nxt, self.una, self.rcv = self.isn, self.isn, 0
        self.scale = rng.choice([None, 0, 2, 7, 10])
        self.win = rng.choice([1000, 8192, 65535])
        self.fin = False
        self.limit = 0  # how far the other side's advertised windows let this side send


def case_tcp(k, rng, name):
    """A plausible connection with loss, repetition and forgeries mixed in."""
    fam = rng.choice([4, 6])
    a, b = k.pair(fam)
    outbound = rng.random() < 0.5
    c = Case(k, rng, name, [Rule("in", "accept", proto="tcp", dport=(False, ["80"]))])
    client = Endpoint(rng, b if outbound else a, rng.randint(1024, 60000))
    server = Endpoint(rng, a if outbound else b, 80)
    cd, sd = ("out", "in") if outbound else ("in", "out")
    m32 = 0xFFFFFFFF

    def seg(me, peer, flags, seq=None, ack=None, data=b"", win=None, opts=()):
        if "A" in flags and ack is None and seq is None:
            peer.limit = max(peer.limit, me.rcv + (me.win if "S" in flags else me.win << (me.scale or 0)))
        return ip(fam, me.addr, peer.addr) / TCP(
            sport=me.port, dport=peer.port, flags=flags, seq=(me.nxt if seq is None else seq) & m32,
            ack=((me.rcv if ack is None else ack) & m32) if "A" in flags else 0, window=me.win if win is None else win,
            options=list(opts)) / Raw(data)

    def syn_opts(e):
        return [("MSS", 1460)] + ([("WScale", e.scale)] if e.scale is not None else [])

    # Before anything: segments that cannot start a connection.
    if rng.random() < 0.3:
        c.send(cd, seg(client, server, rng.choice(["A", "PA", "R", "RA", "FA", "SA"]), ack=5))
    c.send(cd, seg(client, server, "S", opts=syn_opts(client)))
    if rng.random() < 0.3:
        c.send(cd, seg(client, server, "S", opts=syn_opts(client)))  # retransmitted
    client.nxt += 1
    server.rcv = client.nxt
    server.limit = server.isn + 1 + client.win
    r = rng.random()
    if r < 0.12:  # refused
        c.send(sd, seg(server, client, "RA", seq=0))
        return c
    if r < 0.2:
        # A forged reset that does not acknowledge the SYN. RFC 9293 3.10.7.3 has the client
        # ignore it; the kernel lets it disturb the handshake, so nothing after it compares.
        c.send(sd, seg(server, client, "RA", seq=0, ack=client.nxt + rng.choice([1000, -1000])), cls="tcp_window")
        return c
    if r < 0.32 and r >= 0.26:  # both sides call at once (RFC 9293 figure 7)
        c.send(sd, seg(server, client, "S", opts=syn_opts(server)))
        server.nxt += 1
        client.rcv = server.nxt
        c.send(cd, seg(client, server, "SA", seq=client.isn, opts=syn_opts(client)))
        c.send(sd, seg(server, client, "SA", seq=server.isn, opts=syn_opts(server)))
        c.send(cd, seg(client, server, "PA", data=b"hello"))
        client.nxt += 5
        server.rcv = client.nxt
        c.send(sd, seg(server, client, "A"))
        return c
    if r < 0.26:  # an answer to some older SYN (RFC 9293 figures 8 and 9), and its refutation
        old = client.isn - rng.randint(10, 1000)
        c.send(sd, seg(server, client, rng.choice(["SA", "A"]), ack=old))
        c.send(cd, seg(client, server, "R", seq=old))
        return c
    c.send(sd, seg(server, client, "SA", opts=syn_opts(server)))
    if rng.random() < 0.3:
        c.send(sd, seg(server, client, "SA", opts=syn_opts(server)))
    server.nxt += 1
    client.rcv = server.nxt
    if client.scale is None or server.scale is None:
        client.scale = server.scale = 0
    c.send(cd, seg(client, server, "A"))
    ends = {client: (cd, server), server: (sd, client)}

    def room(me, peer):
        return max(0, me.limit - me.nxt)

    for _ in range(rng.randint(3, 25)):
        me = rng.choice([client, server])
        d, peer = ends[me]
        x = rng.random()
        if x < 0.45 and not me.fin:  # data, sometimes acknowledged
            n = min(rng.choice([1, 100, 1460, 1460]), room(me, peer))
            if n:
                c.send(d, seg(me, peer, "PA", data=b"d" * n))
                me.nxt += n
                if rng.random() < 0.9:
                    peer.rcv = me.nxt
                    c.send(ends[peer][0], seg(peer, me, "A"))
        elif x < 0.55:  # an old segment again
            n = min(100, (me.nxt - me.isn - 1) & m32)
            if n and not me.fin:
                c.send(d, seg(me, peer, "A", seq=me.nxt - n, data=b"d" * n))
        elif x < 0.62:  # keep-alive
            if not me.fin:
                c.send(d, seg(me, peer, "A", seq=me.nxt - 1))
        elif x < 0.70:  # far outside the window
            off = rng.choice([1, -1]) * (1 << 30) + rng.randint(0, 1000)
            # The kernel lets very old segments through unrecorded; RFC 5961 receivers discard them.
            # Once a FIN has been seen it also lets any RST end the connection, however far off
            # (RFC 5961 3.2 says discard), so nothing after that one compares.
            flags = rng.choice(["A", "PA", "R", "FA"])
            c.send(d, seg(me, peer, flags, seq=me.nxt + off, data=b"" if rng.random() < .5 else b"zz"),
                   cls="tcp_window" if off < 0 or flags == "R" else None)
            if flags == "R" and (me.fin or peer.fin):
                return c
        elif x < 0.76:  # acknowledges what was never sent
            c.send(d, seg(me, peer, "A", ack=peer.nxt + rng.randint(1 << 20, 1 << 30)))
        elif x < 0.80 and not (me.fin and peer.fin):  # a stray SYN on a live connection
            c.send(d, seg(me, peer, "S", seq=me.nxt + rng.randint(1 << 20, 1 << 28)))
        elif x < 0.84:
            c.send(d, seg(me, peer, rng.choice(["", "SF", "SR", "FSRPAU", "F", "FPU", "SRA", "P"])))
        elif x < 0.94 and not me.fin:
            c.send(d, seg(me, peer, "FA"))
            me.nxt += 1
            me.fin = True
            if rng.random() < 0.9:
                peer.rcv = me.nxt
                c.send(ends[peer][0], seg(peer, me, "A"))
        elif x > 0.97:
            c.send(d, seg(me, peer, "R", seq=peer.rcv))
            break
    return c


def case_talk(k, rng, name):
    """UDP and ping conversations, and ICMP errors about them, true and forged."""
    fam = rng.choice([4, 6])
    c = Case(k, rng, name, [Rule("in", "accept", proto="udp", dport=(False, ["53"])),
                            Rule("in", "accept", proto="icmp" if fam == 4 else "icmpv6", type=8 if fam == 4 else 128)])
    for _ in range(4):
        a, b = k.pair(fam)
        outbound = rng.random() < 0.5
        cl, sv = (b, a) if outbound else (a, b)
        cd, sd = ("out", "in") if outbound else ("in", "out")
        kind = rng.choice(["udp", "ping", "tcp"])
        sp, dp = rng.randint(1024, 65535), 53
        if kind == "udp":
            ask = ip(fam, cl, sv) / UDP(sport=sp, dport=dp) / Raw(b"q" * rng.randint(0, 50))
            answer = ip(fam, sv, cl) / UDP(sport=dp, dport=sp) / Raw(b"r" * 30)
        elif kind == "tcp":
            ask = ip(fam, cl, sv) / TCP(sport=sp, dport=80, flags="S", seq=7)
            answer = ip(fam, sv, cl) / TCP(sport=80, dport=sp, flags="SA", seq=9, ack=8)
        elif fam == 4:
            ask, answer = ip(4, cl, sv) / ICMP(type=8, id=sp), ip(4, sv, cl) / ICMP(type=0, id=sp)
        else:
            ask, answer = ip(6, cl, sv) / ICMPv6EchoRequest(id=sp), ip(6, sv, cl) / ICMPv6EchoReply(id=sp)
        if rng.random() < 0.3:
            c.send(sd, answer)  # before it was asked for
            # The kernel just began a connection the other way round when the rules let it.
            if sd == "out" and kind != "ping":
                continue
        c.send(cd, ask)
        for _ in range(rng.randint(1, 5)):
            x = rng.random()
            router = k.pair(fam)[0 if sd == "in" else 1]
            if x < 0.4:
                c.send(sd, answer)
            elif x < 0.6:
                c.send(cd, ask)
            else:
                quoted = raw(ask)
                cls = None
                forged = rng.random() < 0.4
                to = cl
                if forged:
                    how = rng.choice(["port", "to", "short"])
                    if how == "port":
                        q = ask.copy()
                        if kind == "ping":
                            q[2 - 1].id = (sp + 1) & 0xFFFF
                        else:
                            q.payload.sport = sp - 1
                        quoted = raw(q)
                    elif how == "to":
                        to = k.pair(fam)[0 if cd == "in" else 1]
                    else:
                        n = rng.choice([4, 19, 27 if fam == 4 else 47])
                        quoted = quoted[:n]
                        # Seven transport bytes: the ports are there, but RFC 792 promises eight.
                        cls = "icmp_error_unmatched" if n >= 27 else None
                if fam == 4:
                    err = rng.choice([ICMP(type=3, code=3), ICMP(type=3, code=4, nexthopmtu=1400), ICMP(type=11), ICMP(type=12)])
                    c.send(sd, ip(4, router, to) / err / Raw(quoted[:rng.choice([28, 60, 200])]), cls=cls)
                else:
                    err = rng.choice([ICMPv6DestUnreach(code=4), ICMPv6PacketTooBig(), ICMPv6TimeExceeded()])
                    c.send(sd, ip(6, router, to) / err / Raw(quoted), cls=cls)
        # An error about nothing at all.
        if rng.random() < 0.5:
            x, y = k.pair(fam)
            q = raw(ip(fam, y, x) / UDP(sport=1, dport=2) / Raw(b"12345678"))
            c.send("in", ip(fam, x, y) / (ICMP(type=3, code=3) if fam == 4 else ICMPv6DestUnreach()) / Raw(q))
    return c


def case_fragments(k, rng, name):
    c = Case(k, rng, name, [Rule("in", "accept", proto="udp", dport=(False, ["53"])),
                            Rule("in", "accept", proto="tcp", dport=(False, ["80"])),
                            Rule("in", "accept", proto="icmp", type=8), Rule("in", "accept", proto="icmpv6", type=128)])
    for _ in range(5):
        fam = rng.choice([4, 6])
        a, b = k.pair(fam)
        d = rng.choice(["in", "in", "out"])
        s, t = (a, b) if d == "in" else (b, a)
        dp = rng.choice([53, 53, 54])
        size = rng.choice([1200, 2000, 5000])
        if rng.random() < 0.7:
            body = UDP(sport=4000, dport=dp) / Raw(bytes(rng.getrandbits(8) for _ in range(size)))
        else:
            body = (ICMP(type=8, id=9) if fam == 4 else ICMPv6EchoRequest(id=9)) / Raw(b"p" * size)
        ident = rng.getrandbits(16)
        if fam == 4:
            pieces = [raw(x) for x in fragment(IP(src=s, dst=t, id=ident) / body, fragsize=rng.choice([400, 576, 1000]))]
        else:
            pieces = [raw(x) for x in fragment6(IPv6(src=s, dst=t) / IPv6ExtHdrFragment(id=ident) / body, rng.choice([600, 1000, 1280]))]
        if len(pieces) < 2:
            continue
        x = rng.random()
        if x < 0.45:
            c.datagram(d, pieces)
        elif x < 0.6 and len(pieces) > 2:  # disorder after the first piece
            rest = pieces[1:]
            rng.shuffle(rest)
            c.datagram(d, pieces[:1] + rest)
        elif x < 0.7:  # the first piece is not first: this filter does not wait for it
            c.datagram(d, pieces[1:] + pieces[:1], cls="datagram")
        elif x < 0.8:  # corrupted inside: only whoever reassembles can tell
            bad = bytearray(pieces[-1])
            bad[-1] ^= 0xFF
            for p in pieces[:-1]:
                c.send(d, p, held="lost")
            c.lines.append("# checksum of the whole is wrong; the kernel sees it after reassembly")
            k.unjudged += 1
            os.write(k.fds[d], bytes(bad))
            k.log.verdicts()
        elif x < 0.9 and fam == 4:  # overlap: the kernel drops the datagram, so must we
            bad = bytearray(pieces[1])
            off = struct.unpack(">H", bad[6:8])[0]
            bad[6:8] = struct.pack(">H", off - 1)
            bad[10:12] = b"\0\0"
            bad[10:12] = struct.pack(">H", ipsum(bad[:20]))
            c.datagram(d, [pieces[0], bytes(bad)] + pieces[2:])
        else:  # never finished
            for p in pieces[:-1]:
                c.send(d, p, held="lost")
    # TCP: the whole handshake, then one segment in pieces, then its acknowledgement.
    a, b = k.pair(4)
    c.send("in", ip(4, a, b) / TCP(sport=5000, dport=80, flags="S", seq=99, window=60000))
    c.send("out", ip(4, b, a) / TCP(sport=80, dport=5000, flags="SA", seq=499, ack=100, window=60000))
    c.send("in", ip(4, a, b) / TCP(sport=5000, dport=80, flags="A", seq=100, ack=500, window=60000))
    whole = IP(src=a, dst=b, id=77) / TCP(sport=5000, dport=80, flags="PA", seq=100, ack=500, window=60000) / Raw(b"t" * 3000)
    c.datagram("in", [raw(x) for x in fragment(whole, fragsize=1000)])
    c.send("out", ip(4, b, a) / TCP(sport=80, dport=5000, flags="A", seq=500, ack=3100, window=60000))
    c.send("in", ip(4, a, b) / TCP(sport=5000, dport=80, flags="FA", seq=3100, ack=500, window=60000))
    return c


def ipsum(h):
    s = sum(struct.unpack(">%dH" % (len(h) // 2), bytes(h)))
    while s >> 16:
        s = (s & 0xFFFF) + (s >> 16)
    return ~s & 0xFFFF


def case_broken(k, rng, name):
    """Packets that are wrong somewhere, against rules that accept everything."""
    c = Case(k, rng, name, [], "accept", "accept")
    for _ in range(30):
        fam = rng.choice([4, 6])
        a, b = k.pair(fam)
        base = ip(fam, a, b)
        good = base / rng.choice([
            TCP(sport=1000, dport=80, flags="S"), UDP(sport=1000, dport=53) / Raw(b"hello"),
            ICMP(type=8) if fam == 4 else ICMPv6EchoRequest(data=b"x")])
        h = 20 if fam == 4 else 40
        x = rng.randrange(10)
        cls = None
        if x == 0:  # transport checksum
            p = bytearray(raw(good))
            at = h + {TCP: 16, UDP: 6}.get(type(good.payload), 2)
            p[at] ^= 0x55
        elif x == 1 and fam == 4:  # header checksum
            p = bytearray(raw(good))
            p[10] ^= 0x55
        elif x == 2:  # cut short
            p = raw(good)
            p = p[:rng.randint(1, len(p) - 1)]
        elif x == 3:  # transport header cut short, lengths consistent
            n = rng.randint(0, 7)
            q = base.copy()
            if fam == 4:
                q.proto = rng.choice([1, 6, 17])
            else:
                q.nh = rng.choice([58, 6, 17])
            p = raw(q / Raw(b"\0" * n))
        elif x == 4:  # TCP data offset too small or too large
            p = raw(base / TCP(sport=1000, dport=80, flags="S", dataofs=rng.choice([0, 4, 6, 15])))
        elif x == 5:  # UDP length lies
            p = raw(base / UDP(sport=1, dport=2, len=rng.choice([0, 7, 200])) / Raw(b"abc"))
        elif x == 6 and fam == 4:
            opts = rng.choice([[IPOption_NOP()], [IPOption_RR(routers=["1.2.3.4"])], [IPOption_Router_Alert()],
                               [IPOption_LSRR(routers=[b])], [IPOption_SSRR(routers=[b])]])
            p = raw(IP(src=a, dst=b, options=opts) / UDP(sport=1000, dport=53))
        elif x == 7 and fam == 6:
            ext = rng.choice([
                IPv6ExtHdrHopByHop(options=[PadN(optdata=b"\0" * 4)]), IPv6ExtHdrDestOpt(options=[PadN(optdata=b"\0" * 4)]),
                IPv6ExtHdrDestOpt(options=[PadN(optdata=b"\0" * 12)]) / IPv6ExtHdrDestOpt(options=[PadN(optdata=b"\0" * 4)]),
                IPv6ExtHdrFragment(id=5), AH(nh=17, spi=1, seq=1, icv=b"\0" * 12, payloadlen=4),
                IPv6ExtHdrDestOpt(options=[PadN(optdata=b"\0" * 4)]) / IPv6ExtHdrHopByHop(options=[PadN(optdata=b"\0" * 4)])])
            udp = UDP(sport=1000, dport=53)
            if isinstance(ext, AH):  # scapy leaves the checksum 0 here
                if rng.random() < 0.7:
                    udp.chksum = in6_chksum(17, base, raw(UDP(sport=1000, dport=53, chksum=0)))
                else:
                    cls = "bad_l4_checksum"  # required over IPv6 (RFC 8200 8.1); the kernel shrugs
            p = raw(base / ext / udp)
            if isinstance(ext.payload, IPv6ExtHdrHopByHop):  # only ever first (RFC 8200 4.1)
                cls = "bad_extension_header"
        elif x == 8 and fam == 6:  # headers that end in nothing, or run off the end
            p = bytearray(raw(base / IPv6ExtHdrDestOpt(options=[PadN(optdata=b"\0" * 4)]) / UDP(sport=1, dport=2)))
            p[rng.choice([40, 41])] = rng.choice([59, 200])
            p = bytes(p)
            if p[40] == 200:
                pass  # an unknown protocol: both track it by address alone
        elif x == 9 and fam == 6:
            p = raw(base / IPv6ExtHdrRouting(type=0, addresses=[b], segleft=1) / UDP(sport=1000, dport=53))
            cls = "source_route"
        else:
            p = raw(good)
        c.send("in", bytes(p), cls=cls)
    return c


def case_limits(k, rng, name):
    """Token buckets in real time. Sends come in bursts far from the refill moments."""
    fam = rng.choice([4, 6])
    per_source = rng.random() < 0.5
    # One token takes 100 ms to come back; a burst takes well under 1 ms a packet.
    burst = rng.randint(1, 6)
    c = Case(k, rng, name, [Rule("in", "accept", proto="tcp", family=fam, dport=(False, ["22"]), limit=(10, "second", burst, per_source))])
    a, b = k.pair(fam)
    a2, _ = k.pair(fam)
    port = 2000
    for _ in range(3):
        for _ in range(burst + 2):
            port += 1
            c.send("in", ip(fam, a, b) / TCP(sport=port, dport=22, flags="S"))
            if rng.random() < 0.5:
                c.send("in", ip(fam, a2, b) / TCP(sport=port, dport=22, flags="S"))
        time.sleep(rng.choice([0.15, 0.25, 0.35]))
    return c


KINDS = {"rules": (case_rules, 8), "tcp": (case_tcp, 10), "talk": (case_talk, 4), "fragments": (case_fragments, 3),
         "broken": (case_broken, 3), "limits": (case_limits, 1)}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--cases", type=int, default=100)
    ap.add_argument("--only")
    ap.add_argument("out")
    args = ap.parse_args()
    rng = random.Random(args.seed)
    k = Kernel()
    k.used = set()
    k.unjudged = 0
    kinds = args.only.split(",") if args.only else list(KINDS)
    weights = [KINDS[x][1] for x in kinds]
    total = 0
    with open(args.out, "w") as f:
        f.write("# tools/oracle.py --seed %d --cases %d; Linux %s, %s\n" % (
            args.seed, args.cases, os.uname().release, sh("nft", "--version").strip()))
        for i in range(args.cases):
            kind = rng.choices(kinds, weights)[0]
            c = KINDS[kind][0](k, rng, "%s-%d-%d" % (kind, args.seed, i))
            f.write("\n".join(c.lines) + "\n")
            total += c.n
    print("%s: %d cases, %d packets" % (args.out, args.cases, total))


main()
