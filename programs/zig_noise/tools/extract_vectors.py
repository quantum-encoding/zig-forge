#!/usr/bin/env python3
"""Cut the vectors this library covers out of the published cacophony and snow files.

    python3 -I tools/extract_vectors.py <cacophony.txt> <snow.txt>

Refuses an input whose sha256 is not the recorded one, so the committed subset can be
reproduced and compared (`git diff --exit-code vectors/`). Vectors are copied verbatim:
nothing in them is computed here.
"""
import hashlib
import json
import os
import sys

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SOURCES = [
    ("cacophony.json",
     "https://github.com/haskell-cryptography/cacophony/blob/8ee9d41e34a1a596cfa3ab12aa4069ff87dc1247/vectors/cacophony.txt",
     "3bde7c09a6f349ee11c825c50fcc02649f8f02a47c857a459206b357f9386cae"),
    ("snow.json",
     "https://github.com/mcginty/snow/blob/b202ffcf26c9b8c64fd67f75a8897f4b29af365a/tests/vectors/snow.txt",
     "69da433305fd045f6c9f01b656662a389d022688986fd39fbe7af009cd402fd3"),
]
WANTED = {f"Noise_{p}_25519_ChaChaPoly_{h}" for p in ("NK", "XX", "IK", "IKpsk2") for h in ("BLAKE2s", "SHA256")}


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    for path, (out, url, want) in zip(sys.argv[1:], SOURCES):
        raw = open(path, "rb").read()
        got = hashlib.sha256(raw).hexdigest()
        if got != want:
            sys.exit(f"{path}: sha256 {got}, expected {want}")
        vectors = [v for v in json.loads(raw)["vectors"] if v["protocol_name"] in WANTED]
        with open(os.path.join(HERE, "vectors", out), "w", encoding="utf-8") as f:
            json.dump({"source": url, "source_sha256": want, "vectors": vectors}, f, indent=1)
            f.write("\n")
        print(f"{out}: {len(vectors)} vectors")


if __name__ == "__main__":
    main()
