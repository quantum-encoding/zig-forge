#!/usr/bin/env python3
"""Check zimg's encoders with other programs.

usage: compare_encoders.py ZIMG REF FILE...    (REF: folder with libwebp/b, libjpeg-turbo/b)

For each picture: the PNG is read by Pillow and the WebP by dwebp, and both must give back every
pixel; the JPEGs, in five settings, must be cjpeg's bytes. Then sizes against Pillow's PNG
(optimize) and cwebp's lossless WebP.
"""
import concurrent.futures as cf, os, subprocess, sys, tempfile
import numpy as np
from PIL import Image

zimg, ref = sys.argv[1:3]
settings = [
    (["--quality=90"], ["-quality", "90", "-optimize"]),
    (["--quality=75", "--usual-tables"], ["-quality", "75"]),
    (["--quality=35", "--4:2:2"], ["-quality", "35", "-sample", "2x1", "-optimize"]),
    (["--quality=100", "--4:4:4"], ["-quality", "100", "-sample", "1x1", "-optimize"]),
    (["--quality=5", "--gray", "--usual-tables"], ["-quality", "5", "-grayscale"]),
]


def run(*a):
    r = subprocess.run(a, capture_output=True, text=True)
    if r.returncode:
        raise RuntimeError(f"{' '.join(a)}: {r.stderr.strip()[:1500]}")


def pam(path):
    d = open(path, "rb").read()
    at = d.index(b"ENDHDR\n") + 7
    h = dict(x.split(b" ", 1) for x in d[:at].splitlines() if b" " in x)
    return np.frombuffer(d, np.uint8, offset=at).reshape(int(h[b"HEIGHT"]), int(h[b"WIDTH"]), int(h[b"DEPTH"]))


def one(path):
    bad, sizes = [], [0] * 4
    with tempfile.TemporaryDirectory() as t:
        try:
            a = np.array(Image.open(path).convert("RGBA"))
        except (OSError, ValueError, SyntaxError, Image.DecompressionBombError):
            return path, None, sizes
        flat = a[..., :3].astype(int)
        alpha = a[..., 3:].astype(int)
        flat = ((flat * alpha + 255 * (255 - alpha)) * 2 + 255) // 510
        src = t + "/s.png"
        Image.fromarray(a, "RGBA").save(src)
        Image.fromarray(flat.astype(np.uint8), "RGB").save(t + "/s.ppm")
        try:
            run(zimg, "png", src, t + "/a.png", "--as-stored")
            if not np.array_equal(np.array(Image.open(t + "/a.png").convert("RGBA")), a):
                bad.append("png differs")
            run(zimg, "webp", src, t + "/a.webp", "--as-stored")
            run(ref + "/libwebp/b/dwebp", "-quiet", "-pam", t + "/a.webp", "-o", t + "/a.pam")
            if not np.array_equal(pam(t + "/a.pam"), a):
                bad.append("webp differs")
            for mine, theirs in settings:
                run(zimg, "jpeg", src, t + "/a.jpg", "--as-stored", *mine)
                run(ref + "/libjpeg-turbo/b/cjpeg-static", "-baseline", "-dct", "int", *theirs, "-outfile", t + "/b.jpg", t + "/s.ppm")
                if open(t + "/a.jpg", "rb").read() != open(t + "/b.jpg", "rb").read():
                    bad.append("jpeg differs " + " ".join(mine))
            Image.fromarray(a, "RGBA").save(t + "/b.png", optimize=True) if (alpha < 255).any() else Image.fromarray(a[..., :3], "RGB").save(t + "/b.png", optimize=True)
            run(ref + "/libwebp/b/cwebp", "-quiet", "-lossless", "-exact", src, "-o", t + "/b.webp")
            sizes = [os.path.getsize(t + x) for x in ("/a.png", "/b.png", "/a.webp", "/b.webp")]
        except RuntimeError as e:
            bad.append(str(e))
    return path, bad, sizes


if __name__ == "__main__":
    total, good, skipped = np.zeros(4), 0, 0
    with cf.ThreadPoolExecutor(os.cpu_count()) as pool:
        for path, bad, sizes in pool.map(one, sys.argv[3:]):
            if bad is None:
                skipped += 1
                continue
            total += sizes
            good += not bad
            for b in bad:
                print(f"{os.path.basename(path)}: {b}")
    print(f"{good} of {len(sys.argv) - 3 - skipped} pictures right, {skipped} that Pillow does not open skipped; PNG {total[0]:.0f} bytes, Pillow's {total[1]:.0f}; WebP {total[2]:.0f}, cwebp's {total[3]:.0f}")
