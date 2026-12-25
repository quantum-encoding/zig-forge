#!/usr/bin/env python3
"""Decode libaom's test vectors and compare the MD5 of every frame with the published .md5 file.

usage: conformance.py ZVIDEO DIR [NAME_FILTER]

DIR holds the av1-1-b*.{ivf,mkv} files and their .md5 files (see tools/fetch_vectors.sh).
"""
import glob, os, re, subprocess, sys
from concurrent.futures import ThreadPoolExecutor


def one(job):
    zvideo, path = job
    want = [l.split()[0] for l in open(path + ".md5")]
    try:
        run = subprocess.run([zvideo, "md5", path], capture_output=True, text=True, timeout=300)
    except subprocess.TimeoutExpired:
        return path, 0, len(want), "timed out"
    got = [l.split()[0] for l in run.stdout.splitlines() if not l.endswith("total")]
    good = 0
    while good < min(len(got), len(want)) and got[good] == want[good]:
        good += 1
    err = None
    if run.returncode:
        lines = [l for l in run.stderr.splitlines() if "panic" in l or l.startswith("error")]
        where = [l for l in run.stderr.splitlines() if re.match(r"\S+/zig_video/src/\S+:\d+", l)]
        err = (lines or ["exit %d" % run.returncode])[0] + (" at " + where[0].split(": 0x")[0].rsplit("/src/", 1)[1] if where else "")
    elif len(got) != len(want):
        err = f"{len(got)} frames, expected {len(want)}"
    elif good != len(want):
        err = f"first bad frame {good}"
    return path, good, len(want), err


if __name__ == "__main__":
    pat = sys.argv[3] if len(sys.argv) > 3 else ""
    files = [f for f in sorted(glob.glob(os.path.join(sys.argv[2], "*")))
             if f.endswith((".ivf", ".mkv", ".webm", ".obu")) and re.search(pat, f)]
    with ThreadPoolExecutor(12) as ex:
        res = list(ex.map(one, [(sys.argv[1], f) for f in files]))
    for path, good, total, err in res:
        if err:
            print(f"FAIL {os.path.basename(path)}: {good}/{total} frames; {err}")
    print(f"{sum(not r[3] for r in res)}/{len(res)} vectors, {sum(r[1] for r in res)}/{sum(r[2] for r in res)} frames bit-exact")
    sys.exit(any(r[3] for r in res) or not res)
