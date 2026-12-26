# Mutation tests

Each mutation breaks one rule in a copy of the sources and runs the tests that should notice.
Reproduce, from this folder:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig WORKDIR [NAME...]
```

Recorded 26 Dec 2026 with the patched Zig 0.17.0: 50 mutations, 50 red; the unchanged copy
(`none`) passes. The expected values come from the decoders and encoders named in
`testdata/manifest.txt`, except in the tests of limits, damage and round trips.

What the first runs changed:

- `limit-gif-frames` survived: the test took the limit while playing for the one in `info`. Each now
  has its own check and mutation.
- `avif-premultiplied` survived: no committed file had colour multiplied by alpha. One was added.
- `png-paeth-tie` first changed the tie between left and above, which only happens when both
  choices are equal; it now changes the one between above and corner.
- `webp-key-frame` first changed a condition that a full opaque frame makes no difference to (none
  of 324 files showed it); it now changes the one on the frame before.

| Mutation | File | Tests with |
|---|---|---|
| `limit-pixels` | `types.zig` | limits |
| `limit-side` | `types.zig` | limits |
| `limit-memory` | `types.zig` | limits |
| `limit-gif-frames` | `gif.zig` | limits |
| `limit-gif-played-frames` | `gif.zig` | limits |
| `limit-animation-pixels` | `root.zig` | limits |
| `damage-refused` | `types.zig` | damaged |
| `jpeg-second-frame` | `jpeg.zig` | damaged |
| `png-tail-of-cut-file` | `png.zig` | damaged |
| `png-crc` | `png.zig` | PngSuite |
| `png-paeth-tie` | `png.zig` | PngSuite |
| `png-average` | `png.zig` | PngSuite |
| `apng-previous` | `png.zig` | APNG |
| `blend-over` | `types.zig` | APNG |
| `jpeg-chroma-rounding` | `jpeg.zig` | djpeg |
| `jpeg-ycck` | `jpeg.zig` | djpeg |
| `jpeg-red` | `jpeg.zig` | djpeg |
| `jpeg-restart` | `jpeg.zig` | djpeg |
| `gif-previous` | `gif.zig` | GIF |
| `vp8-filter-limit` | `vp8.zig` | dwebp |
| `vp8-calm` | `vp8.zig` | dwebp |
| `vp8l-select` | `vp8l.zig` | dwebp |
| `vp8l-alpha-hint` | `webp.zig` | dwebp |
| `webp-key-frame` | `webp.zig` | dwebp |
| `avif-far-chroma` | `avif.zig` | avifdec |
| `avif-limited-range` | `avif.zig` | avifdec |
| `avif-depth-is-not-alpha` | `avif.zig` | avifdec |
| `avif-turn` | `avif.zig` | avifdec |
| `avif-crop` | `avif.zig` | avifdec |
| `avif-premultiplied` | `avif.zig` | avifdec |
| `avif-extent` | `avif.zig` | damaged |
| `avif-references` | `avif.zig` | limits: AVIF |
| `avif-listed-twice` | `avif.zig` | limits: AVIF |
| `avif-frames` | `avif.zig` | limits: AV1 |
| `avif-work` | `avif.zig` | limits: AV1 |
| `avif-animation-work` | `avif.zig` | limits: an AVIF |
| `avif-frame-headers` | `avif.zig` | limits: AV1 |
| `exif-turn` | `types.zig` | EXIF |
| `icc-tetrahedra` | `icc.zig` | Little CMS |
| `icc-lab-scale` | `icc.zig` | Little CMS |
| `icc-parametric` | `icc.zig` | Little CMS |
| `icc-adaptation` | `icc.zig` | gamma |
| `icc-cmyk-on-rgb` | `icc.zig` | gamma |
| `encode-quantize` | `encode_jpeg.zig` | cjpeg |
| `encode-table-ties` | `encode_jpeg.zig` | cjpeg |
| `encode-dummy-blocks` | `encode_jpeg.zig` | cjpeg |
| `encode-stuffing` | `encode_jpeg.zig` | encoders give |
| `encode-png-alpha` | `encode_png.zig` | encoders give |
| `encode-webp-place` | `encode_webp.zig` | encoders give |
| `encode-webp-code-limit` | `encode_webp.zig` | encoders give |
