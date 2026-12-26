#!/usr/bin/env python3
"""Read random messages with zig_mail, CPython's email package, GMime and Go, and compare.

    python3 -I tools/compare.py <zig-mail-shape> <compiled compare.go> [messages [seed [examples]]]

Half of the messages are well formed: there every reader must agree on everything. The other half
is odd in one to four places. There the readers disagree among themselves, so the differences are
counted by kind, with examples; only one kind fails the run: a From field that zig_mail accepts
and in which another reader sees another address.
"""
import collections, email, email.header, email.policy, json, random, re, struct, subprocess, sys, warnings
import email.utils
import gi
gi.require_version("GMime", "3.0")
from gi.repository import GMime

warnings.simplefilter("ignore")
GMime.init()
R = random.Random(int(sys.argv[4]) if len(sys.argv) > 4 else 1)
COUNT = int(sys.argv[3]) if len(sys.argv) > 3 else 20000
SHOW = int(sys.argv[5]) if len(sys.argv) > 5 else 2

WORDS = ["alpha", "Beta", "x", "caf\u00e9", "\u4e2d\u6587", "of", "Re:", "1", "\u00df-\u00fc"]


def ew(s, charset="utf-8"):
    import base64
    b = s.encode(charset, "replace")
    if R.random() < .5:
        return "=?%s?B?%s?=" % (charset, base64.b64encode(b).decode())
    return "=?%s?q?%s?=" % (charset, "".join(chr(c) if chr(c).isalnum() and c < 128 else "=%02X" % c for c in b))


def words(encode=True):
    s = [R.choice(WORDS) for _ in range(R.randint(1, 5))]
    return " ".join(w if w.isascii() else ew(w, R.choice(["utf-8", "UTF-8", "iso-8859-1"]) if w[0] != "\u4e2d" else "utf-8") for w in s)


def addr():
    a = R.choice(["ann", "bob.lee", "c+tag", '"q u"', "x_y"]) + "@" + R.choice(["a.example", "b.test", "mail.c.example"])
    k = R.random()
    if k < .3:
        return a
    name = R.choice(["Ann Lee", '"Lee, Ann"', '"a \\"b\\" c"', ew("J\u00f6rg"), "X"])
    return "%s <%s>" % (name, a) if k < .9 else "%s (%s)" % (a, R.choice(["Ann", "Lee Ann"]))


def body(kind):
    text = "\r\n".join(" ".join(R.choice(["one", "two", "--x", "a=b", "."]) for _ in range(R.randint(0, 6))).strip() for _ in range(R.randint(0, 5)))
    import base64, quopri
    if kind == "base64":
        return base64.encodebytes(text.encode()).decode().replace("\n", "\r\n").rstrip("\r\n")
    if kind == "quoted-printable":
        return quopri.encodestring(text.replace("\r\n", "\n").encode()).decode().replace("\n", "\r\n")
    return text


def entity(depth, top=False):
    h = []
    if top:
        h += ["From: " + addr(), "Subject: " + words(), "Date: " + email.utils.formatdate(R.randint(0, 2**31), R.random() < .5)]
        h += ["To: " + ", ".join(addr() for _ in range(R.randint(1, 3)))]
        h += ["MIME-Version: 1.0"]
    k = R.random()
    if k < .45 and depth < 4:
        b = R.choice(["b%d", "=_b%d", "b%d'x"]) % R.randint(0, 99999)
        quoted = '"%s"' % b
        h.append("Content-Type: multipart/%s;%sboundary=%s" % (R.choice(["mixed", "alternative", "related"]), R.choice([" ", "\r\n ", "\r\n\t"]), quoted))
        parts = [entity(depth + 1) for _ in range(R.randint(1, 3))]
        return "\r\n".join(h) + "\r\n\r\n" + R.choice(["", "preamble\r\n"]) + "".join("--%s\r\n%s\r\n" % (b, p) for p in parts) + "--%s--\r\n" % b + R.choice(["", "epilogue"])
    if k < .55 and depth < 4:
        return "\r\n".join(h + ["Content-Type: message/rfc822"]) + "\r\n\r\n" + entity(depth + 1, True)
    cte = R.choice(["7bit", "base64", "quoted-printable", None])
    t = R.choice(["text/plain", "text/html; charset=utf-8", "application/octet-stream", "image/png; name=\"a b.png\"", None])
    if t:
        h.append("Content-Type: " + t)
    if cte:
        h.append("Content-Transfer-Encoding: " + cte)
    if R.random() < .3:
        h.append("Content-Disposition: attachment; " + R.choice(['filename=x.txt', 'filename="a b.txt"', "filename*=utf-8''%C3%A9.txt", "filename*0=ab;\r\n filename*1=\"cd.txt\""]))
    return "\r\n".join(h) + ("\r\n" if h else "") + "\r\n" + body(cte)


ODD = ["\r\n", "\n", "\r", " ", "\t", "--", "=?utf-8?q?", "?=", '"', "(", ")", "<", ">", "@", ",", ";", ":", "=", "\\", ".", "\x00", "\u00e9", "\r\n ", "\r\n\r\n",
       "From: evil@x.example\r\n", "Content-Type: text/plain\r\n", "Content-Type: multipart/mixed; boundary=zz\r\n", "Content-Transfer-Encoding: base64\r\n", "boundary=q", "*0*=", "%41", "A", "group: ", "<@r.example:", "; x"]


def odd(m):
    for _ in range(R.randint(1, 4)):
        # Mostly in the first header, where the addresses are.
        at = R.randint(0, min(len(m), 80) if R.random() < .5 else len(m))
        k = R.random()
        m = m[:at] + R.choice(ODD) + m[at:] if k < .6 else m[:at] + m[at + R.randint(1, 6):]
    return m


# --- the other readers ---

def py_text(raw):
    try:
        return "".join(p.decode(c or "ascii", "replace") if isinstance(p, bytes) else p for p, c in email.header.decode_header(raw))
    except Exception:
        return None


def py(b):
    m = email.message_from_bytes(b, policy=email.policy.default)
    parts = []

    def walk(p, d):
        leaf = not (p.is_multipart())
        names = [n for n, _ in p.raw_items()]
        data = None
        if leaf:
            try:
                data = (p.get_payload(decode=True) or b"").hex()
            except Exception:
                data = "?"
        try:
            name = p.get_filename()
        except Exception:
            name = "?"
        parts.append([d, p.get_content_type(), names, name, data])
        if not leaf:
            for c in p.get_payload():
                walk(c, d + 1)
    walk(m, 0)
    try:
        f = m["From"]
        sender = None if f is None else [[a.display_name, a.username, a.domain] for a in f.addresses]
        if f is not None and f.defects:
            sender = "bad"
    except Exception:
        sender = "bad"
    try:
        date = m["Date"].datetime
        date = None if date is None else int(date.timestamp()) if date.tzinfo else int(date.replace(tzinfo=__import__("datetime").timezone.utc).timestamp())
    except Exception:
        date = None
    return {"from": sender, "date": date, "parts": parts}


def got(f):
    try:
        return f()
    except UnicodeDecodeError:  # GMime hands out bytes that are not UTF-8
        return "?"


def gm(b):
    m = GMime.Parser.new_with_stream(GMime.StreamMem.new_with_buffer(b)).construct_message(None)
    if m is None:
        return None
    parts = []

    def headers(o):
        l = o.get_header_list()
        return [l.get_header_at(i).get_name() for i in range(l.get_count())]

    def walk(o, d, names):
        t = o.get_content_type()
        entry = [d, ("%s/%s" % (t.get_media_type(), t.get_media_subtype())).lower() if t else None, names, None, None]
        parts.append(entry)
        if isinstance(o, GMime.Multipart):
            for i in range(o.get_count()):
                c = o.get_part(i)
                walk(c, d + 1, headers(c))
        elif isinstance(o, GMime.MessagePart):
            c = o.get_message()
            if c is not None and c.get_mime_part() is not None:
                walk(c.get_mime_part(), d + 1, headers(c) + headers(c.get_mime_part()))
        elif isinstance(o, GMime.Part):
            entry[3] = got(o.get_filename)
            w, s = o.get_content(), GMime.StreamMem.new()
            if w is not None:
                w.write_to_stream(s)
                entry[4] = bytes(s.get_byte_array()).hex()
            else:
                entry[4] = ""
    if m.get_mime_part() is None:
        return None
    walk(m.get_mime_part(), 0, headers(m) + headers(m.get_mime_part()))
    f = m.get_from()
    boxes = []

    def flat(l):
        for i in range(l.length()):
            a = l.get_address(i)
            if isinstance(a, GMime.InternetAddressMailbox):
                boxes.append([got(a.get_name) or "", got(a.get_addr) or ""])
            else:
                flat(a.get_members())
    if f is not None:
        flat(f)
    d = m.get_date()
    return {"from": boxes, "subject": got(m.get_subject), "parts": parts, "date": d.to_unix() if d else None}


# --- comparing ---

def main():
    good = [entity(0, True) for _ in range(COUNT // 2)]
    msgs = [m.encode() for m in good] + [odd(entity(0, True)).encode() for _ in range(COUNT - COUNT // 2)]
    stream = b"".join(struct.pack(">I", len(m)) + m for m in msgs)
    zig, go = ([json.loads(l) for l in subprocess.run([p], input=stream, stdout=subprocess.PIPE, check=True).stdout.splitlines()] for p in sys.argv[1:3])
    kinds, examples, wrong = collections.Counter(), collections.defaultdict(list), 0
    agree = collections.Counter()

    def differ(i, kind, ours, theirs, fatal=False):
        nonlocal wrong
        clean = i < len(good)
        kind = ("well formed: " if clean else "odd: ") + kind
        kinds[kind] += 1
        if clean or fatal:
            wrong += 1
        if len(examples[kind]) < SHOW:
            examples[kind].append((msgs[i], ours, theirs))

    for i, b in enumerate(msgs):
        z = zig[i]
        if isinstance(z, str):
            kinds["zig_mail: " + z] += 1
            continue
        ours = z["from"] if isinstance(z["from"], str) else [[n, bytes.fromhex(l).decode("utf-8", "replace"), bytes.fromhex(d).decode("utf-8", "replace")] for n, l, d in z["from"] or []]
        specs = [("%s@%s" % (l, d)) for _, l, d in ours] if ours != "bad" else None

        def senders(who, theirs):
            if ours == "bad" or z["from"] is None or theirs is None or theirs == "bad":
                if i < len(good):
                    differ(i, who + " From", ours, theirs)
                return
            agree[who + " From"] += 1
            # Go joins spaces, GMime keeps quotes, backslashes and folds.
            plain = lambda l: [" ".join(re.sub(r'["\\]', "", a).split()) for a in l]
            if plain(theirs) != plain(specs):
                differ(i, who + " From", ours, theirs, True)

        p = py(b)
        # CPython ends a line at a CR; zig_mail reports the CR as a defect.
        if not z["bare_cr"]: senders("CPython", p["from"] if p["from"] in (None, "bad") else ["%s@%s" % (u, d) for _, u, d in p["from"]])
        g = gm(b)
        if g:
            # GMime joins several From fields, and reads on behind a line that is no field.
            fields = [n.lower() for n in z["parts"][0][2]]
            if fields.count("from") == 1 and not z["parts"][0][-1] and len(fields) == len(g["parts"][0][2]):
                senders("GMime", [a for _, a in g["from"]] if g["from"] else None)
        o = go[i]
        senders("Go", o[0] and [a for _, a in o[0]])
        if i < len(good):
            # GMime 3.2.13 drops a word when neighbours spell their charset in different cases.
            if g["subject"] != z["subject"] and o[2] != z["subject"]: differ(i, "GMime Subject", z["subject"], g["subject"])
            if o[2] != z["subject"]: differ(i, "Go Subject", z["subject"], o[2])
            if [n for n, _ in o[0]] != [n for n, _, _ in ours]: differ(i, "Go names", ours, o[0])
            if [n for n, _ in g["from"]] != [n for n, _, _ in ours]: differ(i, "GMime names", ours, g["from"])
        for who, d in (("CPython", p["date"]), ("GMime", g and g["date"]), ("Go", o[1])):
            if d is not None and z["date"] is not None and d != z["date"]:
                differ(i, who + " Date", z["date"], d)
            elif i < len(good) and (d is None or z["date"] is None):
                differ(i, who + " Date", z["date"], d)
        for who, x in (("CPython", p), ("GMime", g)):
            if not x:
                continue
            a, t = z["parts"], x["parts"]
            if [q[:2] for q in a] != [q[:2] for q in t]:
                differ(i, who + " structure", [q[:2] for q in a], [q[:2] for q in t])
                continue
            agree[who + " structure"] += 1
            if [q[2] for q in a] != [q[2] for q in t]:
                differ(i, who + " field names", [q[2] for q in a], [q[2] for q in t])
            if [q[3] for q in a] != [q[3] for q in t]:
                differ(i, who + " file names", [q[3] for q in a], [q[3] for q in t])
            if [q[4] for q in a] != [q[4] for q in t]:
                differ(i, who + " bodies", [q[4] for q in a], [q[4] for q in t])
    print("%d messages, half of them odd" % COUNT)
    print("compared and equal unless listed below:", dict(agree))
    for k, n in sorted(kinds.items()):
        print("%6d  %s" % (n, k))
    for k, l in sorted(examples.items()):
        for b, ours, theirs in l:
            print("\n### %s\n%r\n  ours:   %s\n  theirs: %s" % (k, b[:1500], ours, theirs))
    print("\n%s" % ("FAILED: %d" % wrong if wrong else "passed"))
    return 1 if wrong else 0


sys.exit(main())
