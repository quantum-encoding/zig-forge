# Speed of zig_shape

Against HarfBuzz 15.2.0 (release build) on its own benchmark texts, line by line, with a cached plan on
both sides: one thread of a rented AMD EPYC 7B12 virtual machine, ReleaseFast, best of twelve, 25 Dec
2026. The glyphs and positions are the same.

| font, text | this package | HarfBuzz |
|---|---|---|
| Roboto, English prose | 29.3 ms | 5.8 ms |
| Roboto, English words | 36.9 ms | 9.2 ms |
| Amiri, Persian prose | 101 ms | 43 ms |
| Noto Nastaliq Urdu, Persian words | 210 ms | 93 ms |
| Noto Sans Devanagari, Hindi words | 53 ms | 28 ms |
