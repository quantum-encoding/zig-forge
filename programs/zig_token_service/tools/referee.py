#!/usr/bin/env python3
"""Reads what tools/tokens.zig prints and compares it with rules written from RFC 7515, 7519 and
8259 with CPython's json, hmac and base64. usage: tokens SEED COUNT | referee.py"""
import base64, collections, decimal, hashlib, hmac, json, re, sys

SECRET, NOW = b"a secret of the fuzzer, 32 bytes at least", 1_700_000_000
MAX = 1 << 63


class No(Exception):
    pass


def decode(b):
    if re.search(rb"[^A-Za-z0-9_-]", b) or len(b) % 4 == 1:
        raise No("base64")
    r = base64.urlsafe_b64decode(b + b"=" * (-len(b) % 4))
    if base64.urlsafe_b64encode(r).rstrip(b"=") != b:
        raise No("base64, not as written")
    return r


class Num(str):
    pass


def load(b):
    def bad(x):
        raise No("NaN")
    try:
        s = b.decode()
        r = json.loads(s, object_pairs_hook=lambda p: Pairs(p), parse_int=Num, parse_float=Num, parse_constant=bad)
        s2 = json.dumps(r, ensure_ascii=False)
        s2.encode()
    except (ValueError, RecursionError):
        raise No("JSON")
    if not isinstance(r, Pairs):
        raise No("no object")
    return r


class Pairs(list):
    def one(self, name):
        """None if it is not there."""
        v = [b for a, b in self if a == name]
        if len(v) > 1:
            raise No("twice " + name)
        return v[0] if v else None

    def has(self, name):
        return any(a == name for a, _ in self)


def whole(v):
    if not isinstance(v, Num) or not re.fullmatch(r"-?\d+", v) or not -MAX <= int(v) < MAX:
        raise No("time")
    return int(v)


def number(v):
    """zig_jwt takes 1.7e9 too, as RFC 7519 allows."""
    if not isinstance(v, Num):
        raise No("time")
    d = decimal.Decimal(v)
    if d.adjusted() > 30 or d != d.to_integral_value() or not -MAX <= d < MAX:
        raise No("time")
    return int(d)


def text(o, n):
    """std.json, which zig_jwt uses, takes an array of small numbers for a string as well."""
    v = o.one(n)
    if type(v) is list and all(isinstance(x, Num) and re.fullmatch(r"-?\d+(\.0+)?", x) and 0 <= float(x) < 256 for x in v):
        return bytes(int(float(x)) for x in v).decode("latin1")
    if v is not None and type(v) is not str:
        raise No("type")
    return v


def audience(v):
    """zig_jwt takes numbers that no variable of std.json holds for strings."""
    if isinstance(v, Num):
        return not -MAX <= int(v) < MAX if re.fullmatch(r"-?\d+", v) and v != "-0" else float(v) in (float("inf"), float("-inf"))
    return type(v) is str


def signed(t):
    p = t.split(b".")
    if len(p) != 3:
        raise No("parts")
    want = hmac.new(SECRET, p[0] + b"." + p[1], hashlib.sha256).digest()
    if decode(p[2]) != want:
        raise No("signature")
    return load(decode(p[0])), load(decode(p[1]))


def service(t):
    h, c = signed(t)
    if text(h, "alg") != "HS256" or h.has("crit"):
        raise No("alg")
    text(h, "typ"), text(c, "jti")
    aud = c.one("aud")
    if aud is not None and not all(map(audience, aud if type(aud) is list else [aud])):
        raise No("aud")
    exp, nbf, iat = (None if c.one(n) is None else number(c.one(n)) for n in ("exp", "nbf", "iat"))
    if text(c, "iss") != "i" or not text(c, "sub") or text(c, "token_use") != "access" or exp is None:
        raise No("claims")
    if NOW >= exp or nbf is not None and NOW < nbf:
        raise No("time")


def module(t):
    if not 0 < len(t) <= 4096:
        raise No("length")
    h, c = signed(t)
    if len(decode(t.split(b".")[0])) > 1024:
        raise No("long header")
    if type(h.one("alg")) is not str or h.one("alg") != "HS256" or h.has("crit"):
        raise No("alg")
    for n in ("sub", "exp", "nbf"):
        c.one(n)
    if type(c.one("sub")) is not str:
        raise No("sub")
    if c.has("nbf") and NOW < whole(c.one("nbf")) or c.has("exp") and NOW >= whole(c.one("exp")):
        raise No("time")
    return c.one("sub").encode()


tally, shown = collections.Counter(), collections.Counter()
for line in sys.stdin:
    a, b, sub, t = line.rstrip("\n").split(" ")
    t = bytes.fromhex(t)
    for who, says, f in (("service", a, service), ("module", b, module)):
        try:
            r, why = f(t), None
        except No as e:
            why = str(e)
        ok = says == "1"
        if ok and why is None and who == "module" and r != bytes.fromhex(sub):
            key = "module: ANOTHER SUBJECT"
        elif ok == (why is None):
            key = f"{who}: {'taken' if ok else 'refused'} by both"
        else:
            key = f"{who}: DIFFERS, says {says}, referee {why or 'takes it'}"
            shown[key] += 1
            if shown[key] <= 3:
                print(key, t[:900])
        tally[key] += 1
for k, v in sorted(tally.items()):
    print(v, k)
sys.exit(any("DIFFERS" in k or "ANOTHER" in k for k in tally))
