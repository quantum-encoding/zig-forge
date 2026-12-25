#!/usr/bin/env python3
"""Encode synthetic clips with libaom, SVT-AV1 and rav1e, using options the published vectors do
not, and compare our output with dav1d's for the whole stream.

usage: cross_check.py ZVIDEO WORKDIR [NAME_FILTER]     (needs ffmpeg, dav1d and the encoders)

Streams are kept in WORKDIR and only encoded once.
"""
import hashlib, os, re, subprocess, sys
from concurrent.futures import ThreadPoolExecutor

# Sources: name -> (lavfi graph, pixel format)
ZOOM = "mandelbrot=s={s}:r=25:start_scale=0.4:end_scale=0.1:end_pts=60,rotate=0.02*n:ow=iw:oh=ih"
NOISY = "testsrc2=s={s}:r=25,noise=alls=12:allf=t"
SCREEN = "color=white:s={s}:r=25,drawgrid=w=16:h=16:c=black,drawgrid=w=48:h=40:t=4:c=red,scroll=h=0.0227:v=0"
MOVE = "testsrc2=s={s}:r=25,scroll=h=0.013:v=0.007"
A = "aomenc"
V = "SvtAv1EncApp"
R = "rav1e"
JOBS = {}


def job(name, enc, src, size, frames, *opts, fmt="yuv420p"):
    JOBS[name] = (enc, src.format(s=size), frames, list(opts), fmt)


CIF = "352x288"
job("superres-fixed", A, MOVE, CIF, 8, "--superres-mode=1", "--superres-denominator=13")
job("superres-random", A, ZOOM, CIF, 10, "--superres-mode=2")
job("superres-oddsize", A, MOVE, "226x178", 8, "--superres-mode=1", "--superres-denominator=11", "--superres-kf-denominator=16")
job("superres-odd357", A, MOVE, "357x219", 8, "--superres-mode=1", "--superres-denominator=15", "--superres-kf-denominator=9")
job("superres-narrow14", A, MOVE, "14x40", 8, "--superres-mode=1", "--superres-denominator=13", "--superres-kf-denominator=13", "--end-usage=q", "--cq-level=30")
job("superres-narrow26", A, MOVE, "26x64", 8, "--superres-mode=1", "--superres-denominator=16", "--superres-kf-denominator=16", "--end-usage=q", "--cq-level=30")
job("resize-random", A, MOVE, CIF, 14, "--resize-mode=2")
job("resize-fixed", A, ZOOM, CIF, 10, "--resize-mode=1", "--resize-denominator=12", "--resize-kf-denominator=8")
job("resize-superres", A, MOVE, CIF, 12, "--resize-mode=2", "--superres-mode=2")
job("odd-1x1", A, NOISY, "35x33", 8)
job("odd-size", A, ZOOM, "177x141", 10)
job("sb64", A, ZOOM, CIF, 10, "--sb-size=64")
job("sb128", A, ZOOM, CIF, 10, "--sb-size=128")
job("tiles", A, MOVE, "704x576", 6, "--tile-columns=2", "--tile-rows=2", "--sb-size=64", "--cpu-used=5")
job("tiles-nonuniform", A, MOVE, CIF, 5, "--tile-width=1,3,2", "--tile-height=2,1,2", "--sb-size=64", "--cpu-used=4")
job("tile-groups", A, MOVE, "704x576", 6, "--tile-columns=2", "--tile-rows=1", "--sb-size=64", "--num-tile-groups=3", "--cpu-used=5")
job("restoration", A, NOISY, CIF, 8, "--enable-restoration=1", "--end-usage=q", "--cq-level=50")
job("restoration-128", A, NOISY, CIF, 8, "--enable-restoration=1", "--sb-size=128", "--end-usage=q", "--cq-level=35")
job("lossless", A, NOISY, "178x146", 5, "--lossless=1")
job("qm", A, ZOOM, CIF, 8, "--enable-qm=1", "--end-usage=q", "--cq-level=45")
job("qm-wide", A, NOISY, CIF, 8, "--enable-qm=1", "--qm-min=0", "--qm-max=15", "--end-usage=q", "--cq-level=30")
job("aq1", A, ZOOM, CIF, 10, "--aq-mode=1")
job("aq2", A, NOISY, CIF, 10, "--aq-mode=2")
job("aq3-rt", A, MOVE, CIF, 12, "--rt", "--aq-mode=3", "--cpu-used=7", "--end-usage=cbr", "--target-bitrate=200", "--lag-in-frames=0")
job("deltaq", A, ZOOM, CIF, 8, "--deltaq-mode=2", "--enable-tpl-model=1")
job("deltaq-lf", A, NOISY, CIF, 8, "--deltaq-mode=3", "--delta-lf-mode=1", "--end-usage=q", "--cq-level=40")
job("screen", A, SCREEN, CIF, 8, "--tune-content=screen")
job("screen-key", A, SCREEN, CIF, 4, "--tune-content=screen", "--kf-max-dist=0")
job("screen-128", A, SCREEN, CIF, 6, "--tune-content=screen", "--sb-size=128", "--kf-max-dist=2")
job("grain-1", A, MOVE, CIF, 6, "--film-grain-test=1")
job("grain-5", A, ZOOM, CIF, 6, "--film-grain-test=5")
job("grain-10", A, MOVE, "177x141", 6, "--film-grain-test=10")
job("grain-13", A, ZOOM, CIF, 6, "--film-grain-test=13")
job("grain-16", A, MOVE, CIF, 6, "--film-grain-test=16")
job("grain-denoise", A, NOISY, CIF, 6, "--denoise-noise-level=30")
job("mono", A, ZOOM, "177x141", 8, "--monochrome")
job("reduced-tx", A, ZOOM, CIF, 8, "--reduced-tx-type-set=1")
job("error-resilient", A, MOVE, CIF, 8, "--error-resilient=1")
job("frame-parallel", A, MOVE, CIF, 8, "--frame-parallel=1")
job("sframe", A, MOVE, CIF, 16, "--sframe-dist=5", "--sframe-mode=2", "--error-resilient=1", "--lag-in-frames=0")
job("fwd-kf", A, MOVE, CIF, 40, "--enable-fwd-kf=1", "--kf-max-dist=16", "--kf-min-dist=16", "--lag-in-frames=25", "--cpu-used=5")
job("no-order-hint", A, MOVE, CIF, 8, "--enable-order-hint=0")
job("intra-only", A, NOISY, CIF, 4, "--kf-max-dist=0", "--enable-filter-intra=1", "--cpu-used=1")
job("slowest", A, ZOOM, "176x144", 12, "--cpu-used=0")
job("slowest-move", A, MOVE, "176x144", 12, "--cpu-used=0", "--sb-size=64")
job("annexb", A, MOVE, CIF, 6, "--annexb=1", "--obu")
job("section5", A, MOVE, CIF, 6, "--obu")
job("still", A, NOISY, "177x141", 1, "--limit=1", "--usage=2", "--cpu-used=4")
job("10bit", A, ZOOM, CIF, 8, "--bit-depth=10", "--input-bit-depth=10", fmt="yuv420p10le")
job("10bit-superres", A, NOISY, "226x178", 8, "--bit-depth=10", "--input-bit-depth=10", "--superres-mode=1", "--superres-denominator=14", fmt="yuv420p10le")
job("10bit-grain", A, ZOOM, "177x141", 6, "--bit-depth=10", "--input-bit-depth=10", "--film-grain-test=7", fmt="yuv420p10le")
job("10bit-lossless", A, NOISY, "178x146", 4, "--bit-depth=10", "--input-bit-depth=10", "--lossless=1", fmt="yuv420p10le")
job("10bit-qm-restore", A, NOISY, CIF, 6, "--bit-depth=10", "--input-bit-depth=10", "--enable-qm=1", "--enable-restoration=1", "--end-usage=q", "--cq-level=45", fmt="yuv420p10le")
job("10bit-screen", A, SCREEN, CIF, 4, "--bit-depth=10", "--input-bit-depth=10", "--tune-content=screen", "--kf-max-dist=0", fmt="yuv420p10le")
job("svt-p3", V, ZOOM, CIF, 20, "--preset", "3")
job("svt-p6", V, MOVE, "640x360", 40, "--preset", "6")
job("svt-grain", V, NOISY, CIF, 16, "--preset", "6", "--film-grain", "20")
job("svt-tiles", V, MOVE, "1280x720", 16, "--preset", "8", "--tile-columns", "2", "--tile-rows", "1")
job("svt-scm", V, SCREEN, CIF, 10, "--preset", "4", "--scm", "1")
job("svt-lowdelay", V, MOVE, CIF, 20, "--preset", "7", "--pred-struct", "1")
job("svt-superres", V, ZOOM, "640x360", 10, "--preset", "6", "--superres-mode", "2")
job("svt-resize", V, MOVE, "640x360", 14, "--preset", "7", "--resize-mode", "2")
job("svt-10bit", V, ZOOM, CIF, 12, "--preset", "5", fmt="yuv420p10le")
job("rav1e-s4", R, MOVE, CIF, 12, "--speed", "4")
job("rav1e-s8", R, ZOOM, "640x360", 12, "--speed", "8", "--tiles", "4")
job("rav1e-10bit", R, NOISY, CIF, 8, "--speed", "6", fmt="yuv420p10le")


def encode(name, work):
    enc, src, frames, opts, fmt = JOBS[name]
    out = os.path.join(work, name + (".obu" if "--obu" in opts else ".ivf"))
    if os.path.exists(out):
        return out
    y4m, tmp = out + ".y4m", os.path.join(work, "tmp-" + os.path.basename(out))
    subprocess.run(["ffmpeg", "-y", "-loglevel", "error", "-f", "lavfi", "-i", src, "-frames:v", str(frames),
                    "-pix_fmt", fmt, "-strict", "-1", y4m], check=True)
    if enc == A:
        speed = [] if any(o.startswith("--cpu-used") for o in opts) else ["--cpu-used=3"]
        cont = [] if "--obu" in opts else ["--ivf"]
        cmd = [A, "--quiet", "--passes=1", "--threads=1", *speed, *cont, *opts, "-o", tmp, y4m]
    elif enc == V:
        cmd = [V, "-i", y4m, "-b", tmp, "--lp", "2", *opts]
    else:
        cmd = [R, y4m, "-o", tmp, "--threads", "2", "-y", *opts]
    r = subprocess.run(cmd, capture_output=True, text=True)
    os.truncate(y4m, 0)
    if r.returncode:
        raise RuntimeError("encoder: " + (r.stderr or r.stdout).strip()[-200:])
    os.replace(tmp, out)
    return out


def one(args):
    zvideo, work, name = args
    try:
        path = encode(name, work)
    except Exception as e:
        return name, None, str(e)[:200]
    # Annex B streams have no signature that dav1d guesses from the .obu name.
    demux = ["--demuxer", "annexb"] if name == "annexb" else []
    ref = subprocess.run(["dav1d", "-q", *demux, "-i", path, "--muxer", "yuv", "-o", "-"], capture_output=True)
    # Hashing the raw output here: dav1d 1.5.5's own md5 muxer disagrees with its yuv muxer (and
    # with aomdec) on one film grain stream.
    want = hashlib.md5(ref.stdout).hexdigest() if ref.stdout else ""
    ours = subprocess.run([zvideo, "md5", path], capture_output=True, text=True)
    lines = ours.stdout.splitlines()
    got = lines[-1].split()[0] if lines and lines[-1].endswith("total") else ""
    if ref.returncode or not want:
        return name, None, "dav1d: " + str(ref.stderr[-150:])
    if got == want:
        return name, True, f"{len(lines) - 1} frames"
    err = [l for l in ours.stderr.splitlines() if "panic" in l or l.startswith("error") or "/src/av1/" in l]
    return name, False, "; ".join(e.split("/src/")[-1][:90] for e in err[:3]) or "output differs"


if __name__ == "__main__":
    zvideo, work = sys.argv[1], sys.argv[2]
    pat = sys.argv[3] if len(sys.argv) > 3 else ""
    os.makedirs(work, exist_ok=True)
    names = [n for n in JOBS if re.search(pat, n)]
    with ThreadPoolExecutor(6) as ex:
        res = list(ex.map(one, [(zvideo, work, n) for n in names]))
    for name, ok, msg in res:
        if ok is not True:
            print("SKIP" if ok is None else "FAIL", name + ":", msg)
    print(f"{sum(r[1] is True for r in res)}/{sum(r[1] is not None for r in res)} streams identical to dav1d, "
          f"{sum(int(r[2].split()[0]) for r in res if r[1])} frames")
    sys.exit(any(r[1] is False for r in res))
