# Audit of zig_shape

25 Dec 2026, by an agent that did not write the code. Started from commit `27b3283e`; the changes
below are in the commits that brought this file. Zig 0.17.0 with the forge's patch, x86_64 Linux.

## Verdict

Promote, for exactly this scope: Unicode 18.0.0 bidirectional levels, grapheme, word and line
boundaries and script runs (UAX #9, #14, #24, #29), and OpenType shaping with GSUB, GPOS, GDEF, `kern`,
HVAR and FeatureVariations as HarfBuzz 15.2.0 does it, on untrusted fonts and text. Not in scope: what
the README lists as not supported, and `zig_shape_draw`.

## What was checked

| what | how | result |
|---|---|---|
| Anchors | Unicode files, HarfBuzz 15.2.0 and its tests fetched again and compared by hash | identical |
| README numbers | HarfBuzz's 6,376 shaping tests run on the original source | 6,005, as claimed; 6,007 with the changes |
| Source | read whole, against UAX #9 and the OpenType specification, with HarfBuzz's source beside it | see below |
| Random fonts | `tools/hb_random_fonts.py` against libharfbuzz: glyphs, clusters, positions, break flags | 57,600 of 57,600 in the last run, 271,200 strings in runs before it |
| Real fonts | 210 Regular fonts of Noto and Liberation, new seed | 22,287 of 22,287 strings agree |
| Damaged fonts | copies of 450 random fonts, ReleaseSafe | 5,213,586 cases, no crash, slowest 198 ms |
| Time | texts of growing length through every public function, with the most expensive fonts found | text algorithms linear; shaping held by its budget, at most about 80 microseconds per character |
| Mutations | 51 new ones beside the author's 76 | 127 of 127 red (`MUTATIONS.md`) |
| Speed | five of HarfBuzz's benchmark texts, same glyphs | 1.9 to 5.0 times HarfBuzz's time; Amiri was 3.6 times and is 2.4 |
| `zig build test` from an empty cache | | 35 of 35 tests |
| `zig-lens --strict` | | clean |

## What changed

Each has a test that fails without it.

- The work budget also counts glyphs compared or skipped in contexts, variation regions and feature
  variation conditions.
- Scaling saturates at the ends of the 32-bit range.
- An extension lookup whose subtables have different types is ignored, as in HarfBuzz.
- A font at its default position ignores variation deltas, and a run that ran out of budget gets the
  widths of the default instance.
- A plan keeps, for each subtable, a filter of the glyphs it can start at, so most are passed over
  without a search. Glyphs, positions, flags and the budget spent are the same: compared with the version
  before it on 294,320 texts with sound and damaged fonts.
- With GPOS in use, cross-stream `kern` subtables are skipped, and break flags are right when kerning
  is off.

## Known differences from HarfBuzz

After a reverse chaining lookup, HarfBuzz's next merge of clusters can miss part of a cluster; this
package merges all of it. The README says when.

## What was not checked

- 32-bit targets: only x86_64 was run, and the freestanding builds were only compiled.
- Apple layout tables, Graphite and the other things the README lists as not supported.
- `zig_shape_draw`, beyond its own golden picture.
