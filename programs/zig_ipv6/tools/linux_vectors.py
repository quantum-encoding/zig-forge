#!/usr/bin/env python3
"""Record how the Linux IPv6 stack answers, for tests/linux_test.zig to compare against.

    for part in startup answers sources; do
      unshare -Urn --map-root-user <venv with scapy>/bin/python -I tools/linux_vectors.py $part &
    done; wait

Must run in a network namespace of its own, and refuses to run anywhere else. Linux gets one TAP
interface; this program is the other end of its cable. Writes

  vectors/linux_answers.tsv   name, frame sent to Linux, frames Linux sent back ("-" for none)
  vectors/linux_startup.tsv   the frames Linux sends when an interface comes up
  vectors/linux_source.tsv    Linux's source address choices: address set, destination, source
"""
import fcntl
import ipaddress
import os
import platform
import random
import select
import struct
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LINUX_MAC, PEER_MAC = "02:00:00:00:00:01", "02:00:00:00:00:99"
LINUX_LL, PEER_LL = "fe80::ff:fe00:1", "fe80::99"
LINUX, PEER = "2001:db8::1", "2001:db8::99"


def check_namespace():
    links = [
        line.split(":")[0].strip() for line in open("/proc/net/dev").readlines()[2:]]
    if links != ["lo"]:
        sys.exit("refusing to run: this is not a fresh network namespace (has %s)" % links)


def ip(*args):
    subprocess.run(["ip", *args], check=True)


def sysctl(path, value):
    with open("/proc/sys/net/ipv6/" + path, "w") as f:
        f.write(str(value))


def open_tap(name):
    fd = os.open("/dev/net/tun", os.O_RDWR | os.O_NONBLOCK)
    fcntl.ioctl(fd, 0x400454CA, struct.pack("16sH22x", name.encode(), 0x0002 | 0x1000))  # TAP, no header
    return fd


def collect(fd, seconds):
    frames, end = [], time.monotonic() + seconds
    while (left := end - time.monotonic()) > 0:
        if select.select([fd], [], [], left)[0]:
            frames.append(os.read(fd, 2000))
    return frames


def write(name, header, rows):
    header += ". Linux %s, tools/linux_vectors.py" % platform.release()
    with open(os.path.join(HERE, "vectors", name), "w", encoding="ascii", newline="\n") as f:
        f.write("# " + header + "\n")
        f.writelines("\t".join(r) + "\n" for r in rows)
    print(name, len(rows), "rows")


# ---- startup ----

def startup():
    """Linux brings an interface up: MLD, duplicate address detection, router solicitation."""
    fd = open_tap("s0")
    ip("link", "set", "s0", "address", LINUX_MAC)
    sysctl("conf/s0/accept_ra", 1)
    ip("link", "set", "s0", "up")
    frames = [f for f in collect(fd, 6) if f[12:14] == b"\x86\xdd"]
    os.close(fd)
    write("linux_startup.tsv", "frames in the order sent", [(f.hex(),) for f in frames])


# ---- answers ----

def requests():
    from scapy.layers.inet import TCP, UDP
    from scapy.layers.inet6 import (HBHOptUnknown, ICMPv6DestUnreach, ICMPv6EchoReply, ICMPv6EchoRequest,
                                    ICMPv6ND_NA, ICMPv6ND_NS, ICMPv6ND_RS, ICMPv6NDOptDstLLAddr,
                                    ICMPv6NDOptMTU, ICMPv6NDOptSrcLLAddr, ICMPv6Unknown, IPv6,
                                    IPv6ExtHdrDestOpt, IPv6ExtHdrFragment, IPv6ExtHdrHopByHop,
                                    IPv6ExtHdrRouting, PadN, RouterAlert, fragment6, in6_getnsma)
    from scapy.layers.l2 import Ether
    from scapy.packet import Raw
    from scapy.utils import checksum
    rng = random.Random(4443)
    data = lambda n: Raw(bytes(rng.randrange(256) for _ in range(n)))
    uni = lambda **k: Ether(src=PEER_MAC, dst=LINUX_MAC) / IPv6(src=PEER, dst=LINUX, **k)
    multi = lambda src=PEER, dst="ff02::1", mac="33:33:00:00:00:01", **k: (
        Ether(src=PEER_MAC, dst=mac) / IPv6(src=src, dst=dst, **k))
    opt = lambda t, d=b"": HBHOptUnknown(otype=t, optdata=d)
    echo = lambda n=8, **k: ICMPv6EchoRequest(id=77, seq=5, **k) / data(n)
    udp = lambda n=8: UDP(sport=4000, dport=4001) / data(n)
    ns_group = "ff02::1:ff00:1"
    ns_mac = "33:33:ff:00:00:01"
    ns = lambda tgt=LINUX, **k: ICMPv6ND_NS(tgt=tgt, **k)
    sll = lambda **k: ICMPv6NDOptSrcLLAddr(lladdr=PEER_MAC, **k)

    # Echo
    for n in (0, 1, 8, 1000, 1452):
        yield "echo-%d" % n, uni() / echo(n)
    yield "echo-hop-limit-1", uni(hlim=1) / echo()
    yield "echo-link-local", Ether(src=PEER_MAC, dst=LINUX_MAC) / IPv6(src=PEER_LL, dst=LINUX_LL) / echo()
    yield "echo-all-nodes", multi() / echo()
    yield "echo-all-nodes-link-local", multi(src=PEER_LL) / echo()
    yield "echo-group-not-joined", multi(dst="ff02::1234", mac="33:33:00:00:12:34") / echo()
    yield "echo-not-our-address", Ether(src=PEER_MAC, dst=LINUX_MAC) / IPv6(src=PEER, dst="2001:db8::2") / echo()
    yield "echo-from-unspecified", Ether(src=PEER_MAC, dst=LINUX_MAC) / IPv6(src="::", dst=LINUX) / echo()
    yield "echo-from-multicast", Ether(src=PEER_MAC, dst=LINUX_MAC) / IPv6(src="ff02::5", dst=LINUX) / echo()
    yield "echo-from-loopback", Ether(src=PEER_MAC, dst=LINUX_MAC) / IPv6(src="::1", dst=LINUX) / echo()
    yield "echo-to-loopback", Ether(src=PEER_MAC, dst=LINUX_MAC) / IPv6(src=PEER, dst="::1") / echo()
    yield "echo-bad-checksum", uni() / echo(cksum=0x1234)
    yield "echo-hbh", uni() / IPv6ExtHdrHopByHop(options=[RouterAlert(value=0), PadN()]) / echo()
    yield "echo-dst-skip-option", uni() / IPv6ExtHdrDestOpt(options=[opt(0x1E, b"ab")]) / echo()
    yield "echo-atomic-fragment", uni() / IPv6ExtHdrFragment(id=3) / echo()
    yield "echo-reply-unasked", uni() / ICMPv6EchoReply(id=1, seq=1)
    yield "icmp-unknown-informational", uni() / ICMPv6Unknown(type=200, code=0, msgbody=b"1234")

    # Upper layers
    yield "udp-closed", uni() / udp()
    yield "udp-closed-long", uni() / udp(1400)
    yield "udp-closed-link-local", Ether(src=PEER_MAC, dst=LINUX_MAC) / IPv6(src=PEER_LL, dst=LINUX_LL) / udp()
    yield "udp-closed-multicast", multi() / udp()
    yield "udp-closed-group-frame", Ether(src=PEER_MAC, dst="33:33:00:00:00:01") / IPv6(src=PEER, dst=LINUX) / udp()
    yield "udp-zero-checksum", uni() / UDP(sport=1, dport=2, chksum=0) / data(4)
    yield "udp-bad-checksum", uni() / UDP(sport=1, dport=2, chksum=5) / data(4)
    yield "udp-length-short", uni() / UDP(sport=1, dport=2, len=7) / data(4)
    yield "udp-length-long", uni() / UDP(sport=1, dport=2, len=30) / data(4)
    yield "unknown-protocol", uni(nh=200) / data(16)
    yield "unknown-protocol-multicast", multi(nh=200) / data(16)
    yield "unknown-protocol-after-dst", uni() / IPv6ExtHdrDestOpt(nh=200, options=[PadN(optdata=bytes(4))]) / data(16)
    yield "no-next-header", uni(nh=59) / data(16)

    # Extension headers
    for where, header in (("hbh", IPv6ExtHdrHopByHop), ("dst", IPv6ExtHdrDestOpt)):
        for t in (0x3E, 0x7E, 0xBE, 0xFE):
            yield "%s-option-%02x" % (where, t), uni() / header(options=[opt(t, b"abcd")]) / udp()
            yield "%s-option-%02x-multicast" % (where, t), multi() / header(options=[opt(t, b"abcd")]) / udp()
        yield "%s-second-option-unknown" % where, uni() / header(options=[opt(0x1E, b"xy"), opt(0xC5, b"abcd")]) / udp()
    yield "dst-option-be-about-error", uni() / IPv6ExtHdrDestOpt(options=[opt(0xBE, b"abcd")]) / \
        ICMPv6DestUnreach(code=4) / IPv6(src=LINUX, dst=PEER) / udp()
    yield "hbh-not-first", uni() / IPv6ExtHdrDestOpt(nh=0, options=[PadN(optdata=bytes(4))]) / \
        IPv6ExtHdrHopByHop(options=[PadN(optdata=bytes(4))]) / udp()
    yield "routing-0-left-0", uni() / IPv6ExtHdrRouting(type=0, segleft=0, addresses=[]) / echo()
    yield "routing-0-left-1", uni() / IPv6ExtHdrRouting(type=0, segleft=1, addresses=["2001:db8::5"]) / echo()
    yield "routing-253-left-0", uni() / IPv6ExtHdrRouting(type=253, segleft=0, addresses=["2001:db8::5"]) / echo()
    yield "routing-253-left-1", uni() / IPv6ExtHdrRouting(type=253, segleft=1, addresses=["2001:db8::5"]) / echo()
    yield "header-past-end", uni(nh=60) / Raw(bytes([17, 5, 1, 4, 0, 0, 0, 0]))
    yield "payload-length-long", uni(plen=100) / echo()
    yield "payload-length-short", uni(plen=16) / echo(8) / Raw(b"padding after the packet")
    yield "version-4", uni(version=4) / echo()

    # Fragments
    ff = lambda **k: uni(nh=44) / IPv6ExtHdrFragment(nh=17, **k)
    yield "fragment-not-multiple-of-8", ff(id=100, offset=0, m=1) / Raw(bytes(15))
    yield "fragment-past-65535", ff(id=101, offset=8191, m=0) / Raw(bytes(16))
    whole = uni() / IPv6ExtHdrFragment(id=102) / echo(3000)
    for i, part in enumerate(fragment6(whole[IPv6], 1400)):
        yield "echo-3000-part-%d" % i, Ether(src=PEER_MAC, dst=LINUX_MAC) / part
    whole = uni() / IPv6ExtHdrFragment(id=103) / udp(3000)
    for i, part in reversed(list(enumerate(fragment6(whole[IPv6], 1300)))):
        yield "udp-3000-part-%d" % i, Ether(src=PEER_MAC, dst=LINUX_MAC) / part
    yield "overlap-0", ff(id=104, offset=0, m=1) / Raw(bytes(16))
    yield "overlap-1", ff(id=104, offset=1, m=1) / Raw(bytes(16))
    yield "overlap-2", ff(id=104, offset=2, m=0) / Raw(bytes(8))
    # Linux forgets a voided packet at once and would take a further fragment as a new one; the
    # rule about "those not yet received" (RFC 5722) is tested in tests/reassembly_test.zig.
    yield "first-fragment-no-header", uni(nh=44) / IPv6ExtHdrFragment(nh=60, id=105, offset=0, m=1) / Raw(bytes([17, 3, 1, 4, 0, 0, 0, 0]))
    yield "timeout-0", uni(nh=44) / IPv6ExtHdrFragment(nh=17, id=106, offset=0, m=1) / Raw(bytes(range(64)))

    # Neighbor discovery
    good = multi(dst=ns_group, mac=ns_mac, hlim=255) / ns() / sll()
    yield "ns-multicast", good
    yield "ns-unicast", uni(hlim=255) / ns() / sll()
    yield "ns-unicast-no-option", uni(hlim=255) / ns()
    yield "ns-link-local", multi(src=PEER_LL, dst=ns_group, mac=ns_mac, hlim=255) / ns(LINUX_LL) / sll()
    yield "ns-dad-for-ours", multi(src="::", dst=ns_group, mac=ns_mac, hlim=255) / ns()
    yield "ns-dad-with-option", multi(src="::", dst=ns_group, mac=ns_mac, hlim=255) / ns() / sll()
    yield "ns-dad-to-all-nodes", multi(src="::", hlim=255) / ns()
    yield "ns-not-ours", multi(dst=ns_group, mac=ns_mac, hlim=255) / ns("2001:db8:1::1") / sll()
    yield "ns-hop-limit-254", multi(dst=ns_group, mac=ns_mac, hlim=254) / ns() / sll()
    yield "ns-code-1", multi(dst=ns_group, mac=ns_mac, hlim=255) / ns(code=1) / sll()
    yield "ns-target-multicast", multi(dst=ns_group, mac=ns_mac, hlim=255) / ns("ff02::1") / sll()
    yield "ns-option-length-0", multi(dst=ns_group, mac=ns_mac, hlim=255) / ns() / sll(len=0)
    yield "ns-option-length-2", multi(dst=ns_group, mac=ns_mac, hlim=255) / ns() / sll(len=2)
    yield "ns-unknown-option", multi(dst=ns_group, mac=ns_mac, hlim=255) / ns() / ICMPv6NDOptMTU() / sll()
    yield "ns-truncated", multi(dst=ns_group, mac=ns_mac, hlim=255) / ICMPv6Unknown(type=135, msgbody=bytes(15))
    yield "ns-atomic-fragment", multi(dst=ns_group, mac=ns_mac, hlim=255) / IPv6ExtHdrFragment(id=5) / ns() / sll()
    yield "ns-extra-header", multi(dst=ns_group, mac=ns_mac, hlim=255) / IPv6ExtHdrDestOpt(options=[PadN(optdata=bytes(4))]) / ns() / sll()
    yield "na-unasked", uni(hlim=255) / ICMPv6ND_NA(tgt="2001:db8::77", S=1) / ICMPv6NDOptDstLLAddr(lladdr=PEER_MAC)
    yield "rs-to-host", multi(hlim=255) / ICMPv6ND_RS() / sll()


def answers():
    fd = open_tap("t0")
    ip("link", "set", "t0", "address", LINUX_MAC)
    for name, value in (("accept_ra", 0), ("accept_dad", 0), ("dad_transmits", 0), ("router_solicitations", 0)):
        sysctl("conf/t0/" + name, value)
    sysctl("auto_flowlabels", 0)
    sysctl("icmp/ratelimit", 0)
    sysctl("ip6frag_time", 2)
    ip("link", "set", "t0", "up")
    ip("addr", "add", LINUX + "/64", "dev", "t0", "nodad")
    for peer in (PEER, PEER_LL):
        ip("neigh", "add", peer, "lladdr", PEER_MAC, "dev", "t0", "nud", "permanent")
    collect(fd, 3)  # let its MLD reports pass
    rows = []
    for name, request in requests():
        raw = bytes(request)
        os.write(fd, raw)
        got = [f for f in collect(fd, 2.5 if name.startswith("timeout") else 0.05)
               if f[12:14] == b"\x86\xdd" and f[20] != 0]  # not its MLD reports
        rows.append((name, raw.hex(), *([f.hex() for f in got] or ["-"])))
    os.close(fd)
    write("linux_answers.tsv", "name, frame to Linux (%s, %s, %s), its answers" % (LINUX_MAC, LINUX_LL, LINUX), rows)


# ---- source address selection ----

def sources():
    """`ip route get` asks the kernel's RFC 6724 implementation (net/ipv6/addrconf.c)."""
    rng = random.Random(6724)
    # Not used: fec0::/10, 3ffe::/16 and 2001:10::/28, whose labels differ in Linux's table.
    prefixes = ["2001:db8:1:1", "2001:db8:1:2", "2001:db8:ffff:1", "2a00:1:2:3", "2002:c633:6401:1", "2002:c633:6402:9",
                "2001:0:5ef5:79fd", "fd11:1111:1111:1", "fd22:2222:2222:2", "fdff:1:1:1"]
    ip("link", "add", "d0", "type", "dummy")
    for name in ("accept_ra", "accept_dad", "dad_transmits"):
        sysctl("conf/d0/" + name, 0)
    ip("link", "set", "d0", "address", LINUX_MAC)
    rows = []
    for _ in range(60):
        ip("link", "set", "d0", "up")
        ip("-6", "route", "replace", "default", "dev", "d0")
        chosen = []
        for p in rng.sample(prefixes, rng.randrange(1, 6)):
            a = "%s::%x" % (p, rng.randrange(1, 0xFFFF))
            deprecated = rng.random() < 0.3
            ip("addr", "add", a + "/64", "dev", "d0", "nodad", *(["preferred_lft", "0"] if deprecated else []))
            chosen.append((a, deprecated))
        # Linux keeps its list in an order of its own, which settles ties: no destination may tie.
        for _ in range(8):
            dst = rng.choice(["%s::%x" % (rng.choice(prefixes), rng.randrange(1, 0xFFFF)),
                              "fe80::%x" % rng.randrange(1, 0xFFFF), "ff02::%x" % rng.randrange(1, 0xFFFF),
                              "ff05::%x" % rng.randrange(1, 0xFFFF), "ff0e::%x" % rng.randrange(1, 0xFFFF),
                              "2a00:1:%x::1" % rng.randrange(0xFFFF), "::ffff:0:0:1", "2600::1"])
            if dst in (a for a, _ in chosen):
                continue
            got = subprocess.run(["ip", "-6", "route", "get", dst, "oif", "d0"], text=True, capture_output=True)
            words = got.stdout.split()
            if "src" not in words:
                continue
            src = words[words.index("src") + 1]
            if ties(dst, src, chosen + [(LINUX_LL, False)]):
                continue
            rows.append((",".join([LINUX_LL] + [a + ("!" if d else "") for a, d in chosen]), dst, src))
        ip("addr", "flush", "dev", "d0")
        ip("link", "set", "d0", "down")
    write("linux_source.tsv", "addresses of the interface (! = deprecated), destination, source Linux picks "
          "(cases where two addresses tie in every rule are left out)", rows)


def ties(dst, src, addresses):
    """Whether another address is equal in every rule to the one picked: the RFC leaves that
    choice open, and Linux settles it by the order of its own list."""
    def label(a):
        a = ipaddress.IPv6Address(a)
        rows = (("::1/128", 0), ("::ffff:0:0/96", 4), ("::/96", 3), ("2001::/32", 5), ("2002::/16", 2), ("fc00::/7", 13))
        return next((n for p, n in rows if a in ipaddress.IPv6Network(p)), 1)

    def key(a, deprecated):
        x, d = int(ipaddress.IPv6Address(a)), int(ipaddress.IPv6Address(dst))
        return (min(64, 128 - (x ^ d).bit_length()), label(a) == label(dst), deprecated, a.startswith("fe80"))
    picked = [key(a, d) for a, d in addresses if ipaddress.IPv6Address(a) == ipaddress.IPv6Address(src)]
    return not picked or [key(a, d) for a, d in addresses].count(picked[0]) > 1


if __name__ == "__main__":
    check_namespace()
    subprocess.run(["ip", "link", "set", "lo", "up"], check=True)
    {"startup": startup, "answers": answers, "sources": sources}[sys.argv[1]]()
