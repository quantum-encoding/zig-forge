#!/usr/bin/env python3
"""Extract the committed test vectors from the published files named in src/testdata/SOURCES.md.

    python3 -I tools/make_vectors.py <dir> <output dir>

<dir> holds XTSTestVectors.zip (NIST CAVP), evpciph_aes_common.txt (OpenSSL, for the IEEE 1619
vectors) and argon2-test.c (the Argon2 reference implementation). Each file's sha256 is checked.
"""
import hashlib
import os
import re
import sys
import zipfile

SOURCES = {
    "XTSTestVectors.zip": "67bb04b018182f65530596786e7783f817d2e56509bf3b1f066609b8e3e29c36",
    "evpciph_aes_common.txt": "85d3a8d3ba83a12c8a58e5191d11cc2223e25a159e3d8129b84f4e96b6df7b9a",
    "argon2-test.c": "6a8eb32be02dcb8dc9651fd74e5bc2e0e3ce69cf11f7dc6cea78638aaffbeb05",
}
EVERY = 10  # keep every tenth NIST vector; --all keeps them all


def load(folder, name):
    data = open(os.path.join(folder, name), "rb").read()
    if hashlib.sha256(data).hexdigest() != SOURCES[name]:
        sys.exit(f"{name}: sha256 differs from the pinned one")
    return data


def nist(folder, every):
    load(folder, "XTSTestVectors.zip")
    rows = []
    with zipfile.ZipFile(os.path.join(folder, "XTSTestVectors.zip")) as z:
        for name in sorted(n for n in z.namelist() if n.endswith(".rsp")):
            text = z.read(name).decode("ascii").replace("\r", "")
            found = []
            for block in re.split(r"\n\s*\n", text):
                f = dict(re.findall(r"^(\w+) = (\w+)$", block, re.M))
                # Whole blocks only: the library refuses partial ones.
                if "CT" not in f or int(f["DataUnitLen"]) % 128:
                    continue
                if "i" in f:
                    tweak = f["i"]
                else:
                    tweak = int(f["DataUnitSeqNumber"]).to_bytes(16, "little").hex()
                found.append(("nist", f["Key"], tweak, f["PT"], f["CT"]))
            rows += found[::every]
    return rows


def ieee(folder):
    text = load(folder, "evpciph_aes_common.txt").decode()
    text = text[text.index("AES XTS test vectors from IEEE Std 1619-2007"):]
    text = text[: text.index("\nTitle", 1)] if "\nTitle" in text[1:] else text
    rows = []
    for block in re.split(r"\n\s*\n", text):
        f = dict(re.findall(r"^(\w+) = (\w+)$", block, re.M))
        if "Ciphertext" in f and "Plaintext" in f and "Result" not in f and len(f["Plaintext"]) % 32 == 0:
            rows.append(("ieee", f["Key"], f["IV"], f["Plaintext"], f["Ciphertext"]))
    return rows


def argon2(folder):
    text = load(folder, "argon2-test.c").decode()
    rows = []
    variant = version = None
    pattern = re.compile(
        r"version = (ARGON2_VERSION_NUMBER|0x10);|Test (Argon2i[d]?)|"
        r'hashtest\(version, (\d+), (\d+), (\d+), "(\w+)", "(\w+)",\s*"([0-9a-f]+)",\s*"[^"]*"(?:\s*"[^"]*")*, (Argon2_id?)\)')
    for m in pattern.finditer(text):
        if m[1]:
            version = m[1]
        elif m[3] and version == "ARGON2_VERSION_NUMBER" and int(m[4]) <= 16:
            variant = "argon2id" if m[9] == "Argon2_id" else "argon2i"
            rows.append((variant, m[3], str(1 << int(m[4])), m[5], m[6], m[7], m[8]))
    return rows


def main():
    args = [a for a in sys.argv[1:] if a != "--all"]
    folder, out = args
    every = 1 if "--all" in sys.argv else EVERY
    for name, rows in (("xts.txt", nist(folder, every) + ieee(folder)), ("argon2.txt", argon2(folder))):
        with open(os.path.join(out, name), "w") as f:
            f.writelines(" ".join(r) + "\n" for r in rows)
        print(name, len(rows))


main()
