#!/usr/bin/env python3
"""Turn the openspf and ARC test suites (YAML) and Wycheproof's RSA signatures (JSON) into lines
of JSON for zig-mail-suite.

    python3 -I tools/suites.py rfc7208-tests.yml arc-draft-validation-tests.yml \\
        rsa_signature_{2048,3072,4096}_sha256_test.json | zig-mail-suite

The files are fetched, see docs/TESTING.md; they are not part of this repository.
"""
import json, sys, yaml


def spf(d):
    zone = []
    for name, records in d["zonedata"].items():
        name = str(name)
        types = {k for r in records if isinstance(r, dict) for k in r}
        for r in records:
            if r == "TIMEOUT":
                # Behind a TXT record it is about records of type SPF, which nobody asks for.
                if zone and zone[-1]["name"] == name and zone[-1]["type"] == "TXT":
                    continue
                zone.append({"name": name, "type": "TIMEOUT"})
                continue
            (kind, v), = r.items()
            if v == "NONE":
                continue
            if kind == "SPF":  # stands for TXT too, unless there is a TXT record
                if "TXT" in types:
                    continue
                kind = "TXT"
            e = {"name": name, "type": kind}
            if kind == "MX":
                e["preference"], v = v
            zone.append(dict(e, value="".join(v) if isinstance(v, list) else str(v)))
    for name, t in d["tests"].items():
        want = t["result"] if isinstance(t["result"], list) else [t["result"]]
        yield {"suite": "spf", "name": d["description"] + ": " + name, "zone": zone, "ip": t["host"], "helo": t["helo"],
               "mail_from": t["mailfrom"] or "", "want": want, "explanation": t.get("explanation")}


def keys(d):
    return [{"name": n, "type": "TXT", "value": v} for n, v in (d.get("txt-records") or {}).items()]


# The ARC suite is from the time of the drafts. RFC 8617 says otherwise about these:
DRAFT = {
    # Section 5.2, step 2: a chain whose newest seal says "fail" is "fail". The suite has no result.
    "cv_fail_i1_as_cv_fail": "fail", "cv_fail_i2_as2_fail": "fail", "cv_fail_i2_as1_fail": "fail",
    # Section 4.1.2: tags mean what they mean in DKIM, so without c= it is simple/simple.
    "ams_fields_c_na": "fail",
}


def arc(d):
    for name, t in d["tests"].items():
        yield {"suite": "arc", "name": d["description"] + ": " + name + " (" + t["description"] + ")", "zone": keys(d),
               "message": t["message"], "want": [DRAFT.get(name, t["cv"].lower())]}


def rsa(d):
    for g in d["testGroups"]:
        for t in g["tests"]:
            # "acceptable" is the DigestInfo without its NULL, which RFC 8017 section 8.2.2 lets a
            # verifier refuse.
            yield {"suite": "rsa", "name": "RSA %d: %d %s" % (g["keySize"], t["tcId"], t["comment"]), "zone": [],
                   "key": g["publicKeyDer"], "message": t["msg"], "signature": t["sig"],
                   "want": ["invalid" if t["result"] == "acceptable" else t["result"]]}


for path in sys.argv[1:]:
    if path.endswith(".json"):
        for case in rsa(json.load(open(path, encoding="utf-8"))):
            print(json.dumps(case))
        continue
    for d in yaml.safe_load_all(open(path, encoding="utf-8")):
        for case in (spf if "zonedata" in d else arc)(d):
            print(json.dumps(case))
