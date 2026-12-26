#!/usr/bin/env python3
"""Zone files, damaged at random, read by dns-dump and by dnspython.

  zonetext.py <dns-dump> <zone file> <count> [seed]

What both take has to be the same records. What only one takes is counted by the reason.
"""
import collections, random, subprocess, sys, tempfile, os
import dns.zone, dns.rdatatype, dns.name

P, F, N, SEED = sys.argv[1], open(sys.argv[2]).read(), int(sys.argv[3]), int(sys.argv[4]) if len(sys.argv) > 4 else 1
r = random.Random(SEED); tmp = tempfile.mkdtemp()
p = subprocess.Popen([P], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
BITS = ["(", ")", '"', "\\", ";", "\n", " ", "\t", "@", ".", "IN", "CNAME", "3600", "1h30m", "2w", "\\032", "\\.", "*", "x", "0", "TXT", "::", " ( ", " )\n", "\n ", ";c\n"]
seen = collections.Counter(); bad = 0


def other(text):
    z = dns.zone.from_text(text, origin=None, relativize=False, check_origin=True)
    out = set()
    for name, node in z.nodes.items():
        for rs in node.rdatasets:
            for d in rs: out.add((name.canonicalize().to_wire().hex(), int(rs.rdtype), d.to_digestable().hex()))
    return out


def lower(kind, name, data):
    b = bytes.fromhex(data)
    if kind in (2, 5, 6, 12): b = (b[:-20].lower() + b[-20:]) if kind == 6 else b.lower()
    if kind == 15: b = b[:2] + b[2:].lower()
    if kind == 33: b = b[:6] + b[6:].lower()
    return (bytes.fromhex(name).lower().hex(), kind, b.hex())


for n in range(N):
    text = F
    for _ in range(r.randint(1, 3)):
        at = r.randrange(len(text))
        k = r.random()
        if k < .5: text = text[:at] + r.choice(BITS) + text[at:]
        elif k < .8: text = text[:at] + text[at + r.randint(1, 6):]
        else: text = text[:at] + text[(b := r.randrange(len(text))):b + r.randint(1, 30)] + text[at:]
    path = f"{tmp}/z"; open(path, "w").write(text)
    p.stdin.write(path + "\n"); p.stdin.flush()
    got = []
    while (line := p.stdout.readline()) != ".\n":
        if not line: sys.exit(f"dns-dump died, seed {SEED}, file {path}")
        got.append(line.split())
    err = got[0][2] if got and got[0][0] == "error" else None
    try: want = other(text); e2 = None
    except Exception as e: want = None; e2 = type(e).__name__ + ": " + str(e).split(":")[-1][:40]
    if err and e2: seen["both refuse"] += 1
    elif err: seen[f"only dns-dump refuses: {err}"] += 1; open(f"{tmp}/refused-{err}", "w").write(text)
    elif e2: seen[f"only dns-dump takes: {e2}"] += 1; open(f"{tmp}/taken-{seen[f'only dns-dump takes: {e2}']}", "w").write(text)
    else:
        mine = {lower(int(k), a, d) for a, k, _, d in got}
        if mine == want: seen["the same records"] += 1
        else:
            bad += 1
            open(f"{tmp}/differs{bad}", "w").write(text)
            if bad < 6: print("DIFFERENT", f"{tmp}/differs{bad}", sorted(mine - want)[:2], sorted(want - mine)[:2])
for k, v in seen.most_common(): print(v, k)
print(bad, "with different records;", tmp)
sys.exit(bad != 0)
