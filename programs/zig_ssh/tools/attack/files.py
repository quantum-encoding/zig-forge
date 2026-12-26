"""files.py HELPER SSH_KEYGEN SECONDS: known_hosts and key files, damaged and made up, against ssh-keygen. HELPER is zig-ssh-files."""
import base64, collections, os, random, subprocess, sys, tempfile, time
Z, K, end = sys.argv[1], sys.argv[2], time.time() + float(sys.argv[3]); D = tempfile.mkdtemp(prefix="files."); os.chdir(D)
rnd = random.Random(os.getpid()); diffs = collections.defaultdict(list); n = collections.Counter()
def run(*a): r = subprocess.run(a, capture_output=True, stdin=subprocess.DEVNULL, timeout=20); return r.returncode, r.stdout, r.stderr
for i in range(3): subprocess.run([K, "-q", "-t", "ed25519", "-N", "", "-f", f"k{i}"], check=True)
subprocess.run([K, "-q", "-t", "rsa", "-N", "", "-f", "r"], check=True)
pubs = [" ".join(open(f"{k}.pub").read().split()[:2]) for k in ("k0", "k1", "k2", "r")]
HOSTS = ["h", "h.example", "H", "[h]:23", "*", "*.example", "?", "!h", "[h]:*", "h,x", "h,!h", "*,!h", "127.0.0.1", "", "#", "h*", "||", "|1|", "[*]:23", "h.", "*h"]
def line():
    h = rnd.choice(HOSTS)
    if rnd.random() < .3: h += "," + rnd.choice(HOSTS)
    if rnd.random() < .2:
        import hashlib, hmac
        salt = os.urandom(20); h = "|1|" + base64.b64encode(salt).decode() + "|" + base64.b64encode(hmac.new(salt, rnd.choice([b"h", b"[h]:23", b"x"]), hashlib.sha1).digest()).decode()
    t = rnd.choice(["", "", "", "", "@revoked ", "@cert-authority ", "@x "]) + h + rnd.choice([" ", "  ", "\t"]) + rnd.choice(pubs) + rnd.choice(["", " c", " a b", "\r"])
    if rnd.random() < .1: t = rnd.choice([" ", "#", "\t"]) + t
    if rnd.random() < .1: j = rnd.randrange(len(t)); t = t[:j] + rnd.choice(["", " ", "=", "x", ","]) + t[j + 1:]
    return t
ED = {p.split()[1]: i for i, p in enumerate(pubs[:3])}
while time.time() < end:
    text = "\n".join(line() for _ in range(rnd.randrange(1, 5))) + rnd.choice(["\n", ""]); open("kh", "w").write(text)
    for name, port in (("h", "22"), ("h", "23"), ("h.example", "22")):
        n["known_hosts"] += 1; f = name if port == "22" else f"[{name}]:{port}"
        c, out, _ = run(K, "-F", f, "-f", "kh"); plain, revoked, other = set(), set(), False
        for l in out.decode().splitlines():
            w = l.split()
            if l.startswith("# Host") or not w: continue
            mark = w.pop(0) if w[0][0] == "@" else ""
            if mark == "@cert-authority" or len(w) < 3: continue
            if w[1] != "ssh-ed25519": other = other or not mark; continue
            try: blob = base64.b64decode(w[2], validate=True)
            except ValueError: continue
            if base64.b64encode(blob).decode() == w[2] and len(blob) == 51 and blob.startswith(b"\0\0\0\x0bssh-ed25519\0\0\0 "): (revoked if mark else plain).add(ED.get(w[2], "another"))
        want = "revoked" if 0 in revoked else "known" if 0 in plain else "changed" if plain else "unknown"
        z = run(Z, "check", "kh", name, port, "k0.pub"); got = z[1].decode().strip() or f"exit {z[0]} {z[2][-600:]}"
        if got != want: diffs[("known_hosts", want, got)].append((f, text, out))
    raw = open(rnd.choice(["k0", "k1"])).read(); b = bytearray(base64.b64decode("".join(raw.splitlines()[1:-1])))
    was = bytes(b); how = ""
    for _ in range(rnd.choice([0, 1, 1, 2])):
        j = rnd.randrange(len(b)); r = rnd.random(); how += f" {j}{'flip' if r < .6 else 'cut' if r < .8 else 'put'}"
        if r < .6: b[j] ^= 1 << rnd.randrange(8)
        elif r < .8: del b[j:j + rnd.randrange(1, 9)]
        else: b[j:j] = os.urandom(rnd.randrange(1, 9))
    e = base64.b64encode(b).decode(); w = rnd.choice([70, 64, 10000])
    open("key", "w").write(raw.splitlines()[0] + "\n" + "\n".join(e[i:i + w] for i in range(0, len(e), w)) + "\n" + raw.splitlines()[-1] + "\n"); os.chmod("key", 0o600)
    n["key"] += 1; c, out, err = run(K, "-y", "-P", "", "-f", "key"); z = run(Z, "key", "key")
    want = " ".join(out.decode(errors="replace").split()[:2]) if c == 0 else "no"; got = z[1].decode().strip() or f"exit {z[0]} {z[2][-300:]}"
    if got != want: diffs[("key", want[:20], got[:12], f"{len(how.split())} edits")].append((how, was[:0] if want != "no" else bytes(b), err[-80:]))
print(dict(n))
for k, v in sorted(diffs.items(), key=str): print(len(v), k, v[0], *sorted(x[0] for x in v[:200] if k[0] == "key"))
