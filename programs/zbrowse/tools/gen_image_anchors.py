#!/usr/bin/env python3
"""Writes the picture test data: JPEG and GIF files made by Pillow (libjpeg-turbo), WebP
by cwebp, and what
Pillow decodes from them and from PngSuite.

usage: python3 -I tools/gen_image_anchors.py testdata/images

expected.zz is zlib-compressed: for each file, sorted by name, a line "name width height\n"
followed by straight-alpha RGBA bytes.
"""
import glob, io, math, os, subprocess, sys, tempfile, zlib
from PIL import Image

root = sys.argv[1]


def scene(w, h):
    im = Image.new("RGB", (w, h))
    px = im.load()
    for y in range(h):
        for x in range(w):
            r = int(127 + 120 * math.sin(x / 9))
            g = int(255 * y / max(1, h - 1))
            b = 220 if (x - w / 2) ** 2 + (y - h / 2) ** 2 < (min(w, h) / 3) ** 2 else 40
            px[x, y] = (r, g, b)
    return im


jobs = {
    "base420.jpg": (scene(67, 45), dict(quality=90, subsampling=2)),
    "base422.jpg": (scene(64, 48), dict(quality=80, subsampling=1)),
    "base444.jpg": (scene(33, 50), dict(quality=95, subsampling=0)),
    "grey.jpg": (scene(41, 23).convert("L"), dict(quality=85)),
    "prog420.jpg": (scene(80, 61), dict(quality=85, subsampling=2, progressive=True)),
    "prog444.jpg": (scene(17, 13), dict(quality=92, subsampling=0, progressive=True)),
    "proggrey.jpg": (scene(50, 50).convert("L"), dict(quality=75, progressive=True)),
    "restart.jpg": (scene(70, 40), dict(quality=85, subsampling=2, restart_marker_blocks=3)),
    "cmyk.jpg": (scene(48, 32).convert("CMYK"), dict(quality=95)),
    "tiny.jpg": (scene(1, 1), dict(quality=90)),
}
for name, (im, kw) in jobs.items():
    im.save(os.path.join(root, name), "JPEG", **kw)
pal = scene(61, 37).quantize(200)
pal.save(os.path.join(root, "plain.gif"), interlace=0)
pal.save(os.path.join(root, "interlaced.gif"), interlace=1)
two = scene(20, 20).quantize(4)
two.save(os.path.join(root, "clear.gif"), transparency=1, interlace=0)


def seen_through(w, h):
    im = scene(w, h).convert("RGBA")
    im.putalpha(Image.radial_gradient("L").resize((w, h)))
    return im


webp = {
    "lossy": (scene(67, 45), "-q 60"),
    "lossy-low": (scene(90, 70), "-q 5 -m 6"),
    "lossy-high": (scene(40, 33), "-q 98"),
    "lossy-simple": (scene(61, 50), "-q 20 -nostrong -f 80"),
    "lossy-sharp": (scene(61, 50), "-q 30 -strong -f 60 -sharpness 6"),
    "lossy-segments": (scene(70, 90), "-q 50 -segments 4 -sns 100"),
    "lossy-fast": (scene(50, 40), "-q 40 -m 0"),
    "lossy-tiny": (scene(1, 1), "-q 80"),
    "lossy-alpha": (seen_through(66, 47), "-q 60"),
    "lossy-alpha-raw": (seen_through(33, 20), "-q 60 -alpha_method 0 -alpha_filter none"),
    "lossy-alpha-best": (seen_through(50, 60), "-q 60 -alpha_filter best -alpha_q 60"),
    "lossless": (scene(67, 45), "-lossless -z 9"),
    "lossless-fast": (scene(64, 40), "-lossless -z 0"),
    "lossless-alpha": (seen_through(45, 52), "-lossless -exact"),
    "lossless-2": (scene(41, 30).quantize(2).convert("RGB"), "-lossless"),
    "lossless-4": (scene(41, 30).quantize(4).convert("RGB"), "-lossless"),
    "lossless-16": (scene(41, 30).quantize(16).convert("RGB"), "-lossless"),
    "lossless-200": (scene(90, 60).quantize(200).convert("RGB"), "-lossless -z 9"),
}
with tempfile.TemporaryDirectory() as tmp:
    for name, (im, how) in webp.items():
        im.save(os.path.join(tmp, "in.png"))
        subprocess.run(["cwebp", "-quiet", *how.split(), os.path.join(tmp, "in.png"), "-o", os.path.join(root, name + ".webp")], check=True)
seen_through(40, 30).save(os.path.join(root, "moving.webp"), save_all=True, append_images=[seen_through(40, 30).rotate(90)], duration=50, lossless=True)

out = io.BytesIO()
files = sorted(glob.glob(os.path.join(root, "*.webp")) + glob.glob(os.path.join(root, "*.jpg")) + glob.glob(os.path.join(root, "*.gif")) + glob.glob(os.path.join(root, "pngsuite", "*.png")))
for f in files:
    name = os.path.relpath(f, root)
    if os.path.basename(f).startswith("x"):
        continue  # deliberately damaged
    im = Image.open(f)
    im.load()
    if im.mode == "L" and "transparency" in im.info:
        # Pillow scales grey below 8 bits up but leaves the transparent value unscaled
        # (tbbn0g04: key 15 of 15 is white, 255).
        depth = open(f, "rb").read()[24]
        im.info["transparency"] = im.info["transparency"] * 255 // ((1 << min(depth, 8)) - 1)
    if im.mode in ("I;16", "I;16B", "I"):
        key = im.info.get("transparency")
        g = im.convert("I")
        rgba = Image.new("RGBA", im.size)
        rgba.putdata([(v >> 8, v >> 8, v >> 8, 0 if v == key else 255) for v in g.getdata()])
        im = rgba
    out.write(f"{name} {im.width} {im.height}\n".encode())
    out.write(im.convert("RGBA").tobytes())
open(os.path.join(root, "expected.zz"), "wb").write(zlib.compress(out.getvalue(), 9))
