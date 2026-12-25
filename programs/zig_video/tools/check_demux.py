#!/usr/bin/env python3
"""Remux AV1 files with ffmpeg into every container we read and compare our packet list
(timestamp in seconds, payload size) with ffprobe's.

usage: check_demux.py ZVIDEO WORKDIR FILE...      (needs ffmpeg and ffprobe on PATH)
"""
import os, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

VARIANTS = {
    "ivf": ["-f", "ivf"],
    "webm": ["-f", "webm"],
    "live.webm": ["-f", "webm", "-live", "1", "-cluster_time_limit", "100"],  # unknown-size clusters
    "mkv": ["-f", "matroska"],
    "mp4": ["-f", "mp4"],
    "faststart.mp4": ["-f", "mp4", "-movflags", "+faststart"],
    "frag.mp4": ["-f", "mp4", "-movflags", "+frag_keyframe+empty_moov+default_base_moof", "-frag_duration", "100000"],
    "frag_nobase.mp4": ["-f", "mp4", "-movflags", "+frag_every_frame+empty_moov"],
    "obu": ["-f", "obu"],
}


def one(job):
    zvideo, src, dst, opts = job
    mux = subprocess.run(["ffmpeg", "-y", "-loglevel", "error", "-i", src, "-c", "copy", *opts, dst],
                         capture_output=True, text=True)
    if mux.returncode:
        return dst, 0, "ffmpeg cannot mux this: " + mux.stderr.strip()[-100:], True
    probe = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
                            "packet=pts_time,size", "-of", "csv=p=0", dst], capture_output=True, text=True).stdout
    want = [tuple(l.split(",")[:2]) for l in probe.split()]
    ours = subprocess.run([zvideo, "packets", dst], capture_output=True, text=True)
    if ours.returncode:
        return dst, 0, "zvideo: " + ours.stderr[:200], False
    rows = [l.split() for l in ours.stdout.splitlines()]
    if dst.endswith(".obu"):  # no timestamps in the format, and ffprobe's packets drop the delimiter
        got, exp = [int(s) for _, _, s in rows], [int(s) for _, s in want]
        ok = len(got) == len(exp) and all(g - e in (0, 2) for g, e in zip(got, exp))
    else:
        got, exp = [(float(t), int(s)) for _, t, s in rows], [(float(t), int(s)) for t, s in want]
        # Edit lists shift ffprobe's times by a constant.
        shift = got[0][0] - exp[0][0] if got and exp else 0
        if not dst.endswith("mp4") and abs(shift) > 1e-3:
            ok = False
        else:
            ok = len(got) == len(exp) and all(
                g[1] == e[1] and abs(g[0] - shift - e[0]) < 2e-3 for g, e in zip(got, exp))
    return dst, len(got), None if ok else f"differs: {got[:3]} vs {exp[:3]}", False


if __name__ == "__main__":
    zvideo, work, files = sys.argv[1], sys.argv[2], sys.argv[3:]
    os.makedirs(work, exist_ok=True)
    jobs = [(zvideo, f, os.path.join(work, os.path.basename(f) + "." + ext), opts)
            for f in files for ext, opts in VARIANTS.items()]
    with ThreadPoolExecutor(8) as ex:
        res = list(ex.map(one, jobs))
    for dst, _, err, _ in res:
        if err:
            print(os.path.basename(dst), err)
    skipped = sum(r[3] for r in res)
    bad = sum(bool(r[2]) and not r[3] for r in res)
    print(f"{len(res) - bad - skipped}/{len(res) - skipped} files agree ({skipped} not muxable), "
          f"{sum(r[1] for r in res)} packets compared")
    sys.exit(bad > 0)
