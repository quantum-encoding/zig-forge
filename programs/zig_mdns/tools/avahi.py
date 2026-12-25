#!/usr/bin/env python3
"""zmdns against avahi-daemon and python-zeroconf, each on its own side of a virtual cable.

    sudo python3 -I tools/avahi.py <zmdns> [--python <python with zeroconf and dnspython>]
                                          [--keep <directory for captures>] [group ...]

Linux, as root. Every group has its own pair of network namespaces, so all run at the same time.
Needs avahi-daemon, avahi-utils, dbus and tcpdump. No packet leaves the machine. Exit 1 if a check fails.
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
PYTHON = sys.executable
if "--python" in args:
    at = args.index("--python")
    PYTHON = args[at + 1]
    del args[at:at + 2]
KEEP = None
if "--keep" in args:
    at = args.index("--keep")
    KEEP = os.path.abspath(args[at + 1])
    os.makedirs(KEEP, exist_ok=True)
    del args[at:at + 2]
ZMDNS = os.path.abspath(args[0])
ONLY = set(args[1:])
CONF = """[server]
host-name={host}
use-ipv4=yes
use-ipv6=yes
allow-interfaces=eth0
ratelimit-interval-usec=1000000
ratelimit-burst=1000
[publish]
publish-hinfo=no
publish-workstation=no
[rlimits]
"""
AVAHI = """
mount --make-rprivate /; mount -t tmpfs tmpfs /run; mkdir -p /run/dbus /run/avahi-daemon
mount -t tmpfs tmpfs /etc/avahi/services
dbus-daemon --system --fork --nopidfile
exec avahi-daemon -f {conf} --no-drop-root --no-rlimits --no-chroot --debug
"""


def sh(*a):
    subprocess.run(a, check=True, stdout=subprocess.DEVNULL)


class Pair:
    """Namespaces a (zmdns, 10.9.0.1) and b (the other side, 10.9.0.2)."""

    def __init__(self, tag):
        self.tag, self.running, self.results = tag, [], []
        self.dir = tempfile.mkdtemp(prefix="zmdns-")
        self.ns = {s: f"zm-{tag}-{s}" for s in "ab"}
        self.delete()
        for n in self.ns.values():
            sh("ip", "netns", "add", n)
            sh("ip", "netns", "exec", n, "sysctl", "-qw", "net.ipv6.conf.default.accept_dad=0", "net.ipv6.conf.all.accept_dad=0")
            sh("ip", "-n", n, "link", "set", "lo", "up")
        sh("ip", "-n", self.ns["a"], "link", "add", "eth0", "type", "veth", "peer", "name", "eth0", "netns", self.ns["b"])
        for s, last in (("a", 1), ("b", 2)):
            sh("ip", "-n", self.ns[s], "addr", "add", f"10.9.0.{last}/24", "dev", "eth0")
            sh("ip", "-n", self.ns[s], "addr", "add", f"fd09::{last}/64", "dev", "eth0")
            sh("ip", "-n", self.ns[s], "link", "set", "eth0", "up")
            sh("ip", "-n", self.ns[s], "route", "add", "default", "dev", "eth0")
        self.avahi = None
        if KEEP:
            self.until(self.start("a", "tcpdump", "-i", "eth0", "-U", "-w", os.path.join(KEEP, tag + ".pcap"), "udp port 5353"), "listening")

    def delete(self):
        for n in self.ns.values():
            subprocess.run(["ip", "netns", "del", n], stderr=subprocess.DEVNULL)

    def start(self, side, *cmd, name=None):
        out = open(os.path.join(self.dir, f"{len(self.running)}.log"), "w+")
        p = subprocess.Popen(["ip", "netns", "exec", self.ns[side], *cmd], stdout=out, stderr=subprocess.STDOUT)
        p.log = out.name
        self.running.append(p)
        return p

    def start_avahi(self, host="avahibox"):
        conf = os.path.join(self.dir, "avahi.conf")
        with open(conf, "w") as f:
            f.write(CONF.format(host=host))
        script = os.path.join(self.dir, "avahi.sh")
        with open(script, "w") as f:
            f.write(AVAHI.format(conf=conf))
        self.avahi = self.start("b", "unshare", "-m", "sh", script)
        self.until(self.avahi, r"Server startup complete")

    def client(self, *cmd, wait=20):
        """An Avahi client on Avahi's side. With wait=None it goes on running."""
        full = ["nsenter", "-t", str(self.avahi.pid), "-m", "-n", *cmd]
        if wait is None:
            p = subprocess.Popen(["stdbuf", "-oL", *full], stdout=open(os.path.join(self.dir, f"c{len(self.running)}.log"), "w"), stderr=subprocess.STDOUT)
            p.log = os.path.join(self.dir, f"c{len(self.running)}.log")
            self.running.append(p)
            return p
        return subprocess.run(["timeout", str(wait), *full], capture_output=True, text=True).stdout

    def zmdns(self, *cmd):
        """Runs to its end."""
        return subprocess.run(["ip", "netns", "exec", self.ns["a"], ZMDNS, *cmd], capture_output=True, text=True, timeout=60).stdout

    def read(self, p):
        with open(p.log, errors="replace") as f:
            return f.read()

    def until(self, p, pattern, limit=20):
        end = time.time() + limit
        while time.time() < end:
            if re.search(pattern, self.read(p)):
                return True
            time.sleep(0.05)
        return False

    def stop(self, p, sig=signal.SIGINT):
        if p.poll() is None:
            p.send_signal(sig)
            try:
                p.wait(5)
            except subprocess.TimeoutExpired:
                p.kill()
                p.wait()

    def check(self, what, ok, detail=""):
        self.results.append((what, bool(ok), detail))

    def close(self):
        for p in reversed(self.running):
            self.stop(p, signal.SIGTERM)
        self.delete()
        shutil.rmtree(self.dir, ignore_errors=True)


def packets(p, pcap):
    """What a capture holds, one line per message."""
    here = os.path.dirname(os.path.abspath(__file__))
    return subprocess.run([PYTHON, "-I", os.path.join(here, "show_pcap.py"), pcap], capture_output=True, text=True).stdout.splitlines()


def browse(p):
    """Avahi offers, zmdns looks."""
    p.start_avahi()
    s = p.client("avahi-publish-service", "--subtype=_printer._sub._http._tcp", "Büro. \\1", "_http._tcp", "8080", "path=/x y", "flag", "empty=", wait=None)
    p.until(s, "Established")
    out = p.zmdns("-1", "-t", "5", "browse", "_http._tcp")
    p.check("browse finds Avahi's service, dot and backslash escaped", "+ eth0 _http._tcp.local PTR Büro\\. \\\\1._http._tcp.local\n" in out, out)
    out = p.zmdns("-1", "-t", "5", "browse", "_http._tcp,_printer")
    shared = os.path.join(p.dir, "shared.txt")
    with open(shared, "wb", 0) as f:
        for _ in range(2):
            f.write(b"before\n")
            subprocess.run(["ip", "netns", "exec", p.ns["a"], ZMDNS, "-1", "-t", "5", "browse", "_http._tcp"], stdout=f)
    lines = open(shared).read().splitlines()
    p.check("output goes behind what others wrote to the file", len(lines) == 4 and lines[0] == lines[2] == "before" and lines[1] == lines[3], repr(lines))
    p.check("browse by subtype", "_printer._sub._http._tcp.local PTR Büro\\. \\\\1._http._tcp.local" in out, out)
    out = p.zmdns("-t", "3", "resolve", "Büro. \\1", "_http._tcp")
    for want in ("SRV 0 0 8080 avahibox.local", 'TXT "path=/x y" "flag" "empty="', "avahibox.local A 10.9.0.2", "avahibox.local AAAA fd09::2"):
        p.check(f"resolve: {want}", want in out, out)
    out = p.zmdns("-1", "-t", "5", "types")
    p.check("types lists _http._tcp", "PTR _http._tcp.local" in out, out)
    out = p.zmdns("-1", "-t", "5", "query", "2.0.9.10.in-addr.arpa", "PTR")
    p.check("reverse lookup of Avahi's address", "PTR avahibox.local" in out, out)


def offer(p):
    """zmdns offers, Avahi looks."""
    p.start_avahi()
    z = p.start("a", ZMDNS, "--host", "zigbox", "register", "Zig. Töpfe", "_http._tcp,_printer", "8081", "path=/a=b", "flag")
    p.check("both names are claimed", p.until(z, r"claimed eth0 zigbox\n(.*\n)*claimed eth0 Zig. Töpfe\n"), p.read(z))
    out = p.client("avahi-browse", "-rpt", "_http._tcp")
    line = [x for x in out.splitlines() if x.startswith("=")]
    p.check("avahi-browse resolves on IPv4 and IPv6", {x.split(";")[2] for x in line} == {"IPv4", "IPv6"}, out)
    # Avahi escapes bytes of the name in decimal.
    p.check("avahi-browse shows name, host, port and attributes", line and all(
        x.split(";")[3] == "Zig\\.\\032T\\195\\182pfe" and x.split(";")[6] == "zigbox.local" and x.split(";")[8] == "8081"
        and set(re.findall(r'"(.*?)"', x)) == {"path=/a=b", "flag"} for x in line), out)
    out = p.client("avahi-browse", "-pt", "_printer._sub._http._tcp")
    p.check("avahi-browse by subtype", "+;eth0;" in out, out)
    out = p.client("avahi-resolve-host-name", "-4", "zigbox.local")
    p.check("avahi-resolve-host-name", "10.9.0.1" in out, out)
    out = p.client("avahi-resolve-address", "10.9.0.1")
    p.check("avahi-resolve-address, IPv4", "zigbox.local" in out, out)
    out = p.client("avahi-resolve-address", "fd09::1")
    p.check("avahi-resolve-address, IPv6", "zigbox.local" in out, out)


def goodbye(p):
    p.start_avahi()
    z = p.start("a", ZMDNS, "--host", "zigbox", "register", "Short", "_x-test._udp", "9", "a=b")
    b = p.client("avahi-browse", "-p", "_x-test._udp", wait=None)
    p.check("Avahi sees the service come", p.until(b, r"\+;eth0;IPv[46];Short;"), p.read(b))
    p.stop(z)
    p.check("and go, within three seconds of our goodbye", p.until(b, r"-;eth0;IPv[46];Short;", 3), p.read(b))
    p.stop(b)
    s = p.client("avahi-publish-service", "Brief", "_x-test._udp", "9", wait=None)
    y = p.start("a", ZMDNS, "browse", "_x-test._udp")
    p.check("zmdns sees Avahi's service come", p.until(y, r"\+ eth0 .*Brief"), p.read(y))
    p.stop(s)
    p.check("and go, within three seconds of its goodbye", p.until(y, r"- eth0 .*Brief", 3), p.read(y))


def service_conflict(p):
    p.start_avahi()
    s = p.client("avahi-publish-service", "Same", "_http._tcp", "80", wait=None)
    p.until(s, "Established")
    z = p.start("a", ZMDNS, "--host", "zigbox", "register", "Same", "_http._tcp", "81")
    p.check("a service name that Avahi has: ours changes", p.until(z, r"renamed eth0 Same \(2\)\n(.*\n)*claimed eth0 Same \(2\)"), p.read(z))
    out = p.client("avahi-browse", "-rpt", "_http._tcp")
    ports = {(x.split(";")[3], x.split(";")[8]) for x in out.splitlines() if x.startswith("=")}
    p.check("Avahi sees both under their own names", ports == {("Same", "80"), ("Same\\032\\0402\\041", "81")}, out)
    t = p.client("avahi-publish-service", "Same (2)", "_http._tcp", "82", wait=None)
    p.check("a service name that we have: Avahi's changes", p.until(t, r"(?i)collision|#2|\(2\).*[#3]"), p.read(t))
    time.sleep(1)
    p.check("ours stays", p.read(z).count("renamed") == 1, p.read(z))


def host_conflict(p):
    p.start_avahi("samebox")
    z = p.start("a", ZMDNS, "--host", "samebox", "register", "One", "_http._tcp", "81")
    p.check("a host name that Avahi has: ours changes", p.until(z, r"renamed eth0 samebox-2\n(.*\n)*claimed eth0 samebox-2"), p.read(z))
    out = p.client("avahi-resolve-host-name", "-4", "samebox-2.local")
    p.check("Avahi resolves the new one", "10.9.0.1" in out, out)


def host_defence(p):
    z = p.start("a", ZMDNS, "--host", "firstbox", "register", "One", "_http._tcp", "81")
    p.until(z, r"claimed eth0 One")
    p.start_avahi("firstbox")
    p.check("a host name that we have: Avahi's changes", "Server startup complete. Host name is firstbox-2.local" in p.read(p.avahi), p.read(p.avahi))
    p.check("ours stays", "renamed" not in p.read(z), p.read(z))


def restraint(p):
    """What goes over the wire while a browser stays open."""
    p.start_avahi()
    s = p.client("avahi-publish-service", "Quiet", "_http._tcp", "80", wait=None)
    p.until(s, "Established")
    time.sleep(3)
    pcap = os.path.join(p.dir, "wire.pcap")
    t = p.start("a", "tcpdump", "-i", "eth0", "-U", "-w", pcap, "udp port 5353")
    p.until(t, "listening")
    p.start("a", ZMDNS, "browse", "_http._tcp")
    time.sleep(9)
    p.stop(t)
    lines = packets(p, pcap)
    # Each message goes out on IPv4 and IPv6.
    ours = [x for x in lines if x.split()[1] == "10.9.0.1"]
    theirs = [x for x in lines if x.split()[1] == "10.9.0.2" and "Quiet._http._tcp.local" in x and " R " in x]
    p.check("queries after 0, 1, 3 and 7 seconds", len(ours) == 4, "\n".join(lines))
    p.check("the first without known answers, later ones with", ["an=1" in x for x in ours] == [False, True, True, True], "\n".join(ours))
    p.check("Avahi keeps silent once we list its answer", 1 <= len(theirs) <= 2, "\n".join(theirs))


def suppression(p):
    """Our answers to queries made by dnspython."""
    p.start_avahi()
    z = p.start("a", ZMDNS, "--host", "zigbox", "register", "Known", "_http._tcp", "81", "a=b")
    p.until(z, r"claimed eth0 Known")
    time.sleep(2.5)
    here = os.path.dirname(os.path.abspath(__file__))
    q = p.start("b", PYTHON, "-I", os.path.join(here, "ask.py"))
    q.wait(40)
    out = p.read(q)
    for line in out.splitlines():
        m = re.match(r"(ok|FAIL)  (.*)", line)
        if m:
            p.check(m[2], m[1] == "ok", out)
    p.check("all of ask.py ran", "done" in out, out)


def zeroconf(p):
    """python-zeroconf as a third implementation."""
    z = p.start("a", ZMDNS, "--host", "zigbox", "register", "From Zig", "_http._tcp", "8081", "path=/", "flag")
    p.until(z, r"claimed eth0 From Zig")
    here = os.path.dirname(os.path.abspath(__file__))
    q = p.start("b", PYTHON, "-I", os.path.join(here, "peer.py"))
    p.check("python-zeroconf finds and resolves ours", p.until(q, r"found From Zig\._http\._tcp\.local\. zigbox\.local\. 8081 .*10\.9\.0\.1.* \[\('flag', None\), \('path', '/'\)\]"), p.read(q))
    p.until(q, "registered")
    out = p.zmdns("-t", "3", "resolve", "From Python", "_http._tcp")
    for want in ("SRV 0 0 9000 pybox.local", '"k=v"', "pybox.local A 10.9.0.2"):
        p.check(f"we resolve python-zeroconf's: {want}", want in out, out)
    p.stop(z)
    p.check("python-zeroconf sees ours go", p.until(q, r"gone From Zig", 3), p.read(q))


GROUPS = {f.__name__: f for f in (browse, offer, goodbye, service_conflict, host_conflict, host_defence, restraint, suppression, zeroconf)}


def run(name):
    p = Pair(name)
    try:
        GROUPS[name](p)
    except Exception as e:  # noqa: BLE001 a broken group must not hide the others
        p.check("the group ran to its end", False, repr(e))
    finally:
        p.close()
    return name, p.results


todo = [g for g in GROUPS if not ONLY or g in ONLY]
bad = total = 0
with cf.ThreadPoolExecutor(len(todo)) as pool:
    for name, results in pool.map(run, todo):
        for what, ok, detail in results:
            total += 1
            bad += not ok
            print(f"{'ok  ' if ok else 'FAIL'}  {name}: {what}", flush=True)
            if not ok:
                print("      | " + "\n      | ".join(detail.strip().splitlines()[-30:]))
print(f"\n{total} checks, {bad} failed")
sys.exit(bad != 0)
