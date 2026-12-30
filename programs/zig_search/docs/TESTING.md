# How zig_search is tested

## What was compared with what

On a rented AMD EPYC 7B12 (e2-standard-4, Debian 12), Zig 0.17.0-p2, 25 December 2026:

| Judge | Result |
|---|---|
| SQLite 3.40.1 FTS5 (`tools/fts5_goldens.py`) | 330 queries with phrases, prefixes and NOT: the same matches, scores within 1e-7. 330 nested boolean queries over two fields: the same matches |
| bm25s 0.3.17 on Cranfield (`tools/cranfield.py`) | 224,577 scores, largest relative difference 5.6e-8 |
| Cranfield's relevance judgements, by trec_eval's code | MAP 0.2645, nDCG@10 0.3467; Tantivy 0.27.0 with the same words 0.2636 and 0.3472 |
| BEIR's (`tools/beir.py`) | nDCG@10: SciFact 0.6622 (Tantivy 0.6608), FiQA 0.2377 (0.2385) |
| numpy's brute force on GloVe (`tools/recall.py`) | exact search: the same ten for all 500 queries, cosine and dot product, scores within 1e-5 |
| ranx 0.3.21 (`tools/fusion_goldens.py`) | 60 pairs of rankings joined, both ways: the same scores |
| ICU's NFKC_Casefold (`tools/icu_fold.py`) | the characters it changes, thinned out where the rule is regular, and 3,000 random strings |
| Unicode 18 `NormalizationTest.txt` | NFC and NFD, all lines |

No stemming and no stop words, on either side.

Words and vectors on SciFact (`tools/hybrid.py`), the vectors by all-MiniLM-L6-v2:

| | nDCG@10 | recall@100 |
|---|---|---|
| words | 0.6622 | 0.8859 |
| vectors (numpy's cosine: the same) | 0.6451 | 0.9250 |
| both | 0.6862 | 0.9543 |

The project's own tests: indexes that lived through 14 rounds of changes answer like new ones; leaving
documents out early never changes a result, to the bit; power is lost at every write of 25 commits and
the index is the old one or the new one; damaged records and pages, with checksums made right again, are
refused or read, never a crash. `MUTATIONS.md` says what breaking the code does.

### Speed

One thread, file in the page cache, same machine. Tantivy (through Python) keeps its index in memory.

| FiQA: 57,638 documents, 44 MB | zig_search | Tantivy 0.27.0 |
|---|---|---|
| index everything | 5.0 s, 89 MB file | 1.4 s |
| best 10, 648 questions as they are | 1.0 ms each | 0.75 ms |
| best 100 | 1.7 ms | 0.82 ms |
| best 10, every match scored | 3.0 ms | |

Best 10 by vector; recall is the share of the true ten, by numpy:

| | GloVe, 50,000 x 100 | | MiniLM, 5,183 x 384 | |
|---|---|---|---|---|
| lengths | 0.37 to 14.8 | | 1.6 to 3.3 | |
| cosine `f32`, exact | 1.000 | 15.9 ms | 1.000 | 6.1 ms |
| graph, `ef` 128 | 0.924 | 8.1 ms | 0.998 | 4.9 ms |
| graph, `ef` 512 | 0.989 | 27.9 ms | 1.000 | 12.3 ms |
| cosine `i8`, exact | 0.985 | 4.3 ms | 0.990 | 0.5 ms |
| graph, `ef` 128 | 0.916 | 4.8 ms | 0.989 | 1.7 ms |
| dot product `f32`, exact | 1.000 | 15.2 ms | 1.000 | 6.1 ms |
| graph, `ef` 128 | **0.419** | 5.8 ms | 0.983 | 4.3 ms |
| graph, `ef` 512 | **0.623** | 17.2 ms | 0.998 | 10.9 ms |

At these sizes the exact search over `i8` is the better choice; graphs over the 50,000 took 28 to 71 s
to build.

## Tests

```sh
zig build test                   # all suites; compiles for x86_64- and aarch64-freestanding
zig build test-oracle            # one of cli, unicode, oracle, model, crash, hostile, syntax, vectors
zig build fuzz -- 60 1           # damaged records and pages for 60 s from seed 1
python3 -I tools/mutate.py ZIG WORKDIR
```

`src/unicode_tables.zig`, `tests/NormalizationTest-nfc.txt`: from the Unicode Character Database, (c)
Unicode, Inc., Unicode License V3. Sources and SHA-256 are in the generators and at the head of the file.
