#!/usr/bin/env python3
"""Decode with python-hpack what our encoder wrote, and compare with the original headers.

    python3 -I tools/check_encoder.py <python-hpack src dir> <out dir of hpack-suite --encode>

python-hpack is https://pypi.org/project/hpack/ (unpack the sdist or wheel; no install).
"""
import glob
import json
import os
import sys

sys.path.insert(0, os.path.abspath(sys.argv[1]))
import hpack  # noqa: E402

files = sorted(glob.glob(os.path.join(sys.argv[2], "*.json")))
blocks = fields = 0
for path in files:
    decoder = hpack.Decoder()
    decoder.max_header_list_size = 1 << 24
    for case in json.load(open(path))["cases"]:
        got = [(str(n), str(v)) for n, v in decoder.decode(bytes.fromhex(case["wire"]))]
        want = [next(iter(h.items())) for h in case["headers"]]
        if got != want:
            sys.exit("MISMATCH %s case %s" % (path, case["seqno"]))
        blocks += 1
        fields += len(want)
print("python-hpack %s decoded %d stories, %d blocks, %d fields: all equal"
      % (hpack.__version__, len(files), blocks, fields))
sys.exit(not files)
