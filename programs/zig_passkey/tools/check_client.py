#!/usr/bin/env python3
"""zpasskey's client with a software authenticator, judged by py_webauthn and by zpasskey itself.
Usage: check_client.py ZPASSKEY DEVICE. The authenticator must be new: it gets the PIN 123456."""
import base64, json, os, subprocess, sys

import webauthn

tool, device = sys.argv[1:]
b64 = lambda b: base64.urlsafe_b64encode(b).rstrip(b"=").decode()
site = ["--origin", "https://example.org", "--rp-id", "example.org"]


def run(*args, pins="", ok=True, text=None):
    p = subprocess.run([tool, *args], input=pins if text is None else text, capture_output=True, text=True, timeout=30)
    if (p.returncode == 0) != ok:
        sys.exit(f"{args}: exit {p.returncode}: {p.stderr}")
    return p.stdout if ok else p.stderr


print(run("info", device).strip()[:300])
run("set-pin", device, pins="123\n", ok=False)
run("set-pin", device, pins="654321\n")
assert "pin_invalid" in run("change-pin", device, pins="111111\n123456\n", ok=False)
run("change-pin", device, pins="654321\n123456\n")
n = 0
for algorithm in (-7, -8):
    for pin in (True, False):
        for resident in (True, False):
            if resident and not pin:
                continue  # needs the PIN
            challenge = os.urandom(32)
            args = ["--challenge", b64(challenge), *site]
            pins = {"pins": "123456\n"} if pin else {}
            flags = ["--pin"] if pin else []
            made = run("create", *args, "--user", b64(b"user%d" % n), "--user-name", "u", "--algorithms", str(algorithm), *flags, *(["--resident"] if resident else []), device, **pins)
            theirs = webauthn.verify_registration_response(credential=made, expected_challenge=challenge, expected_origin="https://example.org", expected_rp_id="example.org", require_user_verification=pin)
            check = ["--user-verification"] if pin else []
            ours = json.loads(run("register", *args, *check, "-", text=made))
            assert ours["publicKey"] == b64(theirs.credential_public_key) and ours["userVerified"] == theirs.user_verified == pin
            challenge = os.urandom(32)
            args = ["--challenge", b64(challenge), *site]
            ids = [] if resident else ["--id", json.loads(made)["id"]]
            got = run("get", *args, *ids, *flags, device, **pins)
            l = webauthn.verify_authentication_response(credential=got, expected_challenge=challenge, expected_origin="https://example.org", expected_rp_id="example.org", credential_public_key=theirs.credential_public_key, credential_current_sign_count=theirs.sign_count, require_user_verification=pin)
            ours = json.loads(run("login", *args, *check, "--key", ours["publicKey"], "--count", str(ours["signCount"]), "-", text=got))
            assert ours["signCount"] == l.new_sign_count
            if resident:
                assert json.loads(got)["response"]["userHandle"] == b64(b"user%d" % n)
            n += 1
print(f"{n} credentials made and used; py_webauthn and zpasskey agree")
