#!/usr/bin/env python3
"""Write testdata/rfc9001_appendix_a.txt from the RFC text.

Usage: python3 -I tools/extract_rfc9001.py rfc9001.txt > testdata/rfc9001_appendix_a.txt

Every value is copied from Appendix A of https://www.rfc-editor.org/rfc/rfc9001.txt by its
position in the text; nothing is computed here except joining lines of hex.
"""
import hashlib, re, sys

raw = open(sys.argv[1], "rb").read()
text = raw.decode()
text = text[text.rindex("Appendix A.  Sample Packet Protection"):text.rindex("Appendix B.  AEAD")]
sec = {}
parts = re.split(r"\n(A\.\d)\.  [^\n]*\n", text)
for name, body in zip(parts[1::2], parts[2::2]):
    sec[name] = body

HEXLINE = re.compile(r"^\s+(?:= )?((?:[0-9a-f]{2,}\s?)+)$")

def after(body, marker, nth=0):
    """The run of hex lines following the nth occurrence of marker."""
    at = -1
    for _ in range(nth + 1):
        at = body.index(marker, at + 1)
    out = ""
    for line in body[at + len(marker):].split("\n")[1:]:
        m = HEXLINE.match(line)
        if m:
            out += m.group(1).replace(" ", "")
        elif out:
            break
    assert out and len(out) % 2 == 0, marker
    return out

def inline(body, pattern):
    return re.search(pattern, body).group(1)

a1, a2, a3, a4, a5 = (sec["A.%d" % i] for i in range(1, 6))
v = [
    ("dcid", "8394c8f03e515708"),
    ("client_initial_secret", after(a1, "client_initial_secret\n       = HKDF")),
    ("client_key", after(a1, '(client_initial_secret, "quic key"')),
    ("client_iv", after(a1, '(client_initial_secret, "quic iv"')),
    ("client_hp", after(a1, '(client_initial_secret, "quic hp"')),
    ("server_initial_secret", after(a1, "server_initial_secret\n       = HKDF")),
    ("server_key", after(a1, '(server_initial_secret, "quic key"')),
    ("server_iv", after(a1, '(server_initial_secret, "quic iv"')),
    ("server_hp", after(a1, '(server_initial_secret, "quic hp"')),
    ("client_crypto_frame", after(a2, "frames to make a 1162-byte payload:")),
    ("client_header", after(a2, "tag.  The header includes")),
    ("client_sample", inline(a2, r"sample = ([0-9a-f]+)")),
    ("client_mask", after(a2, "mask = AES-ECB")),
    ("client_packet", after(a2, "The resulting protected packet is:")),
    ("server_payload", after(a3, "frame, a CRYPTO frame, and no PADDING")),
    ("server_header", after(a3, "packet number encoding for a packet number of 1:")),
    ("server_sample", inline(a3, r"sample = ([0-9a-f]+)")),
    ("server_mask", inline(a3, r"mask   = ([0-9a-f]+)")),
    ("server_packet", after(a3, "The final protected packet is then:")),
    ("retry_packet", after(a4, "value is not included in the final Retry packet:")),
    ("chacha_secret", after(a5, "   secret\n".rstrip("\n"))),
    ("chacha_key", after(a5, '"quic key"')),
    ("chacha_iv", after(a5, '"quic iv"')),
    ("chacha_hp", after(a5, '"quic hp"')),
    ("chacha_ku", after(a5, '"quic ku"')),
    ("chacha_header", inline(a5, r"unprotected header = ([0-9a-f]+)")),
    ("chacha_sample", inline(a5, r"sample = ([0-9a-f]+)")),
    ("chacha_mask", inline(a5, r"mask   = ([0-9a-f]+)")),
    ("chacha_packet", inline(a5, r"packet = ([0-9a-f]+)")),
]
assert "0x" + v[0][1] in a2 + text
print("# RFC 9001 Appendix A, extracted by tools/extract_rfc9001.py")
print("# source: https://www.rfc-editor.org/rfc/rfc9001.txt")
print("# sha256: " + hashlib.sha256(raw).hexdigest())
for k, h in v:
    print(k, h)
