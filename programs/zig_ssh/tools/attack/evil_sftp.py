"""An SFTP server that answers with whatever it likes; sshd starts it as its subsystem. Prints its seed to EVIL_LOG."""
import os, random, struct, sys, time
seed = int.from_bytes(os.urandom(4), "big"); rnd = random.Random(seed)
if len(sys.argv) > 1: open(sys.argv[1], "a").write(f"{seed}\n")
i, o = sys.stdin.buffer, sys.stdout.buffer
u = lambda n: struct.pack(">I", n & 0xffffffff)
def s(b): return u(len(b)) + b
def out(t, body): o.write(s(bytes([t]) + body)); o.flush()
NAMES = [b"a", b"b", b"sub", b"..", b".", b"", b"../out", b"/tmp/evil-out", b"x/../../out", b"a\0b", b"\x1b[2Jz", b"-rf", b"new\nline", b"\xff\xfe", b"n" * 255, b"n" * 5000, b"a/", b"..\0", b"~", b"\xe2\x80\xaegpj"]
calm = rnd.random() < .7
# Mostly a proper server, with one lie now and then.
steady = rnd.random() < .6; wild = .003 if steady else 1; left = 60
def name():
    if steady and rnd.random() > .02: return b"%x" % rnd.randrange(200)
    return rnd.choice(NAMES[:5] + [b"%x" % rnd.randrange(50)] * 5 if calm or rnd.random() < .8 else NAMES)
def attrs():
    if steady and rnd.random() > .02: return u(13) + struct.pack(">Q", 70000) + u(rnd.choice([0o100644, 0o100600, 0o104755, 0o42755])) + u(rnd.getrandbits(32)) * 2
    if rnd.random() < .03: return u(rnd.getrandbits(32)) + rnd.randbytes(30)
    f = 4 | (1 if rnd.random() < .5 else 0) | (8 if rnd.random() < .5 else 0)
    return u(f) + (struct.pack(">Q", rnd.choice([0, 5, 2**63, 2**64 - 1])) if f & 1 else b"") + u(rnd.choice([0o100644, 0o40755, 0o40755, 0o120777, 0, 0o106777, 0o20666, 0xffffffff])) + (u(rnd.getrandbits(32)) * 2 if f & 8 else b"")
lists, reads = 0, 0
while True:
    h = i.read(4)
    if len(h) < 4: break
    m = i.read(struct.unpack(">I", h)[0]); t, id = m[0], m[1:5]
    if rnd.random() < .004 * wild:
        k = rnd.randrange(6)
        if k == 0: o.write(rnd.randbytes(50)); o.flush(); continue
        if k == 1: o.write(u(rnd.choice([0, 2**32 - 1, 262145]))); o.flush(); continue
        if k == 2: id = u(rnd.getrandbits(32))
        if k == 3: out(rnd.choice([101, 102, 103, 104, 105, 201, 7]), id + rnd.randbytes(rnd.randrange(60))); continue
        if k == 4: break
        if k == 5: out(101, id + u(4) + s(b"twice \x1b[31m") + s(b"")); 
    if t == 1: out(2, u(3)); continue
    if rnd.random() < .02 * wild: out(101, id + u(rnd.choice([0, 1, 2, 3, 4, 8, 99])) + s(rnd.choice([b"", b"\x1b]0;evil\x07", b"z" * 3000])) + s(b"")); continue
    if t in (7, 8, 17): out(105, id + (attrs() if rnd.random() < .6 else u(4) + u(0o40755)))
    elif t in (3, 11): out(102, id + s(b"h" * rnd.choice([1, 8, 256, 257] if rnd.random() < .05 else [1, 8]))); lists = 0; reads = 0
    elif t == 12:
        lists += 1
        left -= 1
        if lists > rnd.choice([1, 1, 2, 5]) or left < 0: out(101, id + u(1) + s(b"") + s(b""))
        else:
            n = rnd.randrange(0 if rnd.random() < .05 else 1, 7); b = b""
            for _ in range(n): x = name(); b += s(x) + s(x) + attrs()
            out(104, id + u(n if rnd.random() < .97 else rnd.choice([n + 1, 2**32 - 1])) + b)
    elif t == 5 and steady and rnd.random() > .002:
        n = struct.unpack(">I", m[5:9])[0]; off, ask = struct.unpack(">QI", m[9 + n:]); n = min(ask, max(0, 70000 - off))
        out(103, id + s(b"D" * n)) if n else out(101, id + u(1) + s(b"") + s(b""))
    elif t == 5:
        reads += 1; ask = struct.unpack(">I", m[-4:])[0]
        if reads > rnd.choice([1, 2, 40]): out(101, id + u(1) + s(b"") + s(b""))
        else: out(103, id + s(b"D" * rnd.choice([1, 7, ask, ask, ask, 0, ask + 1] if rnd.random() < .1 else [ask, ask, 1, 100])))
    elif t == 16: out(104, id + u(1) + s(rnd.choice([b"/", b"/home/x", b"/\x1b[2J"])) + s(b"") + u(0))
    else: out(101, id + u(0) + s(b"") + s(b""))
