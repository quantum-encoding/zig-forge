# zig_shape

`zig_shape` turns Unicode text into positioned glyphs in pure Zig: bidirectional levels, grapheme,
word and line boundaries, script runs, and OpenType shaping (GSUB, GPOS, GDEF, the old `kern`
table) for Latin and other simple scripts, Arabic, Hebrew, Thai, the Indic scripts, Khmer,
Myanmar, Hangul and the scripts of the Universal Shaping Engine.

Unicode 18.0.0 (UAX #9, #14, #24, #29). Shaping follows HarfBuzz 15.2.0, which uses the same
Unicode version: the behaviour, and in places the structure, come from reading its source
(`testdata/licenses/LICENSE-HARFBUZZ.txt`). `AUDIT.md` records the audit of 25 Dec 2026.

The core makes no OS calls and links no libc: callers pass in the allocator and the font's bytes.
`zig build freestanding` compiles it for `x86_64-freestanding` and `aarch64-freestanding`.

```sh
zig build test                  # all vectors in testdata/, the sample, fuzz seeds, freestanding check
zig build test-unicode          # only the Unicode conformance files
zig build test-shape            # only the shaping vectors and damaged fonts
zig build test-limits           # only the work and arithmetic limits
zig build test --fuzz           # Zig's fuzzer
zig build test-draw -Dupdate-goldens=true                     # redraw goldens/sample.png
zig build hb-conformance -- <vectors.txt> <font directory>    # HarfBuzz's whole test suite
zig build fuzz-fonts -- <seconds> <seed> <font.ttf>...        # damaged copies of real fonts
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig <dir>   # mutation tests (MUTATIONS.md)
```

## Use

```zig
const shape = @import("zig_shape");

const face = try shape.Face.init(font_bytes, 0);
var font: shape.Font = .init(&face);      // positions in font units; set x_scale, y_scale for others
var plan: shape.Plan = try .init(gpa, &face, .{ .script = .deva, .direction = .ltr, .language = "hi" }, &.{}, &.{});
defer plan.deinit();                      // one plan serves any number of runs

var buffer: shape.Buffer = .init(gpa);
defer buffer.deinit();
for (text, 0..) |cp, i| try buffer.add(cp, @intCast(i));
try shape.shape(&plan, &font, &buffer);
for (buffer.text(), buffer.positions()) |glyph, position| ...
```

A run has one script and one direction; `paragraph.itemize` cuts a paragraph into such runs.
Glyphs come out in visual order. `glyph.cluster` is the index of the first character a glyph
stands for, and `glyph.mask & GlyphFlags.unsafe_to_break` says whether a line can be broken before
it without shaping again.

| module | what |
|---|---|
| `bidi` | `paragraphEnd` (P1), `resolve` (P2 to I2, and L1 for the paragraph as one line), `finishLine` (L1 for one line), `visualRuns`, `visualOrder`, `reorder` (L2), `mirror` (L4) |
| `segment` | `Graphemes` (extended clusters), `Words`, `Lines`: iterators returning the end of each segment; `GraphemeState`, the cluster rule as a streaming state machine |
| `script` | `Runs`: script runs with Script_Extensions and paired brackets; `of`, `extensions`, `fromTag` |
| `paragraph` | `itemize`: levels and script runs together, for shaping |
| `Face`, `Font` | a font file, and the same at a size: character map, advances, glyph boxes |
| `Plan`, `Buffer`, `shape` | shaping, with user features (`Feature`, whole text or a range of clusters) |
| `variations` | user axis settings to coordinates, for variable fonts |
| `zig_shape_draw` | a second module: shaped text on a zraster canvas through zfont's glyph cache |

![Five scripts in both directions, drawn by zig_shape_draw](goldens/sample.png)

## Tests and details

`zig build test` runs the tests.

- [How it is tested, and against what](docs/TESTING.md)
- [Speed](docs/SPEED.md)
- [What the audit covered](AUDIT.md)

## Not supported

- Apple Advanced Typography (`morx`, `kerx`, `trak`, state-machine `kern`) and Graphite.
- Varying advances from `gvar` when a variable font has no HVAR; MVAR; avar version 2;
  LookupVariations.
- Arabic fonts without Unicode character maps, and the Zawgyi encoding of Myanmar.
- Glyph boxes for CFF, bitmap and COLR glyphs. They matter only where marks are placed without
  GPOS and for vertical origins without VORG; otherwise fonts with CFF outlines shape normally.
  `zig_shape_draw` draws TrueType outlines only, because zfont does.
- Synthetic slant and bold, optical size, `JSTF`, `BASE`, and justification.
- Dictionary line and word breaking. Thai, Lao, Khmer and Myanmar text gets no break opportunity
  inside a run, which is what LB1 says to do without a dictionary.
- Tailoring of any Unicode rule, legacy grapheme clusters, sentence boundaries.
- Fitting lines: `segment.Lines` finds opportunities and the caller measures.
