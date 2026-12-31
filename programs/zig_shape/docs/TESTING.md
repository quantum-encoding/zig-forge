# How zig_shape is tested

## Unicode 18.0.0 conformance files, in `zig build test`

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

## HarfBuzz 15.2.0's shaping tests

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

## Real fonts against libharfbuzz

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

## Random fonts against libharfbuzz

`tools/hb_random_fonts.py` makes well-formed fonts with random tables: every lookup type and format,
flags, mark filtering sets, extension and nested lookups, `kern`, variation data, and features for
15 scripts of every shaper. The last run, eight seeds of 600 fonts, agrees with libharfbuzz on
57,600 of 57,600 strings. Runs with other seeds found one difference, where this package does not
follow HarfBuzz: a reverse chaining lookup leaves HarfBuzz's cursor before the text, and a merge of clusters that
follows (reordering in Indic and USE scripts, monotone cluster levels) then does not take in the rest
of a cluster it touches. Here it does. 416 cases, picked because they expose mutations, are in
`zig build test`.

## Damaged fonts

Any bytes are accepted as a font. Reads outside a table give zero, counts are clamped to the table,
and work is limited: about 8,000 units per character (the most expensive real font measured needs
1,200), after which `shape` returns `error.TooComplex` and leaves the buffer in a valid state. A
unit is a rule or subtable tried, a glyph moved, 8 glyphs compared or skipped, or 16 region axes
read for a variation. Nested lookups stop at 64 levels, matches at 64 glyphs.

`zig build test` shapes 1,500 damaged copies of fonts, fails every allocation once, and has fuzz
targets for the Unicode algorithms and for fonts. `zig build fuzz-fonts` over 450 random fonts ran
5,213,586 damaged copies (three texts each) in ReleaseSafe without a crash or a leak; the slowest
took 198 ms. See `MUTATIONS.md` for what breaking the code does.
