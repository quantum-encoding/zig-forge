#!/usr/bin/env python3
"""Compares zpasskey with py_webauthn. Usage:
compare_webauthn.py PY_WEBAUTHN_CHECKOUT ZPASSKEY [DAMAGED_PER_RESPONSE] [SEED]

Runs py_webauthn's own tests, which hold responses of real authenticators, with its two verify
functions wrapped: every call is also put to zpasskey, and every response both accept is put to
both again with damage. Prints each kind of disagreement with a count and one example."""
import collections, json, os, random, re, subprocess, sys, tempfile, unittest

checkout, tool = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
rounds = int(sys.argv[3]) if len(sys.argv) > 3 else 0
rng = random.Random(int(sys.argv[4]) if len(sys.argv) > 4 else 1)
sys.path.insert(0, checkout)
import webauthn
from OpenSSL import crypto
from webauthn.helpers import base64url_to_bytes, bytes_to_base64url

from webauthn.helpers import known_root_certs as known

# What py_webauthn adds to the caller's roots by itself.
as_bytes = lambda pem: pem if isinstance(pem, bytes) else pem.encode()
built_in = {
    "apple": [as_bytes(known.apple_webauthn_root_ca)],
    "android-key": [as_bytes(getattr(known, f"google_hardware_attestation_root_{i}")) for i in (2, 3, 4, 5)],
}
store_time = None
set_time = crypto.X509Store.set_time


def record_time(self, when):
    global store_time
    store_time = when
    return set_time(self, when)


crypto.X509Store.set_time = record_time
work = tempfile.mkdtemp()
seen = collections.OrderedDict()
totals = collections.Counter()


def as_json(credential):
    if isinstance(credential, (str, dict)):
        # Some of the recordings are in plain base64, which browsers do not send.
        c = json.loads(credential if isinstance(credential, str) else json.dumps(credential))
        for k in ("clientDataJSON", "attestationObject", "authenticatorData", "signature", "userHandle"):
            if c["response"].get(k):
                c["response"][k] = bytes_to_base64url(base64url_to_bytes(c["response"][k]))
        return c
    r = credential.response
    names = {"client_data_json": "clientDataJSON", "attestation_object": "attestationObject", "authenticator_data": "authenticatorData",
             "signature": "signature", "user_handle": "userHandle"}
    out = {j: bytes_to_base64url(getattr(r, p)) for p, j in names.items() if getattr(r, p, None) is not None}
    return {"id": credential.id, "rawId": bytes_to_base64url(credential.raw_id), "type": "public-key", "response": out}


def ours(kind, credential, kw):
    args = [tool, kind, "--challenge", bytes_to_base64url(kw["expected_challenge"]), "--rp-id", kw["expected_rp_id"], "--cross-origin"]
    origins = kw["expected_origin"]
    for o in [origins] if isinstance(origins, str) else origins:
        args += ["--origin", o]
    if kw.get("require_user_verification"):
        args.append("--user-verification")
    if kind == "register":
        algorithms = kw.get("supported_pub_key_algs", [-7, -8, -35, -37, -38, -39, -48, -49, -50, -257, -258, -259])
        args += ["--allow-sha1", "--allow-software", "--algorithms", ",".join(str(int(a)) for a in algorithms)]
        fmt = re.search(rb"cfmt.(none|packed|tpm|android-key|apple|fido-u2f|android-safetynet)", base64url_to_bytes(credential["response"]["attestationObject"]))
        fmt = fmt.group(1).decode() if fmt else ""
        roots = list((kw.get("pem_root_certs_bytes_by_fmt") or {}).get(fmt, [])) + built_in.get(fmt, [])
        for i, pem in enumerate(roots):
            path = os.path.join(work, f"root{i}.pem")
            with open(path, "wb") as f:
                f.write(pem)
            args += ["--root", path]
        if store_time:
            import calendar
            args += ["--time", str(calendar.timegm(store_time.timetuple()))]
    else:
        key = kw["credential_public_key"]
        flags = base64url_to_bytes(credential["response"]["authenticatorData"])[32:33]
        args += ["--key", bytes_to_base64url(key), "--count", str(kw["credential_current_sign_count"])]
        if flags and flags[0] & 8:
            args.append("--backup-eligible")
    p = subprocess.run(args + ["-"], input=json.dumps(credential).encode(), capture_output=True)
    if p.returncode not in (0, 1):
        return f"exit {p.returncode}: {p.stderr[-300:]!r}"
    if kind == "register" and p.returncode == 0:
        r = json.loads(p.stdout)
        if r["attestation"] == "certified" and not r["trusted"]:
            return "accepted, certificate not trusted"
    return "accepted" if p.returncode == 0 else p.stderr.decode().split("refused: ")[-1].strip()


def compare(kind, real, credential, kw, damaged):
    try:
        real(credential=json.dumps(credential), **kw)
        theirs = "accepted"
    except Exception as e:
        theirs = f"{type(e).__name__}: {re.sub(r'0x[0-9a-f]+|[0-9]{3,}', 'N', str(e))[:90]}"
    if len(kw["expected_challenge"]) < 16:
        totals[kind, "skipped: a challenge zpasskey takes to be too short"] += 1
        return False
    mine = ours(kind, credential, kw)
    agree = (theirs == "accepted") == mine.startswith("accepted")
    totals[kind, "damaged" if damaged else "their tests", "agree" if agree else "DISAGREE", "accepted" if mine.startswith("accepted") else "refused"] += 1
    if not agree or mine.startswith("exit"):
        key = (kind, "damaged" if damaged else current, theirs, mine)
        n, example = seen.get(key, (0, json.dumps(credential)))
        seen[key] = (n + 1, example)
    return agree and mine.startswith("accepted")


def damage(credential):
    c = json.loads(json.dumps(credential))
    field = rng.choice([k for k in c["response"] if k in ("clientDataJSON", "attestationObject", "authenticatorData", "signature")])
    b = bytearray(base64url_to_bytes(c["response"][field]))
    for _ in range(rng.choice([1, 1, 1, 2, 5])):
        how, at = rng.randrange(6), rng.randrange(max(len(b), 1))
        if how == 0:
            b[at:at + 1] = b""
        elif how == 1:
            b.insert(at, rng.randrange(256))
        elif how == 2:
            b = b[:at] or bytearray(b"\0")
        else:
            b[at % len(b)] ^= 1 << rng.randrange(8)
        b = b or bytearray(b"\0")
    c["response"][field] = bytes_to_base64url(bytes(b))
    return c


def wrap(kind, name):
    real = getattr(webauthn, name)
    module = sys.modules[real.__module__]
    before = {k: v for k, v in vars(module).items() if callable(v)}

    def call(*, credential, **kw):
        try:
            c = as_json(credential)
            c["response"]["clientDataJSON"]
        except Exception:
            c = None
        if any(getattr(module, k) is not v for k, v in before.items()):
            # The test replaces part of py_webauthn, which would then not see any damage.
            totals[kind, "skipped: py_webauthn is patched"] += 1
        elif c:
            if compare(kind, real, c, kw, False):
                for _ in range(rounds):
                    compare(kind, real, damage(c), kw, True)
        return real(credential=credential, **kw)

    setattr(webauthn, name, call)


wrap("register", "verify_registration_response")
wrap("login", "verify_authentication_response")
current = ""


class Result(unittest.TextTestResult):
    def startTest(self, test):
        global current, store_time
        current, store_time = test.id(), None
        super().startTest(test)


os.chdir(checkout)
suite = unittest.defaultTestLoader.discover("tests", pattern="test_verify_*.py", top_level_dir=checkout)
unittest.TextTestRunner(resultclass=Result, verbosity=0).run(suite)
for k, n in sorted(totals.items()):
    print(n, *k)
for (kind, where, theirs, mine), (n, example) in seen.items():
    print(f"\n{n} x {kind}, {where}\n  theirs: {theirs}\n  ours:   {mine}")
    if len(sys.argv) > 5:
        print("  " + example)
