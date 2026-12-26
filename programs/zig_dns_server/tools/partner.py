#!/usr/bin/env python3
"""Random zones, answered by dns-server and by BIND, NSD and Knot DNS.

  partner.py <dns-server> <rounds> [seed]     needs dnspython, named, nsd, knotd

Every name in and around the zone is asked for with every type. dns-server has to answer as the
others do; where they differ among themselves, as one of them.
"""
import os, random, socket, struct, subprocess, sys, tempfile, time
import dns.flags, dns.message, dns.name, dns.rdatatype as T

B, ROUNDS, SEED = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]) if len(sys.argv) > 3 else 1
D = tempfile.mkdtemp(prefix="dnspartner"); os.chmod(D, 0o755)
BASE = 20000 + SEED % 500 * 20
WORDS = ["a", "b", "c", "*", "ns"]
TYPES = ["A", "AAAA", "NS", "CNAME", "MX", "TXT", "SOA", "DS", "SRV", "CAA"]


def zone(r):
    names = set()
    for _ in range(r.randint(3, 14)):
        names.add(".".join(r.choice(WORDS) for _ in range(r.randint(1, 4))))
    names = sorted(names)
    out = ["$ORIGIN z.test.", "$TTL 3600", "@ IN SOA ns.z.test. h.z.test. ( 1 2 3 4 %d )" % r.choice([60, 7200]), "@ NS ns", "@ NS ns.other.test.", "ns A 192.0.2.53"]
    def target():
        t = r.choice(names) if r.random() < .8 else r.choice(["out.test.", "@", "nothing", "a.nothing"])
        return t
    for n in names:
        kind = r.random()
        if kind < .25:
            if n != "ns": out.append(f"{n} CNAME {target()}")
        elif kind < .42 and not n.startswith("*") and n != "ns":
            out += [f"{n} NS {r.choice(['ns.' + n, 'a.b.' + n, n, 'ns', 'ns.other.test.', target()])}" for _ in range(r.randint(1, 2))]
            if r.random() < .5: out.append(f"{n} DS 1 8 2 {'ab' * 32}")
            if r.random() < .7: out.append(f"ns.{n} A 192.0.2.7\nns.{n} AAAA 2001:db8::7")
            if r.random() < .3: out.append(f"{n} A 192.0.2.8")
        elif kind < .95:
            for t in r.sample(["A", "AAAA", "MX", "TXT", "SRV", "CAA"], r.randint(1, 3)):
                for _ in range(r.randint(1, 3)):
                    out.append(f"{n} {t} " + {"A": f"192.0.2.{r.randint(1, 99)}", "AAAA": f"2001:db8::{r.randint(1, 99)}", "MX": f"{r.randint(1, 9)} {target()}", "TXT": f'"{"t" * r.randint(1, 200)}"', "SRV": f"1 2 3 {target()}", "CAA": '0 issue "ca"'}[t])
    return "\n".join(out) + "\n", names


def run(cmd):
    return subprocess.Popen(cmd, stdout=open(f"{D}/log", "a"), stderr=subprocess.STDOUT)


def servers(path):
    w = lambda n, t: open(f"{D}/{n}", "w").write(t)
    w("named.conf", f'options {{ directory "{D}"; pid-file none; session-keyfile "{D}/sk"; listen-on port {BASE+1} {{ 127.0.0.1; }}; listen-on-v6 {{ none; }}; recursion no; minimal-responses yes; minimal-any yes; dnssec-validation no; check-names primary ignore; notify no; }};\ncontrols {{ }};\nzone "z.test" {{ type primary; file "{path}"; check-integrity no; check-names ignore; check-mx ignore; check-srv-cname ignore; check-mx-cname ignore; check-sibling no; }};\n')
    w("nsd.conf", f'server:\n  ip-address: 127.0.0.1@{BASE+2}\n  username: ""\n  chroot: ""\n  zonesdir: "{D}"\n  database: ""\n  pidfile: "{D}/nsd.pid"\n  xfrdfile: "{D}/x"\n  zonelistfile: "{D}/zl"\n  xfrdir: "{D}"\n  server-count: 1\n  minimal-responses: yes\n  refuse-any: no\n  rrl-ratelimit: 0\nremote-control:\n  control-enable: no\nzone:\n  name: z.test\n  zonefile: "{path}"\n')
    w("knot.conf", f'server:\n  listen: 127.0.0.1@{BASE+3}\n  rundir: "{D}"\n  udp-workers: 1\n  tcp-workers: 1\n  background-workers: 1\ndatabase:\n  storage: "{D}/kdb{BASE}"\nzone:\n  - domain: z.test\n    file: "{path}"\n    semantic-checks: off\n')
    return [run([B, "-b", "127.0.0.1", "-p", str(BASE), "--rate-limit", "0", "-z", path]),
            run(["/usr/sbin/named", "-g", "-n", "1", "-c", f"{D}/named.conf"]),
            run(["/usr/sbin/nsd", "-d", "-c", f"{D}/nsd.conf"]),
            run(["/usr/sbin/knotd", "-c", f"{D}/knot.conf"])]


socks = {}
def ask(i, wire):
    s = socks.setdefault(i, socket.socket(socket.AF_INET, socket.SOCK_DGRAM)); s.settimeout(3)
    s.sendto(wire, ("127.0.0.1", BASE + i))
    while True:
        a = s.recv(65535)
        if a[:2] == wire[:2]: return a


def ready(i, limit=12):
    q = dns.message.make_query("z.test", "SOA"); end = time.time() + limit
    while time.time() < end:
        try:
            s = socks.setdefault(i, socket.socket(socket.AF_INET, socket.SOCK_DGRAM)); s.settimeout(.2)
            s.sendto(q.to_wire(), ("127.0.0.1", BASE + i))
            m = dns.message.from_wire(s.recv(65535))
            if m.rcode() == 0 and m.id == q.id: return True
        except OSError: time.sleep(.05)
    return False


def form(m, glue):
    def recs(section): return tuple(sorted(f"{rr.name.to_text().lower()} {rr.ttl} {T.to_text(rr.rdtype)} {str(d).lower()}" for rr in section for d in rr))
    extra = ()
    if glue:
        # Only addresses of servers below the cut are owed; others may be given or not.
        cuts = [rr for rr in m.authority if rr.rdtype == T.NS]
        need = {d.target for rr in cuts for d in rr if d.target.is_subdomain(rr.name)}
        extra = recs([rr for rr in m.additional if rr.name in need])
    return (m.rcode(), bool(m.flags & dns.flags.AA), bool(m.flags & dns.flags.TC), recs(m.answer), recs(m.authority), extra)


asked = differ = split = 0
r = random.Random(SEED)
for n in range(ROUNDS):
    text, names = zone(r)
    path = f"{D}/z{n}.zone"; open(path, "w").write(text); os.chmod(path, 0o644)
    for s in socks.values(): s.close()
    socks.clear()
    ps = servers(path)
    try:
        up = [ready(i) for i in range(4)]
        if not up[0]:
            # A zone the others may take, and this one refuses.
            print("refused by dns-server:", up, open(f"{D}/log").read()[-300:] if not any(up[1:]) else [l for l in open(f"{D}/log") if ".zone:" in l][-1:])
            differ += any(up[1:]); continue
        if not any(up[1:]): print("nobody else took", path); continue
        qs = set(names)
        for x in list(qs):
            qs |= {"a." + x, "x.y." + x, "ns." + x, x.split(".", 1)[-1], x.replace("*", "q")}
        for q in sorted(qs) + ["@", "nothing", "a.nothing"]:
            full = "z.test." if q == "@" else q + ".z.test."
            for t in TYPES:
                m = dns.message.make_query(full, t, use_edns=r.random() < .7, payload=r.choice([512, 1232])); m.flags &= ~dns.flags.RD
                w = m.to_wire(); got = []
                for i in range(4):
                    if not up[i]: continue
                    a = dns.message.from_wire(ask(i, w)); got.append(form(a, True))
                asked += 1
                if any(g[2] for g in got): got = [g[:1] for g in got]   # cut off: each does it its own way
                if len(set(got[1:])) > 1: split += 1
                if got[0] not in got[1:]:
                    differ += 1
                    if differ < 12: print(f"DIFFERENT seed {SEED} {path} {full} {t}\n" + "\n".join(f"  {g}" for g in got))
    finally:
        for p in ps: p.terminate()
        for p in ps:
            try: p.wait(5)
            except subprocess.TimeoutExpired: p.kill()
print(f"{asked} questions, {split} on which the others differ, {differ} answered as none of them")
sys.exit(differ != 0)
