#!/usr/bin/env python3
"""zdhcp against other DHCP implementations, each pair in network namespaces of its own.

    sudo python3 -I tools/live.py <zdhcp> [--keep DIR] [case ...]

Needs dnsmasq, udhcpc, udhcpd, dhclient, dhcpd, dhcpcd, kea-dhcp4, kea-dhcp6, dhcp6c (WIDE) and tcpdump; the network of the
machine is not touched. All cases run side by side. Prints one line per check; exit 1 when one
failed. --keep leaves logs and packet captures in DIR.
"""
import concurrent.futures as cf
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

args = sys.argv[1:]
keep = None
if "--keep" in args:
    i = args.index("--keep")
    keep = os.path.abspath(args[i + 1])
    del args[i:i + 2]
ZDHCP = os.path.abspath(args[0])
ONLY = args[1:]
ROOT = keep or tempfile.mkdtemp(prefix="zdhcp-live-")
os.makedirs(ROOT, exist_ok=True)
CASES = {}


def case(f):
    CASES[f.__name__] = f
    return f


def sh(*argv, check=True):
    p = subprocess.run(argv, capture_output=True, text=True)
    if check and p.returncode:
        raise RuntimeError(f"{' '.join(argv)}: {p.stderr.strip()}")
    return p.stdout


class Net:
    """Two hosts, `s` (192.0.2.1/24) and `c` (no address), on one wire."""

    def __init__(self, name, number):
        self.name, self.dir, self.children, self.results = name, os.path.join(ROOT, name), [], []
        shutil.rmtree(self.dir, ignore_errors=True)
        os.makedirs(self.dir)
        os.chmod(self.dir, 0o777)
        self.s, self.c = f"zd{number}s", f"zd{number}c"
        self.spaces = [self.s, self.c]
        for ns in self.spaces:
            sh("ip", "netns", "add", ns)
            os.makedirs(f"/etc/netns/{ns}", exist_ok=True)
            open(f"/etc/netns/{ns}/resolv.conf", "w").close()
            sh("ip", "-n", ns, "link", "set", "lo", "up")
        self.mac = f"02:00:00:00:{number:02x}:01"
        sh("ip", "-n", self.s, "link", "add", "eth0", "type", "veth", "peer", "name", "eth0", "netns", self.c)
        sh("ip", "-n", self.c, "link", "set", "eth0", "address", self.mac)
        sh("ip", "-n", self.s, "addr", "add", "192.0.2.1/24", "dev", "eth0")
        sh("ip", "-n", self.s, "link", "set", "eth0", "up")
        sh("ip", "-n", self.c, "link", "set", "eth0", "up")
        self.start(self.s, "tcpdump", "-U", "--immediate-mode", "-i", "eth0", "-w", self.path("wire.pcap"), "udp port 67 or udp port 68 or arp or udp port 546 or udp port 547", log="tcpdump")
        self.until(lambda: "listening" in self.log("tcpdump"), 10)

    def extra(self, letter):
        ns = self.s[:-1] + letter
        sh("ip", "netns", "add", ns)
        self.spaces.append(ns)
        return ns

    def program(self, path):
        """A copy, so that a distribution's AppArmor profile does not keep it out of our files."""
        return shutil.copy(path, self.path(os.path.basename(path) + ".copy"))

    def path(self, name):
        return os.path.join(self.dir, name)

    def write(self, name, text):
        with open(self.path(name), "w") as f:
            f.write(text)
        os.chmod(self.path(name), 0o666)
        return self.path(name)

    def start(self, ns, *argv, log):
        f = open(self.path(log + ".log"), "a")
        p = subprocess.Popen(["ip", "netns", "exec", ns, *argv], stdout=f, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
        self.children.append(p)
        return p

    def stop(self, p, sig=signal.SIGTERM):
        if p.poll() is None:
            p.send_signal(sig)
            try:
                p.wait(5)
            except subprocess.TimeoutExpired:
                p.kill()
                p.wait()

    def log(self, name):
        try:
            return open(self.path(name + ".log"), errors="replace").read()
        except FileNotFoundError:
            return ""

    def until(self, f, seconds):
        end = time.time() + seconds
        while time.time() < end:
            v = f()
            if v:
                return v
            time.sleep(0.1)
        return f()

    def address(self):
        m = re.search(r"inet (\S+)", sh("ip", "-n", self.c, "-4", "addr", "show", "dev", "eth0"))
        return m and m.group(1)

    def routes(self):
        return sh("ip", "-n", self.c, "-4", "route")

    def ping(self):
        return subprocess.run(["ip", "netns", "exec", self.c, "ping", "-c1", "-W2", "192.0.2.1"], capture_output=True).returncode == 0

    def ok(self, what, good, detail=""):
        self.results.append((bool(good), f"{self.name}: {what}" + ("" if good else f"  [{detail}]")))

    def close(self):
        for p in reversed(self.children):
            self.stop(p)
        for ns in self.spaces:
            for pid in sh("ip", "netns", "pids", ns, check=False).split():
                os.kill(int(pid), signal.SIGKILL)
            sh("ip", "netns", "del", ns, check=False)
            shutil.rmtree(f"/etc/netns/{ns}", ignore_errors=True)


# ---- the client against other servers ----

DNSMASQ = ["dnsmasq", "-d", "-C", "/dev/null", "-p", "0", "--log-dhcp", "--dhcp-authoritative", "-i", "eth0", "--bind-interfaces"]


def dnsmasq(n, *extra, lease="120"):
    p = n.start(n.s, *DNSMASQ, f"--dhcp-leasefile={n.path('dnsmasq.leases')}", f"--dhcp-range=192.0.2.50,192.0.2.60,255.255.255.0,{lease}", *extra, log="server")
    n.until(lambda: "DHCP, IP range" in n.log("server"), 5)
    return p


def zclient(n, *extra):
    return n.start(n.c, ZDHCP, "client", "eth0", *extra, log="client")


def bound(n, pattern, seconds=15):
    return n.until(lambda: (lambda a: a and re.match(pattern, a) and a)(n.address()), seconds)


@case
def client_dnsmasq(n):
    script = n.write("script", '#!/bin/sh\necho "$1" >> %s/events\nenv > %s/env-$1\n' % (n.dir, n.dir))
    os.chmod(script, 0o755)
    dnsmasq(n, "--dhcp-option=option:router,192.0.2.1", "--dhcp-option=option:dns-server,192.0.2.53,198.51.100.53",
            "--dhcp-option=option:domain-search,a.example.net,example.org", "--domain=example.net", "--dhcp-option=26,1400",
            "--dhcp-option=121,198.51.100.0/24,192.0.2.7,0.0.0.0/0,192.0.2.1")
    c = zclient(n, "--release", "--hostname", "box", "--script", script, "--resolv", n.path("resolv"), "--state", n.path("state"))
    a = bound(n, r"192\.0\.2\.(5\d|60)/24")
    n.ok("gets an address", a, n.log("client"))
    n.until(lambda: os.path.exists(n.path("env-bound")), 5)
    r = n.routes()
    n.ok("classless routes and default route", "default via 192.0.2.1" in r and "198.51.100.0/24 via 192.0.2.7" in r, r)
    n.ok("MTU", "mtu 1400" in sh("ip", "-n", n.c, "link", "show", "eth0"))
    n.ok("ping through the address", n.ping())
    resolv = open(n.path("resolv")).read()
    n.ok("resolv.conf", "search a.example.net example.org\nnameserver 192.0.2.53\nnameserver 198.51.100.53\n" in resolv, resolv)
    env = open(n.path("env-bound")).read()
    n.ok("script environment", "ZDHCP_DOMAIN=example.net\n" in env and f"ZDHCP_ADDRESS={a.split('/')[0]}\n" in env, env)
    n.ok("the server knows the name", " box " in open(n.path("dnsmasq.leases")).read())
    n.ok("renews at half the lease", n.until(lambda: "renewed" in n.log("client"), 70), n.log("client"))
    n.ok("the renewal is unicast", re.search(r"renewed", n.log("client")) and n.log("server").count("DHCPREQUEST") == 2)
    n.stop(c)
    n.ok("releases when stopped", n.until(lambda: "DHCPRELEASE" in n.log("server"), 3), n.log("server"))
    n.ok("the interface is clean after", not n.address() and "default" not in n.routes(), n.routes())
    c = zclient(n, "--state", n.path("state"), "--once")
    n.ok("asks for the old address", bound(n, re.escape(a)), n.log("client"))
    n.ok("--once ends", c.wait(10) == 0)
    n.ok("with one request", n.log("server").count("DHCPDISCOVER") == 1, n.log("server"))


@case
def client_dnsmasq_wrong_address(n):
    dnsmasq(n)
    zclient(n, "--state", n.write("state", "10.9.9.9\n"))
    n.ok("refused, then a new address", bound(n, r"192\.0\.2\.(5\d|60)/24"), n.log("client"))
    n.ok("the server said no", "DHCPNAK" in n.log("server"), n.log("server"))


@case
def client_conflict(n):
    # A third host has the address the server will give out, and the server does not look.
    dnsmasq(n, "--no-ping", "--dhcp-host=" + n.mac + ",192.0.2.55")
    x = n.extra("x")
    sh("ip", "-n", n.s, "link", "add", "link", "eth0", "name", "mv0", "netns", x, "type", "macvlan", "mode", "bridge")
    sh("ip", "-n", x, "addr", "add", "192.0.2.55/24", "dev", "mv0")
    sh("ip", "-n", x, "link", "set", "mv0", "up")
    zclient(n)
    n.ok("sees the conflict", n.until(lambda: "conflict: 192.0.2.55" in n.log("client"), 10), n.log("client"))
    n.ok("the server gets the decline", n.until(lambda: "DHCPDECLINE" in n.log("server"), 3), n.log("server"))
    n.ok("gets another address", bound(n, r"192\.0\.2\.", 25) not in (None, "192.0.2.55/24"), n.log("client"))


@case
def client_expiry(n):
    n.write("udhcpd.leases", "")
    conf = n.write("udhcpd.conf", f"start 192.0.2.20\nend 192.0.2.30\ninterface eth0\nlease_file {n.path('udhcpd.leases')}\nopt subnet 255.255.255.0\nopt router 192.0.2.1\nopt lease 60\nmin_lease 60\n")
    s = n.start(n.s, "udhcpd", "-f", conf, log="server")
    zclient(n)
    a = bound(n, r"192\.0\.2\.(2\d|30)/24")
    start = time.time()
    n.ok("gets an address from udhcpd", a, n.log("client") + n.log("server"))
    n.ok("renews after 30 s", n.until(lambda: "renewed" in n.log("client"), 35), n.log("client"))
    n.stop(s)
    n.until(lambda: "lost" in n.log("client"), 70)
    n.ok("gives it up when the lease ends", "expired" in n.log("client") and 85 <= time.time() - start <= 95, f"{time.time() - start} {n.log('client')}")
    n.ok("the address and route are gone", not n.address() and not n.routes(), n.routes())


@case
def client_dhcpd(n):
    conf = n.write("dhcpd.conf", "authoritative;\nsubnet 192.0.2.0 netmask 255.255.255.0 {\n range 192.0.2.70 192.0.2.80;\n option routers 192.0.2.1;\n option domain-name \"example.net\";\n default-lease-time 600;\n}\n")
    n.start(n.s, n.program("/usr/sbin/dhcpd"), "-f", "-d", "-user", "root", "-group", "root", "-cf", conf, "-lf", n.write("dhcpd.leases", ""), "-pf", n.path("dhcpd.pid"), "eth0", log="server")
    n.until(lambda: "Server starting" in n.log("server"), 5)
    zclient(n, "--anonymous")
    n.ok("gets an address from ISC dhcpd, anonymously", bound(n, r"192\.0\.2\.(7\d|80)/24"), n.log("client") + n.log("server"))


@case
def client_kea(n):
    conf = n.write("kea.conf", '{"Dhcp4":{"interfaces-config":{"interfaces":["eth0"]},"lease-database":{"type":"memfile","persist":false},"valid-lifetime":600,"renew-timer":200,"rebind-timer":400,"control-socket":{"socket-type":"unix","socket-name":"%s"},"subnet4":[{"subnet":"192.0.2.0/24","pools":[{"pool":"192.0.2.90-192.0.2.99"}],"option-data":[{"name":"routers","data":"192.0.2.1"},{"name":"domain-search","data":"example.net, a.example.net"}]}]}}' % n.path("kea.sock"))
    n.start(n.s, "env", f"KEA_PIDFILE_DIR={n.dir}", f"KEA_LOCKFILE_DIR={n.dir}", n.program("/usr/sbin/kea-dhcp4"), "-c", conf, log="server")
    n.until(lambda: "DHCP4_STARTED" in n.log("server"), 10)
    zclient(n, "--resolv", n.path("resolv"))
    n.ok("gets an address from Kea", bound(n, r"192\.0\.2\.9\d/24"), n.log("client") + n.log("server"))


# ---- other clients against the server ----

CONFIG = """
lease_file = "{dir}/leases"
[[subnet]]
interface = "eth0"
network = "192.0.2.0/24"
server = "192.0.2.1"
ranges = ["192.0.2.100-192.0.2.120"]
lease = {lease}
routers = ["192.0.2.1"]
dns = ["192.0.2.53"]
domain = "example.net"
search = ["example.net", "example.org"]
routes = ["0.0.0.0/0 192.0.2.1", "198.51.100.0/24 192.0.2.7"]
"""


def zserver(n, lease=600, more=""):
    conf = n.write("zdhcp.toml", CONFIG.format(dir=n.dir, lease=lease) + more)
    before = n.log("server").count("serving")
    p = n.start(n.s, ZDHCP, "server", conf, log="server")
    n.until(lambda: n.log("server").count("serving") > before, 5)
    return p


def table(n):
    return sh(ZDHCP, "leases", n.path("leases"))


@case
def server_udhcpc(n):
    script = n.write("script", '#!/bin/sh\necho "$1" >> %s/events\nenv > %s/env-$1\n[ "$ip" ] && ip addr replace $ip/$mask dev $interface\nexit 0\n' % (n.dir, n.dir))
    os.chmod(script, 0o755)
    s = zserver(n, lease=20)
    c = n.start(n.c, "busybox", "udhcpc", "-f", "-i", "eth0", "-s", script, "-x", "hostname:box", "-O", "search", "-O", "staticroutes", "-R", log="client")
    a = bound(n, r"192\.0\.2\.1[012]\d/24")
    n.ok("udhcpc gets an address", a, n.log("client") + n.log("server"))
    env = n.until(lambda: os.path.exists(n.path("env-bound")) and open(n.path("env-bound")).read(), 5) or ""
    n.ok("with every setting", all(x in env for x in ("router=192.0.2.1", "dns=192.0.2.53", "domain=example.net", "lease=20", "search=example.net example.org", "serverid=192.0.2.1")), env)
    n.ok("the name is in the lease file", "\tbox" in table(n), table(n))
    n.ok("ping", n.ping())
    n.until(lambda: os.path.exists(n.path("env-renew")), 15)
    n.ok("renews", os.path.exists(n.path("env-renew")), n.log("client"))
    # Killed without warning, and started again: the client must not notice.
    n.stop(s, signal.SIGKILL)
    zserver(n, lease=20)
    os.unlink(n.path("env-renew"))
    n.ok("renews after the server was killed", n.until(lambda: os.path.exists(n.path("env-renew")), 15), n.log("client") + n.log("server"))
    n.stop(c)
    n.ok("release frees the address", n.until(lambda: "unused" in table(n), 3), table(n))


@case
def server_dhclient(n):
    zserver(n)
    lf = n.write("dhclient.leases", "")
    n.start(n.c, n.program("/sbin/dhclient"), "-d", "-v", "-lf", lf, "-pf", n.path("dhclient.pid"), "eth0", log="client")
    n.ok("dhclient gets an address", bound(n, r"192\.0\.2\.1[012]\d/24", 25), n.log("client") + n.log("server"))
    t = n.until(lambda: "expire" in open(lf).read() and open(lf).read(), 5) or ""
    n.ok("with every setting", 'domain-name "example.net"' in t and "domain-name-servers 192.0.2.53" in t and "dhcp-lease-time 600" in t, t)


@case
def server_dhcpcd(n):
    zserver(n)
    n.start(n.c, "dhcpcd", "-B", "-4", "-d", "-L", "eth0", log="client")
    n.ok("dhcpcd gets an address", bound(n, r"192\.0\.2\.1[012]\d/24", 25), n.log("client") + n.log("server"))
    r = n.until(lambda: "198.51.100.0/24 via 192.0.2.7" in n.routes() and n.routes(), 10) or n.routes()
    n.ok("and the classless routes", "default via 192.0.2.1" in r and "198.51.100.0/24" in r, r)


@case
def server_zdhcp(n):
    zserver(n, more=f'[[subnet.host]]\nmac = "{n.mac}"\naddress = "192.0.2.200"\nname = "fixed"\n')
    zclient(n, "--release")
    n.ok("a reservation, and our own client", bound(n, r"192\.0\.2\.200/24"), n.log("client") + n.log("server"))


@case
def server_relay(n):
    # The client is on 198.18.0.0/24 behind a relay; `m` is the relay between the two.
    m = n.extra("m")
    sh("ip", "-n", n.s, "link", "add", "up0", "type", "veth", "peer", "name", "up0", "netns", m)
    sh("ip", "-n", n.s, "link", "set", "eth0", "netns", m)
    sh("ip", "-n", n.s, "addr", "add", "192.0.2.1/24", "dev", "up0")
    sh("ip", "-n", m, "addr", "add", "192.0.2.9/24", "dev", "up0")
    sh("ip", "-n", m, "addr", "add", "198.18.0.1/24", "dev", "eth0")
    for ns, link in ((n.s, "up0"), (m, "up0"), (m, "eth0"), (m, "lo")):
        sh("ip", "-n", ns, "link", "set", link, "up")
    sh("ip", "netns", "exec", m, "sysctl", "-qw", "net.ipv4.ip_forward=1")
    sh("ip", "-n", n.s, "route", "add", "198.18.0.0/24", "via", "192.0.2.9")
    conf = n.write("zdhcp.toml", f'lease_file = "{n.dir}/leases"\n[[subnet]]\ninterface = "up0"\nnetwork = "198.18.0.0/24"\nserver = "192.0.2.1"\nrelays = ["198.18.0.1"]\nranges = ["198.18.0.50-198.18.0.60"]\nrouters = ["198.18.0.1"]\nlease = 60\n')
    n.start(n.s, ZDHCP, "server", conf, log="server")
    n.start(m, "dnsmasq", "-d", "-C", "/dev/null", "-p", "0", "--log-dhcp", "--dhcp-relay=198.18.0.1,192.0.2.1", log="relay")
    n.until(lambda: "relay" in n.log("relay") and "serving" in n.log("server"), 5)
    zclient(n)
    n.ok("an address through dnsmasq as relay", bound(n, r"198\.18\.0\.(5\d|60)/24"), n.log("client") + n.log("server") + n.log("relay"))
    n.ok("the renewal reaches the server directly", n.until(lambda: "renewed" in n.log("client"), 40), n.log("client") + n.log("server"))


# ---- DHCPv6 ----

NET6 = "2001:db8:1::"


def six(n):
    """The server's address, and what a router advertisement would tell the client of the link."""
    sh("ip", "-n", n.s, "-6", "addr", "add", NET6 + "1/64", "dev", "eth0", "nodad")
    sh("ip", "-n", n.c, "-6", "route", "add", NET6 + "/64", "dev", "eth0")
    for ns in (n.s, n.c):
        n.until(lambda: "scope link" in address6_text(n, ns) and "tentative" not in address6_text(n, ns), 5)


def address6_text(n, ns):
    return sh("ip", "-n", ns, "-6", "addr", "show", "dev", "eth0")


def address6(n, pattern, seconds=15):
    """A global address of the client that has passed duplicate detection."""
    def find():
        for line in address6_text(n, n.c).splitlines():
            m = re.search(r"inet6 (\S+)/\d+ scope global(.*)", line)
            if m and "tentative" not in m.group(2) and "dadfailed" not in m.group(2) and re.fullmatch(pattern, m.group(1)):
                return m.group(1)
    return n.until(find, seconds)


def ping6(n):
    return subprocess.run(["ip", "netns", "exec", n.c, "ping", "-6", "-c1", "-W2", NET6 + "1"], capture_output=True).returncode == 0


def dnsmasq6(n, *extra, lease="120", args=f"{NET6}50,{NET6}60,64"):
    p = n.start(n.s, *DNSMASQ, f"--dhcp-leasefile={n.path('dnsmasq.leases')}", f"--dhcp-range={args}" + (f",{lease}" if lease else ""), *extra, log="server")
    n.until(lambda: "DHCPv6" in n.log("server"), 5)
    return p


def zclient6(n, *extra):
    return n.start(n.c, ZDHCP, "client6", "eth0", *extra, log="client")


@case
def client6_dnsmasq(n):
    six(n)
    script = n.write("script", '#!/bin/sh\nenv > %s/env-$1\n' % n.dir)
    os.chmod(script, 0o755)
    dnsmasq6(n, "--dhcp-option=option6:dns-server,[2001:db8::53],[2001:db8::54]", "--dhcp-option=option6:domain-search,a.example.net,example.org")
    c = zclient6(n, "--release", "--script", script, "--resolv", n.path("resolv"))
    a = address6(n, NET6 + r"(5.|60)")
    n.ok("gets an address", a, n.log("client") + n.log("server"))
    n.ok("ping through the address", ping6(n))
    resolv = open(n.path("resolv")).read()
    n.ok("resolv.conf", "search a.example.net example.org\nnameserver 2001:db8::53\nnameserver 2001:db8::54\n" in resolv, resolv)
    env = open(n.path("env-bound")).read()
    n.ok("script environment", f"ZDHCP_ADDRESSES={a}/128,120,120\n" in env, env)
    n.ok("renews at half the lease", n.until(lambda: "renewed" in n.log("client"), 65) and "DHCPRENEW" in n.log("server"), n.log("client"))
    n.stop(c)
    n.ok("releases when stopped", n.until(lambda: "DHCPRELEASE" in n.log("server"), 3), n.log("server"))
    n.ok("the interface is clean after", "scope global" not in address6_text(n, n.c), address6_text(n, n.c))


@case
def client6_stateless(n):
    six(n)
    dnsmasq6(n, "--enable-ra", "--dhcp-option=option6:dns-server,[2001:db8::53]", lease="", args=f"{NET6},ra-stateless,64")
    c = zclient6(n, "--stateless", "--once", "--anonymous", "--resolv", n.path("resolv"))
    n.ok("--once ends", c.wait(15) == 0, n.log("client"))
    n.ok("settings beside a SLAAC address", "nameserver 2001:db8::53" in open(n.path("resolv")).read(), n.log("client"))
    n.ok("the kernel made the address", address6(n, NET6[:-1] + ".*"))


@case
def client6_conflict(n):
    six(n)
    duid = "00:03:00:01:" + n.mac
    dnsmasq6(n, f"--dhcp-host=id:{duid},[{NET6}55]")
    x = n.extra("x")
    sh("ip", "-n", n.s, "link", "add", "link", "eth0", "name", "mv0", "netns", x, "type", "macvlan", "mode", "bridge")
    sh("ip", "-n", x, "link", "set", "mv0", "up")
    sh("ip", "-n", x, "-6", "addr", "add", NET6 + "55/64", "dev", "mv0", "nodad")
    c = zclient6(n, "--once")
    n.ok("sees the conflict", n.until(lambda: f"conflict: {NET6}55" in n.log("client"), 10), n.log("client"))
    n.ok("the server gets the decline", n.until(lambda: "DHCPDECLINE" in n.log("server"), 3), n.log("server"))
    n.ok("gets another address", address6(n, NET6 + r"(5[^5]|60)"), n.log("client") + n.log("server"))
    n.ok("--once waits for a good one", c.wait(5) == 0)


def kea6(n, valid, more=""):
    conf = n.write("kea.conf", '{"Dhcp6":{"interfaces-config":{"interfaces":["eth0"]},"lease-database":{"type":"memfile","persist":false},"preferred-lifetime":%d,"valid-lifetime":%d,"renew-timer":20,"rebind-timer":40,"control-socket":{"socket-type":"unix","socket-name":"%s"},"subnet6":[{"subnet":"%s/64","interface":"eth0",%s"pools":[{"pool":"%s90-%s99"}],"pd-pools":[{"prefix":"2001:db8:8000::","prefix-len":40,"delegated-len":56}],"option-data":[{"name":"dns-servers","data":"2001:db8::53"}]}]}}' % (valid, valid, n.path("kea.sock"), NET6, more, NET6, NET6))
    p = n.start(n.s, "env", f"KEA_PIDFILE_DIR={n.dir}", f"KEA_LOCKFILE_DIR={n.dir}", n.program("/usr/sbin/kea-dhcp6"), "-c", conf, log="server")
    n.until(lambda: "DHCP6_STARTED" in n.log("server"), 10)
    return p


@case
def client6_kea(n):
    six(n)
    s = kea6(n, 60, '"rapid-commit":true,')
    zclient6(n, "--prefix", "56", "--rapid-commit")
    a = address6(n, NET6 + r"9\d")
    start = time.time()
    n.ok("an address and a prefix from Kea", a and re.search(r"bound 2001:db8:80\S*::/56", n.log("client")), n.log("client") + n.log("server"))
    n.stop(s, signal.SIGKILL)
    n.until(lambda: "lost" in n.log("client"), 75)
    n.ok("gives it up when the lease ends", "expired" in n.log("client") and 55 <= time.time() - start <= 65, f"{time.time() - start} {n.log('client')}")
    n.ok("the address is gone", "scope global" not in address6_text(n, n.c))


@case
def client6_kea_anonymous(n):
    six(n)
    kea6(n, 600)
    zclient6(n, "--anonymous", "--prefix", "0", "--no-address")
    n.ok("a prefix only, anonymously", n.until(lambda: re.search(r"bound 2001:db8:80\S*::/56", n.log("client")), 15), n.log("client") + n.log("server"))


CONFIG6 = """
lease_file6 = "{dir}/leases6"
[[subnet6]]
interface = "eth0"
network = "2001:db8:1::/64"
ranges = ["2001:db8:1::1000-2001:db8:1::ffff"]
delegations = ["2001:db8:8000::/40 56"]
lease = {lease}
dns = ["2001:db8::53"]
search = ["example.net", "example.org"]
"""
MINE6 = r"2001:db8:1::[1-9a-f][0-9a-f]{3}"


def zserver6(n, lease=600, more="", before=""):
    conf = n.write("zdhcp6.toml", before + CONFIG6.format(dir=n.dir, lease=lease) + more)
    count = n.log("server").count("serving")
    p = n.start(n.s, ZDHCP, "server", conf, log="server")
    n.until(lambda: n.log("server").count("serving") > count, 5)
    return p


def table6(n):
    return sh(ZDHCP, "leases", n.path("leases6"))


@case
def server6_dhclient(n):
    six(n)
    zserver6(n)
    lf = n.write("dhclient.leases", "")
    # Its script sets the address.
    p = n.start(n.c, n.program("/sbin/dhclient"), "-6", "-N", "-P", "-d", "-v", "-lf", lf, "-pf", n.path("dhclient.pid"), "eth0", log="client")
    n.ok("dhclient gets an address", address6(n, MINE6, 25), n.log("client") + n.log("server"))
    t = n.until(lambda: "iaprefix" in open(lf).read() and open(lf).read(), 5) or ""
    n.ok("and a prefix, with every setting", all(x in t for x in ("dhcp6.name-servers 2001:db8::53", 'dhcp6.domain-search "example.net.", "example.org."', "max-life 600", "iaprefix 2001:db8:80")), t)
    n.stop(p)
    n.start(n.c, n.path("dhclient.copy"), "-6", "-N", "-P", "-r", "-v", "-lf", lf, "-pf", n.path("dhclient.pid"), "eth0", log="client")
    n.ok("release frees both", n.until(lambda: table6(n).count("unused") == 2, 10), table6(n))


@case
def server6_dhcpcd(n):
    six(n)
    s = zserver6(n, lease=120)
    conf = n.write("dhcpcd.conf", "ipv6only\nnoipv6rs\nduid\noption domain_name_servers\ninterface eth0\n  ia_na 1\n  ia_pd 2\n")
    n.start(n.c, "dhcpcd", "-B", "-6", "-d", "-f", conf, "eth0", log="client")
    n.ok("dhcpcd gets an address", address6(n, MINE6, 25), n.log("client") + n.log("server"))
    n.ok("and a prefix", n.until(lambda: re.search(r"delegated prefix 2001:db8:80", n.log("client")), 5), n.log("client"))
    before = table6(n)
    n.stop(s, signal.SIGKILL)
    zserver6(n, lease=120)
    n.ok("renews after the server was killed", n.until(lambda: table6(n) != before, 75), n.log("client") + n.log("server"))
    addresses = lambda t: [line.split("\t")[0] for line in t.splitlines()]
    n.ok("with the same leases", addresses(table6(n)) == addresses(before), before + table6(n))


@case
def server6_wide(n):
    six(n)
    zserver6(n, more="rapid_commit = true\n")
    conf = n.write("dhcp6c.conf", "interface eth0 { send ia-na 1; send ia-pd 2; send rapid-commit; request domain-name-servers; };\nid-assoc na 1 { };\nid-assoc pd 2 { };\n")
    n.start(n.c, "dhcp6c", "-D", "-f", "-c", conf, "-p", n.path("dhcp6c.pid"), "eth0", log="client")
    n.ok("dhcp6c gets an address", address6(n, MINE6, 25), n.log("client") + n.log("server"))
    n.ok("and a prefix", table6(n).count("/56\tleased") == 1, table6(n))


@case
def server6_zdhcp(n):
    # Both servers in one process, and both clients.
    six(n)
    duid = "00030001" + n.mac.replace(":", "")
    host = f'[[subnet6.host]]\nduid = "{duid}"\naddress = "{NET6}200"\nprefix = "2001:db8:9000::/48"\n'
    v4 = CONFIG.format(dir=n.dir, lease=600)
    conf = n.write("both.toml", f'lease_file6 = "{n.dir}/leases6"\nuser = 65534\n' + v4 + CONFIG6.replace('lease_file6 = "{dir}/leases6"\n', "").format(lease=600) + host)
    n.start(n.s, ZDHCP, "server", conf, log="server")
    n.until(lambda: "serving 2" in n.log("server"), 5)
    c = zclient6(n, "--release", "--prefix", "0")
    n.ok("a reservation, and our own client", address6(n, NET6 + "200") and "bound 2001:db8:9000::/48" in n.log("client"), n.log("client") + n.log("server"))
    n.start(n.c, ZDHCP, "client", "eth0", log="client4")
    n.ok("DHCPv4 from the same process", bound(n, r"192\.0\.2\.1[012]\d/24"), n.log("client4") + n.log("server"))
    # The cable is pulled and put back.
    sh("ip", "-n", n.s, "link", "set", "eth0", "down")
    time.sleep(1)
    sh("ip", "-n", n.s, "link", "set", "eth0", "up")
    n.ok("asks again when the link comes back", n.until(lambda: "renewed" in n.log("client"), 15), n.log("client"))
    n.stop(c)
    n.ok("release frees both", table6(n).count("unused") == 2, table6(n))


@case
def server6_relay(n):
    # The client is on 2001:db8:5::/64 behind a relay; `m` is the relay between the two.
    m = n.extra("m")
    sh("ip", "-n", n.s, "link", "add", "up0", "type", "veth", "peer", "name", "up0", "netns", m)
    sh("ip", "-n", n.s, "link", "set", "eth0", "netns", m)
    for ns, link in ((n.s, "up0"), (m, "up0"), (m, "eth0"), (m, "lo")):
        sh("ip", "-n", ns, "link", "set", link, "up")
    sh("ip", "-n", n.s, "-6", "addr", "add", NET6 + "1/64", "dev", "up0", "nodad")
    sh("ip", "-n", m, "-6", "addr", "add", NET6 + "9/64", "dev", "up0", "nodad")
    sh("ip", "-n", m, "-6", "addr", "add", "2001:db8:5::1/64", "dev", "eth0", "nodad")
    conf = n.write("zdhcp.toml", f'lease_file6 = "{n.dir}/leases6"\n[[subnet6]]\ninterface = "up0"\nnetwork = "2001:db8:5::/64"\nrelays = ["{NET6}9"]\nranges = ["2001:db8:5::50-2001:db8:5::60"]\nlease = 120\n')
    n.start(n.s, "tcpdump", "-U", "--immediate-mode", "-i", "up0", "-w", n.path("relay.pcap"), "udp port 547", log="tcpdump2")
    n.until(lambda: "listening" in n.log("tcpdump2"), 5)
    n.start(n.s, ZDHCP, "server", conf, log="server")
    n.start(m, "dnsmasq", "-d", "-C", "/dev/null", "-p", "0", "--log-dhcp", f"--dhcp-relay=2001:db8:5::1,{NET6}1", log="relay")
    n.until(lambda: "relay" in n.log("relay") and "serving" in n.log("server"), 5)
    zclient6(n)
    n.ok("an address through dnsmasq as relay", address6(n, r"2001:db8:5::(5.|60)"), n.log("client") + n.log("server") + n.log("relay"))
    n.ok("the renewal too", n.until(lambda: "renewed" in n.log("client"), 70), n.log("client") + n.log("server"))


def run(item):
    number, (name, f) = item
    n = None
    try:
        n = Net(name, number)
        f(n)
        return n.results
    except Exception as e:  # noqa: BLE001 - a case that breaks is a failed case
        return (n.results if n else []) + [(False, f"{name}: broke: {type(e).__name__}: {e}")]
    finally:
        if n:
            n.close()


chosen = {k: v for k, v in CASES.items() if not ONLY or k in ONLY}
failed = total = 0
start = time.time()
with cf.ThreadPoolExecutor(len(chosen)) as pool:
    for done in cf.as_completed([pool.submit(run, item) for item in enumerate(chosen.items(), 1)]):
        for good, line in done.result():
            total += 1
            failed += not good
            print("ok  " if good else "FAIL", line, flush=True)
print(f"{total} checks, {failed} failed, {time.time() - start:.0f} s; logs and captures: {ROOT}")
if not keep and not failed:
    shutil.rmtree(ROOT)
sys.exit(failed != 0)
