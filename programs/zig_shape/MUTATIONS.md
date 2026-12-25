# Mutation tests

Each mutation breaks one rule in the source and runs the tests for that part
(`zig build test-unicode`, or `test-shape` and `test-limits`). A mutation that does not compile is an error in the list, not a catch. Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig <scratch-dir>
```

The tool works on private copies, `WORKERS` at a time (two unless set), so the tree is never edited.

Recorded 25 Dec 2026 with Zig 0.17.0 (patched forge toolchain): 127 mutations, 127 red.

The first run of the shaping list left six alive: reverse chaining, a context whose nested lookup
grows the text, right-to-left cursive attachment, marks on different ligature components, a feature
turned off by the caller, and the Hebrew meteg. The full HarfBuzz run covers those rules but
`zig build test` did not. The `made` pack and a Hebrew phrase were added for them.

Three mutants were replaced because they change nothing: "a mark after an isolate initiator or PDI
takes its type" (N1 treats those types as neutral, exactly like ON), and "U+2329 is not mapped to
U+3008" (BD16 looks brackets up by their closing half, so only the U+232A mapping is read). The third was
"ZWNJ does not stop half forms": the ZWNJ already stands between the consonant and the halant that
the `half` lookups need side by side.

The 51 `audit-*` mutations were written by the audit of 25 Dec 2026, not by the author of the code.
22 of them survived at first. The `random` pack, more `made` fonts and `limit_tests.zig` were added for
them; one showed a branch of cursive attachment that nothing can reach, which was removed.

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
| `flag-ignore`: LookupFlag ignores nothing | `src/apply.zig` | red | 5: Annotated OpenType Specification tests (HarfBuzz aots), every line; Unicode text-rendering-tests: GSUB, GPOS, kern, cmap, Balinese and Kannada; libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags; and 2 more |
| `flag-attachment`: MarkAttachmentType ignored | `src/apply.zig` | red | 2: Annotated OpenType Specification tests (HarfBuzz aots), every line; libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `flag-filter-set`: mark filtering sets let everything through | `src/apply.zig` | red | 2: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags; libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `coverage-range`: coverage ranges lose their last glyph | `src/layout.zig` | red | 4: Annotated OpenType Specification tests (HarfBuzz aots), every line; Unicode text-rendering-tests: GSUB, GPOS, kern, cmap, Balinese and Kannada; libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags; and 1 more |
| `class-default`: a glyph past format 1 classes has the last class | `src/layout.zig` | red | 1: Annotated OpenType Specification tests (HarfBuzz aots), every line |
| `gsub1-modulo`: SingleSubst does not wrap at 65536 | `src/apply.zig` | red | 2: Annotated OpenType Specification tests (HarfBuzz aots), every line; libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `gsub4-order`: ligature components start one late | `src/apply.zig` | red | 5: Annotated OpenType Specification tests (HarfBuzz aots), every line; Unicode text-rendering-tests: GSUB, GPOS, kern, cmap, Balinese and Kannada; libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags; and 2 more |
| `context-records`: nested lookups run at the first glyph | `src/apply.zig` | red | 3: Annotated OpenType Specification tests (HarfBuzz aots), every line; libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags; libharfbuzz on made fonts: reverse chaining, growing contexts, cursive chains, mark components, features |
| `context-growth`: positions are not moved when a nested lookup grows the text | `src/apply.zig` | red | 1: libharfbuzz on made fonts: reverse chaining, growing contexts, cursive chains, mark components, features |
| `chain-backtrack`: backtrack is not matched | `src/apply.zig` | red | 6: Annotated OpenType Specification tests (HarfBuzz aots), every line; Unicode text-rendering-tests: GSUB, GPOS, kern, cmap, Balinese and Kannada; a failed run still has widths: varied while the budget lasts, then the default instance's; and 3 more |
| `chain-lookahead`: lookahead is not matched | `src/apply.zig` | red | 5: Annotated OpenType Specification tests (HarfBuzz aots), every line; Unicode text-rendering-tests: GSUB, GPOS, kern, cmap, Balinese and Kannada; libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags; and 2 more |
| `reverse-chain`: GSUB 8 runs forwards | `src/layout.zig` | red | 2: libharfbuzz on made fonts: reverse chaining, growing contexts, cursive chains, mark components, features; libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `extension`: extension lookups are not followed | `src/layout.zig` | red | 3: Annotated OpenType Specification tests (HarfBuzz aots), every line; Unicode text-rendering-tests: GSUB, GPOS, kern, cmap, Balinese and Kannada; libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `gpos1-format2`: SinglePos format 2 always takes the first value | `src/apply.zig` | red | 2: Annotated OpenType Specification tests (HarfBuzz aots), every line; libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `gpos2-second`: a pair with a second value does not skip it | `src/apply.zig` | red | 2: Annotated OpenType Specification tests (HarfBuzz aots), every line; libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `gpos2-classes`: PairPos classes swapped | `src/apply.zig` | red | 3: Unicode text-rendering-tests: GSUB, GPOS, kern, cmap, Balinese and Kannada; libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags; libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `gpos3-rtl`: cursive attachment ignores RightToLeft | `src/apply.zig` | red | 2: libharfbuzz on made fonts: reverse chaining, growing contexts, cursive chains, mark components, features; libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `gpos5-component`: marks go on the last component | `src/apply.zig` | red | 2: Annotated OpenType Specification tests (HarfBuzz aots), every line; libharfbuzz on made fonts: reverse chaining, growing contexts, cursive chains, mark components, features |
| `gpos6-component`: marks on different components attach to each other | `src/apply.zig` | red | 1: libharfbuzz on made fonts: reverse chaining, growing contexts, cursive chains, mark components, features |
| `mark-advance`: marks forget the advance between | `src/apply.zig` | red | 5: Annotated OpenType Specification tests (HarfBuzz aots), every line; Unicode text-rendering-tests: GSUB, GPOS, kern, cmap, Balinese and Kannada; libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags; and 2 more |
| `nesting`: nested lookups may go one deeper than allowed, for ever | `src/apply.zig` | red | 2: a failed run still has widths: varied while the budget lasts, then the default instance's; a lookup that keeps growing the text is stopped |
| `plan-order`: lookups run in feature order | `src/plan.zig` | red | 2: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags; libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `plan-stage`: a feature off by the caller stays on | `src/plan.zig` | red | 2: libharfbuzz on made fonts: reverse chaining, growing contexts, cursive chains, mark components, features; libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `script-tag`: only first-version Indic tags | `src/tags.zig` | red | 2: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags; libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `cmap-delta`: cmap 4 ignores idDelta | `src/face.zig` | red | 3: Annotated OpenType Specification tests (HarfBuzz aots), every line; Unicode text-rendering-tests: GSUB, GPOS, kern, cmap, Balinese and Kannada; libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
| `round`: positions round half away from zero | `src/face.zig` | red | 3: Unicode text-rendering-tests: GSUB, GPOS, kern, cmap, Balinese and Kannada; libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags; libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `normalize-order`: marks are not sorted | `src/normalize.zig` | red | 2: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags; libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `normalize-compose`: nothing is composed | `src/normalize.zig` | red | 2: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags; libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `ignorables`: ZWJ and its like stay visible | `src/shape.zig` | red | 2: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags; libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `cluster-merge`: clusters keep the later value | `src/buffer.zig` | red | 3: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags; libharfbuzz on made fonts: reverse chaining, growing contexts, cursive chains, mark components, features; libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `arabic-medial`: medial forms are initial | `src/arabic.zig` | red | 2: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags; libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `arabic-marks`: hamza marks are not moved forward | `src/arabic.zig` | red | 1: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
| `indic-reph`: the reph stays where Ra was | `src/indic.zig` | red | 2: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags; libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `indic-matra`: left vowel signs stay at the start of the syllable | `src/indic.zig` | red | 2: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags; libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `indic-zwj`: halant and ZWJ do not ask for a half form | `src/indic.zig` | red | 1: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
| `indic-circle`: no dotted circle in broken syllables | `src/syllabic.zig` | red | 2: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags; libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `vowel-constraint`: imitated vowels pass | `src/syllabic.zig` | red | 1: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
| `hebrew-meteg`: meteg stays after the second vowel | `src/hebrew.zig` | red | 2: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags; libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `thai-sara-am`: NIKHAHIT stays above the tone mark | `src/thai.zig` | red | 2: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags; libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `audit-skip-zwj`: a context does not see past ZWJ | `src/apply.zig` | red | 1: libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `audit-skip-hidden`: positioning stops at hidden characters | `src/apply.zig` | red | 1: libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `audit-context-mask`: a context sees only glyphs the feature is on for | `src/apply.zig` | red | 1: libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `audit-syllable`: matches run across syllables | `src/apply.zig` | red | 1: libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `audit-record-seq`: a nested lookup may aim one past the match | `src/apply.zig` | red | 1: libharfbuzz on made fonts: reverse chaining, growing contexts, cursive chains, mark components, features |
| `audit-match-max`: a ligature may have more components than a match holds | `src/apply.zig` | red | 1: libharfbuzz on made fonts: reverse chaining, growing contexts, cursive chains, mark components, features |
| `audit-lig-attached`: a loose glyph ligates with one attached to a component | `src/apply.zig` | red | 1: libharfbuzz on made fonts: reverse chaining, growing contexts, cursive chains, mark components, features |
| `audit-components`: every glyph counts as one component | `src/apply.zig` | red | 1: libharfbuzz on made fonts: reverse chaining, growing contexts, cursive chains, mark components, features |
| `audit-shrink`: a match may end before its nested lookup | `src/apply.zig` | red | 1: libharfbuzz on made fonts: reverse chaining, growing contexts, cursive chains, mark components, features |
| `audit-grow-max`: a match may grow past what it holds | `src/apply.zig` | red | 1: libharfbuzz on made fonts: reverse chaining, growing contexts, cursive chains, mark components, features |
| `audit-multiple-class`: a decomposed ligature stays a ligature | `src/apply.zig` | red | 1: libharfbuzz on made fonts: reverse chaining, growing contexts, cursive chains, mark components, features |
| `audit-multiple-comp`: the parts of a decomposition are not numbered | `src/apply.zig` | red | 1: libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `audit-alternate`: an alternate that is not there picks the last | `src/apply.zig` | red | 1: libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `audit-ligate-base`: a base and marks become a ligature | `src/apply.zig` | red | 1: libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `audit-ligate-after`: marks after the last component keep their number | `src/apply.zig` | red | 1: libharfbuzz on made fonts: reverse chaining, growing contexts, cursive chains, mark components, features |
| `audit-reverse-nested`: reverse chaining runs as a nested lookup | `src/apply.zig` | red | 1: libharfbuzz on made fonts: reverse chaining, growing contexts, cursive chains, mark components, features |
| `audit-vertical-advance`: vertical advances grow the wrong way | `src/apply.zig` | red | 1: libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `audit-pair-flags`: a pair of zeros is unsafe to break | `src/apply.zig` | red | 2: libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags; libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `audit-pair-next`: a pair with a second value does not reach the glyph after | `src/apply.zig` | red | 1: libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `audit-cursive-down`: downward cursive entries forget the offset | `src/apply.zig` | red | 1: libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `audit-cursive-pair`: two glyphs may hang from each other | `src/apply.zig` | red | 1: libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `audit-cursive-parent`: re-parenting runs through the new parent | `src/apply.zig` | red | 1: libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `audit-props-restored`: a nested lookup's flags stay on | `src/apply.zig` | red | 1: libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `audit-mark-set-missing`: a mark filtering set that is not there filters all | `src/apply.zig` | red | 1: libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `audit-peek-second`: a rule that fails on the second glyph reports the first | `src/apply.zig` | red | 1: libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `audit-charge-delta`: variation data in value records is free | `src/apply.zig` | red | 1: variation data read for advances and value records is paid for |
| `audit-charge-ahead`: lookahead is free | `src/apply.zig` | red | 1: glyphs looked at in a context are paid for |
| `audit-charge-back`: backtrack is free | `src/apply.zig` | red | 1: glyphs looked at in a context are paid for |
| `audit-uniform-nested`: a nested extension lookup may mix kinds | `src/apply.zig` | red | 1: libharfbuzz on made fonts: reverse chaining, growing contexts, cursive chains, mark components, features |
| `audit-uniform`: an extension lookup may mix kinds | `src/plan.zig` | red | 2: an extension lookup that mixes kinds of subtables is ignored, as in HarfBuzz; libharfbuzz on made fonts: reverse chaining, growing contexts, cursive chains, mark components, features |
| `audit-digest-wrap`: a coverage range that wraps in the digest loses a bit | `src/layout.zig` | red | 2: Unicode text-rendering-tests: GSUB, GPOS, kern, cmap, Balinese and Kannada; libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags |
| `audit-scale-x`: horizontal positions wrap | `src/face.zig` | red | 1: an advance past the range of a position saturates |
| `audit-scale-y`: vertical positions wrap | `src/face.zig` | red | 1: vertical advances saturate too |
| `audit-condition-budget`: variation data read by conditions is free | `src/variations.zig` | red | 1: conditions of feature variations share one allowance for the variation data they read |
| `audit-condition-range`: a condition's range loses its end | `src/variations.zig` | red | 1: libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `audit-condition-first`: a later record adds to the first that holds | `src/variations.zig` | red | 1: libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `audit-hvar-map`: glyphs past the advance map are read past its end | `src/variations.zig` | red | 1: libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `audit-tent-invalid`: a region through zero scales | `src/variations.zig` | red | 1: libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `audit-kern-concat`: a run with kerning off is safe to join | `src/kern.zig` | red | 1: libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `audit-kern-gpos`: cross-stream kerning joins GPOS | `src/kern.zig` | red | 1: libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `audit-kern-half`: half a kern rounds to zero | `src/kern.zig` | red | 1: libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `audit-kern-marks`: marks come between a pair | `src/kern.zig` | red | 1: libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `audit-default-axes`: a font at its default position still reads variations | `src/apply.zig` | red | 1: libharfbuzz on random fonts: every lookup type and format, every shaper, variable fonts |
| `audit-spent-widths`: a run that failed early has default widths | `src/shape.zig` | red | 1: a failed run still has widths: varied while the budget lasts, then the default instance's |
| `audit-spent-varied`: a run past its budget goes on reading variations | `src/shape.zig` | red | 1: a failed run still has widths: varied while the budget lasts, then the default instance's |
| `audit-advance-charge`: variation data in advances is free | `src/shape.zig` | red | 1: variation data read for advances and value records is paid for |
| `audit-ready-charge`: a subtable passed over is free | `src/apply.zig` | red | 1: subtables that cannot start at a glyph are paid for |
| `audit-ready-offset`: every lookup has the first one's subtables | `src/plan.zig` | red | 5: Annotated OpenType Specification tests (HarfBuzz aots), every line; Unicode text-rendering-tests: GSUB, GPOS, kern, cmap, Balinese and Kannada; libharfbuzz on Noto Devanagari, Arabic, Hebrew and Thai: glyphs, clusters, positions, flags; and 2 more |
| `audit-ready-union`: a lookup's digest misses its subtables | `src/plan.zig` | red | 11: Annotated OpenType Specification tests (HarfBuzz aots), every line; Unicode text-rendering-tests: GSUB, GPOS, kern, cmap, Balinese and Kannada; a failed run still has widths |
| `audit-ready-digest`: subtables that may apply are passed over | `src/apply.zig` | red | 10: Annotated OpenType Specification tests (HarfBuzz aots), every line; Unicode text-rendering-tests: GSUB, GPOS, kern, cmap, Balinese and Kannada; a failed run still has widths: varied while the budget lasts, then the default instance's; and 7 more |
| `audit-length`: the text may grow without end | `src/buffer.zig` | red | 1: text cannot grow without end |
