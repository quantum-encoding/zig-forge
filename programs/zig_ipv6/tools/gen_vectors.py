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


# ---- neighbor discovery and MLD messages, as Ethernet frames ----

def messages():
    import scapy
    from scapy.layers.inet import UDP
    from scapy.layers.inet6 import (ICMPv6MLDMultAddrRec, ICMPv6MLQuery, ICMPv6MLQuery2, ICMPv6MLReport,
                                    ICMPv6MLDone, ICMPv6MLReport2, ICMPv6ND_NA, ICMPv6ND_NS, ICMPv6ND_RA,
                                    ICMPv6ND_Redirect, ICMPv6ND_RS, ICMPv6NDOptDstLLAddr, ICMPv6NDOptMTU,
                                    ICMPv6NDOptPrefixInfo, ICMPv6NDOptRDNSS, ICMPv6NDOptRedirectedHdr,
                                    ICMPv6NDOptSrcLLAddr, ICMPv6PacketTooBig, IPv6, IPv6ExtHdrHopByHop,
                                    PadN, RouterAlert)
    from scapy.layers.l2 import Ether
    host_mac, router_mac, other_mac = "02:00:00:00:00:01", "02:00:00:00:00:fe", "02:00:00:00:00:77"
    host_ll, router_ll = "fe80::ff:fe00:1", "fe80::fe"
    rows = []

    def add(name, p):
        rows.append((name, bytes(p).hex()))

    def group(dst, src=router_ll, mac=router_mac, hlim=255):
        low = ipaddress.IPv6Address(dst).packed[12:]
        return Ether(src=mac, dst="33:33:" + ":".join("%02x" % b for b in low)) / IPv6(src=src, dst=dst, hlim=hlim)

    def ra(options, src=router_ll, **k):
        p = group("ff02::1", src=src) / ICMPv6ND_RA(**k)
        for o in options:
            p = p / o
        return p
    sll = ICMPv6NDOptSrcLLAddr(lladdr=router_mac)
    pio = lambda prefix, plen=64, L=1, A=1, valid=86400, pref=14400: ICMPv6NDOptPrefixInfo(
        prefix=prefix, prefixlen=plen, L=L, A=A, validlifetime=valid, preferredlifetime=pref)

    add("ra-full", ra([sll, ICMPv6NDOptMTU(mtu=1400), pio("2001:db8:1::"), pio("2001:db8:2::", A=0),
                       ICMPv6NDOptRDNSS(dns=["2001:db8::53"], lifetime=600)],
                      chlim=61, M=0, O=1, routerlifetime=1800, reachabletime=20000, retranstimer=2000))
    add("ra-bare", ra([], routerlifetime=1800))
    add("ra-lifetime-0", ra([sll], routerlifetime=0))
    add("ra-other-router", ra([ICMPv6NDOptSrcLLAddr(lladdr=other_mac)], src="fe80::77", routerlifetime=1800))
    add("ra-global-source", ra([sll, pio("2001:db8:1::")], src="2001:db8::fe", routerlifetime=1800))
    add("ra-hostile-values", ra([sll, ICMPv6NDOptMTU(mtu=1279), pio("2001:db8:3::", valid=100, pref=101),
                                 pio("fe80::"), pio("ff02::"), pio("2001:db8:4::", plen=65), pio("2001:db8:5::", plen=129),
                                 pio("2001:db8:6::", valid=0, pref=0)],
                                chlim=1, routerlifetime=1800, reachabletime=3600001, retranstimer=1))
    add("ra-mtu-9000", ra([sll, ICMPv6NDOptMTU(mtu=9000)], routerlifetime=1800))
    for name, valid, pref in (("short", 60, 60), ("3h", 10800, 10800), ("5h", 18000, 18000), ("preferred-0", 86400, 0),
                              ("infinite", 0xFFFFFFFF, 0xFFFFFFFF), ("week", 604800, 604800), ("withdrawn", 0, 0)):
        add("ra-prefix-" + name, ra([sll, pio("2001:db8:1::", valid=valid, pref=pref)], routerlifetime=1800))

    na = lambda R, S, O, mac, tgt="2001:db8:1::77", src=None, dst=host_ll: Ether(src=other_mac, dst=host_mac) / IPv6(
        src=src or tgt, dst=dst, hlim=255) / ICMPv6ND_NA(tgt=tgt, R=R, S=S, O=O) / (
        ICMPv6NDOptDstLLAddr(lladdr=mac) if mac else b"")
    for r in (0, 1):
        for s in (0, 1):
            for o in (0, 1):
                for label, mac in (("same", other_mac), ("diff", "02:00:00:00:00:78"), ("none", None)):
                    add("na-R%d-S%d-O%d-%s" % (r, s, o, label), na(r, s, o, mac))
    add("na-router-is-host", na(0, 1, 1, router_mac, tgt=router_ll))
    add("na-dad-defend", group("ff02::1", src=host_ll, mac=other_mac) / ICMPv6ND_NA(tgt=host_ll, R=0, S=0, O=1) /
        ICMPv6NDOptDstLLAddr(lladdr=other_mac))
    add("na-solicited-multicast", group("ff02::1", src=host_ll, mac=other_mac) / ICMPv6ND_NA(tgt=host_ll, R=0, S=1, O=1))
    add("ns-dad-collision", group("ff02::1:ff00:1", src="::", mac=other_mac) / ICMPv6ND_NS(tgt=host_ll))
    add("ns-resolving-tentative", group("ff02::1:ff00:1", src="fe80::77", mac=other_mac) / ICMPv6ND_NS(tgt=host_ll) /
        ICMPv6NDOptSrcLLAddr(lladdr=other_mac))

    sent = IPv6(src=host_ll, dst="2001:db8:9::9") / UDP(sport=9, dport=9)
    redirect = lambda tgt, dst="2001:db8:9::9", src=router_ll, lladdr="02:00:00:00:00:55", hlim=255: Ether(
        src=router_mac, dst=host_mac) / IPv6(src=src, dst=host_ll, hlim=hlim) / ICMPv6ND_Redirect(tgt=tgt, dst=dst) / \
        ICMPv6NDOptDstLLAddr(lladdr=lladdr) / ICMPv6NDOptRedirectedHdr(pkt=sent)
    add("redirect-router", redirect("fe80::55"))
    add("redirect-on-link", redirect("2001:db8:9::9"))
    add("redirect-global-target", redirect("2001:db8:9::1"))
    add("redirect-multicast", redirect("fe80::55", dst="ff0e::1"))
    add("redirect-not-the-router", redirect("fe80::55", src="fe80::66"))
    add("redirect-global-source", redirect("fe80::55", src="2001:db8::fe"))
    add("redirect-forwarded", redirect("fe80::55", hlim=254))
    add("redirect-unknown-destination", redirect("fe80::55", dst="2001:db8:8::8"))

    big = lambda mtu, dst="2001:db8:9::9", src=host_ll: Ether(src=router_mac, dst=host_mac) / IPv6(
        src="2001:db8:ffff::1", dst=src) / ICMPv6PacketTooBig(mtu=mtu) / IPv6(src=src, dst=dst) / UDP(sport=9, dport=9)
    for mtu in (1279, 1280, 1400, 1450, 1500, 65535, 70000):
        add("too-big-%d" % mtu, big(mtu))
    add("too-big-stranger", big(1300, dst="2001:db8:7::7"))

    ra_hbh = IPv6ExtHdrHopByHop(options=[RouterAlert(value=0), PadN(optdata=b"")])
    q = lambda dst="ff02::1", src=router_ll, hlim=1: group(dst, src=src, hlim=hlim)
    add("mld2-general", q() / ra_hbh / ICMPv6MLQuery2(mrd=1000, QRV=2, QQIC=125))
    add("mld2-general-float", q() / ra_hbh / ICMPv6MLQuery2(mrd=0x9234, QRV=2, QQIC=125))
    add("mld2-group", q("ff0e::7") / ra_hbh / ICMPv6MLQuery2(mrd=1000, mladdr="ff0e::7"))
    add("mld2-sources", q("ff0e::7") / ra_hbh / ICMPv6MLQuery2(mrd=1000, mladdr="ff0e::7",
                                                               sources=["2001:db8::a", "2001:db8::b"]))
    add("mld2-sources-many", q("ff0e::7") / ra_hbh / ICMPv6MLQuery2(
        mrd=1000, mladdr="ff0e::7", sources=["2001:db8::%x" % i for i in range(1, 20)]))
    add("mld1-general", q() / ra_hbh / ICMPv6MLQuery(mrd=1000))
    add("mld-no-router-alert", q() / ICMPv6MLQuery2(mrd=1000))
    add("mld-hop-limit-2", q(hlim=2) / ra_hbh / ICMPv6MLQuery2(mrd=1000))
    add("mld-global-source", q(src="2001:db8::fe") / ra_hbh / ICMPv6MLQuery2(mrd=1000))
    add("mld1-overheard", group("ff0e::7", src="fe80::77", mac=other_mac, hlim=1) / ra_hbh / ICMPv6MLReport(mladdr="ff0e::7"))

    # What the host should send, for byte comparison.
    ours = lambda dst, hlim=255, src=host_ll: group(dst, src=src, mac=host_mac, hlim=hlim)
    add("want-ns-multicast", ours("ff02::1:ff00:77") / ICMPv6ND_NS(tgt="fe80::77") / ICMPv6NDOptSrcLLAddr(lladdr=host_mac))
    add("want-ns-unicast", Ether(src=host_mac, dst=other_mac) / IPv6(src=host_ll, dst="fe80::77", hlim=255) /
        ICMPv6ND_NS(tgt="fe80::77") / ICMPv6NDOptSrcLLAddr(lladdr=host_mac))
    add("want-rs", ours("ff02::2") / ICMPv6ND_RS() / ICMPv6NDOptSrcLLAddr(lladdr=host_mac))
    rec = lambda t, g, s=(): ICMPv6MLDMultAddrRec(rtype=t, dst=g, sources=list(s))
    rep = lambda *r: ours("ff02::16", hlim=1) / ra_hbh / ICMPv6MLReport2(records=list(r))
    add("want-mld2-join", rep(rec(4, "ff0e::7")))
    add("want-mld2-leave", rep(rec(3, "ff0e::7")))
    add("want-mld2-current", rep(rec(2, "ff02::1:ff00:1"), rec(2, "ff0e::7")))
    add("want-mld2-group", rep(rec(2, "ff0e::7")))
    add("want-mld2-sources", rep(rec(1, "ff0e::7", ["2001:db8::a", "2001:db8::b"])))
    add("want-mld1-report", ours("ff0e::7", hlim=1) / ra_hbh / ICMPv6MLReport(mladdr="ff0e::7"))
    add("want-mld1-done", ours("ff02::2", hlim=1) / ra_hbh / ICMPv6MLDone(mladdr="ff0e::7"))
    out("messages.tsv", "scapy %s, tools/gen_vectors.py. name, Ethernet frame. The host is %s, %s; the router %s, %s"
        % (scapy.__version__, host_mac, host_ll, router_mac, router_ll), rows)


{"addresses": addresses, "packets": packets, "messages": messages}[sys.argv[1]]()
