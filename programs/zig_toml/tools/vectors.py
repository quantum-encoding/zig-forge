#!/usr/bin/env python3
"""Put the TOML 1.0.0 cases of toml-test into one file: vectors.py TOML_TEST_DIR >src/vectors/toml-test.jsonl

A line has the case's name, its document in base64 (some are no UTF-8), and what it says, in
toml-test's tagged JSON, or null if it has to be refused.
"""
import base64, json, os, sys

tests = os.path.join(sys.argv[1], "tests")
for name in sorted(open(os.path.join(tests, "files-toml-1.0.0")).read().split()):
    if name.endswith(".toml"):
        data = open(os.path.join(tests, name), "rb").read()
        valid = name.startswith("valid/")
        says = json.load(open(os.path.join(tests, name[:-5] + ".json"))) if valid else None
        print(json.dumps({"name": name[:-5], "toml": base64.b64encode(data).decode(), "says": says}, separators=(",", ":")))
