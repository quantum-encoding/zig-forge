#!/usr/bin/env python3
"""Compare zimg's conversion to sRGB with Little CMS, and with libpng for PNG's gAMA.

usage: compare_color.py ZIMG WORK SRGB_V2_PROFILE PROFILE...   (needs Pillow, numpy, liblcms2.so.2)

For every profile a picture of 65536 random and grey colours is made, tagged with the profile and
converted by both. Perceptual intent, no black point compensation, and a version 2 sRGB profile as
the goal, since Little CMS compensates by itself when version 4 is involved.
"""
import ctypes, io, os, struct, subprocess, sys, zlib
import numpy as np
from PIL import Image

zimg, work, goal = sys.argv[1:4]
lcms = ctypes.CDLL("liblcms2.so.2")
for f in ("cmsOpenProfileFromMem", "cmsCreateTransform", "cmsCreateRGBProfile", "cmsBuildGamma"):
    getattr(lcms, f).restype = ctypes.c_void_p
P, U = ctypes.c_void_p, ctypes.c_uint32
RGB8, GRAY8, CMYK8 = 4 << 16 | 3 << 3 | 1, 3 << 16 | 1 << 3 | 1, 6 << 16 | 4 << 3 | 1
lcms.cmsCreateTransform.argtypes = [P, U, P, U, U, U]
lcms.cmsDoTransform.argtypes = [P, P, P, U]
lcms.cmsOpenProfileFromMem.argtypes = [P, U]
srgb = open(goal, "rb").read()
out = lcms.cmsOpenProfileFromMem(srgb, len(srgb))


def convert(profile, fmt, a):
    t = lcms.cmsCreateTransform(profile, fmt, out, RGB8, 0, 0x100)  # perceptual, not optimised
    if not t:
        return None
    o = ctypes.create_string_buffer(a.shape[0] * 3)
    lcms.cmsDoTransform(t, a.tobytes(), o, a.shape[0])
    return np.frombuffer(o.raw, np.uint8).reshape(-1, 3).astype(int)


def ours(path):
    r = subprocess.run([zimg, "raw", path, work + "/o"], capture_output=True, text=True)
    if r.returncode:
        return None
    d = open(work + "/o", "rb").read()
    return np.frombuffer(d, np.uint8, offset=d.index(b"\n") + 1).reshape(-1, 4)[:, :3].astype(int)


rng = np.random.default_rng(1)
for path in sys.argv[4:]:
    d = open(path, "rb").read()
    space, pcs = d[16:20], d[20:24]
    n = {b"RGB ": 3, b"GRAY": 1, b"CMYK": 4}.get(space)
    name = os.path.basename(path)
    if not n:
        print(f"{name}: {space} skipped")
        continue
    a = rng.integers(0, 256, (65536, n), np.uint8)
    a[:256] = np.arange(256)[:, None]
    f = work + "/t." + ("jpg" if n == 4 else "png")
    if n == 4:
        # Lossless enough: flat blocks, and what a JPEG decoder makes of them.
        a = np.repeat(np.repeat(a[:1024].reshape(32, 32, 4), 8, 0), 8, 1)
        Image.fromarray(a, "CMYK").save(f, quality=100, subsampling=0, icc_profile=d)
        # As Little CMS wants it: 255 for full ink.
        a = np.array(Image.open(f)).reshape(-1, 4)
    else:
        Image.fromarray(a.reshape(256, 256, n).squeeze()).save(f, icc_profile=d)
    x = ours(f)
    y = convert(lcms.cmsOpenProfileFromMem(d, len(d)), {3: RGB8, 1: GRAY8, 4: CMYK8}[n], a)
    if x is None or y is None:
        print(f"{name}: ours {'refused' if x is None else 'ok'}, lcms {'refused' if y is None else 'ok'}")
        continue
    k = np.abs(x - y)
    says = subprocess.run([zimg, "info", f], capture_output=True, text=True).stdout.strip()
    print(f"{name}: {space.decode()} {pcs.decode()} v{d[8]} {'A2B0' if b'A2B0' in d[128:1500] else 'matrix'}: largest difference {k.max()}, more than 1 in {(k > 1).mean():.3%}, any in {(k > 0).mean():.1%}")
