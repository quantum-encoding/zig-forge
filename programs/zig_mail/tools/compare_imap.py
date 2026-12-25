#!/usr/bin/env python3
"""Drive a real IMAP server with zig_mail and see by Python's imaplib and email what became of it.

    python3 -I tools/compare_imap.py <zig-mail-imap> <ca.pem> <server name> <port> <starttls|implicit> <user> <password> <mechanism or ""> [messages [seed]]

The mailboxes of the user are deleted first, so give it a user of its own. Half of the messages
are put there by imaplib and half by zig_mail; both read all of them.
"""
import email, email.header, email.policy, imaplib, json, random, re, ssl, subprocess, sys

TOOL, CA, SERVER, PORT, MODE, USER, PASSWORD, MECH = sys.argv[1:9]
N = int(sys.argv[9]) if len(sys.argv) > 9 else 60
R = random.Random(int(sys.argv[10]) if len(sys.argv) > 10 else 1)
imaplib._MAXLINE = 1 << 24
NAMES = ["Entw\u00fcrfe", "a&b", "\u65e5\u672c\u8a9e/x \U0001f600", 'quote"back\\slash', "plain/deep/er", "{5}", "percent%star*"]


def utf7(s):
    out, run = "", ""
    for c in s + "\0":
        if " " <= c <= "~" or c == "\0":
            if run:
                import base64
                out += "&" + base64.b64encode(run.encode("utf-16-be")).decode().rstrip("=").replace("/", ",") + "-"
                run = ""
            out += "" if c == "\0" else "&-" if c == "&" else c
        else:
            run += c
    return out


def quote(s):
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


def word():
    return R.choice(["alpha", "beta", "=?utf-8?B?w6k=?=", '"q"', "(c)", "back\\slash", "{12}", "x" * 60, "]", "NIL", "caf\u00e9"])


def part(depth):
    if depth < 3 and R.random() < 0.35:
        b = "b%d" % R.randrange(10**9)
        kids = [part(depth + 1) for _ in range(R.randrange(1, 4))]
        return "Content-Type: multipart/%s; boundary=\"%s\"\r\n\r\npreamble\r\n" % (R.choice(["mixed", "alternative"]), b) + "".join("--%s\r\n%s\r\n" % (b, k) for k in kids) + "--%s--\r\n" % b
    body = "\r\n".join(R.choice(["text", ")", "* 1 EXPUNGE", "A5 OK", "{9}", ".", "", "l\u00e9n"]) for _ in range(R.randrange(8)))
    kind = R.choice(["text/plain; charset=utf-8", "text/html", "application/octet-stream", "image/png; name=\"a \\\"b\\\".png\""])
    extra = R.choice(["", "Content-Disposition: attachment; filename=\"x;y.txt\"\r\n", "Content-ID: <1@x>\r\nContent-Description: %s\r\n" % word().encode("ascii", "replace").decode()])
    return "Content-Type: %s\r\nContent-Transfer-Encoding: 8bit\r\n%s\r\n%s" % (kind, extra, body)


def message(i):
    to = ", ".join(R.choice(["b%d@b.example" % k, "\"N, %d\" <n%d@b.example>" % (k, k)]) for k in range(R.randrange(1, 5)))
    return ("From: a@a.example\r\nTo: %s\r\nSubject: %s\r\nMessage-ID: <%d.%d@x.example>\r\nMIME-Version: 1.0\r\n%s" % (to, " ".join(word().encode("ascii", "replace").decode() for _ in range(R.randrange(1, 6))), i, R.randrange(10**6), part(0))).encode()


def connect():
    ctx = ssl.create_default_context(cafile=CA)
    ctx.check_hostname = False  # the oracle is on the loopback interface
    if MODE == "implicit":
        c = imaplib.IMAP4_SSL("127.0.0.1", int(PORT), ssl_context=ctx, timeout=20)
    else:
        c = imaplib.IMAP4("127.0.0.1", int(PORT), timeout=20)
        c.starttls(ctx)
    c.login(USER, PASSWORD)
    return c


def tool(steps):
    q = {"server": SERVER, "port": int(PORT), "mode": MODE, "ca": CA, "user": USER, "password": PASSWORD, "mechanism": MECH, "steps": steps}
    r = subprocess.run([TOOL], input=json.dumps(q).encode(), capture_output=True, timeout=60)
    if r.returncode:
        sys.exit(r.stderr.decode()[:3000])
    out = json.loads(r.stdout)
    return out[0], out[1:]


bad = 0


def check(what, got, want):
    global bad
    if got != want:
        bad += 1
        if bad < 8:
            print("DIFFERENT %s\n  got  %.600r\n  want %.600r" % (what, got, want))


def names(c):
    out = []
    for l in c.list()[1]:
        if isinstance(l, tuple):
            out.append(l[1].decode())
        elif l:
            m = re.match(rb'\(.*?\) (?:"(?:\\.|[^"])*"|NIL) (.*)$', l)
            s = m[1].decode()
            out.append(re.sub(r"\\(.)", r"\1", s[1:-1]) if s.startswith('"') else s)
    return sorted(x for x in out if x)


o = connect()
for n in sorted(names(o), reverse=True):
    if n.upper() != "INBOX":
        o.delete(quote(n))
o.select("INBOX")
o.store("1:*", "+FLAGS", "\\Deleted") if int(o.select("INBOX")[1][0]) else None
o.expunge()

# Names.
info, r = tool([{"do": "create", "name": n} for n in NAMES] + [{"do": "list"}])
made = [n for n, x in zip(NAMES, r) if x is None]
print("server: utf8 %s, IMAP4rev2 %s; refused names: %s" % (info["utf8"], info["rev2"], [(n, x["text"]) for n, x in zip(NAMES, r) if x is not None]))
theirs = names(o)
for n in made:
    if utf7(n) not in theirs:
        print("the server's own list has %r for %r" % ([x for x in theirs if x not in map(utf7, made)], n))
        check("name " + n, info["utf8"], True)  # then `listed` is what counts
    check("listed " + n, n in r[-1], True)
check("count of names", len(r[-1]), len(theirs))
if made:
    _, r = tool([{"do": "rename", "name": made[0], "to": "new \u00e9"}, {"do": "delete", "name": made[1]}, {"do": "list"}])
    check("renamed", (utf7("new \u00e9") in names(o), utf7(made[0]) in names(o), utf7(made[1]) in names(o)), (True, False, False))

# Messages in, by both.
messages = [message(i) for i in range(N)]
half = N // 2
for m in messages[:half]:
    o.append("INBOX", "(\\Seen)", None, m)
_, r = tool([{"do": "append", "name": "INBOX", "message": m.decode(), "flags": ["$Junk"]} for m in messages[half:]] + [{"do": "status", "name": "INBOX"}, {"do": "select", "name": "INBOX"}, {"do": "search"}, {"do": "fetch"}, {"do": "idle"}])
status, selected, unseen, fetched, idle = r[-5:]
check("status", (status["messages"], status["unseen"]), (N, N - half))
check("selected", selected["exists"], N)
check("idle", idle, None)
o.select("INBOX")
uids = [int(x) for x in o.uid("SEARCH", "ALL")[1][0].split()]
check("append's identifiers", [x and x["uid"] for x in r[:-5]], uids[half:])
check("unseen", [u for x in unseen for u in range(x["first"], x["last"] + 1)], uids[half:])
check("fetched", [m["uid"] for m in fetched], uids)
H = lambda s: bytes.fromhex(s)
for i, (m, raw) in enumerate(zip(fetched, messages)):
    check("body", H(m["body"]), raw)
    check("size", m["size"], len(raw))
    check("seen", (m["flags"]["seen"], "$Junk" in m["flags"]["others"]), (i < half, i >= half))
    if i >= half:
        check("received", m["received"]["unix"], 1000000000)  # a Maildir does not keep the zone
    p = email.message_from_bytes(raw, policy=email.policy.compat32)
    # In UTF-8 mode a server may decode it.
    read = (lambda x: str(email.header.make_header(email.header.decode_header(x)))) if info["utf8"] else str
    check("subject", read(H(m["subject"]).decode()), read(str(p["Subject"])))
    check("message-id", H(m["message_id"]).decode(), p["Message-ID"])
    check("to", [H(x).decode() for x in m["to"]], re.findall(r"\w+@b.example", p["To"]))
    leaves = [x for x in p.walk() if not x.is_multipart()]
    want = [(x.get_content_maintype(), x.get_content_subtype(), "8bit", x._payload.encode("ascii", "surrogateescape")) for x in leaves]
    got = [tuple(H(y).decode().lower() for y in x[:3]) + (H(x[3]),) for x in m["parts"]]
    check("parts", got, want)
# Sections.
some = R.sample(range(N), min(N, 20))
_, r = tool([{"do": "select", "name": "INBOX"}] + [{"do": "sections", "uids": [uids[i]], "from": 5, "count": 40} for i in some])
for i, x in zip(some, r[1:]):
    head, _, body = messages[i].partition(b"\r\n\r\n")
    fields = head.split(b"\r\n")
    mine = [f for f in fields if f.split(b":")[0] in (b"To", b"Subject")]
    rest = [f for f in fields if f not in mine]
    if isinstance(x, dict):
        check("sections", x, None)
        continue
    check("header", H(x[0]), head + b"\r\n\r\n")
    check("text", H(x[1]), body)
    check("fields", H(x[2]), b"\r\n".join(mine) + b"\r\n\r\n")
    check("other fields", H(x[3]), b"\r\n".join(rest) + b"\r\n\r\n")
    check("a piece", H(x[4]), messages[i][5:45])
# Changes.
a, b, c, d, e, f = R.sample(uids, 6)
target = "new \u00e9"
_, r = tool([{"do": "select", "name": "INBOX"}, {"do": "store", "uids": [a, b, c], "flags": ["\\Seen", "\\Deleted", "$X"]}, {"do": "unstore", "uids": [c], "flags": ["\\Seen", "\\Deleted"]}, {"do": "copy", "uids": [d, e], "to": target}, {"do": "move", "uids": [f], "to": target}, {"do": "expunge", "uids": [a, d]}, {"do": "copy", "uids": [e], "to": "nowhere"}, {"do": "search", "subject": "caf"}, {"do": "unselect"}])
check("refused copy", r[6].get("failed"), "Refused")
check("steps", [x for x in r[1:] if isinstance(x, dict) and "failed" in x][1:], [])
o.select("INBOX")
left = [int(x) for x in o.uid("SEARCH", "ALL")[1][0].split()]
check("what is left", left, [u for u in uids if u not in (a, f)])
flags = o.uid("FETCH", "%d,%d" % (b, c), "(FLAGS)")[1]
by = {int(re.search(rb"UID (\d+)", x)[1]): x for x in flags}
check("flags", (b"\\Deleted" in by[b], b"\\Deleted" in by[c], b"\\Seen" in by[c], b"$X" in by[c]), (True, False, False, True))
o.select(quote(utf7(target)))
there = {int(u): o.uid("FETCH", u.decode(), "(BODY.PEEK[])")[1][0][1] for u in o.uid("SEARCH", "ALL")[1][0].split()}
span = lambda l: [u for x in l for u in range(x["first"], x["last"] + 1)]
for step, sent in ((r[3], [d, e]), (r[4], [f])):
    if step:
        check("which was copied", sorted(span(step["from"])), sorted(sent))
        got = [there.get(new) for new in span(step["to"])]
        want = [messages[uids.index(old)] for old in span(step["from"])]
        if got != want and info["rev2"]:
            # Stalwart 0.11.8 lists both sides in order, whichever became which; imaplib gets the
            # same answer from it.
            print("the server's COPYUID pairs the wrong messages")
            got, want = sorted(got), sorted(want)
        check("copied", got, want)
check("all copies", sorted(there.values()), sorted(messages[uids.index(u)] for u in (d, e, f)))
o.logout()
print("%d messages, %d parts, %d names, %d different" % (N, sum(len(m["parts"]) for m in fetched), len(made), bad))
sys.exit(bad != 0)
