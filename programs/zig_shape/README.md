# zig_shape

`zig_shape` resolves bidirectional text, finds grapheme, word and line boundaries, and cuts text
into script runs, following UAX #9, #29, #14 and #24 for Unicode 18.0.0, in pure Zig.

OpenType shaping (GSUB, GPOS, and the Arabic, Indic, Hebrew and Thai shapers) is being added to
this package and is not here yet. Nothing in this directory has been audited; it is not in the
"Promoted libraries" table.

The core makes no OS calls and links no libc: callers pass in the allocator, and
`zig build freestanding` compiles it for `x86_64-freestanding` and `aarch64-freestanding`.

```sh
zig build test                  # everything below, plus the freestanding check
zig build test --fuzz           # Zig's fuzzer over boundaries, levels and script runs
python3 -I tools/gen_ucd.py <ucd-dir> src/ucd                 # regenerate the tables
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig <dir>   # mutation tests (MUTATIONS.md)
```

## Modules

All text is `[]const u32`, one code point per element. Values past U+10FFFF and surrogates are
accepted and treated as unassigned.

| module | what |
|---|---|
| `bidi` | `paragraphEnd` (P1), `resolve` (P2 to I2 and L1 for the whole paragraph as one line), `finishLine` (L1 for one line), `visualRuns` and `visualOrder` (L2), `mirror` (L4) |
| `segment` | `Graphemes` (extended clusters), `Words`, `Lines`: iterators that return the end of each segment. `GraphemeState` is the cluster rule as a streaming state machine |
| `script` | `Runs`: script runs with Script_Extensions and paired brackets. `of`, `extensions`, `fromTag` |

`bidi.resolve` allocates a fixed multiple of the text length and frees it before returning. The
iterators allocate nothing. All of them take time linear in the text, whatever its nesting.

## Test results

| file (Unicode 18.0.0) | cases | passed |
|---|---|---|
| `BidiTest.txt` | 490,846 lines, 770,241 line and direction pairs | all |
| `BidiCharacterTest.txt` | 91,707 | all |
| `GraphemeBreakTest.txt` | 853 | all |
| `WordBreakTest.txt` | 1,944 | all |
| `LineBreakTest.txt` | 19,346 | all |

Script runs have no Unicode test file. They agree with Pango 1.59.0 on 600 generated strings
(`tools/pango_script_anchor.py`) that use no character with Script_Extensions, which Pango
ignores. How runs treat Script_Extensions is covered only by this package's own unit tests.

Sources and SHA-256 of every vector: `testdata/SOURCES.md`.

## Not supported

- Dictionary line and word breaking. Thai, Lao, Khmer and Myanmar text gets no break
  opportunity inside a run, which is what LB1 says to do without a dictionary.
- Tailoring of any of the rules, and legacy grapheme clusters.
- Sentence boundaries.
