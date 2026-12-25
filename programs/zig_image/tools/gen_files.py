#!/usr/bin/env python3
"""Make more test files with other projects' encoders.   usage: gen_files.py REF OUT

OUT/jpeg: cjpeg and jpegtran over sizes, sampling factors, modes and restart intervals; CMYK and
YCCK from ImageMagick. OUT/gif, OUT/webp: random animations from gifsicle, gif2webp, img2webp and
webpmux. OUT/avif: avifenc over depths, layouts, ranges, matrices, alpha, grids and turns.
"""
import concurrent.futures as cf, itertools, os, random, subprocess, sys
import numpy as np
from PIL import Image

ref, out = sys.argv[1:3]
J, W, A = ref + "/libjpeg-turbo/b/", ref + "/libwebp/b/", ref + "/libavif/b/"
for k in ("jpeg", "gif", "webp", "avif", "src"):
    os.makedirs(f"{out}/{k}", exist_ok=True)
photo = Image.open(ref + "/libjpeg-turbo/testimages/testorig.ppm").convert("RGB")
jobs = []


def run(*a, **k):
    jobs.append((a, k))


def source(w, h, ext="ppm", alpha=False):
    p = f"{out}/src/{w}x{h}{'a' if alpha else ''}.{ext}"
    if not os.path.exists(p):
        im = photo.crop((40, 20, 40 + min(w, 180), 20 + min(h, 120))).resize((w, h))
        if alpha:
            y, x = np.mgrid[0:h, 0:w]
            im.putalpha(Image.fromarray(((x * 7 + y * 5) % 256).astype(np.uint8)))
        im.save(p)
    return p


samples = ["1x1", "2x1", "1x2", "2x2", "4x1", "1x4", "4x2", "2x4", "4x1,1x1,2x1", "2x2,2x1,1x1", "1x1,2x2,2x2", "3x1", "3x2,1x1,1x2", "1x1,1x1,1x2"]
for (w, h), s in itertools.product([(1, 1), (2, 3), (3, 2), (5, 7), (8, 8), (16, 17), (17, 16), (33, 31), (64, 48), (227, 149)], samples):
    for mode in ([], ["-progressive"], ["-restart", "1"], ["-optimize", "-quality", "30", "-restart", "3B"]):
        run(J + "cjpeg-static", *mode, "-sample", s, "-outfile", f"{out}/jpeg/{w}x{h}-{s.replace(',', '_')}-{''.join(mode)}.jpg", source(w, h))
for q in (1, 5, 50, 95, 100):
    run(J + "cjpeg-static", "-quality", str(q), "-outfile", f"{out}/jpeg/q{q}.jpg", source(227, 149))
run(J + "cjpeg-static", "-rgb", "-outfile", f"{out}/jpeg/rgb.jpg", source(227, 149))
run(J + "cjpeg-static", "-grayscale", "-progressive", "-outfile", f"{out}/jpeg/gray.jpg", source(227, 149))
run(J + "cjpeg-static", "-scans", f"{out}/src/scans", "-outfile", f"{out}/jpeg/scans.jpg", source(227, 149))
open(f"{out}/src/scans", "w").write("0;\n1;\n2;\n")  # sequential, a scan for each component
for mode in ("None", "JPEG", "Plane"):
    for s in ("1x1", "2x2"):
        run("convert", source(227, 149), "-colorspace", "CMYK", "-interlace", mode, "-sampling-factor", s, f"{out}/jpeg/cmyk-{mode}-{s}.jpg")

rng = random.Random(20261225)


def frame(w, h, seed, colors=None):
    r = np.random.default_rng(seed)
    a = np.zeros((h, w, 4), np.uint8)
    y, x = np.mgrid[0:h, 0:w]
    for c in range(3):
        a[..., c] = (x * r.integers(1, 9) + y * r.integers(1, 9) + r.integers(256)) % 256
    a[..., 3] = 255 if seed % 3 == 0 else np.clip((np.hypot(x - w / 2, y - h / 2) * r.integers(2, 12)), 0, 255)
    im = Image.fromarray(a)
    if colors:
        q = im.convert("RGB").quantize(colors)
        if seed % 3:
            q.info["transparency"] = int(r.integers(colors))
        return q
    return im


def gif(i):
    r = random.Random(i)
    w, h = r.randrange(1, 90), r.randrange(1, 70)
    args = ["gifsicle", "--no-warnings", "--logical-screen", f"{w}x{h}"]
    for k in range(r.randrange(1, 9)):
        fw, fh = r.randrange(1, w + 1), r.randrange(1, h + 1)
        p = f"{out}/src/g{i}_{k}.gif"
        im = frame(fw, fh, i * 100 + k, r.choice([2, 3, 4, 16, 200]))
        im.save(p, interlace=r.randrange(2), optimize=False)
        args += ["--position", f"{r.randrange(0, w - fw + 1)},{r.randrange(0, h - fh + 1)}", "--disposal", r.choice(["none", "asis", "background", "previous"]), "--delay", str(r.randrange(2, 50)), p]
    subprocess.run(args + (["-O2"] if r.random() < .3 else []) + ["-o", f"{out}/gif/r{i}.gif"], check=True)


def webp(i):
    r = random.Random(i)
    w, h = r.randrange(1, 90), r.randrange(1, 70)
    args = [W + "webpmux"]
    for k in range(r.randrange(2, 9)):
        fw, fh = r.choice([(w, h), (r.randrange(1, w + 1), r.randrange(1, h + 1))])
        p = f"{out}/src/w{i}_{k}"
        frame(fw, fh, i * 100 + k).save(p + ".png")
        subprocess.run([W + "cwebp", "-quiet", *r.choice([["-lossless"], ["-q", str(r.randrange(101))], ["-q", "60", "-alpha_q", "50"], ["-preset", "drawing", "-m", "6"]]), p + ".png", "-o", p + ".webp"], check=True)
        x, y = r.randrange(0, w - fw + 1) & ~1, r.randrange(0, h - fh + 1) & ~1
        args += ["-frame", p + ".webp", f"+{r.randrange(200)}+{x}+{y}+{r.randrange(2)}{r.choice(['+b', '-b'])}"]
    r2 = subprocess.run(args + ["-loop", str(r.randrange(5)), "-o", f"{out}/webp/r{i}.webp"], capture_output=True, text=True)
    if r2.returncode:
        print("webpmux:", r2.stderr.strip())


png, pnga = source(227, 149, "png"), source(227, 149, "png", True)
for i, a in enumerate([["-lossless", "-z", str(z)] for z in (0, 6, 9)] + [["-near_lossless", "40"], ["-q", "10", "-f", "80", "-sharpness", "5"], ["-segments", "4", "-sns", "100"], ["-nostrong", "-f", "60"], ["-partition_limit", "50"], ["-alpha_filter", "best"], ["-alpha_method", "0"], ["-exact", "-lossless"]]):
    for k, p in enumerate((png, pnga)):
        run(W + "cwebp", "-quiet", *a, p, "-o", f"{out}/webp/s{i}_{k}.webp")
for (w, h) in ((1, 1), (2, 1), (15, 17), (16, 16), (33, 1), (1, 40)):
    run(W + "cwebp", "-quiet", "-q", "40", source(w, h, "png"), "-o", f"{out}/webp/z{w}x{h}.webp")

E = [A + "avifenc", "-s", "8", "-c", "aom", "-j", "1"]
n = 0
for y, d, r, a in itertools.product(("444", "422", "420", "400"), ("8", "10"), ("full", "limited"), (png, pnga)):
    run(*E, "-y", y, "-d", d, "-r", r, "-q", "60", a, f"{out}/avif/{y}-{d}-{r}-{'a' if a == pnga else 'o'}.avif")
for m in (1, 5, 6, 9, 0):
    run(*E, "--cicp", f"1/13/{m}", "-y", "444" if m == 0 else "420", png, f"{out}/avif/matrix{m}.avif")
for k in range(4):
    run(*E, "--irot", str(k), pnga, f"{out}/avif/irot{k}.avif")
for k in range(2):
    run(*E, "--imir", str(k), "--irot", "1", png, f"{out}/avif/imir{k}.avif")
run(*E, "--clap", "101,1,51,1,3,1,5,1", "-y", "444", png, f"{out}/avif/clap.avif")
run(*E, "--lossless", png, f"{out}/avif/lossless.avif")
run(*E, "--premultiply", pnga, f"{out}/avif/premultiplied.avif")
big = source(448, 320, "png", True)
run(*E, "--autotiling", "-g", "2x2", big, big, big, big, f"{out}/avif/grid.avif") if False else run(*E, "-g", "3x2", *[source(128, 128, "png")] * 6, f"{out}/avif/grid.avif")
for w, h in ((1, 1), (2, 3), (15, 17), (64, 1)):
    run(*E, source(w, h, "png", True), f"{out}/avif/z{w}x{h}.avif")


def go(j):
    a, k = j
    r = subprocess.run(a, capture_output=True, text=True, **k)
    if r.returncode:
        print("failed:", " ".join(a)[-160:], r.stderr.strip()[-200:])


with cf.ThreadPoolExecutor(os.cpu_count()) as pool:
    list(pool.map(go, jobs))
    list(pool.map(gif, range(150)))
    list(pool.map(webp, range(150)))
for k in ("jpeg", "gif", "webp", "avif"):
    print(k, len(os.listdir(f"{out}/{k}")))
