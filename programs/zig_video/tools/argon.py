#!/usr/bin/env python3
"""Run the Argon AV1 conformance suite and compare the MD5 of each stream's whole output.

usage: argon.py ZVIDEO ARGON_DIR SET [JOBS [NAMES]]        e.g. argon.py zvideo argon profile0_core 4

The suite is at https://streams.videolan.org/argon/ (2.6 GB). ARGON_DIR/SET holds streams/ and
md5_ref/. NAMES is a comma separated subset. Failing names go to standard output, one line each.
"""
import glob, os, subprocess, sys, time
from concurrent.futures import ThreadPoolExecutor

zvideo, root, name = sys.argv[1:4]
jobs = int(sys.argv[4]) if len(sys.argv) > 4 else 2


def one(path):
    ref = path.replace("/streams/", "/md5_ref/")[:-4] + ".md5"
    want = open(ref).read().split()[0]
    try:
        r = subprocess.run([zvideo, "md5", path, "--threads", "1", "--all-layers",
                            "--max-samples", str(1 << 32)], capture_output=True, text=True, timeout=600)
    except subprocess.TimeoutExpired:
        return path, "timed out"
    lines = r.stdout.splitlines()
    if lines and lines[-1] == f"{want}  total":
        return path, None
    err = [l for l in r.stderr.splitlines() if "panic" in l or "zvideo:" in l or "/src/av1/" in l]
    return path, "; ".join(e.split("/src/")[-1][-70:] for e in err[:2]) or f"output differs ({len(lines) - 1} pictures)"


files = sorted(glob.glob(os.path.join(root, name, "streams", "*.obu")))
if len(sys.argv) > 5:
    files = [f for f in files if os.path.basename(f) in sys.argv[5].split(",")]
start, bad = time.time(), 0
with ThreadPoolExecutor(jobs) as ex:
    for i, (path, err) in enumerate(ex.map(one, files), 1):
        if err:
            bad += 1
            print("FAIL", os.path.basename(path), err, flush=True)
        if i % 100 == 0:
            print(f"... {i}/{len(files)}, {bad} failed, {time.time() - start:.0f} s", flush=True)
print(f"{name}: {len(files) - bad}/{len(files)} streams match", flush=True)
sys.exit(bad > 0 or not files)
