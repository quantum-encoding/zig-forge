#!/usr/bin/env python3
"""The host on a TAP interface against real Linux peers, in network namespaces of its own.

    zig build demo
    unshare -Urn --map-root-user <venv with scapy>/bin/python -I tools/demo.py [-v]

Refuses to run outside a fresh namespace; the machine's own network is never touched. Layout:

    zig-ipv6-tap --- t0 [ br0 = Linux router, MLD querier ] r0 --- f0 [ far: Linux, MTU 1300 ]
                     n0 -+
                         +--- n1 [ near: Linux, also reached as 2001:db8:3::3 ]

Linux sends no Router Advertisements itself; they are built by scapy and sent from the router's
link-local address through a raw socket of the router. Prints one line per check and the count.
Needs ip and bridge (iproute2) and ping (iputils).
"""
import errno
import os
import re
import select
import socket
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BINARY = os.path.join(HERE, "zig-out", "bin", "zig-ipv6-tap")
MAC = "02:00:00:00:00:01"
LL, SLAAC = "fe80::ff:fe00:1", "2001:db8:1::ff:fe00:1"
ROUTER_LL, ROUTER = "fe80::1", "2001:db8:1::1"
FAR, NEAR3 = "2001:db8:2::2", "2001:db8:3::3"
VERBOSE = "-v" in sys.argv
passed = failed = 0


def check(name, ok, detail=""):
    global passed, failed
    passed, failed = passed + bool(ok), failed + (not ok)
    print("%s  %s%s" % ("ok  " if ok else "FAIL", name, "" if ok else "   " + str(detail)), flush=True)


def run(*args, ns=None):
    if ns:
        args = ("nsenter", "-t", str(ns), "-n", *args)
    p = subprocess.run(args, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if VERBOSE:
        print("$", " ".join(args), "\n" + p.stdout)
    return p.stdout


def must(*args, ns=None):
    text = run(*args, ns=ns)
    if text:
        sys.exit("%s: %s" % (" ".join(args), text))


def sysctl(path, value):
    with open("/proc/sys/net/" + path, "w") as f:
        f.write(str(value))


def namespace():
    """Another network namespace, held by a process that ends with this one."""
    p = subprocess.Popen(["unshare", "-n", "cat"], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL)
    mine = os.readlink("/proc/self/ns/net")
    while os.readlink("/proc/%d/ns/net" % p.pid) == mine:
        time.sleep(0.01)
    return p


class Zig:
    """The program under test."""

    def __init__(self, *options):
        self.p = subprocess.Popen([BINARY, "t0", MAC, *options], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.lines, self.partial = [], b""

    def tell(self, line):
        self.p.stdin.write(line.encode() + b"\n")
        self.p.stdin.flush()

    def wait(self, pattern, seconds=3.0):
        """The first line, from now on or not yet looked at, that matches."""
        end = time.monotonic() + seconds
        while True:
            while self.lines:
                line = self.lines.pop(0)
                if VERBOSE:
                    print("  <", line)
                if m := re.fullmatch(pattern, line):
                    return m
            left = end - time.monotonic()
            if left <= 0 or not select.select([self.p.stdout], [], [], left)[0]:
                return None
            data = os.read(self.p.stdout.fileno(), 65536)
            if not data:
                return None
            *whole, self.partial = (self.partial + data).split(b"\n")
            self.lines += [x.decode() for x in whole]

    def show(self):
        self.lines.clear()
        self.tell("show")
        out = []
        while (m := self.wait(r".*")) and m[0] != "shown":
            out.append(m[0])
        return out

    def until(self, wanted, seconds=5.0):
        """Whether `show` prints a line matching `wanted` before the time is up."""
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            if any(re.fullmatch(wanted, line) for line in self.show()):
                return True
            time.sleep(0.1)
        return False

    def stop(self):
        self.tell("quit")
        return self.p.wait(5)


def advertise():
    from scapy.layers.inet6 import ICMPv6ND_RA, ICMPv6NDOptPrefixInfo, ICMPv6NDOptSrcLLAddr
    ra = ICMPv6ND_RA(routerlifetime=1800, chlim=64, cksum=0) / ICMPv6NDOptSrcLLAddr(lladdr=ROUTER_MAC) / \
        ICMPv6NDOptPrefixInfo(prefix="2001:db8:1::", prefixlen=64, L=1, A=1, validlifetime=86400, preferredlifetime=14400)
    s = socket.socket(socket.AF_INET6, socket.SOCK_RAW, socket.IPPROTO_ICMPV6)  # the kernel fills in the checksum
    index = socket.if_nametoindex("br0")
    s.bind((ROUTER_LL, 0, 0, index))
    s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_MULTICAST_HOPS, 255)
    s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_MULTICAST_IF, index)
    s.sendto(bytes(ra), ("ff02::1", 0, 0, index))
    s.close()


ROUTER_MAC = "02:00:00:00:00:fe"


def ping(address, *options, ns=None, count=3):
    text = run("ping", "-6", "-n", "-c", str(count), "-i", "0.05", "-W", "2", *options, address, ns=ns)
    return "%d packets transmitted, %d received" % (count, count) in text, text


def setup():
    links = [line.split(":")[0].strip() for line in open("/proc/net/dev").readlines()[2:]]
    if links != ["lo"]:
        sys.exit("refusing to run: this is not a fresh network namespace (has %s)" % links)
    far, near = namespace(), namespace()
    must("ip", "link", "set", "lo", "up")
    sysctl("ipv6/conf/all/forwarding", 1)
    must("ip", "link", "add", "br0", "address", ROUTER_MAC, "type", "bridge", "mcast_snooping", "1",
         "mcast_querier", "1", "mcast_mld_version", "2")
    must("ip", "tuntap", "add", "dev", "t0", "mode", "tap")
    must("ip", "link", "set", "t0", "master", "br0", "up")
    must("ip", "link", "add", "r0", "type", "veth", "peer", "name", "f0")
    must("ip", "link", "add", "n0", "master", "br0", "type", "veth", "peer", "name", "n1")
    must("ip", "link", "set", "f0", "netns", str(far.pid))
    must("ip", "link", "set", "n1", "netns", str(near.pid))
    for link in ("br0", "r0"):
        sysctl("ipv6/conf/%s/accept_dad" % link, 0)
    must("ip", "link", "set", "br0", "addrgenmode", "none")
    must("ip", "link", "set", "br0", "up")
    must("ip", "link", "set", "n0", "up")
    must("ip", "link", "set", "r0", "mtu", "1300", "up")
    for address, link in ((ROUTER_LL, "br0"), (ROUTER, "br0"), ("2001:db8:2::1", "r0")):
        must("ip", "addr", "add", address + "/64", "dev", link, "nodad")
    must("ip", "link", "set", "f0", "mtu", "1300", "up", ns=far.pid)
    must("ip", "addr", "add", FAR + "/64", "dev", "f0", "nodad", ns=far.pid)
    must("ip", "-6", "route", "add", "default", "via", "2001:db8:2::1", ns=far.pid)
    # near is on the same link as the host, and holds a prefix of its own.
    must("ip", "link", "set", "lo", "up", ns=near.pid)
    must("ip", "link", "set", "n1", "address", "02:00:00:00:00:03", "addrgenmode", "none", "up", ns=near.pid)
    must("ip", "addr", "add", "fe80::3/64", "dev", "n1", "nodad", ns=near.pid)
    must("ip", "addr", "add", NEAR3 + "/128", "dev", "lo", "nodad", ns=near.pid)
    must("ip", "-6", "route", "add", "2001:db8:1::/64", "dev", "n1", ns=near.pid)
    must("ip", "-6", "route", "add", "2001:db8:3::/64", "via", "fe80::3", "dev", "br0")
    return far, near


def groups():
    return run("bridge", "-6", "mdb", "show", "dev", "br0")


def soon(test, seconds=5.0):
    end = time.monotonic() + seconds
    while not (ok := test()) and time.monotonic() < end:
        time.sleep(0.1)
    return ok


def udp_echo(size):
    s = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
    s.settimeout(3)
    s.connect((SLAAC, 7))
    data = os.urandom(size)
    s.send(data)
    try:
        return s.recv(65536) == data
    except OSError:
        return False


def main():
    far, near = setup()
    z = Zig()

    # Discovery
    check("link-local address assigned after duplicate address detection", z.until("address %s link_local assigned" % LL))
    ok, text = ping(LL + "%br0")
    check("Linux pings the link-local address", ok, text)
    check("Linux resolved it with neighbor discovery", re.search(r"^%s .*lladdr %s .*(REACHABLE|DELAY)" % (LL, MAC),
                                                                 run("ip", "-6", "neigh", "show", "dev", "br0"), re.M))

    # SLAAC
    advertise()
    check("address autoconfigured from a Router Advertisement", z.until("address %s autoconf assigned" % SLAAC))
    check("default router learned", any(x == "router " + ROUTER_LL for x in z.show()))
    ok, text = ping(SLAAC)
    check("Linux pings the autoconfigured address", ok, text)
    ok, text = ping(SLAAC, ns=far.pid)
    check("a Linux host two hops away pings it through the router", ok, text)
    ok, text = ping(SLAAC, "-s", "4000")
    check("Linux pings with 4000 octets: fragments reassembled and sent", ok, text)
    text = run("ping", "-6", "-n", "-c", "2", "-W", "1", "ff02::1%br0")
    check("the host answers ff02::1", "from %s%%br0" % LL in text, text)

    # The host asks
    for size in (8, 3000):
        z.tell("ping %s %d" % (ROUTER, size))
        check("the host pings Linux with %d octets" % size, z.wait(r"reply %s \d+ %d" % (ROUTER, size)))
    check("and found it reachable", z.until("neighbor (%s|%s) reachable.*" % (ROUTER, ROUTER_LL)))
    z.tell("udp %s 9999 100" % ROUTER)
    check("Linux's Port Unreachable reaches the sender", z.wait(r"failure %s destination_unreachable 4 0 from .*" % ROUTER))
    z.tell("ping 2001:db8:1::dead")
    check("a neighbor that does not exist is reported after three solicitations",
          z.wait(r"failure 2001:db8:1::dead destination_unreachable 3 0 from .*", 5))

    # UDP
    for size in (0, 1, 1452, 1453, 5000):
        check("UDP echo of %d octets" % size, udp_echo(size))
    s = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
    s.settimeout(2)
    s.connect((SLAAC, 9))
    s.send(b"nobody there")
    try:
        s.recv(100)
        refused = False
    except OSError as e:
        refused = e.errno == errno.ECONNREFUSED
    check("Linux sees a closed port as ECONNREFUSED", refused)

    # Path MTU: the router's far side carries 1300
    z.tell("ping %s 1400" % FAR)
    check("the Linux router sends Packet Too Big", z.wait(r"failure %s packet_too_big 0 1300 from .*" % FAR))
    check("the path MTU is 1300", z.until("destination %s mtu 1300 via .*" % FAR))
    z.tell("ping %s 1400" % FAR)
    check("the next ping of 1400 octets goes in fragments, and is answered", z.wait(r"reply %s \d+ 1400" % FAR))
    z.tell("udp %s 7 1400" % FAR)
    check("UDP that may not be fragmented is refused", z.wait(r"error TooBig"))
    # Not earlier: the reply to it would be what finds the narrow link, and be lost.
    ok, text = ping(SLAAC, "-s", "4000", ns=far.pid)
    check("4000 octets from two hops away: replies are cut to the path MTU", ok, text)

    # Redirect: the router's next hop for 2001:db8:3::/64 is on the host's own link
    z.tell("ping " + NEAR3)
    check("a host behind an on-link router answers", z.wait(r"reply %s \d+ 8" % NEAR3))
    check("Linux's Redirect is followed", z.until("destination %s mtu 1500 via fe80::3" % NEAR3))
    z.tell("ping " + NEAR3)
    check("and the new next hop works", z.wait(r"reply %s \d+ 8" % NEAR3))

    # Duplicate address detection, both ways
    z.tell("add %s/64" % ROUTER)
    check("Linux defends its address: the host marks it duplicate", z.until("address %s manual duplicate" % ROUTER))
    sysctl("ipv6/conf/br0/accept_dad", 1)
    must("ip", "addr", "add", SLAAC + "/64", "dev", "br0")
    check("the host defends its address: Linux reports dadfailed",
          soon(lambda: "dadfailed" in run("ip", "-6", "addr", "show", "dev", "br0")))
    must("ip", "addr", "del", SLAAC + "/64", "dev", "br0")

    # MLD, with Linux's bridge as the querier and snooping switch
    group = "ff02::1:ff00:1"
    check("the bridge knows the solicited-node group from the host's reports", soon(lambda: group in groups()), groups())
    z.tell("join ff0e::7")
    check("joining a group: the bridge adds it", soon(lambda: "grp ff0e::7" in groups()), groups())
    text = ping("ff0e::7", "-I", "br0", "-t", "3", count=1)
    check("the host answers a ping to the group", text[0], text[1])
    z.tell("leave ff0e::7")
    check("leaving it: the bridge drops it", soon(lambda: "grp ff0e::7" not in groups()), groups())
    check("the program ends cleanly", z.stop() == 0)

    # Temporary and stable addresses
    z = Zig("temporary", "stable")
    advertise()
    stable = z.until(r"address fe80::(?!ff:fe00:1)\S+ link_local assigned")
    check("with a stable identifier, the link-local address does not show the MAC", stable)
    advertise()
    check("a temporary address beside the stable one", z.until(r"address 2001:db8:1:\S+ temporary assigned"))
    lines = z.show()
    temporary = next((x.split()[1] for x in lines if " temporary assigned" in x), None)
    s = subprocess.Popen(["nsenter", "-t", str(far.pid), "-n", sys.executable, "-I", "-c",
                          "import socket;s=socket.socket(socket.AF_INET6,socket.SOCK_DGRAM);s.bind(('::',9000));"
                          "print('up',flush=True);s.settimeout(5);print(s.recvfrom(100)[1][0])"],
                         stdout=subprocess.PIPE, text=True)
    s.stdout.readline()
    z.tell("udp %s 9000 8" % FAR)
    got = s.communicate()[0].strip()
    check("a Linux host two hops away sees the temporary address as source", temporary and got == temporary, (got, lines))
    ok, text = ping(temporary or "::1", ns=far.pid)
    check("and can ping it", ok, text)
    check("the program ends cleanly again", z.stop() == 0)

    for p in (far, near):
        p.stdin.close()
        p.wait()
    print("%d checks, %d failed" % (passed + failed, failed))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
