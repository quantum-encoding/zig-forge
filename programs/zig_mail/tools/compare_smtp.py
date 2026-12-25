#!/usr/bin/env python3
"""Send random messages to a real SMTP server and compare what it delivers.

    python3 -I tools/compare_smtp.py <zig-mail-smtp> <server> <port> <mode> <ca.pem> <user:password or -> \\
        <mechanism or -> <recipient> <maildir> [messages [seed]]

`mode` is none, starttls or implicit. Every message must arrive with exactly the lines that were
sent, behind what the server puts in front, and nothing else may arrive: a message that ends early
would leave a second one or a shorter one.
"""
import json, os, random, subprocess, sys, time

TOOL, SERVER, PORT, MODE, CA, LOGIN, MECH, TO, MAILDIR = sys.argv[1:10]
N = int(sys.argv[10]) if len(sys.argv) > 10 else 200
R = random.Random(int(sys.argv[11]) if len(sys.argv) > 11 else 1)
NEW = os.path.join(MAILDIR, "new")
PIECES = [".", "..", "...", ".\n", "\n.\n", "\r\n.\r\n", "\n.\r\n", "\r\n.\n", "\n", "\r\n", "\n\n", "a", "text ", "MAIL FROM:<x@b.example>", "DATA", "QUIT\n",
          "RSET\r\n", "x" * 200, "." + "y" * 900 + "\n", "From here\n", " ", "\t", "é", "z" * 4000 + "\n"]


def message(i):
    body = "".join(R.choice(PIECES) for _ in range(R.randrange(40)))
    # With the fields that Postfix would add otherwise.
    return "X-Number: %d-%d\nFrom: a@a.example\nDate: Fri, 25 Dec 2026 12:00:00 +0000\nMessage-ID: <%d@a.example>\n\n" % (os.getpid(), i, i) + body


def lines(s):
    s = s.replace("\r\n", "\n")
    return s[:-1] if s.endswith("\n") else s


before = set(os.listdir(NEW)) if os.path.isdir(NEW) else set()
sent = [message(i) for i in range(N)]
# Refused here and never sent: lines that are too long.
want = [m for m in sent if max(len(l.encode()) for l in lines(m).split("\n")) <= 998]
user, _, password = LOGIN.partition(":")
request = {"server": SERVER, "port": int(PORT), "mode": MODE, "ca": CA, "user": user if LOGIN != "-" else "", "password": password,
           "mechanism": MECH if MECH != "-" else "", "from": "a@a.example", "to": [TO], "messages": sent}
p = subprocess.run([TOOL], input=json.dumps(request).encode(), stdout=subprocess.PIPE)
answers = json.loads(p.stdout)
taken = [m for m, a in zip(sent, answers) if a == "accepted"]
if taken != want or any(a not in ("accepted", "BadMessage") for a in answers):
    sys.exit("answers: %s" % sorted(set(answers)))
for _ in range(300):
    got = set(os.listdir(NEW)) - before
    if len(got) >= len(want):
        break
    time.sleep(0.1)
time.sleep(0.5)
got = set(os.listdir(NEW)) - before
found = {}
for f in got:
    s = open(os.path.join(NEW, f), encoding="utf-8", newline="").read()
    at = s.index("X-Number: ")
    found[s[at:].split("\n", 1)[0]] = s[at:]
bad = 0
for m in want:
    g = found.get(m.split("\n", 1)[0])
    if g is None or lines(g) != lines(m):
        bad += 1
        if bad < 4:
            print("DIFFERENT\n%r\n%r" % (m[:600], g and g[:600]))
print("%s port %s %s %s: %d sent, %d delivered, %d different" % (MODE, PORT, user or "-", MECH, len(want), len(got), bad))
sys.exit(bad != 0 or len(got) != len(want))
