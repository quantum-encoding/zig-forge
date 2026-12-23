#!/usr/bin/env python3
"""What fontTools makes of web fonts, for src/font/tests.zig.
usage: python3 -I tools/gen_webfont_anchors.py DIR [weight ...]   (needs fonttools and brotli)
Writes DIR/<file>@<weight>.txt: a line for each glyph with its advance, number of points, the
sums of their x and y, and their bounds; weight 0 is the font as it stands."""
import glob, io, os, sys
from fontTools.ttLib import TTFont
from fontTools.varLib import instancer

for f in sorted(f for f in glob.glob(os.path.join(sys.argv[1], "*.woff*")) if not f.endswith(".txt")):
    for w in [0] + ([int(x) for x in sys.argv[2:]] if "fvar" in TTFont(f) else []):
        t = TTFont(f)
        if w:
            axes = {a.axisTag: None for a in t["fvar"].axes}
            axes["wght"] = w
            # Fractions are rounded when a font is saved, not before.
            b = io.BytesIO()
            instancer.instantiateVariableFont(t, axes).save(b)
            t = TTFont(b)
        glyf = t["glyf"]
        with open(f"{f}@{w}.txt", "w") as o:
            for g in t.getGlyphOrder():
                p, ends, flags = glyf[g].getCoordinates(glyf)
                xs, ys = [x for x, _ in p], [y for _, y in p]
                b = (min(xs), min(ys), max(xs), max(ys)) if xs else (0, 0, 0, 0)
                print(t["hmtx"][g][0], len(xs), *(round(v) for v in (sum(xs), sum(ys), *b)), sum(1 for v in flags if v & 1), file=o)
