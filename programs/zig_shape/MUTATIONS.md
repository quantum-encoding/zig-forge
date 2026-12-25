# Mutation tests

Each mutation breaks one rule in the source and runs the tests for that part
(`zig build test-unicode` or `test-shape`). A mutation that does not compile is an error in the list, not a catch. Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig <scratch-dir>
```

The tool works on private copies, two at a time, so the tree is never edited.

Recorded 25 Dec 2026 with Zig 0.17.0 (patched forge toolchain): 76 mutations, 76 red.

The first run of the shaping list left six alive: reverse chaining, a context whose nested lookup
grows the text, right-to-left cursive attachment, marks on different ligature components, a feature
turned off by the caller, and the Hebrew meteg. The full HarfBuzz run covers those rules but
`zig build test` did not. The `made` pack and a Hebrew phrase were added for them.

Three mutants were replaced because they change nothing: "a mark after an isolate initiator or PDI
takes its type" (N1 treats those types as neutral, exactly like ON), and "U+2329 is not mapped to
U+3008" (BD16 looks brackets up by their closing half, so only the U+232A mapping is read). The third was
"ZWNJ does not stop half forms": the ZWNJ already stands between the consonant and the halant that
the `half` lookups need side by side.

| mutation | file | result | tests red |
|---|---|---|---|
| `bidi-depth`: one embedding level too few | `src/bidi.zig` | red | 1: BidiTest.txt, every line in every paragraph direction |
| `bidi-fsi`: FSI with no strong character is RTL | `src/bidi.zig` | red | 2: BidiCharacterTest.txt, every line; BidiTest.txt, every line in every paragraph direction |
| `bidi-overflow`: a PDI inside an overflowed isolate closes a valid one | `src/bidi.zig` | red | 1: BidiTest.txt, every line in every paragraph direction |
| `bidi-w1`: marks are neutral, not like the character before | `src/bidi.zig` | red | 1: BidiTest.txt, every line in every paragraph direction |
| `bidi-w2`: W2 dropped | `src/bidi.zig` | red | 2: BidiCharacterTest.txt, every line; BidiTest.txt, every line in every paragraph direction |
| `bidi-w4`: ES joins Arabic numbers | `src/bidi.zig` | red | 2: BidiCharacterTest.txt, every line; BidiTest.txt, every line in every paragraph direction |
| `bidi-w5`: terminators only before numbers | `src/bidi.zig` | red | 1: BidiTest.txt, every line in every paragraph direction |
| `bidi-w7`: W7 dropped | `src/bidi.zig` | red | 2: BidiCharacterTest.txt, every line; BidiTest.txt, every line in every paragraph direction |
| `bidi-n0-stack`: the bracket stack holds 62 | `src/bidi.zig` | red | 1: BidiCharacterTest.txt, every line |
| `bidi-n0-canon`: U+232A does not close U+3008 | `src/bidi.zig` | red | 1: BidiCharacterTest.txt, every line |
| `bidi-n0-nsm`: marks after a bracket do not follow it | `src/bidi.zig` | red | 1: BidiCharacterTest.txt, every line |
| `bidi-n0-context`: N0c ignores the context before | `src/bidi.zig` | red | 1: BidiCharacterTest.txt, every line |
| `bidi-x10`: sos ignores the run before | `src/bidi.zig` | red | 2: BidiCharacterTest.txt, every line; BidiTest.txt, every line in every paragraph direction |
| `bidi-link`: isolating runs are not joined | `src/bidi.zig` | red | 2: BidiCharacterTest.txt, every line; BidiTest.txt, every line in every paragraph direction |
| `bidi-l1`: trailing white space keeps its level | `src/bidi.zig` | red | 1: BidiTest.txt, every line in every paragraph direction |
| `bidi-l2`: runs at the lowest odd level are not reversed | `src/bidi.zig` | red | 2: BidiCharacterTest.txt, every line; BidiTest.txt, every line in every paragraph direction |
| `gb9c`: conjuncts are cut | `src/segment.zig` | red | 1: GraphemeBreakTest.txt, every line |
| `gb11`: emoji ZWJ sequences are cut | `src/segment.zig` | red | 1: GraphemeBreakTest.txt, every line |
| `gb12`: three flags join | `src/segment.zig` | red | 1: GraphemeBreakTest.txt, every line |
| `wb4`: marks break words | `src/segment.zig` | red | 1: WordBreakTest.txt, every line |
| `wb6`: WB6 does not look ahead | `src/segment.zig` | red | 1: WordBreakTest.txt, every line |
| `wb7c`: WB7c takes any letter | `src/segment.zig` | red | 1: WordBreakTest.txt, every line |
| `wb12`: WB12 dropped | `src/segment.zig` | red | 1: WordBreakTest.txt, every line |
| `lb8a`: a break after ZWJ | `src/segment.zig` | red | 1: LineBreakTest.txt, every line |
| `lb15a`: LB15a at any quote | `src/segment.zig` | red | 1: LineBreakTest.txt, every line |
| `lb15b`: LB15b dropped | `src/segment.zig` | red | 1: LineBreakTest.txt, every line |
| `lb15c`: LB15c dropped | `src/segment.zig` | red | 1: LineBreakTest.txt, every line |
| `lb19a`: East Asian quotes glue | `src/segment.zig` | red | 1: LineBreakTest.txt, every line |
| `lb20a`: word-initial hyphens break | `src/segment.zig` | red | 1: LineBreakTest.txt, every line |
| `lb21a`: LB21a joins Hebrew too | `src/segment.zig` | red | 1: LineBreakTest.txt, every line |
| `lb25`: brackets end a number | `src/segment.zig` | red | 1: LineBreakTest.txt, every line |
| `lb28a`: LB28a's lookahead dropped | `src/segment.zig` | red | 1: LineBreakTest.txt, every line |
| `lb30`: LB30 for wide brackets | `src/segment.zig` | red | 1: LineBreakTest.txt, every line |
| `lb30a`: flags break anywhere | `src/segment.zig` | red | 1: LineBreakTest.txt, every line |
| `script-bracket`: a closing bracket stays where it is | `src/script.zig` | red | 1: script runs agree with Pango on text without Script_Extensions |
| `script-mark`: a mark can start a run | `src/script.zig` | red | 1: script extensions: a danda joins Devanagari or Bengali, a mark never starts a run |
| `script-ext`: Script_Extensions ignored | `src/script.zig` | red | 1: script extensions: a danda joins Devanagari or Bengali, a mark never starts a run |
| `flag-ignore`: LookupFlag ignores nothing | `src/apply.zig` | red | 2: Unicode text-rendering-tests: GSUB, GPOS, kern, cmap, Balinese and Kannada; libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
| `flag-attachment`: MarkAttachmentType ignored | `src/apply.zig` | red | 1: Annotated OpenType Specification tests (HarfBuzz aots), every line |
| `flag-filter-set`: mark filtering sets let everything through | `src/apply.zig` | red | 1: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
| `coverage-range`: coverage ranges lose their last glyph | `src/layout.zig` | red | 2: Unicode text-rendering-tests: GSUB, GPOS, kern, cmap, Balinese and Kannada; libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
| `class-default`: a glyph past format 1 classes has the last class | `src/layout.zig` | red | 1: Annotated OpenType Specification tests (HarfBuzz aots), every line |
| `gsub1-modulo`: SingleSubst does not wrap at 65536 | `src/apply.zig` | red | 1: Annotated OpenType Specification tests (HarfBuzz aots), every line |
| `gsub4-order`: ligature components start one late | `src/apply.zig` | red | 2: Unicode text-rendering-tests: GSUB, GPOS, kern, cmap, Balinese and Kannada; libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
| `context-records`: nested lookups run at the first glyph | `src/apply.zig` | red | 1: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
| `context-growth`: positions are not moved when a nested lookup grows the text | `src/apply.zig` | red | 1: libharfbuzz on made fonts: reverse chaining, growing contexts, cursive chains, mark components, features |
| `chain-backtrack`: backtrack is not matched | `src/apply.zig` | red | 2: Unicode text-rendering-tests: GSUB, GPOS, kern, cmap, Balinese and Kannada; libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
| `chain-lookahead`: lookahead is not matched | `src/apply.zig` | red | 2: Unicode text-rendering-tests: GSUB, GPOS, kern, cmap, Balinese and Kannada; libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
| `reverse-chain`: GSUB 8 runs forwards | `src/layout.zig` | red | 1: libharfbuzz on made fonts: reverse chaining, growing contexts, cursive chains, mark components, features |
| `extension`: extension lookups are not followed | `src/layout.zig` | red | 1: Unicode text-rendering-tests: GSUB, GPOS, kern, cmap, Balinese and Kannada |
| `gpos1-format2`: SinglePos format 2 always takes the first value | `src/apply.zig` | red | 1: Annotated OpenType Specification tests (HarfBuzz aots), every line |
| `gpos2-second`: a pair with a second value does not skip it | `src/apply.zig` | red | 1: Annotated OpenType Specification tests (HarfBuzz aots), every line |
| `gpos2-classes`: PairPos classes swapped | `src/apply.zig` | red | 2: Unicode text-rendering-tests: GSUB, GPOS, kern, cmap, Balinese and Kannada; libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
| `gpos3-rtl`: cursive attachment ignores RightToLeft | `src/apply.zig` | red | 1: libharfbuzz on made fonts: reverse chaining, growing contexts, cursive chains, mark components, features |
| `gpos5-component`: marks go on the last component | `src/apply.zig` | red | 1: Annotated OpenType Specification tests (HarfBuzz aots), every line |
| `gpos6-component`: marks on different components attach to each other | `src/apply.zig` | red | 1: libharfbuzz on made fonts: reverse chaining, growing contexts, cursive chains, mark components, features |
| `mark-advance`: marks forget the advance between | `src/apply.zig` | red | 2: Unicode text-rendering-tests: GSUB, GPOS, kern, cmap, Balinese and Kannada; libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
| `nesting`: nested lookups may go one deeper than allowed, for ever | `src/apply.zig` | red | 1: a lookup that keeps growing the text is stopped |
| `plan-order`: lookups run in feature order | `src/plan.zig` | red | 1: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
| `plan-stage`: a feature off by the caller stays on | `src/plan.zig` | red | 1: libharfbuzz on made fonts: reverse chaining, growing contexts, cursive chains, mark components, features |
| `script-tag`: only first-version Indic tags | `src/tags.zig` | red | 1: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
| `cmap-delta`: cmap 4 ignores idDelta | `src/face.zig` | red | 2: Unicode text-rendering-tests: GSUB, GPOS, kern, cmap, Balinese and Kannada; libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
| `round`: positions round half away from zero | `src/face.zig` | red | 2: Unicode text-rendering-tests: GSUB, GPOS, kern, cmap, Balinese and Kannada; libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
| `normalize-order`: marks are not sorted | `src/normalize.zig` | red | 1: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
| `normalize-compose`: nothing is composed | `src/normalize.zig` | red | 1: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
| `ignorables`: ZWJ and its like stay visible | `src/shape.zig` | red | 1: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
| `cluster-merge`: clusters keep the later value | `src/buffer.zig` | red | 1: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
| `arabic-medial`: medial forms are initial | `src/arabic.zig` | red | 1: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
| `arabic-marks`: hamza marks are not moved forward | `src/arabic.zig` | red | 1: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
| `indic-reph`: the reph stays where Ra was | `src/indic.zig` | red | 1: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
| `indic-matra`: left vowel signs stay at the start of the syllable | `src/indic.zig` | red | 1: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
| `indic-zwj`: halant and ZWJ do not ask for a half form | `src/indic.zig` | red | 1: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
| `indic-circle`: no dotted circle in broken syllables | `src/syllabic.zig` | red | 1: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
| `vowel-constraint`: imitated vowels pass | `src/syllabic.zig` | red | 1: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
| `hebrew-meteg`: meteg stays after the second vowel | `src/hebrew.zig` | red | 1: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
| `thai-sara-am`: NIKHAHIT stays above the tone mark | `src/thai.zig` | red | 1: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
