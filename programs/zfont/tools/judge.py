#!/usr/bin/env python3
"""Compares zfont with fontTools and FreeType on whole fonts: judge.py DUMP PX CUT FONT...

DUMP is the program that `zig build dump` makes. Of each font: every code point's glyph, every
advance and bearing, every point of every outline (fontTools), and at PX pixels an em every
pixel of every glyph (FreeType draws the same points, unhinted). CUT is coarse or fine. pip: fonttools, freetype-py, numpy."""
import collections, ctypes, multiprocessing, os, subprocess, sys, tempfile
import freetype, numpy
from freetype.raw import *
from fontTools.ttLib import TTFont
from fontTools.ttLib.tables._g_l_y_f import GlyphCoordinates

dump, px, cut, paths = sys.argv[1], float(sys.argv[2]), sys.argv[3], sys.argv[4:]
lib = freetype.get_handle()

def draw(contours, scale):
    """The bitmap of contours of (x, y, on): left, top, width, height, rows."""
    pts = [p for c in contours for p in c]
    n = len(pts)
    points = (FT_Vector * n)(*[FT_Vector(round(x * scale * 64), round(y * scale * 64)) for x, y, _ in pts])
    tags = (ctypes.c_ubyte * n)(*[on for _, _, on in pts])
    ends, at = [], -1
    for c in contours:
        at += len(c)
        ends.append(at)
    o = FT_Outline()
    o.n_contours, o.n_points = len(ends), n
    o.points = points
    o.tags = ctypes.cast(tags, type(o.tags))
    cs = (ctypes.c_short * len(ends))(*ends)
    o.contours = ctypes.cast(cs, type(o.contours))
    o.flags = 0x100  # high precision
    x0 = min(p.x for p in points) >> 6
    y1 = -(-max(p.y for p in points) >> 6)
    w = max(1, -(-max(p.x for p in points) >> 6) - x0)
    h = max(1, y1 - (min(p.y for p in points) >> 6))
    FT_Outline_Translate(ctypes.byref(o), -x0 * 64, (h - y1) * 64)
    buf = (ctypes.c_ubyte * (w * h))()
    b = FT_Bitmap()
    b.rows, b.width, b.pitch, b.num_grays, b.pixel_mode = h, w, w, 256, 2
    b.buffer = ctypes.cast(buf, type(b.buffer))
    e = FT_Outline_Get_Bitmap(lib, ctypes.byref(o), ctypes.byref(b))
    assert e == 0, e
    return x0, -y1, w, h, bytes(buf)

FINE = 8

def fine(contours, scale):
    """The same drawn FINE times as large and averaged, so that neither FreeType's rounding of
    points to 1/64 pixel nor its coarse curves show."""
    x0, y0, w, h, rows = draw(contours, scale * FINE)
    a = numpy.frombuffer(rows, numpy.uint8).reshape(h, w)
    left, top = x0 // FINE, y0 // FINE
    right, bottom = -(-(x0 + w) // FINE), -(-(y0 + h) // FINE)
    big = numpy.zeros(((bottom - top) * FINE, (right - left) * FINE))
    big[y0 - top * FINE :][:h, x0 - left * FINE :][:, :w] = a
    return left, top, big.reshape(bottom - top, FINE, right - left, FINE).mean(axis=(1, 3))

def apart(a, b):
    """The largest difference of two pictures (left, top, pixels)."""
    l, t = min(a[0], b[0]), min(a[1], b[1])
    r, m = max(x[0] + x[2].shape[1] for x in (a, b)), max(x[1] + x[2].shape[0] for x in (a, b))
    d = numpy.zeros((m - t, r - l))
    for sign, x in ((1, a), (-1, b)): d[x[1] - t :, x[0] - l :][: x[2].shape[0], : x[2].shape[1]] += sign * x[2]
    return abs(d).max()

def one(path):
    said, deltas = collections.Counter(), collections.Counter()
    notes = []
    def note(kind, what):
        said[kind] += 1
        if said[kind] <= 3: notes.append(f"  {kind}: {what}")
    with tempfile.NamedTemporaryFile() as f:
        r = subprocess.run([dump, path, str(px), cut, f.name], capture_output=True, text=True)
        if r.returncode: return path, 0, {"crash": 1}, [r.stderr[-600:]], {}
        lines = open(f.name).read().split("\n")[:-1]
    if lines[0].startswith("error"): return path, 0, {lines[0]: 1}, [], {}
    font = TTFont(path, lazy=True)
    glyf, hmtx, order = font["glyf"], font["hmtx"], font.getGlyphOrder()
    ids = {n: i for i, n in enumerate(order)}
    head = [int(x) for x in lines[0].split()[1:]]
    want = [font["head"].unitsPerEm, font["maxp"].numGlyphs, font["hhea"].ascent, font["hhea"].descent, font["hhea"].lineGap]
    if head != want: note("header", (head, want))
    sub = [t for t in font["cmap"].tables if t.isUnicode() and t.format in (4, 12)]
    best = max(sub, key=lambda t: t.format, default=None)
    theirs = {c: ids[n] for c, n in best.cmap.items() if ids[n] != 0} if best else {}
    ours, outlines, count = {}, {}, 0
    for l in lines[1:]:
        k, rest = l[0], l[2:]
        if k == "c":
            c, g = rest.split()
            ours[int(c)] = int(g)
        elif k == "g":
            g, adv, lsb, what = (rest + " ").split(" ", 3)
            g = int(g)
            count += 1
            if [int(adv), int(lsb)] != list(hmtx[order[g]]): note("metrics", (g, adv, lsb, hmtx[order[g]]))
            if what.startswith("error"):
                note(what.strip(), g)
                continue
            got = [[tuple(map(float, p.split(","))) for p in c.split(";")] for c in what.strip().split("|")[:-1]]
            outlines[g] = got
            xy, ends, flags = glyf[order[g]].getCoordinates(glyf)
            if [p[:2] for c in got for p in c] != [(float(x), float(y)) for x, y in xy]:
                far = max((max(abs(p[0] - x), abs(p[1] - y)) for p, (x, y) in zip((p for c in got for p in c), xy)), default=0)
                if far > 0.01 or sum(map(len, got)) != len(xy): note("points", (g, far))
            elif [int(p[2]) for c in got for p in c] != [f & 1 for f in flags]: note("on curve", g)
            elif [len(c) for c in got] != [e - s for s, e in zip([-1] + list(ends), ends)]: note("contours", g)
        elif k == "b":
            g, *r = rest.split()
            g = int(g)
            if r[0] == "error":
                note("bitmap " + r[1], g)
                continue
            left, top, w, h = map(int, r[:4])
            shape = [[(x, y, int(on)) for x, y, on in c] for c in outlines[g]]
            mine = left, top, numpy.frombuffer(bytes.fromhex(r[4]), numpy.uint8).reshape(h, w).astype(float)
            worst = apart(mine, fine(shape, px / head[0]))
            if worst > 4:
                # Where outlines overlap, coverage adds up in a pixel; FreeType does the same.
                x0, y0, fw, fh, rows = draw(shape, px / head[0])
                worst = min(worst, apart(mine, (x0, y0, numpy.frombuffer(rows, numpy.uint8).reshape(fh, fw).astype(float))))
            deltas[int(worst)] += 1
            if worst > (12 if cut == "fine" else 64): note("pixels", (g, worst))
    if ours != theirs:
        d = {c for c in ours.keys() | theirs.keys() if ours.get(c) != theirs.get(c)}
        note("cmap", (len(d), [(hex(c), ours.get(c), theirs.get(c)) for c in sorted(d)[:3]]))
    return path, count, said, notes, deltas

if __name__ == "__main__":
    total, kinds, pixels, fonts = 0, collections.Counter(), collections.Counter(), 0
    with multiprocessing.Pool() as pool:
        for path, count, said, notes, deltas in pool.imap_unordered(one, paths):
            fonts += 1
            total += count
            kinds.update(said)
            pixels.update(deltas)
            if said: print(os.path.basename(path), dict(said), *notes, sep="\n" if notes else " ", flush=True)
    print(f"{fonts} fonts, {total} glyphs at {px} px; differences: {dict(kinds)}")
    print("largest difference of a pixel in a glyph, and glyphs:", dict(sorted(pixels.items())))
