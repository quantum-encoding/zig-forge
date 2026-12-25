#!/usr/bin/env python3
"""Edit header metadata at random, with correct checksums, and compare with libcryptsetup.

    python3 -I tools/differential.py <empty work dir> <luks-answer> [--seconds N] [--seed N]

Needs cryptsetup and libcryptsetup >= 2.4; no root, no device mapper. For every image both sides
say whether it loads and, when the costs are small, which slot the passphrase opens and what the
volume key is. Refusing more than libcryptsetup is allowed when a rule in STRICTER explains it;
accepting more, or another slot or key, never is. Exit 1 on any difference. Every case writes an
image: work on a tmpfs.
"""
import argparse
import base64
import collections
import ctypes
import hashlib
import json
import os
import random
import struct
import subprocess
import sys
import time

PASS = b"correct"  # no space: the answer program splits on them
HDR = 0x4000
BIG = [0, 1, 2, 7, 31, 32, 33, 511, 512, 513, 4095, 4096, 4097, 16384, 32768, 163840, 524288,
       2**31 - 1, 2**31, 2**32 - 1, 2**32, 2**63 - 1, 2**63, 2**64 - 512, 2**64 - 1, 2**64]
NAMES = ["0", "1", "2", "5", "31", "32", "00", "01", "-1", "", "x", "4294967296"]
WORDS = ["luks2", "luks1", "raw", "crypt", "linear", "pbkdf2", "argon2i", "argon2id", "argon2d", "sha1",
         "sha256", "sha512", "SHA256", "md5", "aes-xts-plain64", "aes-xts-plain", "aes-cbc-essiv:sha256",
         "cipher_null-ecb", "dynamic", "backup-final", "backup-previous", "", "luks2-keyring", "journal"]


def copy_of(v):
    return json.loads(json.dumps(v))


def nodes(v, path=()):
    yield path, v
    if isinstance(v, dict):
        for k in v:
            yield from nodes(v[k], path + (k,))
    elif isinstance(v, list):
        for i, x in enumerate(v):
            yield from nodes(x, path + (i,))


def value(r, old):
    pick = r.random()
    if isinstance(old, str) and (old.isdigit() or old == "dynamic") and pick < .7:
        near = int(old) if old != "dynamic" else 0
        n = r.choice(BIG) if r.random() < .6 else max(0, near + r.choice([-4096, -512, -1, 1, 512, 4096]))
        return r.choice([str(n)] * 5 + ["0%d" % n, "dynamic", "+%d" % n, " %d" % n, "%d " % n])
    if isinstance(old, int) and not isinstance(old, bool) and pick < .8:
        return r.choice(BIG + [old + 1, old - 1, -1, 32, 64, 48, 4000])
    if isinstance(old, str) and pick < .7:
        return r.choice(WORDS + NAMES)
    return r.choice([None, True, 0, 1.5, "", "0", [], {}, ["0"], {"0": {}}])


def edit(r, tree):
    """One blind change anywhere."""
    everything = list(nodes(tree))[1:]
    path, old = r.choice(everything)
    where, name = tree, path[-1]
    for p in path[:-1]:
        where = where[p]
    what = r.randrange(9)
    if what <= 2:
        where[name] = value(r, old)
    elif what == 3:
        del where[name]
    elif what == 4 and isinstance(where, dict):  # rename
        where[r.choice(NAMES + WORDS)] = where.pop(name)
    elif what == 5 and isinstance(where, dict):  # a copy under another name
        where[r.choice(NAMES[:5])] = copy_of(old)
    elif what == 6:  # references
        refs = r.choice([v for _, v in everything if isinstance(v, list)])
        if r.random() < .6 or not refs:
            refs.append(r.choice(NAMES[:6]))
        else:
            refs.pop(r.randrange(len(refs)))
    elif what == 7 and isinstance(where, dict):  # another order: "first" matters
        items = list(where.items())
        r.shuffle(items)
        where.clear()
        where.update(items)
    else:
        other_path, other = r.choice(everything)
        if len(other_path) == len(path):
            where[name] = copy_of(other)


def consistent(r, tree):
    """A larger change that keeps most rules, to get past the first check."""
    slots = tree["keyslots"]
    what = r.randrange(6)
    if what == 0:  # a second digest, sharing segments or slots
        d = copy_of(tree["digests"]["0"])
        d["keyslots"] = [k for k in slots if r.random() < .5]
        if r.random() < .8:
            tree["digests"]["0"]["keyslots"] = [k for k in slots if k not in d["keyslots"]]
        if r.random() < .4:
            d["segments"] = []
        tree["digests"]["1"] = d
        if r.random() < .5:
            tree["digests"] = dict(reversed(list(tree["digests"].items())))
    elif what == 1:  # a second segment
        s = copy_of(tree["segments"]["0"])
        s["offset"] = str(int(s["offset"]) + r.choice([0, 512, 4096, 8192]))
        if r.random() < .5:
            tree["segments"]["0"]["size"] = r.choice(["4096", "8192", "512"])
        if r.random() < .3:
            s["flags"] = [r.choice(["backup-final", "backup-x", "other"])]
        tree["segments"]["1"] = s
        if r.random() < .7:
            tree["digests"]["0"]["segments"].append("1")
    elif what == 2:
        r.choice(list(slots.values()))["priority"] = r.choice([0, 1, 2, 2, 3])
    elif what == 3:  # areas of two slots trade places
        a, b = r.sample(list(slots.values()), 2)
        a["area"]["offset"], b["area"]["offset"] = b["area"]["offset"], a["area"]["offset"]
    elif what == 4:
        tree["config"][r.choice(["flags", "requirements"])] = r.choice(
            [[], ["x"], [1], {}, {"mandatory": []}, {"mandatory": ["x"]}, {"mandatory": "x"}])
    else:
        tree["tokens"][r.choice(NAMES[:6])] = {
            "type": r.choice(["x", "luks2-keyring"]), "keyslots": r.sample(["0", "1", "2"], r.randrange(3))}


def text_edit(r, text):
    """Things a JSON writer would never produce."""
    what = r.randrange(7)
    i = r.randrange(len(text))
    if what == 0:
        return text + r.choice([" ", "\n", "}", "x", "{}", "\0x", "/**/"])
    if what == 1:
        return r.choice([" ", "\n", "[", "\ufeff"]) + text
    if what == 2:  # a repeated name
        at = text.index(',"', 1)
        return text[:at] + ',"config":{}' + text[at:]
    if what == 3:
        return text[:i] + r.choice('0123456789"{}[]:,-e.\\ ntf') + text[i + 1:]
    if what == 4:
        return text.replace('"type"', '"\\u0074ype"', 1)
    if what == 5:
        return text[:i] + text[i + r.randrange(1, 9):]
    return text.replace(":", " : ", r.randrange(4))


def header(r, seq, copy, text):
    h = bytearray(4096)
    h[0:6] = b"SKUL\xba\xbe" if copy else b"LUKS\xba\xbe"
    struct.pack_into(">HQQ", h, 6, 2, HDR, seq)
    h[72:78] = b"sha256"
    h[168:204] = b"01234567-89ab-4cde-8f01-23456789abcd"
    struct.pack_into(">Q", h, 256, copy * HDR)
    if r.random() < .03:
        h[r.choice([0, 5, 7, 8, 14, 23, 72, 73, 79, 103, 208, 263])] ^= 1 << r.randrange(8)
    area = text.encode()[: HDR - 4096].ljust(HDR - 4096, b"\0")
    h[448:480] = hashlib.sha256(bytes(h) + area).digest()
    if r.random() < .02:
        h[450] ^= 1
    return bytes(h) + area


def repeated(text):
    seen = []

    def hook(pairs):
        seen.append(len(pairs) != len({k for k, _ in pairs}))
        return dict(pairs)
    json.loads(text, object_pairs_hook=hook)
    return any(seen)


def bad_base64(t):
    """Not exactly what an encoder writes, or a digest salt that is not 32 bytes. libcryptsetup
    finds the first out when it uses the field, not when it loads the header."""
    fields = [k["kdf"].get("salt") for k in t["keyslots"].values()]
    fields += [d.get(f) for d in t["digests"].values() for f in ("salt", "digest")]
    for s in fields:
        try:
            raw = base64.b64decode(s, validate=True)
            if len(raw) > 64 or base64.b64encode(raw).decode() != s:
                return True
        except (ValueError, TypeError):
            return True
    return any(len(base64.b64decode(d["salt"])) != 32 for d in t["digests"].values() if d["type"] == "pbkdf2")


def odd_digest(d):
    try:
        return len(base64.b64decode(d["digest"])) not in (20, hashlib.new(d["hash"]).digest_size)
    except (KeyError, TypeError, ValueError):
        return True


def u32(v):
    return isinstance(v, int) and not isinstance(v, bool) and 0 <= v < 2**32


def name_ok(k):
    return k.isdigit() and str(int(k)) == k and int(k) < 32


# Rules this library adds on purpose: do they explain refusing what libcryptsetup loads?
STRICTER = {
    "names are 0..31 without leading zeros": lambda t: not all(
        name_ok(k) for s in ("keyslots", "tokens", "digests", "segments") for k in t[s]),
    "a priority is 0, 1 or 2": lambda t: any(type(s.get("priority", 1)) is not int or s.get("priority", 1) not in (0, 1, 2) for s in t["keyslots"].values()),
    "sizes in config are plain decimal": lambda t: not all(t["config"][k].isdigit() for k in ("json_size", "keyslots_size")),
    "salts and digests are canonical base64, digest salts 32 bytes": bad_base64,
    "key slot numbers are unsigned 32-bit": lambda t: not all(
        u32(n) for s in t["keyslots"].values() for n in [s.get("key_size"), s["area"].get("key_size"), s["af"].get("stripes")]
        + [s["kdf"][k] for k in ("iterations", "time", "memory", "cpus") if k in s["kdf"]]),
    "a digest has a cost and the length of its hash": lambda t: any(
        d["type"] == "pbkdf2" and (not u32(d.get("iterations")) or odd_digest(d)) for d in t["digests"].values()),
    "every slot belongs to exactly one digest": lambda t: any(
        sum(k in d["keyslots"] for d in t["digests"].values()) != 1 for k in t["keyslots"]),
    "slot areas are whole sectors and large enough": lambda t: any(
        int(s["area"]["offset"]) % 512 or int(s["area"]["size"]) % 512 or int(s["area"]["size"]) < s["key_size"] * 4000
        for s in t["keyslots"].values()),
}


def explain(text):
    try:
        tree = json.loads(text)
        if repeated(text):
            return "a repeated name"
    except ValueError:
        return "not RFC 8259 JSON"
    for name, rule in STRICTER.items():
        try:
            if rule(tree):
                return name
        except (KeyError, TypeError, AttributeError, ValueError):
            pass
    return None


def unusable_slot(text):
    """A slot libcryptsetup opens and this library does not: it ignores the stripe count, and
    knows more ciphers and spellings of hash names."""
    hashes = {"sha1", "sha224", "sha256", "sha384", "sha512"}
    try:
        slots = [s for s in json.loads(text)["keyslots"].values() if s["type"] == "luks2"]
        return any(s["af"]["stripes"] != 4000 or s["area"]["encryption"] != "aes-xts-plain64"
                   or not {s["af"]["hash"], s["kdf"].get("hash", "sha256")} <= hashes for s in slots)
    except (KeyError, TypeError, AttributeError, ValueError):
        return False  # a copy that both refuse


def odd_hash_name(image):
    """OpenSSL takes "Sha256" for the header checksum too."""
    names = [image[at + 72 : at + 104].split(b"\0")[0] for at in (0, HDR)]
    return "a checksum hash has its exact name" if any(n != b"sha256" for n in names) else None


def cheap(text):
    """Whether both may be asked to unlock: libcryptsetup obeys any cost."""
    try:
        t = json.loads(text)
        top = {"iterations": 5000, "time": 8, "memory": 4096, "cpus": 4}
        costs = [s["kdf"] for s in t["keyslots"].values()] + list(t["digests"].values())
        sizes = [n for s in t["keyslots"].values() for n in (s["key_size"], s["area"]["key_size"])]
        if not all(type(n) is int and 0 <= n <= 4096 for n in sizes):
            return False
        # libcryptsetup reads -1 as 2^32 - 1.
        return all(type(c.get(k, 0)) is int and 0 <= c.get(k, 0) <= n for c in costs for k, n in top.items())
    except (KeyError, TypeError, AttributeError, ValueError):
        return False


class Theirs:
    def __init__(self):
        l = self.l = ctypes.CDLL("libcryptsetup.so.12")
        l.crypt_get_data_offset.restype = ctypes.c_uint64
        l.crypt_metadata_locking(None, 0)  # /run belongs to root; this also turns auto-repair off
        callback = ctypes.CFUNCTYPE(None, ctypes.c_int, ctypes.c_char_p, ctypes.c_void_p)
        self.quiet = callback(lambda *_: None)
        l.crypt_set_log_callback(None, self.quiet, None)

    def ask(self, path, unlock):
        l, cd = self.l, ctypes.c_void_p()
        if l.crypt_init(ctypes.byref(cd), path.encode()) < 0:
            raise RuntimeError("crypt_init")
        try:
            if l.crypt_load(cd, b"LUKS2", None) < 0:
                return None
            offset = l.crypt_get_data_offset(cd) * 512
            if not unlock:
                return offset, -1, None
            key, size = ctypes.create_string_buffer(512), ctypes.c_size_t(512)
            slot = l.crypt_volume_key_get(cd, -1, key, ctypes.byref(size), PASS, ctypes.c_size_t(len(PASS)))
            return offset, slot, key.raw[: size.value].hex() if slot >= 0 else None
        finally:
            l.crypt_free(cd)


def base_images(work):
    """Volumes made by cryptsetup with three slots, two of which PASS opens."""
    out = []
    p, o = os.path.join(work, "p"), os.path.join(work, "o")
    for path, content in ((p, PASS), (o, b"other")):
        with open(path, "wb") as f:
            f.write(content)

    def cs(*a):
        subprocess.run(["cryptsetup", "-q", "--disable-locks", *a], check=True, stderr=subprocess.DEVNULL)
    cost = ["--pbkdf", "pbkdf2", "--pbkdf-force-iterations", "1000"]
    argon = ["--pbkdf", "argon2id", "--pbkdf-memory", "64", "--pbkdf-parallel", "1", "--pbkdf-force-iterations", "4"]
    for opts in (["--key-size", "256"], ["--key-size", "512", "--sector-size", "4096"]):
        path = os.path.join(work, "base")
        with open(path, "wb") as f:
            f.truncate(4 << 20)
        cs("luksFormat", "--type", "luks2", "--luks2-metadata-size", "16k", "--luks2-keyslots-size", "1m",
           "--offset", "4096", *opts, *cost, path, p)
        cs("luksAddKey", *cost, "--key-file", p, path, o)
        cs("luksAddKey", *argon, "--key-file", p, path, p)
        with open(path, "rb") as f:
            out.append(f.read((2 << 20) + 65536))
    return out


def judge(line, them, unlock, texts, image, count):
    """What is wrong with this pair of answers, or None."""
    if line[0] == "refused":
        if them is None:
            count["both refuse"] += 1
            return None
        why = explain(texts[0]) or explain(texts[1]) or odd_hash_name(image)
        count[f"stricter: {why}"] += 1
        return None if why else "refused here, loaded there"
    if them is None:
        return "loaded here, refused there"
    count["both load"] += 1
    if (texts[0] != texts[1] and (explain(texts[0]) or explain(texts[1]))) or odd_hash_name(image):
        count["different copies, one of them refused here"] += 1
        return None
    offset, slot, key = them
    if line[3] != "-" and int(line[3]) != offset:
        return f"data offset {offset} there"
    if not unlock or line[3] == "-":  # no data segment this library reads
        return None
    if line[5] == "-":
        if slot < 0:
            count["neither unlocks"] += 1
            return None
        count[f"unlocks there, here {line[4]}"] += 1
        return None if line[4] in ("UnsupportedRequirements", "UnsupportedKeyslot", "InvalidKdfParameters") else f"slot {slot} opens there"
    if slot not in (-1, -2) and slot < 0:
        count["gives up at a slot it cannot use, here the next one opens"] += 1
        return None
    count["both unlock"] += 1
    if (slot, key) != (int(line[4]), line[5]) and slot >= 0 and key == line[5] and any(map(unusable_slot, texts)):
        count["same key, another slot: one is unusable here"] += 1
        return None
    if slot < 0:
        return f"nothing opens there ({slot})"
    return None if (int(line[4]), line[5]) == (slot, key) else f"slot {slot} there, same key: {line[5] == key}"


def main():
    a = argparse.ArgumentParser()
    a.add_argument("work")
    a.add_argument("answer")
    a.add_argument("--seconds", type=float, default=50)
    a.add_argument("--seed", type=int, default=1)
    a = a.parse_args()
    if os.listdir(a.work):
        sys.exit(f"{a.work} is not empty")
    r = random.Random(a.seed)
    theirs = Theirs()
    ours = subprocess.Popen([os.path.abspath(a.answer)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    path = os.path.join(a.work, "image")
    bases = base_images(a.work)
    count, bad, slowest = collections.Counter(), 0, 0.0
    end = time.monotonic() + a.seconds
    while time.monotonic() < end:
        base = r.choice(bases)
        pristine = base[4096:HDR].split(b"\0")[0]
        texts = []
        for copy in (0, 1):
            if copy == 0 or r.random() < .2:
                tree = json.loads(pristine)
                try:
                    for _ in range(r.randrange(3)):
                        consistent(r, tree)
                    for _ in range(r.choice([0, 0, 1, 1, 1, 2, 3])):
                        edit(r, tree)
                except (IndexError, KeyError, TypeError, ValueError, AttributeError):
                    pass  # an earlier edit removed what this one wanted
                text = json.dumps(tree, separators=(",", ":"))
                if r.random() < .1:
                    text = text_edit(r, text)
            texts.append(text)
        image = b"".join(header(r, r.choice([3, 3, 4, 5]), c, texts[c]) for c in (0, 1)) + base[2 * HDR:]
        with open(path, "wb") as f:
            f.write(image)
        unlock = all(cheap(t) for t in texts)
        them = theirs.ask(path, unlock)
        asked = time.monotonic()
        ours.stdin.write(f"{path} {PASS.decode()} {int(unlock)}\n")
        ours.stdin.flush()
        line = ours.stdout.readline().split()
        count["images"] += 1
        took = time.monotonic() - asked
        slowest = max(slowest, took)
        problem = judge(line, them, unlock, texts, image, count) if line else "the answer program died"
        if unlock and took > 5:
            problem = f"{took:.1f} s to answer"
        if problem:
            bad += 1
            if bad <= 25:
                with open(os.path.join(a.work, f"differs.{a.seed}.{bad}"), "wb") as f:
                    f.write(image)
                print(f"DIFFERS {a.seed}.{bad}: {problem}; here: {' '.join(line)[:80]}\n  {texts[0]}", flush=True)
                if texts[1] != texts[0]:
                    print(f"  second copy: {texts[1]}")
        if not line:
            break
    ours.stdin.close()
    for k, n in sorted(count.items()):
        print(f"{n:8} {k}")
    print(f"{bad} differences, slowest answer {slowest * 1000:.0f} ms")
    sys.exit(1 if bad or not count["both unlock"] else 0)


if __name__ == "__main__":
    main()
