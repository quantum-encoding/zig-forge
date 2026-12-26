# zfont

`zfont` reads TrueType fonts and renders their glyphs for zigix's compositor and toolkit
(GUI_SPEC §3.5): a hardened `glyf`/`loca` parser (cmap formats 4 and 12, `hmtx`, `hhea`, `head`,
`maxp`, legacy `kern`), a rasterizer by covered area (grayscale, unhinted, quarter-pixel x
positioning), an A8 glyph atlas with shelf packing and least-recently-used page eviction, and
text layout: UTF-8 with replacement, advances and `kern` pairs, line breaking at spaces, and
terminal cell widths. It bundles one UI sans and one monospace font (`fonts/FONTS.md`).

The core is freestanding-safe: no OS calls, no `std.posix`, `std.fs` or libc; allocators are
passed in. `zig build freestanding` (part of `zig build test`) generates code for every public
operation on `x86_64-freestanding` and `aarch64-freestanding`.

```sh
zig build test                          # unit, anchor, property, fuzz-seed and golden tests + freestanding check
zig build test --fuzz                   # Zig's fuzzer on the parser (Zig 0.17)
zig build test -Dupdate-goldens=true    # rewrite goldens/ (PNG + manifest); look at the PNGs
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p1/zig   # mutation tests (MUTATIONS.md)
swift tools/coretext_anchor.swift fonts/Inter-Regular.ttf > src/testdata/coretext-inter.txt
zig build dump -Doptimize=ReleaseSafe && python3 tools/judge.py zig-out/bin/dump 24 fine FONT...   # against fontTools and FreeType
```

Builds and tests with Zig 0.16 and 0.17. Depends on `programs/zraster` (tests only: goldens) and
imports `programs/zig_tui/src/core/width.zig` (Unicode 17 widths) rather than copying it.

## Modules

| module | what |
|---|---|
| `truetype` | `Font.init(bytes)`: every read bounds-checked and alignment-safe (`std.mem.readInt` on byte slices, never `@alignCast`), each table and glyph read only through its own slice. `glyphIndex`, `advance`, `leftSideBearing`, `kerning`, `outline` (compound glyphs flattened, at most 8 deep; at most 4096 points, 512 contours, 256 components). `OTTO`, `CFF ` and `CFF2` are refused, never half-parsed |
| `raster` | `rasterize(outline, scale, x_offset)`, and `rasterizeCut` with a `Cut` (below): signed-area accumulation over lines and flattened quadratics (the font-rs method); a pixel holds the area the lines cover. Contours that overlap inside one pixel are added up, so their shared edge can be darker than the shape. Bitmaps are at most 1024 px a side and within 16384 px of the origin |
| `atlas` | `Atlas`: A8 pages, shelf packing with one pixel of padding, keyed by font, glyph, size (1/64 px) and quarter-pixel offset; when every page is full the least recently used page is cleared and reused. At most 4096 glyphs without a picture (spaces) are remembered |
| `cache` | `GlyphCache.glyph`: atlas lookup, rasterizing on a miss, with the cache's `cut` |
| `text` | `Utf8` (each maximal subpart of an ill-formed sequence becomes one U+FFFD), `layout` (pens on the quarter-pixel grid, rounded to nearest, and kept inside `i32`), `measure`, `wrap` (at spaces; `\n` always breaks; an over-long word gets its own line), `cellWidth` (zig_tui's Unicode 17 table) |
| `static_check` | The bundled-font rule: sfnt `0x00010000`, `glyf` and `loca`, no `CFF `/`CFF2`, no `fvar`/`gvar`. `bundled.zig` runs it at compile time on the embedded fonts, so a font that breaks it fails the build |

## Curves: how exact

Curves are cut into straight lines. `Cut` says how finely; the default is `coarse`. The largest
difference of a pixel from FreeType, which drew the same points unhinted, at eight times the size
and averaged, over 1,417,533 glyphs of 1,202 fonts at 24 px, out of 255:

| cut | a line is off its curve by | half the glyphs | the worst glyph | time per 1000 glyphs at 13, 24, 64 px |
|---|---|---|---|---|
| `coarse` | up to 0.144 px | 19 or less | 56, mostly too light | 1.6, 2.6, 6.4 ms |
| `fine` | up to 1/64 px | 2 or less | 38, where contours overlap | 3.0, 4.2, 8.8 ms |

With `fine`, 98.5% of the glyphs are within 12. The times are one core's, ReleaseFast, Inter. A
cached glyph costs the same with either.

## Fonts

Inter 4.1 Regular (UI sans) and JetBrains Mono 2.304 Regular (monospace), both SIL OFL 1.1,
static TrueType instances, byte-for-byte the release archives' members; sources, versions,
SHA-256s and licence texts are in `fonts/`. Neither has a legacy `kern` table (their kerning is
in GPOS, out of scope in version 1), so `kern` changes nothing for them; it is tested on
generated fonts.

## Tests

- **Unit** tests in each core file: the bundled fonts, odd buffer offsets, generated fonts for
  every rejection (truncation, bad head fields, CFF, loca running backwards or past `glyf`,
  decreasing contour ends, the point, contour, component and depth caps, a self-referencing
  compound, i16 coordinate overflow), cmap 4 and 12, kerning, analytic rasterizer coverage
  (crisp squares, half-pixel edges, exact triangle areas, winding and holes, the area of a
  curve-built circle, quarter-pixel shifts), atlas packing and eviction, UTF-8 against Unicode
  Table 3-8 and CPython, layout and wrapping.
- **External anchor**: glyph ids, advances and the control-point bounding box of every outline
  for 121 code points per font agree with CoreText (`tools/coretext_anchor.swift`,
  `src/testdata/`), compound glyphs included.
- **Limits**: a pen past `i32`, wrapping and eviction in proportion to the text, glyphs without
  a picture, every allocation failing in turn, sizes over 1024 px.
- **Property**: atlas entries never overlap and keep their pixels through 600 insertions and
  evictions; random UTF-8 always makes progress.
- **Fuzz**: a `std.testing.fuzz` target over the whole font path (parse, map, outline,
  rasterize, lay out); seeded loops in every run that corrupt table bytes, table records and
  lengths of the bundled fonts (800 cases) and feed 3000 random buffers behind a TrueType
  header. The seeded loop found a rasterizer crash on float drift, fixed.
- **Goldens** at scales 1 and 2 (`goldens/text@1x.png`, `goldens/text@2x.png`): both fonts,
  accents and symbols, quarter-pixel stems, a wrapped paragraph, a 1-px rule.
- **Mutation** tests: `tools/mutate.py`, recorded in `MUTATIONS.md`.
