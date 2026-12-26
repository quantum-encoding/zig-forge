# Mutation tests

Each mutation breaks one thing in the source, runs the whole suite (`zig build test`: unit,
anchor, property, fuzz-seed and golden tests and the freestanding check), and records what
turned red; the file is restored after each run. Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p1/zig      # from programs/zfont, clean tree
```

Recorded 26 Dec 2026 with Zig 0.17.0-p2: 35 mutations, 35 red, none
survived. A mutant that does not compile is reported as an invalid mutation, never as caught.

Writing the list and its first run found four gaps, each closed by a test before the recorded run:
- `hmetrics-unshared`: the bundled fonts give every glyph its own advance, so nothing read a
  glyph past `numberOfHMetrics`; a generated font with fewer metrics than glyphs now does.
- `components-uncapped`: the depth and point caps stopped every hostile compound first; a
  compound of 300 small components now reaches the component cap.
- `quarter-floor`: the layout test's pens all sat on quarter pixels already; it now starts at
  0.4 px, which rounds and truncates differently.
- `atlas-shelf-overlap` survived the first run: reusing a shelf one pixel too short only takes
  the padding row, which the property did not check. The property now requires live entries to
  stay a pixel apart.

`wrap-no-kern-across` survived its first run: no test had kerning at a space. One has it now.

| mutation | file | result | goldens that differ | tests red |
|---|---|---|---|---|
| `contour-ends-unchecked`: contour end points need not increase | `src/truetype.zig` | red | none | 1: hostile simple glyphs: caps, decreasing contour ends, runaway repeats, i16 overflow |
| `depth-off-by-one`: compound glyphs may nest 9 deep | `src/truetype.zig` | red | none | 1: compound glyphs nest at most 8 deep, and never through themselves |
| `components-uncapped`: no cap on compound components | `src/truetype.zig` | red | none | 1: a compound of too many components is refused even under the point cap |
| `points-uncapped`: a simple glyph may hold more points than the outline | `src/truetype.zig` | red | none | 1: hostile simple glyphs: caps, decreasing contour ends, runaway repeats, i16 overflow |
| `cmap4-delta-overflow`: cmap format 4 adds idDelta without wrapping | `src/truetype.zig` | red | none | 4: limits: a pen past the last pixel stays there; layout: advances, kern pairs, and the quarter-pixel grid; wrap: breaks at spaces, newlines always break, a long word gets its own line; a small font: cmap, advances, kern pairs, simple and compound outlines |
| `glyph-past-numglyphs`: a cmap glyph past numGlyphs is returned | `src/truetype.zig` | red | none | 1: cmap format 12 |
| `hmetrics-unshared`: glyphs past numberOfHMetrics read their own advance slot | `src/truetype.zig` | red | none | 1: glyphs past numberOfHMetrics share the last advance and keep their own bearing |
| `kern-search-reversed`: kern binary search goes the wrong way | `src/truetype.zig` | red | none | 1: a small font: cmap, advances, kern pairs, simple and compound outlines |
| `kern-coverage`: the horizontal format-0 kern subtable is not recognised | `src/truetype.zig` | red | none | 2: layout: advances, kern pairs, and the quarter-pixel grid; a small font: cmap, advances, kern pairs, simple and compound outlines |
| `loca-backwards`: a loca entry may start after it ends | `src/truetype.zig` | red | none | 2: fuzz seeds: corrupted bundled fonts never crash the parser or the rasterizer; loca that runs backwards or past glyf is a bad glyph |
| `head-magic`: the head magic number is not checked | `src/truetype.zig` | red | none | 1: rejects head fields out of range |
| `cff-accepted`: a CFF table is not refused | `src/truetype.zig` | red | none | 1: rejects: OTTO, collections, CFF tables, truncation, bad headers |
| `rule-variable-ok`: the bundled-font rule accepts variation tables | `src/static_check.zig` | red | none | 1: bundled-font rule: version, CFF, variation tables and missing outlines are refused |
| `raster-area-split`: a single-pixel crossing puts all its area on one side | `src/raster.zig` | red | text@1x, text@2x | 7: a diagonal edge: exact triangle areas; a quarter-pixel offset moves edges by a quarter of a pixel; a square on whole pixels is crisp and placed by its corner; quadratic curves: an all-off-curve circle has the area of a circle; the fine cut: a circle within 4 of 255 of 64 samples a pixel each way; winding: overlapping contours saturate, a reversed inner contour cuts a hole; golden: text in both bundled fonts at scales 1 and 2 |
| `raster-no-abs`: coverage ignores contours wound the other way | `src/raster.zig` | red | text@1x, text@2x | 8: a diagonal edge: exact triangle areas; a quarter-pixel offset moves edges by a quarter of a pixel; a square on whole pixels is crisp and placed by its corner; an edge through the middle of a pixel covers half of it; quadratic curves: an all-off-curve circle has the area of a circle; the fine cut: a circle within 4 of 255 of 64 samples a pixel each way; winding: overlapping contours saturate, a reversed inner contour cuts a hole; golden: text in both bundled fonts at scales 1 and 2 |
| `raster-offset-unbounded`: a glyph far from the origin is rasterized anyway | `src/raster.zig` | red | none | 1: scale, empty outlines, and outlines too large |
| `raster-implied-point`: no implied on-curve point between two off-curve points | `src/raster.zig` | red | text@1x, text@2x | 3: quadratic curves: an all-off-curve circle has the area of a circle; the fine cut: a circle within 4 of 255 of 64 samples a pixel each way; golden: text in both bundled fonts at scales 1 and 2 |
| `cache-quarter-offset`: the cache rasterizes quarter offsets as eighths | `src/cache.zig` | red | text@1x, text@2x | 1: golden: text in both bundled fonts at scales 1 and 2 |
| `cache-no-hit`: the cache rasterizes on every call | `src/cache.zig` | red | none | 1: a glyph is rasterized once per key, then served from the atlas |
| `kern-sign`: kerning moves the pen the wrong way | `src/text.zig` | red | none | 1: layout: advances, kern pairs, and the quarter-pixel grid |
| `quarter-floor`: pens truncate to the quarter grid instead of rounding | `src/text.zig` | red | text@1x, text@2x | 2: golden: text in both bundled fonts at scales 1 and 2; layout: advances, kern pairs, and the quarter-pixel grid |
| `pen-overflow`: a pen past i32 is converted all the same | `src/text.zig` | red | none | 1: limits: a pen past the last pixel stays there |
| `wrap-width-stale`: a line's width leaves out the words after the first | `src/text.zig` | red | text@1x, text@2x | 2: golden: text in both bundled fonts at scales 1 and 2; limits: wrapping takes time in proportion, and gives the widths of the whole lines |
| `wrap-no-kern-across`: a line's width forgets the glyph before a joined word | `src/text.zig` | red | none | 0: - |
| `utf8-overlong-e0`: E0 accepts an overlong second byte | `src/text.zig` | red | none | 1: UTF-8: maximal subparts each become one U+FFFD (Unicode Table 3-8; CPython agrees) |
| `utf8-eats-bad-byte`: replacement swallows the byte that broke the sequence | `src/text.zig` | red | none | 2: limits: wrapping takes time in proportion, and gives the widths of the whole lines; UTF-8: maximal subparts each become one U+FFFD (Unicode Table 3-8; CPython agrees) |
| `wrap-first-paragraph`: wrap stops at the first newline | `src/text.zig` | red | none | 1: wrap: breaks at spaces, newlines always break, a long word gets its own line |
| `atlas-mru`: the atlas evicts the most recently used page | `src/atlas.zig` | red | none | 2: a glyph that moved to another page stays when its old page is evicted; the least recently used page is the one evicted |
| `atlas-empties-kept`: glyphs without a picture are never forgotten | `src/atlas.zig` | red | none | 1: limits: glyphs without a picture do not add up |
| `atlas-empties-drop-others`: forgetting them also drops a glyph that got a picture since | `src/atlas.zig` | red | none | 1: limits: glyphs without a picture do not add up |
| `atlas-evict-others`: evicting drops keys that are on another page by now | `src/atlas.zig` | red | none | 1: a glyph that moved to another page stays when its old page is evicted |
| `atlas-keys-kept`: an evicted page keeps its list of keys | `src/atlas.zig` | red | none | 1: a glyph that moved to another page stays when its old page is evicted |
| `cache-size-cap`: sizes over 1024 pixels share a key | `src/cache.zig` | red | none | 1: limits: sizes over 1024 pixels are not one size |
| `fine-is-coarse`: the fine cut makes about a third of the chords it needs | `src/raster.zig` | red | none | 1: the fine cut: a circle within 4 of 255 of 64 samples a pixel each way |
| `atlas-shelf-overlap`: a shelf one pixel too short is reused | `src/atlas.zig` | red | none | 1: property: live entries stay a pixel apart and keep their pixels, through evictions |
