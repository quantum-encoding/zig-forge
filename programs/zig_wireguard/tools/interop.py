#!/usr/bin/env python3
"""zwg against other WireGuards, live, without touching this machine's network.

    python3 -I tools/interop.py <zwg> <wg> <wireguard-go|-> [--soak] [case-substring ...]

Re-executes itself in new user, network, mount and PID namespaces (no root, no sudo), where it
makes two more network namespaces joined by a veth pair:

    ns A: zwg, interface wga            ns B: the other side, interface wgb
    outer 192.0.2.1, 2001:db8::1  ===  outer 192.0.2.2, 2001:db8::2
    inner 10.77.0.1, fd77::1            inner 10.77.0.2, fd77::2

The other side is the kernel's module, wireguard-go, or a second zwg. `--soak` adds a run of
200 seconds across a rekey for each. Prints one line per check; exit 1 if any failed.
"""
import hashlib
import os
import re
import signal
import subprocess
import sys
import tempfile
import time

INNER = {"a": ("10.77.0.1", "fd77::1"), "b": ("10.77.0.2", "fd77::2")}
OUTER = {"a": ("192.0.2.1", "2001:db8::1"), "b": ("192.0.2.2", "2001:db8::2")}
PORT = {"a": 51820, "b": 51821}

SERVE = """
import hashlib, socket, sys
s = socket.create_server((sys.argv[1], 7000), family=socket.AF_INET6 if ':' in sys.argv[1] else socket.AF_INET)
print('ready', flush=True)
c, _ = s.accept()
c.settimeout(30)
h, n = hashlib.sha256(), 0
while True:
    b = c.recv(1 << 16)
    if not b: break
    h.update(b); n += len(b)
c.sendall(h.digest()); print(n)
"""
SEND = """
import hashlib, os, socket, sys, time
n = int(sys.argv[2]); block = os.urandom(1 << 20)
c = socket.create_connection((sys.argv[1], 7000), timeout=30)
h = hashlib.sha256(); t = time.monotonic()
for _ in range(n):
    c.sendall(block); h.update(block)
c.shutdown(socket.SHUT_WR)
got = c.recv(32)
print('%.0f' % (n * 8.388608 / (time.monotonic() - t)))
sys.exit(0 if got == h.digest() else 1)
"""


def sh(*cmd, check=True, stdin=None, timeout=60):
    r = subprocess.run([str(c) for c in cmd], input=stdin, capture_output=True, text=True, timeout=timeout)
    if check and r.returncode != 0:
        raise RuntimeError(f"{' '.join(map(str, cmd))}: {r.stderr.strip() or r.stdout.strip()}")
    return r


class Net:
    """Two namespaces held open by sleeping processes, and everything started in them."""

    def __init__(self):
        self.holder = {}
        for side in "ab":
            p = subprocess.Popen(["unshare", "-n", "sleep", "infinity"])
            self.holder[side] = p
        time.sleep(0.2)
        sh("ip", "link", "add", "va", "type", "veth", "peer", "name", "vb")
        for side in "ab":
            sh("ip", "link", "set", "v" + side, "netns", self.holder[side].pid)
            self.ns(side, "ip", "link", "set", "lo", "up")
            self.ns(side, "ip", "addr", "add", OUTER[side][0] + "/24", "dev", "v" + side)
            self.ns(side, "ip", "addr", "add", OUTER[side][1] + "/64", "dev", "v" + side, "nodad")
            self.ns(side, "ip", "link", "set", "v" + side, "up")
        self.procs = []

    def cmd(self, side, *cmd):
        return ["nsenter", "-t", str(self.holder[side].pid), "-n", "--", *map(str, cmd)]

    def ns(self, side, *cmd, **kw):
        return sh(*self.cmd(side, *cmd), **kw)

    def start(self, side, *cmd, log):
        p = subprocess.Popen(self.cmd(side, *cmd), stdout=log, stderr=subprocess.STDOUT)
        self.procs.append(p)
        return p

    def close(self):
        for p in self.procs + list(self.holder.values()):
            if p.poll() is None:
                p.send_signal(signal.SIGTERM)
        for p in self.procs + list(self.holder.values()):
            try:
                p.wait(5)
            except subprocess.TimeoutExpired:
                p.kill()


class Tunnel:
    def __init__(self, tools, kind, d, psk=None, psk_b=None, outer=0, a_knows_b=True):
        self.t, self.kind, self.dir = tools, kind, d
        self.net = Net()
        self.key = {s: sh(tools["wg"], "genkey").stdout.strip() for s in "ab"}
        self.pub = {s: sh(tools["wg"], "pubkey", stdin=self.key[s]).stdout.strip() for s in "ab"}
        self.log = {s: open(os.path.join(d, s + ".log"), "w+") for s in "ab"}
        psks = {"a": psk, "b": psk_b or psk}
        for side, other in ("ab", "ba"):
            knows = a_knows_b if side == "a" else not a_knows_b
            wgconf = f"[Interface]\nPrivateKey = {self.key[side]}\nListenPort = {PORT[side]}\n"
            quick = wgconf + f"Address = {INNER[side][0]}/24, {INNER[side][1]}/64\n"
            peer = f"\n[Peer]\nPublicKey = {self.pub[other]}\nAllowedIPs = {INNER[other][0]}/32, {INNER[other][1]}/128\n"
            if psks[side]:
                peer += f"PresharedKey = {psks[side]}\n"
            if knows:
                host = OUTER[other][outer]
                peer += f"Endpoint = {'[' + host + ']' if ':' in host else host}:{PORT[other]}\n"
            for name, head in (("wg" + side, quick), ("raw" + side, wgconf)):
                with open(os.path.join(d, name + ".conf"), "w", encoding="utf-8") as f:
                    f.write(head + peer)
            if side == "a" or kind == "zwg":
                self.net.start(side, tools["zwg"], "up", os.path.join(d, f"wg{side}.conf"), log=self.log[side])
                self.wait(lambda s=side: self.net.ns(s, "ip", "route", "get", INNER[other_of(s)][1], check=False).stdout.count("wg" + s))
            else:
                if kind == "kernel":
                    self.net.ns("b", "ip", "link", "add", "wgb", "type", "wireguard")
                else:
                    self.net.start("b", tools["go"], "-f", "wgb", log=self.log["b"])
                    self.wait(lambda: self.net.ns("b", tools["wg"], "show", "wgb", check=False).returncode == 0)
                self.net.ns("b", tools["wg"], "setconf", "wgb", os.path.join(d, "rawb.conf"))
                self.net.ns("b", "ip", "addr", "add", INNER["b"][0] + "/24", "dev", "wgb")
                self.net.ns("b", "ip", "addr", "add", INNER["b"][1] + "/64", "dev", "wgb", "nodad")
                self.net.ns("b", "ip", "link", "set", "wgb", "mtu", "1420", "up")

    def wait(self, ready, seconds=5):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            if ready():
                return
            time.sleep(0.05)
        for s in "ab":
            self.log[s].seek(0)
            sys.stderr.write(self.log[s].read())
        raise RuntimeError("did not come up")

    def ping(self, side, v6=False, size=56, count=5):
        r = self.net.ns(side, "ping", "-n", "-c", count, "-i", "0.05", "-W", "2", "-M", "do", "-s", size, INNER[other_of(side)][v6], check=False)
        m = re.search(r"(\d+) received", r.stdout)
        return m is not None and int(m.group(1)) == count

    def bulk(self, side, v6=False, mib=32):
        """One TCP connection from `side`; the receiver's SHA-256 must match. Returns Mbit/s."""
        other = other_of(side)
        srv = subprocess.Popen(self.net.cmd(other, sys.executable, "-I", "-c", SERVE, INNER[other][v6]), stdout=subprocess.PIPE, text=True)
        try:
            srv.stdout.readline()
            r = self.net.ns(side, sys.executable, "-I", "-c", SEND, INNER[other][v6], mib, check=False)
            srv.wait(10)
        finally:
            if srv.poll() is None:
                srv.kill()
        return r.stdout.strip() if r.returncode == 0 else None

    def status(self, side="a"):
        """zwg's own report, asked for with SIGUSR1."""
        name = f"wg{side}.conf"
        for p in self.net.procs:
            if any(str(x).endswith(name) for x in p.args):
                self.log[side].seek(0, os.SEEK_END)
                at = self.log[side].tell()
                p.send_signal(signal.SIGUSR1)
                time.sleep(0.2)
                self.log[side].seek(at)
                return self.log[side].read()
        return ""

    def peer_sees(self, what):
        """What the other implementation says about us: `endpoints` or `latest-handshakes`."""
        if self.kind == "zwg":
            m = re.search(r"endpoint (\S+) session \w+ handshake (\d+)", self.status("b"))
            return m.group(1 if what == "endpoints" else 2) if m else ""
        return self.net.ns("b", self.t["wg"], "show", "wgb", what).stdout.split()[1]

    def close(self):
        self.net.close()
        for f in self.log.values():
            f.close()


def other_of(side):
    return "b" if side == "a" else "a"


RESULTS = []


def report(kind, what, ok, note=""):
    RESULTS.append(ok)
    print(f"{'ok  ' if ok else 'FAIL'} {kind:12} {what}{' (' + note + ')' if note else ''}", flush=True)


def case_basic(tools, kind, d, outer, psk, a_first):
    t = Tunnel(tools, kind, d, psk=sh(tools["wg"], "genpsk").stdout.strip() if psk else None, outer=outer, a_knows_b=a_first)
    name = f"{'IPv6' if outer else 'IPv4'} outside, {'with' if psk else 'no'} PSK, {'zwg' if a_first else 'peer'} initiates"
    first, second = ("a", "b") if a_first else ("b", "a")
    try:
        ok = t.ping(first) and t.ping(first, v6=True) and t.ping(second) and t.ping(second, v6=True)
        # 1392 + 28 = 1420: the largest packet the tunnel takes, and sizes around the padding.
        ok = ok and all(t.ping(first, size=s, count=2) for s in (0, 1, 15, 16, 17, 1391, 1392))
        ok = ok and int(t.peer_sees("latest-handshakes")) > 0
        report(kind, name + ": ping both ways, IPv4 and IPv6, edge sizes", ok)
        speed = [t.bulk("a"), t.bulk("b", v6=True)]
        report(kind, name + ": 32 MiB of TCP each way, SHA-256 equal", None not in speed, "/".join(s or "-" for s in speed) + " Mbit/s")
    finally:
        t.close()


def case_wrong_psk(tools, kind, d):
    psk = [sh(tools["wg"], "genpsk").stdout.strip() for _ in range(2)]
    t = Tunnel(tools, kind, d, psk=psk[0], psk_b=psk[1])
    try:
        got = t.ping("a", count=1)
        report(kind, "different PSKs: nothing gets through", not got and "session false" in t.status())
    finally:
        t.close()


def case_roaming(tools, kind, d):
    t = Tunnel(tools, kind, d)
    try:
        ok = t.ping("a")
        t.net.ns("a", "ip", "addr", "del", OUTER["a"][0] + "/24", "dev", "va")
        t.net.ns("a", "ip", "addr", "add", "192.0.2.99/24", "dev", "va")
        ok = ok and t.ping("a") and t.ping("b")
        seen = t.peer_sees("endpoints")
        report(kind, "zwg's address changes: traffic goes on, the peer follows", ok and seen == "192.0.2.99:51820", seen)
        t.net.ns("b", "ip", "addr", "del", OUTER["b"][0] + "/24", "dev", "vb")
        t.net.ns("b", "ip", "addr", "add", "192.0.2.88/24", "dev", "vb")
        # Only the peer knows where it now is, so it speaks first.
        ok = t.ping("b") and t.ping("a")
        report(kind, "the peer's address changes: zwg follows", ok and "192.0.2.88:51821" in t.status())
    finally:
        t.close()


def case_spoof(tools, kind, d):
    t = Tunnel(tools, kind, d)
    try:
        ok = t.ping("b", count=1) or t.ping("a", count=1)
        t.net.ns("b", "ip", "addr", "add", "10.77.0.66/32", "dev", "wgb")
        r = t.net.ns("b", "ping", "-n", "-c", "2", "-i", "0.2", "-W", "1", "-I", "10.77.0.66", INNER["a"][0], check=False)
        report(kind, "a source outside AllowedIPs is dropped", ok and " 0 received" in r.stdout and "dropped source_not_allowed 2" in t.status())
    finally:
        t.close()


def case_gone(tools, kind, d):
    t = Tunnel(tools, kind, d)
    try:
        ok = t.ping("a")
        for p in t.net.procs:
            if any(str(x).endswith("wga.conf") for x in p.args):
                p.send_signal(signal.SIGTERM)
                code = p.wait(5)
        left = t.net.ns("a", "ip", "-o", "link").stdout + t.net.ns("a", "ip", "route").stdout
        report(kind, "SIGTERM: exit 0, interface and routes gone", ok and code == 0 and "wga" not in left)
    finally:
        t.close()


def case_soak(tools, kind, d):
    t = Tunnel(tools, kind, d)
    try:
        ok = t.ping("a")
        first = t.peer_sees("latest-handshakes")
        r = t.net.ns("a", "ping", "-n", "-c", "1000", "-i", "0.2", "-W", "2", INNER["b"][0], check=False, timeout=260)
        ok = ok and " 0% packet loss" in r.stdout
        later = t.peer_sees("latest-handshakes")
        gap = int(later) - int(first)
        report(kind, "200 s, 1000 pings across a rekey: none lost, new handshake after 120 s", ok and 119 <= gap <= 126, f"{gap} s")
    finally:
        t.close()


def main():
    if os.environ.get("ZWG_INTEROP_INSIDE") != "1":
        env = {**os.environ, "ZWG_INTEROP_INSIDE": "1", "WG_HIDE_KEYS": "never"}
        os.execvpe("unshare", ["unshare", "-Urnmp", "--fork", "--kill-child", "--mount-proc", "--", sys.executable, "-I", os.path.abspath(__file__), *sys.argv[1:]], env)
    args = [a for a in sys.argv[1:] if a != "--soak"]
    if len(args) < 3:
        sys.exit(__doc__)
    tools = {"zwg": os.path.abspath(args[0]), "wg": os.path.abspath(args[1]), "go": os.path.abspath(args[2])}
    # The wg tool finds wireguard-go's socket under /var/run/wireguard: give it a private /run.
    sh("mount", "-t", "tmpfs", "tmpfs", "/run")
    kinds = ["zwg"]
    if sh("ip", "link", "add", "probe", "type", "wireguard", check=False).returncode == 0:
        sh("ip", "link", "del", "probe")
        kinds.insert(0, "kernel")
    else:
        print("skip kernel: no WireGuard module in this namespace")
    if args[2] != "-":
        kinds.insert(0, "wireguard-go")
    cases = []
    for kind in kinds:
        if "--soak" in sys.argv:
            cases.append((f"{kind} soak", case_soak, kind, ()))
            continue
        for outer, psk, a_first in ((0, False, True), (0, True, False), (1, True, True), (1, False, False)):
            cases.append((f"{kind} basic", case_basic, kind, (outer, psk, a_first)))
        for f in (case_wrong_psk, case_roaming, case_spoof, case_gone):
            cases.append((f"{kind} {f.__name__[5:]}", f, kind, ()))
    for name, f, kind, extra in cases:
        if args[3:] and not any(s in name for s in args[3:]):
            continue
        with tempfile.TemporaryDirectory(dir="/run") as d:
            try:
                f(tools, kind, d, *extra)
            except Exception as e:  # one broken case must not hide the others
                report(kind, f"{name}: {type(e).__name__}: {e}", False)
    print(f"{sum(RESULTS)} of {len(RESULTS)} checks passed")
    sys.exit(0 if RESULTS and all(RESULTS) else 1)


if __name__ == "__main__":
    main()
