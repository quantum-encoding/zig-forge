"""states.py PORTS_A PORTS_B KEY: every message in every state, against two servers; prints where they differ.
After the message the connection goes on as it should: it is accepted if the rest still works."""
import sys, itertools, collections, struct, os, socket
from concurrent.futures import ThreadPoolExecutor
from peer import *
key = load(sys.argv[3])
STEPS = ["version", "kex_a", "kex_b", "kex_c", "kex_d", "service", "none", "offer", "auth", "session", "rk_a", "rk_b", "rk_c", "rk_d", "final"]
def step(p, name):
    if name == "final": p.send(bytes([98]) + u(p.remote) + s("nonsense@x") + b"\1"); p.expect(100); return
    if name == "none": return p.none()
    getattr(p, name.replace("rk_", "kex_"))()
def bodies(t, p):
    yield "empty", b""
    yield "zero4", b"\0" * 4
    good = {1: u(11) + s("") + s(""), 2: s("x"), 3: u(0), 4: b"\1" + s("x") + s(""), 5: s("ssh-userauth"), 6: s("ssh-userauth"), 7: u(0),
        20: None, 21: b"", 30: s(b"\x09" + b"\0" * 31), 31: s("x") * 3, 34: u(2048) + u(2048) + u(8192), 50: s(p.user) + s("ssh-connection") + s("none"), 51: s("publickey") + b"\0", 52: b"", 53: s("b") + s(""),
        60: s("ssh-ed25519") + s("x"), 61: u(1) + s("x"), 80: s("x@y") + b"\1", 81: b"", 82: b"", 90: s("session") + u(7) + u(1000) + u(1000), 91: u(0) + u(0) + u(100) + u(100), 92: u(0) + u(1) + s("") + s(""),
        93: u(0) + u(5), 94: u(0) + s("hi"), 95: u(0) + u(1) + s("hi"), 96: u(0), 97: u(0), 98: u(0) + s("env") + b"\0" + s("A") + s("b"), 99: u(0), 100: u(0), 192: s("hi"), 193: s("hi")}.get(t)
    if t == 20: good = p.kexinit()[1:] if t == 20 and not hasattr(p, "ic") else bytes(p.ic[1:]) if hasattr(p, "ic") else None
    if good is not None: yield "good", good
    if t in (5,): yield "conn", s("ssh-connection")
    if t in (7,): yield "one", u(1) + s("server-sig-algs") + s("ssh-ed25519")
    if t == 50:
        yield "otheruser", s("nobody") + s("ssh-connection") + s("none")
        yield "sigwrongsid", (p.signed(sid=b"\0" * 32)[1:] if p.key else b"")
        yield "password", s(p.user) + s("ssh-connection") + s("password") + b"\0" + s("zz")
KINDS = [1, 2, 3, 4, 5, 6, 7, 8, 9, 19, 20, 21, 22, 29, 30, 31, 32, 34, 49, 50, 51, 52, 53, 60, 61, 66, 79, 80, 81, 82, 83, 89, 90, 91, 92, 93, 94, 95, 96, 97, 98, 99, 100, 101, 127, 128, 191, 192, 193, 194, 255, 0]
NBODY = 8
def one(port, cipher, at, t, nb):
    p = Peer(port, cipher=cipher, key=key, timeout=4, strict=not os.environ.get("LOOSE"))
    keep = dict()
    try:
        for name in STEPS[:at]: step(p, name)
        b = list(bodies(t, p))
        ic = getattr(p, "ic", None)
        if nb >= len(b): return None, None
        label, body = b[nb]
        if ic: p.ic = ic
        n = len(p.log)
        try:
            p.send(bytes([t]) + body)
            for name in STEPS[at:]: step(p, name)
            return label, "accepted"
        except Closed: return label, "closed"
        except socket.timeout: return label, "hangs"
        except AssertionError as e: return label, "accepted*" if False else "derailed " + str(e)
        except Exception as e: return label, "derailed " + type(e).__name__
    except Exception as e: return "setup", f"{type(e).__name__} {e}"
    finally: p.close()
A, B = ([int(x) for x in v.split(",")] for v in sys.argv[1:3])
jobs = [(c, at, t, nb) for c in (GCM, CHACHA) for at in range(1, len(STEPS)) for t in KINDS for nb in range(NBODY) if nb < 3 or t == 50 or t in (5, 7) and nb < 4]
def run(ports):
    # One worker for each port: a server of ours serves one at a time.
    out = {}
    def work(i):
        for j in jobs[i::len(ports)]: out[j] = one(ports[i], *j)
    with ThreadPoolExecutor(len(ports)) as ex: list(ex.map(work, range(len(ports))))
    return out
with ThreadPoolExecutor(2) as ex: ra, rb = ex.map(run, (A, B))
groups = collections.defaultdict(set); same = 0
for j in jobs:
    a, b = ra[j], rb[j]
    if a[0] is None and b[0] is None: continue
    if "setup" in (a[0], b[0]): groups[("SETUP", a[1] if a[0] == "setup" else "", b[1] if b[0] == "setup" else "", j[1])].add(j[2]); continue
    if a == b: same += 1; continue
    groups[(a[1], b[1], STEPS[j[1]], a[0])].add((j[2]))
print("same:", same)
for k, v in sorted(groups.items(), key=str): print(*k, sorted(v), sep=" | ")
