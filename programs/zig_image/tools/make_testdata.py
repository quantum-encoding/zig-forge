#!/usr/bin/env python3
"""Fill testdata/ with files of other projects and what their decoders make of them.

usage: make_testdata.py ZIMG REF DATA OUT     (REF: reference builds and checkouts, DATA: gen_files.py's
output with pngsuite/ and icc/ beside it)

OUT/manifest.txt has a line for each file: name, SHA-256 of the file, reference, size, and for each
frame its time in ms ("-" when the reference does not give one) and the first half of the SHA-256
of its RGBA bytes, with colour under alpha 0 set to 0. Those hashes are of the reference's output,
never of ours; a file is left out when neither reference agrees with zimg to the bit, and is named.
OUT/encoded.txt has the SHA-256 of what cjpeg writes for the encoder's settings, and of our PNG and
WebP files that Pillow and dwebp read back exactly: those last two only show that nothing changed.
"""
import ctypes, glob, hashlib, os, shutil, struct, subprocess, sys, tempfile

zimg, ref, data, out = sys.argv[1:5]
here = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, here)
sys.argv = ["compare.py", zimg, ref, ""]
import compare
import numpy as np
from PIL import Image, ImageCms, ImageOps

P = ref + "/Pillow/Tests/images/"


def small(pattern, most):
    return sorted(f for f in glob.glob(pattern) if os.path.getsize(f) <= most)


def some(pattern, step, most=1 << 30):
    return small(pattern, most)[::step]


sets = {
    "png": [("pngsuite", small(data + "/pngsuite/*.png", 1 << 20))],
    "apng": [("apng", small(P + "apng/*.png", 6000))],
    "jpeg": [("jpeg", some(data + "/jpeg/*.jpg", 9, 9000) + small(data + "/jpeg/cmyk*.jpg", 30000) + small(data + "/jpeg/q[15].jpg", 9000) + [data + "/jpeg/gray.jpg", data + "/jpeg/scans.jpg", data + "/jpeg/rgb.jpg"])],
    "gif": [("gif", some(data + "/gif/r*.gif", 4))],
    "webp": [("webp", small(ref + "/libwebp-test-data/*.webp", 5000)), ("webp", some(data + "/webp/[rz]*.webp", 6, 12000)), ("webp", some(data + "/webp/s*.webp", 5, 9000))],
    "avif": [("avif", small(ref + "/libavif/tests/data/*.avif", 8000)), ("avif", small(data + "/avif/*.avif", 6000) + [data + "/avif/premultiplied.avif"])],
}


def digest(b):
    return hashlib.sha256(b).hexdigest()


def frames(list_):
    words = []
    for a, ms in list_:
        a = np.where(a[..., 3:] == 0, 0, a).astype(np.uint8)
        words.append(f"{'-' if ms is None else ms}:{digest(a.tobytes())[:32]}")
    return words


def exact(a, b):
    kind, compare.kind = compare.kind, "exact"
    try:
        return compare.judge(a, b) is None
    finally:
        compare.kind = kind


names = {"png": "libpng", "apng": "Pillow", "jpeg": "djpeg", "gif": "Pillow", "webp": "libwebp", "avif": "avifdec"}
lines, seen, notes = [], set(), []
for kind, groups in sets.items():
    compare.kind = kind
    for folder, files in groups:
        os.makedirs(f"{out}/{folder}", exist_ok=True)
        for f in files:
            name = f"{folder}/{os.path.basename(f)}"
            if name in seen:
                continue
            seen.add(name)
            try:
                b = compare.remembered(f)
            except Exception:
                b = None
            a = compare.ours(f, "--stored-colours" if kind == "avif" else "--as-stored", *(["--still"] if kind == "png" else []))
            d = open(f, "rb").read()
            by = names[kind]
            if isinstance(a, str) and b is None:
                words = ["refused"]
            elif isinstance(a, str) or b is None:
                notes.append(f"{name}: ours {a if isinstance(a, str) else 'ok'}, {by} {'refused' if b is None else 'ok'}")
                continue
            else:
                if not exact(a, b):
                    c = compare.second(f, a) if kind in ("apng", "gif") else None
                    if kind == "gif" and c:
                        by, b = "libwebp-distinct", compare.distinct(c)
                        a = compare.distinct(a)
                    elif c:
                        by, b = "ffmpeg", c
                    if not c or not exact(a, b):
                        notes.append(f"{name}: no exact reference")
                        continue
                if len(b) == 1:
                    b = [(b[0][0], None)]
                h, w = b[0][0].shape[:2]
                words = [f"{w}x{h}", *frames(b)]
            shutil.copyfile(f, f"{out}/{name}")
            lines.append(" ".join([name, digest(d), by, *words]))

# Turned upright by Pillow from the EXIF block.
os.makedirs(out + "/orientation", exist_ok=True)
base = Image.open(data + "/src/33x31.ppm")
for i in range(1, 9):
    for ext in ("jpg", "png", "webp"):
        name = f"orientation/{i}.{ext}"
        e = Image.Exif()
        e[274] = i
        base.save(f"{out}/{name}", exif=e, **({"quality": 90} if ext == "jpg" else {"lossless": True} if ext == "webp" else {}))
        a = np.array(ImageOps.exif_transpose(Image.open(f"{out}/{name}")).convert("RGBA"))
        lines.append(" ".join([name, digest(open(f"{out}/{name}", "rb").read()), "Pillow", f"{a.shape[1]}x{a.shape[0]}", *frames([(a, None)])]))
open(out + "/manifest.txt", "w").write("\n".join(lines) + "\n")

# Little CMS on 4096 colours: byte k of the input is (k * 151 + k // 256 * 7) % 256.
os.makedirs(out + "/icc", exist_ok=True)
goal = open(ref + "/libavif/tests/data/sRGB2014.icc", "rb").read()
sys.argv = ["", zimg, "", ref + "/libavif/tests/data/sRGB2014.icc"]
import compare_color as cc
for n in ("AdobeCompat-v2", "AdobeCompat-v4", "DisplayP3-v4", "DisplayP3-v2-magic", "ProPhoto-v4", "Rec2020-v2-micro", "sGrey-v2-micro", "sGrey-v4", "CGATS001Compat-v2-micro", "sRGB-v4", "sRGB-v2-nano"):
    d = open(f"{data}/icc/c/profiles/{n}.icc", "rb").read()
    size = {b"RGB ": 3, b"GRAY": 1, b"CMYK": 4}[d[16:20]]
    a = np.array([(k * 151 + k // 256 * 7) % 256 for k in range(4096 * size)], np.uint8).reshape(-1, size)
    fmt = {3: cc.RGB8, 1: cc.GRAY8, 4: 6 << 16 | 4 << 3 | 1}[size]
    o = cc.convert(cc.lcms.cmsOpenProfileFromMem(d, len(d)), fmt, 255 - a if size == 4 else a)
    open(f"{out}/icc/{n}.icc", "wb").write(d)
    open(f"{out}/icc/{n}.rgb", "wb").write(o.astype(np.uint8).tobytes())

# Encoders.
import compare_encoders as ce
rows = []
for name in ("pngsuite/basn2c08.png", "pngsuite/basn6a08.png", "pngsuite/basn3p04.png", "pngsuite/basn0g16.png", "pngsuite/tbbn3p08.png", "orientation/1.png"):
    f = f"{out}/{name}"
    a = np.array(Image.open(f).convert("RGBA")) if "g16" not in name else compare.libpng(open(f, "rb").read())
    with tempfile.TemporaryDirectory() as t:
        flat = ((a[..., :3].astype(int) * a[..., 3:] + 255 * (255 - a[..., 3:].astype(int))) * 2 + 255) // 510
        Image.fromarray(flat.astype(np.uint8), "RGB").save(t + "/s.ppm")
        for mine, theirs in ce.settings:
            ce.run(ref + "/libjpeg-turbo/b/cjpeg-static", "-baseline", "-dct", "int", *theirs, "-outfile", t + "/b.jpg", t + "/s.ppm")
            rows.append(f"{name} jpeg {digest(open(t + '/b.jpg', 'rb').read())} {' '.join(mine)}")
        ce.run(zimg, "png", f, t + "/a.png", "--as-stored")
        assert np.array_equal(np.array(Image.open(t + "/a.png").convert("RGBA")), a), name
        rows.append(f"{name} png {digest(open(t + '/a.png', 'rb').read())}")
        ce.run(zimg, "webp", f, t + "/a.webp", "--as-stored")
        ce.run(ref + "/libwebp/b/dwebp", "-quiet", "-pam", t + "/a.webp", "-o", t + "/a.pam")
        assert np.array_equal(ce.pam(t + "/a.pam"), a), name
        rows.append(f"{name} webp {digest(open(t + '/a.webp', 'rb').read())}")
open(out + "/encoded.txt", "w").write("\n".join(rows) + "\n")
print(len(lines), "files,", len(rows), "encodings; left out:")
print("\n".join(notes))
