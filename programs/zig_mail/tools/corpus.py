#!/usr/bin/env python3
"""Read real messages with zig_mail and CPython's email package, then mixtures of them.

    python3 -I tools/corpus.py <zig-mail-shape> <directory of messages> [mixtures [seed]]

CPython keeps such messages for its own tests (Lib/test/test_email/data). For the messages as
they are, every difference in parts, types and bodies is printed. Mixtures are made of pieces of
several of them; there a From in which the two see different addresses fails the run.
"""
import email, email.policy, json, os, random, struct, subprocess, sys, warnings

warnings.simplefilter("ignore")
TOOL, WHERE = sys.argv[1:3]
MIXTURES = int(sys.argv[3]) if len(sys.argv) > 3 else 20000
R = random.Random(int(sys.argv[4]) if len(sys.argv) > 4 else 1)


def ask(messages):
    stream = b"".join(struct.pack(">I", len(m)) + m for m in messages)
    out = subprocess.run([TOOL], input=stream, stdout=subprocess.PIPE, check=True).stdout.splitlines()
    assert len(out) == len(messages)
    return [json.loads(l) for l in out]


def parts(m, depth=0):
    many = m.is_multipart()
    data = None if many else (m.get_payload(decode=True) or b"").replace(b"\r\n", b"\n").hex()
    yield [depth, m.get_content_type(), data]
    for c in m.get_payload() if many else ():
        yield from parts(c, depth + 1)


def sender(m):
    try:
        f = m["From"]
        return None if f is None or f.defects else ["%s@%s" % (a.username, a.domain) for a in f.addresses]
    except Exception:
        return None


names = sorted(n for n in os.listdir(WHERE) if n.startswith("msg_"))
real = [open(os.path.join(WHERE, n), "rb").read() for n in names]
assert real
same = 0
for name, raw, z in zip(names, real, ask(real)):
    m = email.message_from_bytes(raw, policy=email.policy.default)
    theirs = list(parts(m))
    ours = z if isinstance(z, str) else [[p[0], p[1], None if p[4] is None else bytes.fromhex(p[4]).replace(b"\r\n", b"\n").hex()] for p in z["parts"]]
    if ours == theirs:
        same += 1
        continue
    brief = lambda l: l if isinstance(l, str) else [[d, t, b and "%d bytes" % (len(b) // 2)] for d, t, b in l]
    print("%s\n  ours:   %s\n  theirs: %s" % (name, brief(ours), brief(theirs)))
print("%d messages, %d read alike" % (len(real), same))

wrong = compared = refused = 0
for start in range(0, MIXTURES, 2000):
    mixed = []
    for _ in range(min(2000, MIXTURES - start)):
        out = b""
        for _ in range(R.randint(1, 4)):
            m = R.choice(real)
            a = 0 if not out and R.random() < .8 else R.randrange(len(m) + 1)
            out += m[a:a + R.randrange(1, 3000)]
        mixed.append(out)
    for m, z in zip(mixed, ask(mixed)):
        if isinstance(z, str):
            refused += 1
            continue
        try:
            theirs = sender(email.message_from_bytes(m, policy=email.policy.default))
        except (IndexError, ValueError):  # CPython 3.13 stumbles over some
            continue
        if isinstance(z["from"], list) and theirs is not None and not z["bare_cr"]:
            compared += 1
            ours = ["%s@%s" % (bytes.fromhex(l).decode(), bytes.fromhex(d).decode()) for _, l, d in z["from"]]
            if ours != [t.replace('"', "") for t in theirs] and ours != theirs:
                wrong += 1
                if wrong < 6:
                    print("\n%r\n  ours:   %s\n  theirs: %s" % (m[:600], ours, theirs))
print("%d mixtures, %d refused, %d senders compared, %d differ" % (MIXTURES, refused, compared, wrong))
sys.exit(1 if wrong else 0)
