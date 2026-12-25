#!/usr/bin/env python3
"""Writes testdata/ from the specifications themselves. Usage:
extract_vectors.py rfc8949.txt appendix_a.json webauthn3.html OUTDIR
Sources and their sha256 are in the README."""
import html, json, re, sys

rfc, vectors, webauthn, out = sys.argv[1:5]
text = open(rfc).read()

# RFC 8949 appendix A, Table 6: "|diagnostic | 0xhex |", either of them over several lines.
body = text[text.rindex("Appendix A.  Examples of Encoded CBOR Data Items"):]
body = body[: body.index("Appendix B.")]
rows, left, right = [], "", ""
for line in body.splitlines():
    if re.match(r"\s*\+[-=+]+\+\s*$", line):
        if right.startswith("0x"):
            rows.append((right[2:], left))
        left = right = ""
        continue
    m = re.match(r"\s{0,3}\|(.*?)\s*\| (.*?)\s*\|\s*$", line)
    if m:
        a, b = m.group(1), m.group(2)
        # A line break in the table stands for the space it was broken at.
        left += (" " if left and not left.endswith(("(", "'")) and a and left.endswith(",") else "") + a
        right += b
trips = {e["hex"]: e["roundtrip"] for e in json.load(open(vectors))}
with open(f"{out}/rfc8949-appendix-a.txt", "w") as f:
    for h, d in rows:
        f.write(f"{h}\t{'deterministic' if trips[h] else 'other'}\t{d}\n")

# Appendix F.1: paragraphs that end in hexadecimal items, separated by commas.
bad = text[text.rindex("F.1.  Examples of CBOR Data Items That Are Not Well-Formed"):]
bad = bad[: bad.index("Appendix G.")]
items = []
for paragraph in bad.split("\n\n"):
    m = re.search(r":\s+((?:[0-9a-f]{2}[\s,]*)+)$", " ".join(paragraph.split()) + " ")
    if m:
        items += [i.replace(" ", "") for i in m.group(1).split(",") if i.strip()]
with open(f"{out}/rfc8949-appendix-f.txt", "w") as f:
    f.write("\n".join(items) + "\n")

# WebAuthn Level 3 section 16.
page = open(webauthn).read()
page = page[page.index('id="sctn-test-vectors"'):]
page = html.unescape(re.sub(r"<[^>]*>", "", page))
page = page[: page.index("Test Vectors for WebAuthn Extensions", 5000)]
with open(f"{out}/webauthn-level3-section-16.txt", "w") as f:
    part = ""
    for line in page.splitlines():
        line = line.strip()
        if line in ("Registration:", "Authentication:"):
            part = line[:-1].lower()
        m = re.match(r"(\w+) = h'([0-9a-f]*)'(.*)", line)
        if not m:
            continue
        info = re.search(r"info='([\w.-]+)', L", m.group(3))
        if part == "registration" and m.group(1) == "challenge":
            f.write(f"[{info.group(1)}]\n")
        if m.group(1) in ("challenge", "credential_id", "credential_private_key", "attestation_private_key", "aaguid",
                          "clientDataJSON", "attestationObject", "authenticatorData", "signature", "attestation_ca_cert", "attestation_ca_key"):
            f.write(f"{part + '.' if part else ''}{m.group(1)} = {m.group(2)}\n")
