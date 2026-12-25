#!/usr/bin/env python3
"""Compare zimg's pixels with those of other decoders, file by file.

usage: compare.py ZIMG REF KIND FILE...      (REF: folder with libwebp/b, libjpeg-turbo/b, libavif/b)

KIND: png (libpng through its simplified interface), apng and gif (Pillow, or where that
differs ffmpeg for apng; for gif libwebp's gif2webp and anim_dump, which like browsers do not paint
the background colour), jpeg (djpeg),
webp (dwebp and anim_dump), avif (avifdec). Colour under alpha 0 is not compared. Prints a line
for each file that differs, then totals. Tolerances: apng 2 (blending rounds differently in
Pillow), everything else 0; avif prints its largest differences.
"""
import concurrent.futures as cf, ctypes, glob, hashlib, inspect, os, pickle, struct, subprocess, sys, tempfile, zlib
import numpy as np
from PIL import Image, ImageFile

zimg, ref, kind = sys.argv[1:4]
files = sys.argv[4:]


def ours(path, *flags):
    with tempfile.TemporaryDirectory() as t:
        r = subprocess.run([zimg, "raw", path, t + "/o", *flags], capture_output=True, text=True, timeout=300)
        if r.returncode < 0 or "panic" in r.stderr:
            raise SystemExit(f"CRASH {path}\n{r.stderr[:2000]}")
        if r.returncode:
            return r.stderr.strip().split(": ")[-1]
        d = open(t + "/o", "rb").read()
    out, i = [], 0
    while i < len(d):
        e = d.index(b"\n", i)
        w, h, ms = map(int, d[i:e].split())
        a = np.frombuffer(d, np.uint8, w * h * 4, e + 1).reshape(h, w, 4)
        out.append((a, ms))
        i = e + 1 + w * h * 4
    return out


def pnm(d):
    """PPM, PGM or PAM to RGBA."""
    if d[:2] == b"P7":
        end = d.index(b"ENDHDR\n") + 7
        f = dict(l.split(None, 1) for l in d[:end].decode().splitlines() if " " in l)
        w, h, n = int(f["WIDTH"]), int(f["HEIGHT"]), int(f["DEPTH"])
    else:
        p = d.split(None, 4)
        w, h, n = int(p[1]), int(p[2]), 3 if p[0] == b"P6" else 1
        end = len(d) - w * h * n
    a = np.frombuffer(d, np.uint8, w * h * n, end).reshape(h, w, n)
    if n == 1:
        a = np.repeat(a, 3, 2)
    if n != 4:
        a = np.dstack([a, np.full((h, w), 255, np.uint8)])
    return a


class PngImage(ctypes.Structure):
    _fields_ = [("opaque", ctypes.c_void_p), ("version", ctypes.c_uint32), ("width", ctypes.c_uint32), ("height", ctypes.c_uint32),
                ("format", ctypes.c_uint32), ("flags", ctypes.c_uint32), ("colormap_entries", ctypes.c_uint32),
                ("warning_or_error", ctypes.c_uint32), ("message", ctypes.c_char * 64)]


def libpng(d, gamma=False):
    lib = ctypes.CDLL("libpng16.so.16")
    if not gamma:  # libpng would apply it
        o, i = d[:8], 8
        while i + 12 <= len(d):
            n = struct.unpack(">I", d[i:i + 4])[0]
            if d[i + 4:i + 8] not in (b"gAMA", b"cHRM", b"sRGB", b"iCCP"):
                o += d[i:i + 12 + n]
            i += 12 + n
        d = o
    im = PngImage(version=1)
    if not lib.png_image_begin_read_from_memory(ctypes.byref(im), d, ctypes.c_size_t(len(d))):
        return None
    im.format = 3  # RGBA
    im.flags |= 4  # 16-bit samples are sRGB, not linear
    buf = ctypes.create_string_buffer(im.width * im.height * 4)
    if not lib.png_image_finish_read(ctypes.byref(im), None, buf, 0, None):
        return None
    return np.frombuffer(buf.raw, np.uint8).reshape(im.height, im.width, 4)


def pillow(path):
    out = []
    im = Image.open(path)
    # A default picture outside the animation counts as a frame there.
    skip = 1 if getattr(im, "default_image", False) and im.n_frames > 1 else 0
    for i in range(skip, getattr(im, "n_frames", 1)):
        im.seek(i)
        im.load()
        out.append((np.array(im.convert("RGBA")), im.info.get("duration", 0)))
    return out


def theirs(path):
    d = open(path, "rb").read()
    if kind == "png":
        name = os.path.basename(path)
        if name[3:] in ("i0g16.png", "i2c16.png", "i4a16.png", "i6a16.png"):
            # libpng's simplified interface gets these wrong; PngSuite has each one not interlaced.
            d = open(os.path.join(os.path.dirname(path), "basn" + name[4:]), "rb").read()
        a = libpng(d)
        return None if a is None else [(a, 0)]
    if kind in ("apng", "gif"):
        return pillow(path)
    if kind == "jpeg":
        r = subprocess.run([ref + "/libjpeg-turbo/b/djpeg-static", "-pnm", path], capture_output=True)
        return None if r.returncode not in (0, 2) else [(pnm(r.stdout), 0)]  # 2: with warnings
    if kind == "webp":
        with tempfile.TemporaryDirectory() as t:
            if b"ANMF" in d:
                r = subprocess.run([ref + "/libwebp/b/anim_dump", "-pam", "-folder", t, "-prefix", "f_", path], capture_output=True)
                return None if r.returncode else [(pnm(open(f, "rb").read()), None) for f in sorted(glob.glob(t + "/f_*"))]
            r = subprocess.run([ref + "/libwebp/b/dwebp", "-quiet", "-pam", path, "-o", t + "/o"], capture_output=True)
            return None if r.returncode else [(pnm(open(t + "/o", "rb").read()), 0)]
    if kind == "avif":
        with tempfile.TemporaryDirectory() as t:
            r = subprocess.run([ref + "/libavif/b/avifdec", "-d", "8", "--index", "all" if b"avis" in d[:40] else "0", "--ignore-icc", path, t + "/o.png"], capture_output=True)
            return None if r.returncode else [(np.array(Image.open(f).convert("RGBA")), None) for f in sorted(glob.glob(t + "/o*.png"))]


def remembered(path):
    """What the reference made of a file: it is always the same, and some of them are slow."""
    key = hashlib.sha256(b"\0".join([kind.encode(), os.path.basename(path).encode(), open(path, "rb").read(), inspect.getsource(theirs).encode(), inspect.getsource(pillow).encode(), inspect.getsource(libpng).encode()])).hexdigest()
    at = os.path.join(ref, "remembered", key)
    if os.path.exists(at):
        return pickle.loads(zlib.decompress(open(at, "rb").read()))
    out = theirs(path)
    os.makedirs(os.path.dirname(at), exist_ok=True)
    with open(at + f".{os.getpid()}", "wb") as f:
        f.write(zlib.compress(pickle.dumps(out), 1))
    os.replace(f.name, at)
    return out


def second(path, frames):
    """Another decoder's frames, for apng and gif."""
    h, w = frames[0][0].shape[:2]
    if kind == "apng":
        r = subprocess.run(["ffmpeg", "-v", "error", "-i", path, "-f", "rawvideo", "-pix_fmt", "rgba", "-vsync", "0", "-"], capture_output=True)
    else:
        with tempfile.TemporaryDirectory() as t:
            subprocess.run([ref + "/libwebp/b/gif2webp", "-quiet", path, "-o", t + "/o.webp"], capture_output=True)
            subprocess.run([ref + "/libwebp/b/anim_dump", "-pam", "-folder", t, "-prefix", "f_", t + "/o.webp"], capture_output=True)
            return [(pnm(open(f, "rb").read()), None) for f in sorted(glob.glob(t + "/f_*"))]
    if len(r.stdout) != len(frames) * w * h * 4:
        return None
    return [(np.frombuffer(r.stdout, np.uint8, w * h * 4, k * w * h * 4).reshape(h, w, 4), None) for k in range(len(frames))]


def one(path):
    name = os.path.basename(path)
    try:
        b = remembered(path)
    except (OSError, SyntaxError, ValueError, EOFError, Image.DecompressionBombError, zlib.error, struct.error):
        b = None
    a = ours(path, "--stored-colours" if kind == "avif" else "--as-stored", *(["--still"] if kind == "png" else []))
    if isinstance(a, str) or b is None:
        both = isinstance(a, str) and b is None
        return ("refused" if both else "differ", f"{name}: ours {a if isinstance(a, str) else 'ok'}, theirs {'refused' if b is None else 'ok'}")
    why = judge(a, b)
    if why and kind == "avif" and (b[0][0][..., 0] == b[0][0][..., 2]).all():
        # avifdec copies 8-bit grey into a PNG without expanding a limited range; its 16-bit
        # output goes through libavif's conversion.
        with tempfile.TemporaryDirectory() as t:
            subprocess.run([ref + "/libavif/b/avifdec", "-d", "16", "--index", "0", "--ignore-icc", path, t + "/o.png"], capture_output=True)
            g = np.array(Image.open(t + "/o.png"))
        if g.ndim == 2:
            g = np.floor(g / 257 + 0.5).astype(np.uint8)
            c = [(np.dstack([g, g, g, np.full_like(g, 255)]), None)]
            if not judge(a, c):
                return "same as the 16-bit output", ""
    if why and kind in ("apng", "gif"):
        c = second(path, a)
        if kind == "gif":  # gif2webp joins frames that look the same
            a, c = distinct(a), distinct(c)
        if c and not judge(a, c):
            return "same as the second decoder", f"{name}: Pillow's {why}"
    return ("differ", f"{name}: {why}") if why else ("same", "")


def distinct(frames):
    out = []
    for f, ms in frames:
        f = np.where(f[..., 3:] == 0, 0, f)
        if not out or out[-1][0].shape != f.shape or (out[-1][0] != f).any():
            out.append((f, None))
    return out


def judge(a, b):
    if len(a) != len(b):
        return f"{len(b)} frames, not {len(a)}"
    worst, off = 0, 0
    for i, ((x, ms), (y, dur)) in enumerate(zip(a, b)):
        if x.shape != y.shape:
            return f"frame {i} is {y.shape}, not {x.shape}"
        x = np.where(x[..., 3:] == 0, 0, x).astype(int)
        y = np.where(y[..., 3:] == 0, 0, y).astype(int)
        k = np.abs(x - y)
        worst = max(worst, int(k.max()))
        off = max(off, float((k > 0).mean()))
        if dur is not None and len(a) > 1 and ms is not None and abs(dur - ms) > 1:
            return f"frame {i} lasts {dur} ms, not {ms}"
    if worst > (2 if kind == "apng" else 0):
        return f"values are off by up to {worst}, {off:.2%} of them"
    return None


if __name__ == "__main__":
    count = {}
    with cf.ThreadPoolExecutor(os.cpu_count()) as pool:
        for what, line in pool.map(one, files):
            count[what] = count.get(what, 0) + 1
            if line:
                print(what, line)
    print(kind, len(files), "files:", count)
