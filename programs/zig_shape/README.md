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
zig build hb-conformance -- <vectors.txt> <font directory>    # HarfBuzz's whole test suite, below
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

## Test results

### Unicode 18.0.0 conformance files, in `zig build test`

| file | cases | passed |
|---|---|---|
| `BidiTest.txt` | 490,846 lines, 770,241 line and direction pairs | all |
| `BidiCharacterTest.txt` | 91,707 | all |
| `GraphemeBreakTest.txt` | 853 | all |
| `WordBreakTest.txt` | 1,944 | all |
| `LineBreakTest.txt` | 19,346 | all |

Script runs have no Unicode test file. They agree with Pango 1.59.0 on 600 generated strings that
use no character with Script_Extensions, which Pango ignores; how runs treat Script_Extensions is
covered only by this package's own unit tests.

### HarfBuzz 15.2.0's shaping tests

`tools/hb_vectors.py` rewrites `test/shape/data` of the tag (commit `ed51d202`) into vectors, and
`zig build hb-conformance` runs them: every test the project runs with its OpenType shaper, 6,376 in
all. It leaves out the imported files HarfBuzz lists as disabled because it does not pass them.
Glyphs, clusters and positions must match exactly, and the break flags where a test prints them.

| suite | passed | of |
|---|---|---|
| `aots` (Annotated OpenType Specification; also in `zig build test`) | 276 | 276 |
| `text-rendering-tests` (108 of them also in `zig build test`) | 334 | 437 |
| `in-house` | 5,397 | 5,663 |
| **total** | **6,007** | **6,376** |

326 of the 369 failures use a font with Apple's `morx`, `kerx` or `trak` tables, which are not
supported. Over the other fonts, by script:

| script | passed | of | | script | passed | of |
|---|---|---|---|---|---|---|
| Common (digits, spaces, `aots`) | 4,221 | 4,229 | | Thai | 38 | 38 |
| Latin | 383 | 407 | | Marchen | 35 | 35 |
| Devanagari | 188 | 188 | | Malayalam | 32 | 32 |
| Arabic | 145 | 155 | | Syriac | 28 | 28 |
| Khmer | 136 | 136 | | Hangul, Gurmukhi, Lao | 26 each | 26 each |
| Tibetan | 124 | 124 | | Mongolian | 23 | 23 |
| Hebrew | 57 | 57 | | Sinhala, Ethiopic | 15 each | 15 each |
| Javanese | 55 | 55 | | Phags-pa | 14 | 14 |
| Bengali | 54 | 54 | | Oriya, Telugu, Balinese | 11 each | 11 each |
| Kannada | 52 | 52 | | Myanmar | 10 | 11 |
| Han | 46 | 46 | | Tamil | 6 | 6 |
| Gujarati | 39 | 39 | | 22 others | 85 | 85 |

What the 43 failures are: glyph boxes of bitmap, COLR and CFF glyphs (14); Arabic fonts from before
Unicode, with their own encodings (14); LookupVariations, a newer kind of feature variation (6);
advances or ascenders that vary only in `gvar` or `MVAR` (3); synthetic slant and bold (2);
and one each for
state-machine kerning, a Mac resource-fork font, Zawgyi-encoded Myanmar, and a font whose damaged
GSUB HarfBuzz discards whole and this reader partly uses.

### Real fonts against libharfbuzz

`tools/hb_real_fonts.py` generates text from each font's own repertoire (words with viramas,
joiners and stacked marks, and noise) and records what libharfbuzz 15.2.0 makes of it at three
scales and four cluster levels. 120 Noto and Liberation Regular fonts, 25,920 strings: glyphs,
clusters, positions and all break flags agree on every one. 753 strings with Noto Sans Devanagari,
Naskh Arabic, Sans Hebrew and Sans Thai, sentences included, are in `zig build test`.

So are 592 cases on tiny fonts (`tools/hb_made_fonts.py`) for rules the other packed suites do not
reach: reverse chaining, contexts that grow or shrink the text, cursive chains, marks on ligature
components, features over a range, the limits of a match. The expected results are libharfbuzz's again.

The audit repeated this with the 210 Regular fonts of Debian's `fonts-noto-core`, `-ui-core` and
`fonts-liberation2` and a new seed: 22,287 of 22,287 strings agree.

### Random fonts against libharfbuzz

`tools/hb_random_fonts.py` makes well-formed fonts with random tables: every lookup type and format,
flags, mark filtering sets, extension and nested lookups, `kern`, variation data, and features for
15 scripts of every shaper. The last run, eight seeds of 600 fonts, agrees with libharfbuzz on
57,600 of 57,600 strings. Runs with other seeds found one difference, where this package does not
follow HarfBuzz: a reverse chaining lookup leaves HarfBuzz's cursor before the text, and a merge of clusters that
follows (reordering in Indic and USE scripts, monotone cluster levels) then does not take in the rest
of a cluster it touches. Here it does. 416 cases, picked because they expose mutations, are in
`zig build test`.

### Damaged fonts

Any bytes are accepted as a font. Reads outside a table give zero, counts are clamped to the table,
and work is limited: about 8,000 units per character (the most expensive real font measured needs
1,200), after which `shape` returns `error.TooComplex` and leaves the buffer in a valid state. A
unit is a rule or subtable tried, a glyph moved, 8 glyphs compared or skipped, or 16 region axes
read for a variation. Nested lookups stop at 64 levels, matches at 64 glyphs.

`zig build test` shapes 1,500 damaged copies of fonts, fails every allocation once, and has fuzz
targets for the Unicode algorithms and for fonts. `zig build fuzz-fonts` over 450 random fonts ran
5,213,586 damaged copies (three texts each) in ReleaseSafe without a crash or a leak; the slowest
took 198 ms. See `MUTATIONS.md` for what breaking the code does.

## Speed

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
