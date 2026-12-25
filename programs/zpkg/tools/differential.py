#!/usr/bin/env python3
"""zpkg and other programs, side by side on random input. JUDGE is what `zig build judge` makes.

    python3 -I tools/differential.py JUDGE SECONDS [SEED [tuf|canonical|pattern|tar|image]]

Python needs tuf 7.0.0 (tools/tuf-conformance.sh makes such an environment).

canonical: securesystemslib. pattern: python-tuf. tar: CPython's tarfile; what zpkg takes must be the same
members, and an archive that keeps to zpkg's rules must be taken. image: mke2fs and debugfs, in PATH, fill
filesystems with random files; what zpkg reads must be what was put there.

tuf, the default: python-tuf on random repositories. Each repository lives through many refreshes: versions go up and down, keys are replaced,
delegations come and go, and what is wrong in it is nevertheless well signed. Both clients keep what
they trust from one refresh to the next. Prints how often both said the same, and each kind of
difference; exit 1 when zpkg took something that python-tuf refuses, or for a kind not in STRICTER.
"""
import collections
import contextlib
import copy
import datetime
import hashlib
import io
import json
import os
import random
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.parse

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ec, ed25519
from cryptography.hazmat.primitives.hashes import SHA256
from securesystemslib.formats import encode_canonical
from tuf.api import exceptions
from tuf.api.metadata import DelegatedRole
from tuf.ngclient import FetcherInterface, Updater

NOW = 1_800_000_000
# What zpkg refuses on purpose and python-tuf lets pass.
STRICTER = {
    "wrong-keyid": "a key id that is not the digest of its key",
    "same-key-twice": "one key under two ids is one key",
    "json-twice": "a name twice in one JSON object",
    "spec-text": "spec_version 1 without a dot",
    "field": "true is not a number, null is not an absent field",
    # python-tuf goes on with its own copy of the same version, without a look at what is listed for it.
    "meta-hash": "its own copy must have the listed hash",
    "meta-sha512": "its own copy must have the listed hash",
    "meta-length": "its own copy must have the listed length",
    "meta-version": "the same, by way of a file that changed under one version",
}


def stamp(t):
    return datetime.datetime.fromtimestamp(t, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


class Key:
    def __init__(self, r, kind):
        if kind == "ed25519":
            self.k = ed25519.Ed25519PrivateKey.from_private_bytes(r.randbytes(32))
            public = self.k.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw).hex()
            self.o = {"keytype": "ed25519", "scheme": "ed25519", "keyval": {"public": public}}
        else:
            self.k = ec.derive_private_key(r.randrange(1, 1 << 250), ec.SECP256R1())
            public = self.k.public_key().public_bytes(serialization.Encoding.PEM, serialization.PublicFormat.SubjectPublicKeyInfo).decode()
            self.o = {"keytype": "ecdsa", "scheme": "ecdsa-sha2-nistp256", "keyval": {"public": public}}
        self.name()

    def name(self):
        self.id = hashlib.sha256(encode_canonical(self.o).encode()).hexdigest()

    def twin(self):
        t = copy.copy(self)
        t.o = {**self.o, "x-twin": 1}
        t.name()
        return t

    def sign(self, data):
        return (self.k.sign(data) if isinstance(self.k, ed25519.Ed25519PrivateKey) else self.k.sign(data, ec.ECDSA(SHA256()))).hex()


class Role:
    def __init__(self, keys, threshold):
        self.keys, self.threshold = keys, threshold

    def dict(self):
        return {"keyids": [k.id for k in self.keys], "threshold": self.threshold}


class Repo:
    def __init__(self, r):
        self.r, self.files, self.now = r, {}, set()
        self.pool = [Key(r, r.choice(["ed25519", "ed25519", "ecdsa"])) for _ in range(6)]
        self.roles = {n: self.role() for n in ("root", "timestamp", "snapshot", "targets")}
        self.version = {"root": 0, "timestamp": 1, "snapshot": 1, "targets": 1}
        self.consistent = r.random() < 0.8
        self.children, self.texts, self.why = {}, {}, {}
        self.root()

    def role(self):
        n = self.r.randint(1, 3)
        return Role(self.r.sample(self.pool, n), self.r.randint(1, n))

    def strange(self, name, p=0.02):
        if self.r.random() < p:
            self.now.add(name)
            return True
        return False

    def expires(self):
        if self.strange("expired", 0.02):
            return stamp(NOW - self.r.choice([0, 1, 1000]))
        return stamp(NOW + self.r.choice([1, 1000, 10**8]))

    def signed(self, body, roles):
        r = self.r
        if self.strange("spec", 0.01):
            body["spec_version"] = r.choice(["2.0.0", "0.9", "1.99.99", "", "1.x"])
        if self.strange("spec-text", 0.003):
            body["spec_version"] = "1"
        if self.strange("type", 0.01):
            body["_type"] = r.choice(["root", "timestamp", "snapshot", "targets", "Root"])
        if self.strange("extra", 0.05):
            body["x-" + r.choice(["a", "\u00fc", "q\"\\", "\n\u0001", "\U0001f600"])] = r.choice([None, True, [1, {"b": "\u2028", "a": []}], "z\"\\/\t", {"~": 0, "Z": -5}])
        if self.strange("field", 0.02):
            f = r.choice(sorted(body))
            if r.random() < 0.4:
                del body[f]
            else:
                body[f] = r.choice([None, 0, -1, "", [], {}, "x", True, 1 << 60])
        if self.strange("float", 0.005):
            body["x-f"] = 1.5
        try:
            data = encode_canonical(body).encode()
        except Exception:
            data = json.dumps(body).encode()
        sigs = []
        for role in roles:
            signers = list(role.keys)
            r.shuffle(signers)
            if self.strange("too-few", 0.04):
                signers = signers[: role.threshold - 1]
            else:
                signers = signers[: r.randint(role.threshold, max(role.threshold, len(signers)))]
            for k in signers:
                if any(s["keyid"] == k.id for s in sigs) and not self.strange("sig-twice", 0.02):
                    continue
                sig = k.sign(data)
                if self.strange("bad-sig", 0.02):
                    sig = r.choice([sig[:-2] + "00", "", "zz", sig[:-1], sig.upper(), sig + "00"])
                sigs.append({"keyid": k.id, "sig": sig})
        if self.strange("stranger", 0.05):
            k = Key(r, "ed25519")
            sigs.insert(0, {"keyid": k.id, "sig": k.sign(data)})
        doc = {"signatures": sigs, "signed": body}
        text = json.dumps(doc, ensure_ascii=r.random() < 0.5, indent=r.choice([None, 1]), sort_keys=r.random() < 0.5)
        if self.strange("json-twice", 0.004):
            text = text[:-1] + ', "signatures": ' + json.dumps(sigs) + "}"
        if self.strange("cut", 0.01):
            text = text[: r.randrange(len(text))]
        return text

    def head(self, kind, version):
        return {"_type": kind, "spec_version": self.r.choice(["1.0.31", "1.0.0", "1.0.37"]), "version": version, "expires": self.expires()}

    def keymap(self, roles):
        out = {k.id: k.o for role in roles for k in role.keys}
        if out and self.strange("wrong-keyid", 0.004):
            victim = self.r.choice(sorted(out))
            out = {("ab" * 32 if i == victim else i): o for i, o in out.items()}
        return out

    def root(self):
        r, old = self.r, self.roles["root"]
        self.now = set()
        if self.version["root"]:
            for n in self.roles:
                if r.random() < 0.3:
                    self.roles[n] = self.role()
        if self.strange("same-key-twice", 0.01):
            k = r.choice(self.pool)
            self.roles[r.choice(["root", "timestamp", "snapshot", "targets"])] = Role([k, k.twin()], 2)
        self.version["root"] += 1
        v = self.version["root"]
        body = self.head("root", v + (r.choice([-1, 1]) if v > 1 and self.strange("root-version", 0.03) else 0))
        body["consistent_snapshot"] = self.consistent
        body["keys"] = self.keymap(self.roles.values())
        body["roles"] = {n: x.dict() for n, x in self.roles.items()}
        if self.strange("role-field", 0.01):
            body["roles"][r.choice(sorted(body["roles"]))]["threshold"] = r.choice([0, -1, 9, "1", 1.0])
        if self.strange("keyid-twice", 0.01):
            ids = body["roles"][r.choice(sorted(body["roles"]))]["keyids"]
            ids.append(ids[0])
        self.why["root", v] = self.now
        self.files[f"{v}.root.json"] = self.signed(body, [old, self.roles["root"]] if old is not self.roles["root"] else [old])

    def put(self, name, version, text):
        self.files[f"{version}.{name}.json" if self.consistent else f"{name}.json"] = text

    def target_map(self, names):
        out = {}
        for n in names:
            t = {"length": self.r.randint(0, 99), "hashes": {self.r.choice(["sha256"] * 3 + ["sha512"]): None}}
            for h in t["hashes"]:
                t["hashes"][h] = hashlib.new(h, n.encode()).hexdigest()
            if self.r.random() < 0.3:
                t["custom"] = {"a": 1}
            out[n] = t
        return out

    PATHS = ["a", "a/b", "a/b/c", "x.tgz", "a/x.tgz", "\u00fc/1", "b", "b/q?", "long/er/path.zpk"]
    PATTERNS = ["*", "a/*", "a/b/*", "*.tgz", "a", "a/?", "*/x.tgz", "?", "b/*", "*/*", "\u00fc/*", "long/*/*.zpk", "", "a/**"]

    def targets_body(self, version, depth):
        r = self.r
        body = self.head("targets", version)
        body["targets"] = self.target_map(r.sample(self.PATHS, r.randint(0, 3)))
        if depth < 3 and r.random() < 0.7:
            roles, all_roles = [], []
            for name in r.sample(["one", "two", "three", "clock", "a/b", "\u00fc"], r.randint(0, 3)):
                if name not in self.children:
                    self.children[name] = [self.role(), 1 + max([0] + [n for (k, n) in self.texts if k == name]), None]
                role = self.children[name][0] if r.random() < 0.9 else self.role()
                all_roles.append(role)
                d = {"name": name, **role.dict(), "terminating": r.random() < 0.3}
                if r.random() < 0.75:
                    d["paths"] = r.sample(self.PATTERNS, r.randint(0, 3))
                else:
                    d["path_hash_prefixes"] = [("%x" % r.randrange(16)) for _ in range(r.randint(1, 8))]
                if self.strange("both-paths", 0.01):
                    d["paths"], d["path_hash_prefixes"] = ["*"], ["0"]
                roles.append(d)
            if roles and self.strange("role-twice", 0.01):
                roles.append(copy.deepcopy(roles[0]))
            body["delegations"] = {"keys": self.keymap(all_roles), "roles": roles}
        return body

    def meta(self, version, text):
        r, m = self.r, {"version": version}
        if r.random() < 0.6:
            data = text.encode()
            m["hashes"] = {"sha256": hashlib.sha256(data).hexdigest()}
            m["length"] = len(data)
            if self.strange("meta-hash", 0.02):
                m["hashes"]["sha256"] = "00" * 32
            if self.strange("meta-length", 0.02):
                m["length"] += r.choice([-1, 1])
            if self.strange("meta-sha512", 0.02):
                m["hashes"]["sha512"] = hashlib.sha512(data + b"x" * r.randint(0, 1)).hexdigest()
        if self.strange("meta-version", 0.03):
            m["version"] += r.choice([-1, 1])
        return m

    def once(self, name, version, make):
        """What was published under one version stays what it is."""
        k = (name, version)
        if k not in self.texts:
            self.now = self.why[k] = set()
            self.texts[k] = make()
        self.put(urllib.parse.quote(name, ""), version, self.texts[k])
        return self.texts[k]

    def publish(self):
        r, v = self.r, self.version
        rotated = r.random() < 0.25
        if rotated:
            self.root()
        for n in ("timestamp", "snapshot", "targets"):
            v[n] = max(1, v[n] + (r.choice([-1, -2]) if self.strange("back", 0.04) else r.choice([1, 1, 1, 5] if rotated else [0, 1, 1, 1, 5])))
        t = self.once("targets", v["targets"], lambda: self.signed(self.targets_body(v["targets"], 0), [self.roles["targets"]]))
        snapshot_odd = self.now = set()
        listed = {"targets.json": self.meta(v["targets"], t)}
        for name in list(self.children):
            c = self.children[name]
            if c[2] is None or r.random() < 0.4:
                c[1] = max(1, c[1] + (-1 if self.strange("child-back", 0.03) else 2))
                c[2] = self.once(name, c[1], lambda: self.signed(self.targets_body(c[1], 2), [c[0]]))
            if self.strange("dropped", 0.02):
                del self.children[name]
                continue
            self.now = snapshot_odd
            listed[name + ".json"] = self.meta(c[1], c[2])

        def snapshot():
            body = self.head("snapshot", v["snapshot"])
            body["meta"] = listed
            self.now |= snapshot_odd
            return self.signed(body, [self.roles["snapshot"]])

        s = self.once("snapshot", v["snapshot"], snapshot)

        def timestamp():
            body = self.head("timestamp", v["timestamp"])
            body["meta"] = {"snapshot.json": self.meta(v["snapshot"], s)}
            return self.signed(body, [self.roles["timestamp"]])

        k = ("timestamp", v["timestamp"])
        if k not in self.texts:
            self.now = self.why[k] = set()
            self.texts[k] = timestamp()
        self.files["timestamp.json"] = self.texts[k]


def odd(repo):
    """What is odd in the files that are there now, as role:oddity."""
    out = set()
    for (name, version), why in repo.why.items():
        on = name == "root" or version == (repo.version[name] if name in repo.version else repo.children.get(name, [0, 0])[1])
        if on:
            out |= {(name if name in repo.version else "delegated") + ":" + w for w in why}
    return out


class Fetch(FetcherInterface):
    files = {}

    def _fetch(self, url):
        name = url[len("http://x/"):]
        if name not in self.files:
            raise exceptions.DownloadHTTPError("no", 404)
        return iter([self.files[name].encode()])


def forget(u, directory):
    """5.3.11, which python-tuf leaves out: new timestamp or snapshot keys end the trust in the old files."""
    t = u._trusted_set
    inner = t.update_root

    def update_root(data):
        before = t.root
        after = inner(data)
        if any(set(before.roles[n].keyids) != set(after.roles[n].keyids) for n in ("timestamp", "snapshot")):
            for n in ("timestamp", "snapshot"):
                with contextlib.suppress(FileNotFoundError):
                    os.remove(os.path.join(directory, n + ".json"))
        return after

    t.update_root = update_root


def python(directory, root, files, now, find):
    f = Fetch()
    f.files = files
    try:
        u = Updater(directory, "http://x/", fetcher=f, bootstrap=root)
        forget(u, directory)
        u._trusted_set.reference_time = datetime.datetime.fromtimestamp(now, datetime.timezone.utc)
        u.refresh()
        t = u._trusted_set
        out = f"ok {t.root.version}.{t.timestamp.version}.{t.snapshot.version}.{t.targets.version}"
    except Exception as e:
        return f"no {type(e).__name__}: {str(e)[:90]} / {e.__cause__!r:.90}", False
    for p in find:
        try:
            i = u.get_targetinfo(p)
            out += f" {i.length}" if i else " TargetNotFound"
        except Exception as e:
            out += " refused"
    return out, True


def ask(judge, o):
    judge.stdin.write(json.dumps(o) + "\n")
    judge.stdin.flush()
    return judge.stdout.readline().strip()


CHARS = ["a", "B", "0", " ", "/", "\"", "\\", "\n", "\t", "\0", "\x1f", "\x7f", "\x80", "\u00fc", "\u2028", "\uffff", "\ue000", "\U0001f600", "\U0010ffff"]


def value(r, depth=0):
    k = r.random()
    if depth < 5 and k < 0.3:
        return {word(r): value(r, depth + 1) for _ in range(r.randint(0, 5))}
    if depth < 5 and k < 0.5:
        return [value(r, depth + 1) for _ in range(r.randint(0, 4))]
    return r.choice([None, True, False, 0, -1, r.randint(-(1 << 63), (1 << 63) - 1), word(r), word(r), word(r)])


def word(r):
    return "".join(r.choice(CHARS) for _ in range(r.randint(0, 6)))


def canonical(r, judge):
    v = value(r)
    text = json.dumps(v, ensure_ascii=r.random() < 0.5, indent=r.choice([None, 0, 3]))
    return ask(judge, {"canonical": text}), encode_canonical(v).encode().hex(), text


def pattern(r, judge):
    p = "".join(r.choice("ab/**??\u00fc") for _ in range(r.randint(0, 8)))
    t = "".join(r.choice("aab/\u00fc\U0001f600") for _ in range(r.randint(0, 8)))
    if r.random() < 0.7:
        # Likely to match: each wildcard becomes something it stands for.
        t = "".join(("".join(r.choice("ab\u00fc") for _ in range(r.randint(0, 3))) if c == "*" else r.choice("ab\u00fc") if c == "?" else c) for c in p)
    want = DelegatedRole._is_target_in_pathpattern(t, p)
    return ask(judge, {"pattern": p, "path": t}), str(want).lower(), repr((p, t))


def fix(h):
    h[148:156] = b" " * 8
    h[148:156] = b"%06o\0 " % sum(h)


def archive(r, judge):
    f = io.BytesIO()
    t = tarfile.open(fileobj=f, mode="w", format=tarfile.USTAR_FORMAT, encoding="utf-8")
    kind = {b"0": "file", b"2": "link", b"5": "dir"}
    for i in range(r.randint(0, 5)):
        name = "/".join("".join(r.choice("abc.\u00fc-") for _ in range(r.randint(1, 60))) + "x" for _ in range(r.randint(1, 4)))
        m = tarfile.TarInfo(name)
        m.type, m.mode = r.choice([b"0", b"0", b"2", b"5"]), r.choice([0o644, 0o755, 0o777, 0])
        data = r.randbytes(r.choice([0, 1, 511, 512, 513, 1500])) if m.type == b"0" else b""
        m.size = len(data)
        if m.type == b"2":
            m.linkname = "../" * r.randint(0, name.count("/")) + r.choice(["y", "y/z", "\u00fc"])
        try:
            t.addfile(m, io.BytesIO(data))
        except ValueError:
            pass  # a name that ustar cannot hold
    t.close()
    raw = bytearray(f.getvalue())
    # tarfile fills the last record, and gives plain files device numbers; zpkg's rules have neither.
    end = t.offset
    at, heads = 0, []
    while at < end and any(raw[at:at + 512]):
        heads.append(at)
        raw[at + 329:at + 345] = bytes(16)
        h = raw[at:at + 512]
        fix(h)
        raw[at:at + 512] = h
        at += 512 + (int(h[124:135], 8) + 511) // 512 * 512
    raw = raw[:at + 1024]
    clean = r.random() < 0.3
    if not clean:
        for _ in range(r.randint(1, 3)):
            what = r.random()
            if not raw:
                break
            if what < 0.75 and heads:
                at = r.choice(heads)
                h = raw[at:at + 512]
                field = r.choice([(0, 100), (100, 8), (108, 8), (124, 12), (136, 12), (148, 8), (156, 1), (157, 100), (257, 8), (265, 32), (329, 16), (345, 155), (500, 12)])
                i = field[0] + r.randrange(field[1])
                h[i:i + 1] = bytes([r.choice([0, 32, 47, 46, 48, 49, 55, 56, 92, 128, 255, r.randrange(256)])])
                if r.random() < 0.9:
                    fix(h)
                raw[at:at + 512] = h
            elif what < 0.9:
                i = r.randrange(len(raw))
                raw[i] = r.randrange(256)
            else:
                raw = raw[:r.randrange(len(raw))]
    ours = ask(judge, {"tar": raw.hex()})
    try:
        theirs = ""
        with tarfile.open(fileobj=io.BytesIO(bytes(raw)), mode="r:", encoding="utf-8", errors="surrogateescape", ignore_zeros=False) as t:
            for m in t:
                data = t.extractfile(m).read() if m.type == b"0" else b""
                name, link = (x.encode("utf-8", "surrogateescape").hex() for x in (m.name, m.linkname))
                theirs += f"{name} {kind.get(m.type, m.type)} {m.mode:o} {m.size} {link} {hashlib.sha256(data).hexdigest()} "
    except (tarfile.TarError, ValueError, UnicodeError, EOFError, OverflowError) as e:
        theirs = f"no {e}"
    if ours.startswith("no") and not clean:
        return "no", "no", ""
    return ours, theirs.strip(), raw.hex()


def image(r, judge):
    with tempfile.TemporaryDirectory(dir="/dev/shm") as d:
        tree, img = os.path.join(d, "t"), os.path.join(d, "i")
        os.mkdir(tree)
        dirs, want = [""], {}
        for i in range(r.randint(1, 12)):
            dirs.append(os.path.join(r.choice(dirs), f"d{i}" + "x" * r.choice([0, 1, 100])))
            os.mkdir(os.path.join(tree, dirs[-1]))
        block = r.choice([1024, 2048, 4096])
        for i in range(r.choice([3, 30, 300])):
            p = os.path.join(r.choice(dirs), f"f{i}" + "y" * r.choice([0, 3, 200]))
            size = r.choice([0, 1, block, block + 1, 12 * block, 13 * block + 5, r.randrange(300_000)]) if i < 12 else r.randrange(99)
            with open(os.path.join(tree, p), "wb") as f:
                while f.tell() < size:
                    if r.random() < 0.3:
                        f.seek(min(size - 1, f.tell() + r.choice([block, 7 * block])))
                        f.write(b"e")
                    else:
                        f.write(r.randbytes(min(size - f.tell(), r.choice([block, 5 * block]))))
            with open(os.path.join(tree, p), "rb") as f:
                data = f.read()
            want[p] = f"{len(data)}:{hashlib.sha256(data).hexdigest()}"
        for i in range(r.randint(0, 30)):  # holes among the names
            p = r.choice(sorted(p for p in want if want[p] != "NotFound") or [None])
            if p is None:
                break
            os.unlink(os.path.join(tree, p))
            want[p] = "NotFound"
        kind = r.choice(["ext2", "ext3", "ext4"])
        subprocess.run(["mke2fs", "-q", "-t", kind, "-b", str(block), "-I", r.choice(["128", "256"]), "-N", "2048", "-O", r.choice(["^dir_index", "dir_index"]), "-d", tree, img, "24M"], check=True, stderr=subprocess.DEVNULL)
        subprocess.run(["e2fsck", "-fyD", img], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        paths = sorted(want)
        return ask(judge, {"image": img, "paths": paths}), " ".join(want[p] for p in paths), f"{kind} {block}"


def simple(judge, end, seed, what):
    first, bad, refused = seed, 0, 0
    while time.time() < end and bad < 5:
        ours, theirs, shown = what(random.Random(seed), judge)
        refused += ours == "no"
        if ours != theirs:
            bad += 1
            print(f"DIFFER seed {seed}\n  zpkg:   {ours[:300]}\n  theirs: {theirs[:300]}\n  {shown[:300]}")
        seed += 1
    print(f"{seed - first} from seed {first}; {refused} refused by zpkg; {bad} differences")
    return int(bad != 0)


def main():
    judge = subprocess.Popen([sys.argv[1]], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, encoding="utf-8")
    end, seed = time.time() + float(sys.argv[2]), int(sys.argv[3]) if len(sys.argv) > 3 else 1
    what = sys.argv[4] if len(sys.argv) > 4 else "tuf"
    if what != "tuf":
        return simple(judge, end, seed, {"canonical": canonical, "pattern": pattern, "tar": archive, "image": image}[what])
    same, differ, examples = collections.Counter(), collections.Counter(), {}
    bad = 0

    def tell(o):
        judge.stdin.write(json.dumps(o) + "\n")
        judge.stdin.flush()

    while time.time() < end:
        r = random.Random(seed)
        repo = Repo(r)
        root = repo.files["1.root.json"]
        with tempfile.TemporaryDirectory(dir="/dev/shm") as d:
            tell({"new": True, "root": root})
            first = True
            for step in range(12):
                repo.publish()
                now = NOW + r.choice([0, 0, 0, 2])
                theirs, _ = python(d, root.encode() if first else None, repo.files, now, repo.PATHS)
                first = first and not os.path.lexists(os.path.join(d, "root.json"))
                tell({"now": now, "files": repo.files, "find": repo.PATHS})
                ours = judge.stdout.readline().strip()
                a, b = ours.split(" "), theirs.split(" ")
                if os.environ.get("DUMP") == str(seed):
                    print(step, ours, "|", theirs, "|", " ".join(sorted(odd(repo))))
                if a[0] == b[0] == "no":
                    same["both refused"] += 1
                    # What each had taken before it refused may differ, and so all that follows.
                    if {w.split(":")[1] for w in odd(repo)} & set(STRICTER):
                        break
                    continue
                norm = lambda x: [w if w.isdigit() or "." in w or w == "ok" else "none" for w in x]
                if a[0] == b[0] == "ok" and norm(a) == norm(b):
                    same["both took it, same versions and targets"] += 1
                    continue
                # Never a target that python-tuf does not find, nor "not found" for one that it does.
                worse = a[0] == "ok" and (b[0] == "no" or any(x != y and (x.isdigit() or (x == "TargetNotFound" and y.isdigit())) for x, y in zip(a[2:], b[2:])))
                wrong = odd(repo)
                kinds = " ".join(sorted(wrong)) or "(nothing odd)"
                kind = f"{'zpkg took it' if b[0] == 'no' else 'zpkg refused' if a[0] == 'no' else 'other targets'}: {kinds}"
                if worse or not ({w.split(':')[1] for w in wrong} & set(STRICTER)):
                    bad += 1
                    examples.setdefault(kind, f"seed {seed} step {step}\n    zpkg:   {ours}\n    python: {theirs}")
                differ[kind] += 1
                if os.environ.get("DUMP") == str(seed):
                    print(json.dumps(repo.files, indent=1).replace("\\n", "\n"), root)
                break
        seed += 1
    for k, n in same.most_common():
        print(f"{n:8} {k}")
    for k, n in differ.most_common(40):
        print(f"{n:8} DIFFER {k}")
        if k in examples:
            print("    " + examples[k])
    print(f"seeds to {seed - 1}; {sum(differ.values())} differences, {bad} not expected")
    return 1 if bad else 0


sys.exit(main())
