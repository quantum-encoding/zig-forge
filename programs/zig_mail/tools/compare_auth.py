#!/usr/bin/env python3
"""Compare zig_mail's DKIM, ARC and SPF with dkimpy, OpenDKIM and pyspf on random input.

    python3 -I tools/compare_auth.py <zig-mail-auth> <work directory> [messages [records [seed]]]

Signatures made here are checked by the others and theirs here, on messages with odd white space;
then every message is changed in one place and all have to give the same verdict again.
"""
import json, os, random, re, subprocess, sys, base64

import dkim, spf

TOOL, WORK = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
MESSAGES = int(sys.argv[3]) if len(sys.argv) > 3 else 300
RECORDS = int(sys.argv[4]) if len(sys.argv) > 4 else 5000
R = random.Random(int(sys.argv[5]) if len(sys.argv) > 5 else 1)
os.makedirs(WORK, exist_ok=True)


def run(*args):
    return subprocess.run(args, check=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL).stdout.decode()


def ask(requests):
    out = subprocess.run([TOOL], input="\n".join(map(json.dumps, requests)).encode(), stdout=subprocess.PIPE, check=True).stdout
    out = [json.loads(l) for l in out.splitlines()]
    assert len(out) == len(requests)
    return out


# Keys made by OpenSSL.
KEYS = {}
for name, args in (("r1024", ["RSA", "-pkeyopt", "rsa_keygen_bits:1024"]), ("r2048", ["RSA", "-pkeyopt", "rsa_keygen_bits:2048"]), ("r3072", ["RSA", "-pkeyopt", "rsa_keygen_bits:3072"]), ("ed", ["ED25519"])):
    pem = run("openssl", "genpkey", "-algorithm", *args)
    path = os.path.join(WORK, name + ".pem")
    open(path, "w").write(pem)
    der = subprocess.run(["openssl", "pkey", "-in", path, "-pubout", "-outform", "DER"], check=True, stdout=subprocess.PIPE).stdout
    if name == "ed":
        KEYS[name] = (pem, "v=DKIM1; k=ed25519; p=" + base64.b64encode(der[-32:]).decode(), base64.b64encode(subprocess.run(["openssl", "pkey", "-in", path, "-outform", "DER"], check=True, stdout=subprocess.PIPE).stdout[-32:]))
    else:
        KEYS[name] = (pem, "v=DKIM1; k=rsa; p=" + base64.b64encode(der).decode(), run("openssl", "rsa", "-in", path, "-traditional").encode())
ZONE = [{"name": k + "._domainkey.a.example", "type": "TXT", "value": v[1]} for k, v in KEYS.items()]


def txt(name, timeout=5):
    name = name.decode().rstrip(".")
    return next((z["value"].encode() for z in ZONE if z["name"] == name), None)


def blank():
    return R.choice([" ", "  ", "\t", " \t ", ""])


def message():
    fields = ["From:%sann@a.example%s" % (blank(), blank())]
    for _ in range(R.randint(0, 6)):
        name = R.choice(["To", "Subject", "Date", "X-Other", "Message-ID", "Cc", "List-Id", "Received", "MIME-Version", "DKIM-Unrelated"])
        value = R.choice(["a b", "a  b\t c", "x\r\n y", "x \r\n\t y  ", "", " ", "a;b=c", "\u00e9", "\r\n x"])
        fields.append(name + ":" + blank() + value)
    R.shuffle(fields)
    lines = [R.choice(["", "", " ", "\t ", "text", " text ", "a  b", "a\t b ", ".", "\u00fc" * 3, "x" * 200]) for _ in range(R.randint(0, 8))]
    return "\r\n".join(fields) + "\r\n\r\n" + "".join(l + "\r\n" for l in lines)


def change(m):
    """One small change, where line ends stay CRLF."""
    while True:
        i = R.randrange(len(m))
        if m[i] in "\r\n":
            continue
        n = R.choice([m[:i] + m[i + 1:], m[:i] + R.choice(" \tzA") + m[i:], m[:i] + m[i].swapcase() + m[i + 1:], m + R.choice(["\r\n", " \r\n", "x\r\n"])])
        # Without a colon a line is no field, and there the readers part. dkimpy takes no space before it.
        head = n.split("\r\n\r\n")[0]
        if n != m and all(re.match(r"[!-9;-~]+:|[ \t]+\S", l) for l in head.split("\r\n")) and not head.startswith((" ", "\t")):
            return n


def dkimpy(m):
    try:
        return dkim.DKIM(m.encode(), minkey=1024).verify(dnsfunc=txt)
    except (dkim.DKIMException, ValueError, KeyError, IndexError, UnicodeError):
        return False


def opendkim(messages):
    conf, data = os.path.join(WORK, "opendkim.conf"), os.path.join(WORK, "dns")
    open(data, "w").write("".join("%s %s\n" % (z["name"], z["value"]) for z in ZONE))
    open(conf, "w").write("Mode v\nTestDNSData file:%s\nSyslog no\nMinimumKeyBits 1024\nAllowSHA1Only no\n" % data)
    names = []
    for i, m in enumerate(messages):
        names.append(os.path.join(WORK, "m%d" % i))
        open(names[-1], "wb").write(m.encode())
    verdicts = {}

    def look(some):
        p = subprocess.run(["/usr/sbin/opendkim", "-x", conf, "-t", ",".join(some)], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        for l in p.stdout.decode("utf-8", "replace").splitlines():
            if m := re.match(r"opendkim: (\S+): (.*)", l):
                verdicts[m[1]] = verdicts.get(m[1], "") + m[2]
    for k in range(0, len(names), 50):
        look(names[k:k + 50])
    for n in names:  # in a batch it is silent about some
        if n not in verdicts:
            look([n])
    return [verdicts.get(n, "?") for n in names]


bad = 0


def differ(what, m, *verdicts):
    global bad
    bad += 1
    if bad <= 3:
        print("DIFFERENT %s: %s\n%.1500r" % (what, verdicts, m))


def signatures():
    signed, requests = [], []
    for i in range(MESSAGES):
        m, k = message(), R.choice(list(KEYS))
        hc, bc = R.choice(["simple", "relaxed"]), R.choice(["simple", "relaxed"])
        if i % 2:
            requests.append({"op": "sign", "message": m, "key": KEYS[k][0], "domain": "a.example", "selector": k, "header_canon": hc, "body_canon": bc})
            signed.append(m)
        else:
            length = R.random() < .2
            signed.append(dkim.sign(m.encode(), k.encode(), b"a.example", KEYS[k][2], canonicalize=(hc.encode(), bc.encode()), length=length,
                                    signature_algorithm=b"ed25519-sha256" if k == "ed" else b"rsa-sha256").decode() + m)
    for i, s in zip(range(1, MESSAGES, 2), ask(requests)):
        signed[i] = s[0] + signed[i]
    everything = signed + [change(m) for m in signed]
    ours = ask([{"op": "verify", "message": m, "zone": ZONE} for m in everything])
    od = opendkim(everything)
    count = {}
    for i, (m, o, d) in enumerate(zip(everything, ours, od)):
        us, py = o[:1] == ["pass"], dkimpy(m)
        # OpenDKIM of Debian 12 has no Ed25519, and it reads files without the white space behind
        # the colon, which a simple header signature covers.
        ed = "ed25519" in m
        their = None if ed or "c=simple/" in m else "verification (s=" in d and "succeeded" in d
        if i < MESSAGES and not (us and py and their in (None, True)) or us != py or their not in (None, us):
            differ("signature %d" % i, m, o, py, d)
        key = ("unchanged" if i < MESSAGES else "changed", "pass" if us else "no pass", "ed25519" if ed else "rsa")
        count[key] = count.get(key, 0) + 1
    print("signatures:", ", ".join("%s %d" % (" ".join(k), v) for k, v in sorted(count.items())))


def chains():
    """One to four hosts, each either this library or dkimpy."""
    n = max(4, MESSAGES // 6)
    ms = [message() for _ in range(n)]
    final = list(ms)
    for hop in range(4):
        turn = [i for i in range(n) if hop <= i % 4]
        zig = [i for i in turn if R.random() < .5]
        for i, s in zip(zig, ask([{"op": "seal", "message": final[i], "zone": ZONE, "key": KEYS["r2048"][0], "domain": "a.example", "selector": "r2048"} for i in zig])):
            final[i] = s[0] + final[i]
        for i in set(turn) - set(zig):
            # dkimpy takes the state of the chain from an Authentication-Results field, which is not sent on.
            m = "Authentication-Results: mx.example; arc=%s\r\n" % ("pass" if hop else "none") + final[i]
            s = dkim.ARC(m.encode()).sign(b"r2048", b"a.example", KEYS["r2048"][2], b"mx.example", include_headers=[b"from"], timestamp=1000)
            assert s
            final[i] = b"".join(s).decode() + final[i]
        for i, o in zip(turn, ask([{"op": "chain", "message": final[i], "zone": ZONE} for i in turn])):
            py = dkim.arc_verify(final[i].encode(), dnsfunc=txt)
            if o != ["pass"] or py[0] != b"pass":
                differ("after hop %d by %s" % (hop, "zig_mail" if i in zig else "dkimpy"), final[i], o, py[0], py[2])
    everything = final + [change(m) for m in final]
    count = {}
    for i, (m, o) in enumerate(zip(everything, ask([{"op": "chain", "message": m, "zone": ZONE} for m in everything]))):
        try:
            py = dkim.arc_verify(m.encode(), dnsfunc=txt)[0]
        except Exception as e:
            py = b"fail"
        py = (py or b"fail").decode()
        if o[0] != py or i < n and py != "pass":
            differ("chain %d" % i, m, o, py)
        key = ("unchanged" if i < n else "changed", o[0])
        count[key] = count.get(key, 0) + 1
    print("chains:", ", ".join("%s %d" % (" ".join(k), v) for k, v in sorted(count.items())))


def record(names):
    def spec():
        return R.choice(names + ["%{d}", "%{i}.x.example", "%{ir}.%{v}.arpa", "%{l1r-}.b.example", "%{d2}", "%{o}", "nothing.example", "%{h}", "%{s}", "b.example.", "%{d1r}.example", "%%.example", "%{x}", "example", "b.example/24", "%{p}"])

    def term():
        q = R.choice(["", "", "+", "-", "~", "?"])
        cidr = R.choice(["", "", "", "/24", "//64", "/16//48", "/33", "/0", "/024"])
        return q + R.choice([
            lambda: "all", lambda: "include:" + spec(), lambda: "a" + cidr, lambda: "a:" + spec() + cidr, lambda: "mx" + cidr, lambda: "mx:" + spec() + cidr,
            lambda: "ip4:192.0.2.%d" % R.randint(0, 9) + R.choice(["", "/24", "/31", "/33"]), lambda: "ip6:2001:db8::%d" % R.randint(0, 9) + R.choice(["", "/64", "/129"]),
            lambda: "exists:" + spec(), lambda: "ptr", lambda: "ptr:" + spec(), lambda: "A", lambda: "bogus", lambda: "ip4:192.0.2", lambda: "all:x"])()
    terms = [term() for _ in range(R.randint(0, 4))]
    if R.random() < .3:
        terms.append(R.choice(["redirect=", "exp="]) + spec())
    if R.random() < .1:
        terms.append(R.choice(["x=y", "x=%{y}", "exp=", "redirect=b.example", "="]))
    return R.choice(["v=spf1 "] * 20 + ["v=spf1", "v=spf10 ", "V=SPF1 "]) + R.choice([" ", " ", "  "]).join(terms)


def policies():
    names = ["a.example", "b.example", "c.example", "d.b.example"]
    cases, theirs = [], []
    for _ in range(RECORDS):
        zone = []
        for n in names:
            for _ in range(R.choice([0, 1, 1, 1, 1, 1, 1, 2])):
                zone.append({"name": n, "type": "TXT", "value": record(names)})
            for _ in range(R.randint(0, 2)):
                zone.append({"name": n, "type": "A", "value": "192.0.2.%d" % R.randint(0, 9)})
            for _ in range(R.randint(0, 2)):
                zone.append({"name": n, "type": "MX", "value": R.choice(names), "preference": 10})
            if R.random() < .3:
                zone.append({"name": n, "type": "AAAA", "value": "2001:db8::%d" % R.randint(0, 9)})
        i = R.randint(0, 9)
        zone.append({"name": "%d.2.0.192.in-addr.arpa" % i, "type": "PTR", "value": R.choice(names)})
        ip = R.choice(["192.0.2.%d" % i] * 3 + ["2001:db8::%d" % i])
        c = {"op": "spf", "zone": zone, "ip": ip, "helo": R.choice(names), "mail_from": R.choice(["ann", "a-b.c", ""]) + "@" + R.choice(names)}
        cases.append(c)

        def lookup(name, kind, *_, zone=zone, **__):
            name = name.rstrip(".").lower()
            out = []
            for z in zone:
                if z["name"] == name and z["type"] == kind:
                    v = z["value"]
                    out.append(((name, kind), (z["preference"], v) if kind == "MX" else (v.encode(),) if kind == "TXT" else spf.ipaddress.ip_address(v).packed if kind in ("A", "AAAA") else v))
            return out
        spf.DNSLookup = lookup
        # RFC 7208 section 4.6.4 counts terms that find nothing; pyspf counts every lookup inside
        # mx and ptr. So it is asked with its limit and without.
        both = []
        for spf.MAX_VOID_LOOKUPS in (2, 10 ** 6):
            r = spf.query(i=ip, s=c["mail_from"], h=c["helo"], strict=True).check()
            both.append(r[0])
        # Its own rule, applied before any term is looked at.
        if "trivial recursion" in r[2]:
            both.append("own include")
        theirs.append(both)
    count = {}
    for c, o, p in zip(cases, ask(cases), theirs):
        count[o[0]] = count.get(o[0], 0) + 1
        count["(void lookups counted differently)"] = count.get("(void lookups counted differently)", 0) + (o[0] != p[0] and o[0] == p[1])
        if "own include" in p and o[0] != p[0]:
            count["(own include refused by pyspf)"] = count.get("(own include refused by pyspf)", 0) + 1
        elif o[0] not in p:
            differ("policy", json.dumps(c, indent=0).replace("\n", " "), o, p)
    print("policies:", ", ".join("%s %d" % x for x in sorted(count.items())))


signatures()
chains()
policies()
print("%d different" % bad)
sys.exit(bad != 0)
