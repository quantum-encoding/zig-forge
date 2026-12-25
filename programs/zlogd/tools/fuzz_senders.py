#!/usr/bin/env python3
"""Hostile senders against a running zlogd, checked by a second reading of the RFCs.

    zig build -Doptimize=safe && python3 -I tools/fuzz_senders.py zig-out/bin [seconds] [seed]

Datagrams are built from the grammar of RFC 5424 and RFC 3164 with one or more rules broken, and
sent to a zlogd in a temporary directory, which is killed and restarted now and then. What each
must become is worked out here from the RFCs' text, sharing no code with syslog.zig, and compared
with what tools/check_log.py (no zlogd code either) reads back. Linux, no root.
"""
import calendar
import json
import os
import random
import re
import signal
import socket
import subprocess
import sys
import tempfile
import time

BIN = os.path.abspath(sys.argv[1])
SECONDS = float(sys.argv[2]) if len(sys.argv) > 2 else 50
SEED = int(sys.argv[3]) if len(sys.argv) > 3 else random.randrange(1 << 32)
TOOLS = os.path.dirname(os.path.abspath(__file__))
rng = random.Random(SEED)

# -- what the RFCs say --

NAME = rb"[!#-<>-\\^-~]{1,32}"  # PRINTUSASCII without '=', ' ', ']' and '"'
VALUE = rb'(?>\\["\\\]]|[^"\]])*'
ELEMENT = rb"\[" + NAME + rb"(?: " + NAME + rb'="' + VALUE + rb'")*\]'
RFC5424 = re.compile(rb"1 (\S{1,32}) ([!-~]{1,255}) ([!-~]{1,48}) ([!-~]{1,128}) ([!-~]{1,32}) (-|(?:" + ELEMENT + rb")+)(?: (.*))?", re.S)
TIME = re.compile(rb"(\d{4})-(\d\d)-(\d\d)T(\d\d):(\d\d):(\d\d)(?:\.(\d{1,6}))?(?:Z|([+-])(\d\d):(\d\d))")
TAG = rb"([!-9;-Z\\-~]{1,64})(?:\[([!-\\^-~]{1,32})\])?:(?: |$(?!\n))"
BSD_TIME = re.compile(rb"(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) (?: [1-9]|0[1-9]|[12]\d|3[01]) (?:[01]\d|2[0-3]):[0-5]\d:(?:[0-5]\d|60) ")


def valid_time(t):
    m = TIME.fullmatch(t)
    if not m:
        return False
    y, mo, d, h, mi, s = (int(x) for x in m.groups()[:6])
    if not (1 <= mo <= 12 and d >= 1 and h < 24 and mi < 60 and s < 60):
        return False
    if d > [31, 29 if y % 4 == 0 and (y % 100 != 0 or y % 400 == 0) else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][mo - 1]:
        return False
    off = 0
    if m[8]:
        if int(m[9]) > 23 or int(m[10]) > 59:
            return False
        off = (int(m[9]) * 60 + int(m[10])) * (60 if m[8] == b"+" else -60)
    # zlogd's clock is 64 bits of nanoseconds.
    y400 = y % 400 + 2000
    secs = calendar.timegm((y400, mo, d, h, mi, s)) + (y - y400) // 400 * 146097 * 86400 - off
    return abs(secs) < 9223372036


def is_address(word):
    for family in (socket.AF_INET, socket.AF_INET6):
        try:
            socket.inet_pton(family, word.decode())
            return True
        except (OSError, ValueError):
            pass
    return False


def expect(datagram):
    """(severity, facility, {field: value}, [structured], unparsed)"""
    s = datagram.rstrip(b"\0\n")
    m = re.match(rb"<(0|[1-9]\d{0,2})>", s)
    if not m or int(m[1]) > 191:
        return 5, 1, {"message": s}, [], True
    pri, s = int(m[1]), s[m.end():]
    facility = pri >> 3 or 1  # only the kernel speaks for the kernel
    m = RFC5424.fullmatch(s)
    if m and (m[1] == b"-" or valid_time(m[1])):
        f = {k: v for k, v in zip(("claimed_time", "hostname", "tag", "claimed_pid", "msgid"), m.groups()) if v != b"-"}
        f["message"] = (m[7] or b"").removeprefix(b"\xef\xbb\xbf")
        sd = []
        if m[6] != b"-":
            for e in re.finditer(ELEMENT, m[6]):
                ident = re.match(NAME, e[0][1:])[0]
                sd.append((ident, b""))
                at = 1 + len(ident)
                while e[0][at:at + 1] == b" ":
                    p = re.compile(rb" (" + NAME + rb')="(' + VALUE + rb')"').match(e[0], at)
                    sd.append((ident + b" " + p[1], re.sub(rb'\\(["\\\]])', rb"\1", p[2])))
                    at = p.end()
        return pri & 7, facility, f, sd, False
    f = {}
    m = BSD_TIME.match(s)
    if m:
        f["claimed_time"], s = s[:15], s[16:]
        w = re.match(rb"([!-~]{1,255}) ", s)
        if not re.match(TAG, s) and w and (re.match(TAG, s[w.end():]) or is_address(w[1])):
            f["hostname"], s = w[1], s[w.end():]
    t = re.match(TAG, s)
    if t:
        f["tag"], s = t[1], s[t.end():]
        if t[2]:
            f["claimed_pid"] = t[2]
    f["message"] = s
    return pri & 7, facility, f, [], len(f) == 1


# -- what a sender may think of --

def word(n):
    n = n + 1 if rng.random() < 0.02 else rng.choice([1, 2, 5, 5, 5, n - 1, n])
    return bytes(rng.choice(b"abcXYZ019._-/@%") for _ in range(n))


def stamp():
    if rng.random() < 0.7:
        return b"%04d-%02d-%02dT%02d:%02d:%02d.%d%s" % (rng.randrange(1678, 2262), rng.randrange(1, 13), rng.randrange(1, 29), rng.randrange(24), rng.randrange(60),
                                                       rng.randrange(60), rng.randrange(10**6), rng.choice([b"Z", b"-07:00", b"+13:45"]))
    return rng.choice([b"-", b"2003-10-11T22:14:15.003Z", b"1985-04-12T19:20:50.52-04:00", b"%04d-%02d-%02dT%02d:%02d:%02d%s%s" % (
        rng.choice([0, 1600, 1676, 1678, 1970, 2000, 2024, 2100, 2261, 2263, 9999]), rng.randrange(14), rng.randrange(33), rng.randrange(25), rng.randrange(61),
        rng.randrange(62), rng.choice([b"", b".1", b".123456", b".1234567", b"."]), rng.choice([b"Z", b"+00:00", b"-23:59", b"+24:00", b"z", b"", b"+1:00"]))])


def structured():
    out = b""
    for _ in range(rng.choice([1, 1, 2, 5, 60])):
        out += b"[" + word(32)
        for _ in range(rng.choice([0, 1, 2, 7])):
            v = b"".join(rng.choice([b"x", b" ", b'\\"', b"\\\\", b"\\]", b"\\n", b"\xc3\xa4", b"\n", b"\0", b"[", b"=", b"<0>", b"zRec"]) for _ in range(rng.randrange(9)))
            out += b" " + word(32) + b'="' + v + b'"'
        out += b"]"
    return out


def text():
    kind = rng.randrange(7)
    if kind == 0:
        return rng.randbytes(rng.randrange(200))
    if kind == 1:
        return b"\n<0>Jan  1 00:00:00 kernel: forged\n" * rng.randrange(1, 4)
    if kind == 2:
        return b"zRec" + rng.randbytes(60)
    if kind == 3:
        return b"\xef\xbb\xbftext"
    if kind == 4:
        return b"y" * rng.choice([1000, 8191, 32767, 32768])
    return rng.choice([b"", b"plain text", b"a: b", b"\x1b[2J", b"\0\n\0", b"192.0.2.1 x", b"::1 x", b"x" * 64 + b": y", b"x" * 65 + b": y"])


def datagram():
    pri = b"<%d>" % rng.randrange(192) if rng.random() < 0.9 else b"<" + rng.choice([b"0", b"13", b"34", b"165", b"191", b"192", b"013", b"", b"-1", b"999", b"8", b"1 "]) + b">"
    kind = rng.randrange(10)
    if kind < 5:
        s = pri + b"1 " + b" ".join([stamp(), rng.choice([b"-", b"host", word(255)]), rng.choice([b"-", word(48)]), rng.choice([b"-", b"77", word(128)]),
                                     rng.choice([b"-", word(32)]), rng.choice([b"-", structured()])]) + rng.choice([b"", b" ", *[b" " + text()] * 8, text()])
    elif kind < 9:
        day = rng.choice([b" 1", b"01", b"11", b"31"] * 4 + [b"32", b" 0", b"1 "])
        s = pri + rng.choice([b"", rng.choice([b"Oct"] * 9 + [b"oct", b"Feb"]) + b" " + day + rng.choice([b" 22:14:15 "] * 9 + [b" 24:00:00 ", b" 23:59:60 ", b" 22:14:15"])])
        s += rng.choice([b"", b"host ", b"10.0.0.99 ", b"fe80::1 ", b"fe80::1%lo ", b"::ffff:1.2.3.4 ", b"1:2:3:4:5:6:7:8:9 ", b"1::2::3 ", b"%% ", word(255) + b" "])
        s += rng.choice([b"", word(64) + b": ", word(64) + b"[" + word(32) + b"]: ", b"tag:", b"tag[]: ", b"tag[1:", b"[1]: "]) + text()
    else:
        s = text()
    if rng.random() < 0.15 and s:
        b = bytearray(s)
        for _ in range(rng.randrange(1, 5)):
            b[rng.randrange(len(b))] = rng.choice(b"<>[]\"\\= -:;,01Tz\n\0\xef]")
        s = bytes(b[:rng.randrange(1, len(b) + 1)] if rng.random() < 0.3 else b)
    return s


# -- the run --

def start(d):
    r, w = os.pipe()
    p = subprocess.Popen([f"{BIN}/zlogd", "--dir", f"{d}/log", "--socket", f"{d}/s", "--kmsg", "none", "--ready-fd", str(w), "--rate", "4000000000", "--burst",
                          "4000000000", "--user-size", str(1 << 36), "--user-daily", str(1 << 40), "--segment-size", str(rng.choice([1 << 20, 3 << 20])), "--total-size", str(1 << 36)], pass_fds=(w,))
    os.close(w)
    assert os.read(r, 1) == b"\n", f"zlogd did not start; seed {SEED}"
    os.close(r)
    s = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
    s.connect(f"{d}/s")
    return p, s


forms = {}


def main(d, seconds):
    sent = []
    end = time.time() + seconds * 0.6
    p, s = start(d)
    while time.time() < end:
        for _ in range(500):
            x = datagram()
            if x:
                s.send(x)
                sent.append(x)
        if rng.random() < 0.05:
            # A stop reads what has arrived; a kill may lose what is still in the socket.
            p.send_signal(signal.SIGTERM)
            assert p.wait(30) == 0, f"zlogd ended with {p.returncode}; seed {SEED}"
            p, s = start(d)
    p.send_signal(signal.SIGTERM)
    assert p.wait(30) == 0, f"zlogd ended with {p.returncode}; seed {SEED}"

    c = subprocess.Popen([sys.executable, "-I", f"{TOOLS}/check_log.py", f"{d}/log/user" if os.getuid() else f"{d}/log"], stdout=subprocess.PIPE, text=True)
    n = 0
    for line in c.stdout:
        e = json.loads(line)
        if e["source"] == 5:
            continue
        x = sent[n]
        n += 1
        severity, facility, fields, sd, unparsed = expect(x)

        def show(v):
            return v.decode("utf-8", "backslashreplace")
        got = {k: v for k, name, v in e["fields"] if k not in ("structured", "pid", "uid", "gid")}
        got_sd = [(name, v) for k, name, v in e["fields"] if k == "structured"]
        want_sd = [(show(a), show(b)) for a, b in sd]
        dropped = e["flags"] & 8 != 0
        ok = (e["severity"], e["facility"], e["source"]) == (severity, facility, 1) and bool(e["flags"] & 2) == unparsed
        long = len(fields["message"]) > 32768  # README.md, "Limits"
        fields["message"] = fields["message"][:32768]
        ok = ok and got == {k: show(v) for k, v in fields.items()} and bool(e["flags"] & 1) == long
        ok = ok and (got_sd == want_sd or dropped and len(want_sd) > 80 and got_sd == want_sd[:len(got_sd)])
        ok = ok and [v for k, _, v in e["fields"] if k in ("pid", "uid", "gid")] == [os.getpid(), os.getuid(), os.getgid()]
        if not ok:
            c.kill()
            raise SystemExit("\n".join(s if len(s) < 1500 else s[:700] + " ... " + s[-700:] for s in (
                f"FAIL seed {SEED}, datagram {n}: {x!r}", f"  want {(severity, facility, fields, sd, unparsed)}", f"  got  {e}")))
        form = "unparsed" if unparsed else "RFC 5424" if "msgid" in fields or x[x.find(b">") + 1:][:2] == b"1 " and "tag" in fields else "older form"
        forms[form] = forms.get(form, 0) + 1
    assert c.wait() == 0 and n == len(sent), f"{n} of {len(sent)} datagrams read back; seed {SEED}"
    v = subprocess.run([f"{BIN}/zlog", "verify", "--dir", f"{d}/log"], capture_output=True, text=True)
    assert v.returncode == 0, v.stdout
    out = subprocess.run([f"{BIN}/zlog", "--dir", f"{d}/log"], capture_output=True).stdout.decode()
    bad = re.search("[\x00-\x09\x0b-\x1f\x7f-\x9f\u061c\u200b-\u200f\u2028-\u202e\u2060-\u206f\ufeff]", out)
    assert not bad and out.count("\n") >= n, f"raw control character in the text output: {bad}"


stop = time.time() + SECONDS
while (left := stop - time.time()) > 0 or not forms:
    # In rounds: a log keeps no more than 1024 files.
    with tempfile.TemporaryDirectory(prefix="zlogd-fuzz-") as tmp:
        main(tmp, min(left, 60))
print(f"seed {SEED}: {sum(forms.values())} datagrams became the entries the RFCs ask for: {forms}")
