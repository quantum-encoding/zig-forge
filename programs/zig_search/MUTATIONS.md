# Mutations

`tools/mutate.py` breaks one rule at a time (`tools/mutations.txt`), builds `zig build test-all` and names the
tests that fail. Run on 25 December 2026 on Debian 12, x86_64, Zig 0.17.0-p2: 43 of 43 turn a test red.
Those for limits, counts, block order and the command line tool, and others in the same functions, were
run last, the rest before that change.

`list-bound`, `ties`, `block-order` and `blocks-top` survived at first and got the tests that find them.
Not in the list: `last < doc` in `Merge.take`. The check that blocks ascend (`overlap`) stops the same
damage, so no test can tell whether it is there.
"Does not end": stopped after 400 s; the suite takes less than a minute.

| Mutation | File | What it breaks | Result |
|---|---|---|---|
| fold-order | `unicode.zig` | Marks are not put in canonical order | red: unicode: NormalizationTest.txt, NFC and NFD columns; unicode: folding agrees with ICU's nfkc_cf |
| compose-blocked | `unicode.zig` | A blocked mark is composed all the same | red: unicode: NormalizationTest.txt, NFC and NFD columns |
| hangul | `unicode.zig` | Hangul syllables with a final are not composed | red: unicode: NormalizationTest.txt, NFC and NFD columns; unicode: folding agrees with ICU's nfkc_cf |
| ignorables | `unicode.zig` | Default ignorables of plane 14 stay | red: unicode: folding agrees with ICU's nfkc_cf |
| last-check | `codec.zig` | The sum of the gaps is not compared with the header | red: hostile: damaged pages under right checksums; hostile: damaged records |
| impact-merge | `codec.zig` | Merged impacts keep the longer field | red: model: changes leave what a new index would hold |
| impact-drop | `codec.zig` | The frontier ends after one impact | red: model: changes leave what a new index would hold |
| last-change | `index.zig` | The first change to a document in a batch wins | red: crash: a commit is there whole or not at all; hostile: one allocation fails, whichever it is; model: changes leave what a new index would hold; vectors: exact and by graph, cosine and dot product, through changes |
| last-block | `index.zig` | The term's last document is not looked up after its last block went | red: model: changes leave what a new index would hold |
| tokens-left | `index.zig` | Lengths of deleted documents stay in the average | red: crash: a commit is there whole or not at all; hostile: one allocation fails, whichever it is; model: changes leave what a new index would hold; vectors: exact and by graph, cosine and dot product, through changes |
| idf | `search.zig` | The rarity of a term is smoothed otherwise | red: oracle: matches and scores are those of SQLite FTS5 |
| k1 | `search.zig` | The factor k1 + 1 is left out | red: oracle: matches and scores are those of SQLite FTS5 |
| b | `search.zig` | Length does not count | red: model: one good match behind thousands alike; oracle: matches and scores are those of SQLite FTS5 |
| block-bound | `search.zig` | A block's bound is a fifth too low | red: model: changes leave what a new index would hold; model: one good match behind thousands alike |
| window-end | `search.zig` | A window outlasts its shortest block | red: model: changes leave what a new index would hold |
| weak-share | `search.zig` | Common words may use more than the whole budget | red: does not end |
| list-bound | `search.zig` | A list's bound is that of the chunk before | red: model: one good match behind thousands alike |
| grid | `search.zig` | Scores are not rounded to the grid | red: model: changes leave what a new index would hold |
| excluded | `search.zig` | What is excluded comes back in a window | red: oracle: matches and scores are those of SQLite FTS5; syntax: operators, precedence, fields and defaults |
| phrase-gap | `search.zig` | Words of a phrase may stand a place too far | red: oracle: matches and scores are those of SQLite FTS5 |
| phrase-prefix | `search.zig` | A prefix in a phrase may stand anywhere | red: oracle: matches and scores are those of SQLite FTS5 |
| ties | `search.zig` | Of equal scores the later document wins | red: model: one good match behind thousands alike |
| block-order | `search.zig` | A block before the target is used | red: hostile: blocks out of order |
| precedence | `query.zig` | AND binds no tighter than standing side by side | red: syntax: operators, precedence, fields and defaults |
| depth | `query.zig` | Nesting has no limit | red: syntax: operators, precedence, fields and defaults |
| same-length | `vectors.zig` | Vectors are not made equally long | red: vectors: exact and by graph, cosine and dot product, through changes |
| graph-score | `vectors.zig` | The graph's angle passes for the dot product | red: vectors: exact and by graph, cosine and dot product, through changes |
| too-long | `vectors.zig` | A vector longer than max_norm is taken | red: vectors: what is refused |
| stale-vector | `index.zig` | A replaced document keeps its old vector | red: vectors: exact and by graph, cosine and dot product, through changes |
| orphan-vector | `index.zig` | A deleted document leaves its vector | red: crash: a commit is there whole or not at all; vectors: exact and by graph, cosine and dot product, through changes |
| rank-from | `hybrid.zig` | Ranks count from 0 | red: vectors: joined rankings are ranx's |
| stretch | `hybrid.zig` | Scores are divided but not moved | red: vectors: joined rankings are ranx's |
| tokens-top | `index.zig` | The count of words wraps | red: hostile: counts at the end of their range |
| df-top | `index.zig` | The count of a term's documents wraps | red: hostile: counts at the end of their range |
| blocks-top | `index.zig` | The count of a term's blocks wraps | red: hostile: counts at the end of their range |
| overlap | `index.zig` | A block may begin before the last one ended | red: hostile: blocks that overlap |
| overlap-by-one | `index.zig` | A block may begin where the last one ended | red: hostile: blocks that overlap |
| after-join | `index.zig` | Only a joined block is compared with the one before | red: hostile: blocks that overlap |
| expansions | `search.zig` | Each prefix has the whole limit | red: syntax: limits hold for the whole query; syntax: operators, precedence, fields and defaults |
| matches | `search.zig` | Each match has the whole limit | red: syntax: limits hold for the whole query; syntax: operators, precedence, fields and defaults |
| phrase-ends | `search.zig` | Places behind a phrase are not counted | red: syntax: limits hold for the whole query |
| batch-live | `main.zig` | A batch that was committed counts as open | red: zsearch: a batch that cannot go on is ended once |
| controls | `main.zig` | Control characters from 80 to 9F are printed | red: zsearch: keys cannot forge lines or drive the terminal |
