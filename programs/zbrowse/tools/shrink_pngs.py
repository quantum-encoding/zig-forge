#!/usr/bin/env python3
"""Recompress PNGs in place without changing a pixel. usage: python3 -I tools/shrink_pngs.py DIR"""
import glob, os, sys
from PIL import Image

for f in sorted(glob.glob(os.path.join(sys.argv[1], "*.png"))):
    im = Image.open(f)
    im.load()
    im.save(f, optimize=True)
