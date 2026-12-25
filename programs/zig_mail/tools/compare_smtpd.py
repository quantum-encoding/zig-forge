#!/usr/bin/env python3
"""Hand random messages to zig_mail's receiver, by Python's smtplib and by hand, and see what it takes.

    python3 -I tools/compare_smtpd.py <zig-mail-smtpd> <chain.pem> <key.pem> <ca.pem> <port> <new work directory> [messages [seed]]

By smtplib, which writes CRLF everywhere, every message must arrive as it was sent. By hand, a
message with a CR or LF by itself must be refused, and everything else must arrive as Python's
own reading of the protocol has it: split at CRLF, end at the first line that is a dot.
"""
import atexit, json, os, random, re, smtplib, socket, ssl, subprocess, sys

TOOL, CHAIN, KEY, CA, PORT, WORK = sys.argv[1:7]
N = int(sys.argv[7]) if len(sys.argv) > 7 else 300
R = random.Random(int(sys.argv[8]) if len(sys.argv) > 8 else 1)
os.makedirs(WORK)
PIECES = [b".", b"..", b"\r\n", b"\r\n.", b"\r\n..\r\n", b"a", b"text\r\n", b"MAIL FROM:<x@a.example>\r\n", b"DATA\r\n", b"\xc3\xa9", b" ", b"\x00", b"x" * 5000]
ODD = PIECES + [b"\n", b"\r", b"\n.\n", b"\n.\r\n", b"\r\n.\n", b"\r.\r", b"\r\r\n", b"\r\n.\r\n", b"\r\n.\r\r\n"]


def body(pieces, n):
    return b"".join(R.choice(pieces) for _ in range(R.randrange(n)))


half = N // 2
server = subprocess.Popen([TOOL, PORT, WORK, CHAIN, KEY, str(2 + N - half)], stderr=subprocess.PIPE)
atexit.register(server.kill)
assert server.stderr.readline() == b"listening\n"
want, bad = [], 0
context = ssl.create_default_context(cafile=CA)
for secure in (False, True):
    c = smtplib.SMTP("127.0.0.1", int(PORT), local_hostname="py.example", timeout=20)
    if secure:
        c._host = "mx.z.example"
        c.starttls(context=context)
    for _ in range(half // 2):
        m = b"From: a@a.example\r\n\r\n" + body(PIECES, 30)
        refused = c.sendmail("a@a.example", ["b@z.example", "c@elsewhere.example"], m, mail_options=["BODY=8BITMIME"])
        assert list(refused) == ["c@elsewhere.example"]
        want.append((secure, m if m.endswith(b"\r\n") else m + b"\r\n"))
    c.quit()


def codes(s, n):
    data = b""
    while len(re.findall(rb"^\d{3} .*\r\n", data, re.M)) < n:
        more = s.recv(4096)
        if not more:
            break
        data += more
    return [int(x) for x in re.findall(rb"^(\d{3}) .*\r$", data, re.M)]


count = {"taken": 0, "refused": 0}
for _ in range(N - half):
    raw = b"From: a@a.example\r\n\r\n" + body(ODD, 12) + b"\r\n.\r\n"
    # The first CRLF . CRLF ends it.
    end = raw.index(b"\r\n.\r\n") + 5
    first = raw[:end]
    bare = re.search(rb"(?<!\r)\n|\r(?!\n)", first) is not None
    s = socket.create_connection(("127.0.0.1", int(PORT)), timeout=20)
    codes(s, 1)
    s.sendall(b"EHLO raw.example\r\n")
    codes(s, 1)
    s.sendall(b"MAIL FROM:<a@a.example>\r\nRCPT TO:<b@z.example>\r\nDATA\r\n")
    assert codes(s, 3) == [250, 250, 354]
    cut = R.randrange(len(first))
    s.sendall(first[:cut])
    s.sendall(first[cut:])
    got = codes(s, 1)
    if got != [554 if bare else 250]:
        bad += 1
        print("ANSWER", got, first[:300])
    if not bare:
        want.append((False, re.sub(rb"(^|\r\n)\.", rb"\1", first[:-3])))
        count["taken"] += 1
    else:
        count["refused"] += 1
    s.sendall(b"QUIT\r\n")
    codes(s, 1)
    s.close()
_, said = server.communicate(timeout=20)
if said:
    sys.exit(said.decode()[:2000])
files = sorted(os.listdir(WORK), key=int)
for f, (secure, m) in zip(files, want):
    head, got = open(os.path.join(WORK, f), "rb").read().split(b"\n", 1)
    e = json.loads(head)
    if got != m or e["from"] != "a@a.example" or e["to"] != ["b@z.example"] or e["secure"] != secure:
        bad += 1
        if bad < 4:
            print("DIFFERENT %s\n%r\n%r" % (e, m[:400], got[:400]))
print("smtplib %d; by hand %s; %d stored, %d wanted, %d different" % (half // 2 * 2, count, len(files), len(want), bad))
sys.exit(bad != 0 or len(files) != len(want))
