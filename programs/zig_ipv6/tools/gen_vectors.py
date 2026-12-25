#!/usr/bin/env python3
"""Write vectors/addresses.tsv (CPython's ipaddress) and vectors/packets.tsv (scapy).

    <venv with scapy>/bin/python -I tools/gen_vectors.py addresses|packets

The answers come from the other implementation, never from this library. Deterministic: the
same Python and scapy give the same files. README.md records the versions and hashes used.
"""
import ipaddress
import os
import random
import sys

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def out(name, header, rows):
    with open(os.path.join(HERE, "vectors", name), "w", encoding="ascii", newline="\n") as f:
        f.write("# " + header + "\n")
        for r in rows:
            f.write("\t".join(r) + "\n")
    print(name, len(rows), "rows")


# ---- addresses ----

def spellings(rng, a):
    """Some texts for the address with integer value a, valid by construction or nearly so."""
    groups = [(a >> (112 - 16 * i)) & 0xFFFF for i in range(8)]
    form = rng.randrange(6)
    if form == 0:
        return str(ipaddress.IPv6Address(a))
    if form == 1:
        return ipaddress.IPv6Address(a).exploded
    if form == 2:
        return ":".join("%X" % g for g in groups)
    if form == 3:
        v4 = ".".join(str(b) for b in (groups[6] >> 8, groups[6] & 255, groups[7] >> 8, groups[7] & 255))
        return ":".join("%x" % g for g in groups[:6]) + ":" + v4
    zeros = [i for i in range(8) if groups[i] == 0]
    if zeros:  # "::" at some zero run, not always the one RFC 5952 picks
        i = j = rng.choice(zeros)
        while j < 8 and groups[j] == 0 and rng.random() < 0.8:
            j += 1
        j = max(j, i + 1)
        return ":".join("%x" % g for g in groups[:i]) + "::" + ":".join("%x" % g for g in groups[j:])
    return ":".join("%04x" % g for g in groups)


def mangle(rng, t):
    t = list(t)
    for _ in range(rng.randrange(1, 3)):
        k = rng.randrange(4)
        at = rng.randrange(len(t) + 1)
        if k == 0:
            t.insert(at, rng.choice("0123456789abcdefABCDEFg:.:-/ "))
        elif k == 1 and t:
            t.pop(at % len(t))
        elif k == 2 and t:
            t[at % len(t)] = rng.choice("0159afF:.:")
        else:
            t.insert(at, ":")
    return "".join(t)


def addresses():
    rng = random.Random(5952)
    seen, rows = set(), []

    def add(text):
        if text in seen or not text or "%" in text or "\t" in text:
            return
        seen.add(text)
        try:
            a = ipaddress.IPv6Address(text)
        except ValueError:
            rows.append((text, "-"))
            return
        # For an IPv4-mapped address CPython answers these for the IPv4 address inside, which is
        # a different question from the RFC 4291 address type.
        v6 = a.ipv4_mapped is None
        flags = "".join(c if on else "." for c, on in (
            ("m", v6 and a.is_multicast), ("l", v6 and a.is_link_local),
            ("s", v6 and a.is_site_local), ("o", v6 and a.is_loopback),
            ("u", v6 and a.is_unspecified), ("4", not v6)))
        rows.append((text, a.packed.hex(), str(a), flags))

    for t in ("::", "::1", "1::", ":::", ":", "::1::", "1:2:3:4:5:6:7::", "::2:3:4:5:6:7:8",
              "1:2:3:4:5:6:7:8", "1:2:3:4:5:6:7:8:", "1:2:3:4:5:6:7:8::", "::1:2:3:4:5:6:7:8",
              "1:2:3:4:5:6:7:8:9", "1:2:3:4:5:6:7", ":1:2:3:4:5:6:7:8", "::ffff:1.2.3.4",
              "::1.2.3.4", "::ffff:1.2.3", "::ffff:1.2.3.4.5", "::ffff:1.2.3.256", "::ffff:01.2.3.4",
              "1.2.3.4", "1:2:3:4:5:6:7:1.2.3.4", "1:2:3:4:5:1.2.3.4", "::1.2.3.4:5", "12345::",
              "::g", " ::1", "::1 ", "ff02::1", "FE80::1", "febf::1", "fec0::1", "::00001",
              "0:0:0:0:0:0:0:0", "0:0:0:0:0:0:0:1", "::0.0.0.0", "::ffff:0:0", "1:0:0:2:0:0:0:3",
              "1:0:0:0:2:0:0:0", "1:0:2:0:3:0:4:0", "0:1:0:0:1:0:0:1", "a.1.1.1", "::a.1.1.1"):
        add(t)
    while len(rows) < 1500:
        a = 0
        for _ in range(8):
            r = rng.random()
            a = a << 16 | (0 if r < 0.5 else rng.randrange(16) if r < 0.65 else rng.randrange(65536))
        if rng.random() < 0.3:
            prefix = rng.choice((0xFF02, 0xFF0E, 0xFE80, 0xFEBF, 0xFEC0, 0xFC00, 0xFD12, 0x2001))
            a = a & ((1 << 112) - 1) | prefix << 112
        if rng.random() < 0.05:
            a = a & 0xFFFFFFFF | 0xFFFF << 32
        t = spellings(rng, a)
        add(mangle(rng, t) if rng.random() < 0.45 else t)
    out("addresses.tsv", "text, bytes, canonical text, flags (m multicast, l link-local, s site-local, "
        "o loopback, u unspecified, 4 IPv4-mapped); '-' = refused. CPython %s ipaddress, "
        "tools/gen_vectors.py" % sys.version.split()[0], rows)


# ---- packets ----

def packets():
    import scapy
    from scapy.layers.inet import TCP, UDP
    from scapy.layers.inet6 import (HBHOptUnknown, ICMPv6EchoRequest, ICMPv6MLReport2,
                                    ICMPv6MLDMultAddrRec, IPv6, IPv6ExtHdrDestOpt,
                                    IPv6ExtHdrFragment, IPv6ExtHdrHopByHop, IPv6ExtHdrRouting,
                                    PadN, RouterAlert, fragment6)
    from scapy.packet import Raw
    rng = random.Random(8200)
    a, b = "2001:db8:1::a", "2001:db8:2::b"
    rows = []

    def upper(name, p):
        """kind, name, packet, protocol, offset of the upper-layer header, src, dst"""
        raw = bytes(p)
        q = IPv6(raw)
        layer = q
        while layer.name.startswith("IPv6"):
            layer = layer.payload
        off = len(raw) - len(bytes(layer))
        nh = {"UDP": 17, "TCP": 6}.get(layer.name, 58)
        rows.append(("upper", name, raw.hex(), str(nh), str(off),
                     ipaddress.IPv6Address(q.src).packed.hex(), ipaddress.IPv6Address(q.dst).packed.hex(),
                     str(q.tc), str(q.fl), str(q.hlim)))

    def data(n):
        return Raw(bytes(rng.randrange(256) for _ in range(n)))

    ip = lambda **k: IPv6(src=a, dst=b, **k)
    ra = IPv6ExtHdrHopByHop(options=[RouterAlert(value=0), PadN(optdata=b"")])
    dst = IPv6ExtHdrDestOpt(options=[HBHOptUnknown(otype=0x1E, optdata=b"abc")])
    rh = IPv6ExtHdrRouting(type=0, segleft=0, addresses=["2001:db8::7", "2001:db8::8"])
    for n in (0, 1, 2, 7, 64, 1231, 1452):
        upper("udp-%d" % n, ip(hlim=61, tc=0xB8, fl=0x12345) / UDP(sport=1000 + n, dport=53) / data(n))
        upper("tcp-%d" % n, ip(tc=n & 255, fl=n) / TCP(sport=443, dport=5000, flags="PA", seq=n) / data(n))
        upper("echo-%d" % n, ip() / ICMPv6EchoRequest(id=7, seq=n) / data(n))
    upper("hbh-udp", ip() / ra / UDP() / data(9))
    upper("dst-udp", ip() / dst / UDP() / data(9))
    upper("hbh-dst-rh-dst-tcp", ip() / ra / dst / rh / dst / TCP() / data(33))
    upper("rh-udp", ip() / rh / UDP() / data(5))
    upper("atomic-udp", ip() / IPv6ExtHdrFragment(id=9) / UDP() / data(77))
    upper("hbh-atomic-dst-tcp", ip() / ra / IPv6ExtHdrFragment(id=9) / dst / TCP() / data(3))
    upper("mldv2", IPv6(src="fe80::1", dst="ff02::16", hlim=1) / ra /
          ICMPv6MLReport2(records=[ICMPv6MLDMultAddrRec(rtype=4, dst="ff02::1:ff00:1")]))

    # A packet, then the fragments scapy cuts it into.
    for name, size, mtu, pre in (("frag-1500", 1500, 1280, None), ("frag-5000", 5000, 1280, None),
                                 ("frag-hbh-3000", 3000, 1400, ra), ("frag-8100", 8100, 1500, None)):
        frag = IPv6ExtHdrFragment(id=rng.randrange(1 << 32))
        l4 = UDP(sport=7, dport=9) / data(size)
        base = ip() if pre is None else ip() / pre
        whole = bytes(base / l4)
        parts = fragment6(base / frag / l4, mtu)
        rows.append(("whole", name, whole.hex(), str(mtu), str(frag.id)))
        for q in parts:
            rows.append(("part", name, bytes(q).hex()))
    out("packets.tsv", "scapy %s, tools/gen_vectors.py. upper: name, packet, protocol, offset, src, dst, "
        "traffic class, flow label, hop limit; whole: name, packet, mtu, id; part: name, fragment"
        % scapy.__version__, rows)


{"addresses": addresses, "packets": packets}[sys.argv[1]]()
