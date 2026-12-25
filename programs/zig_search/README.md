# zig_search

`zig_search` finds documents by their words (BM25, phrases, prefixes, boolean queries), by a vector
(cosine or dot product, exact or by an HNSW graph) and by both together, in one [zig_db](../zig_db)
file and its transactions. Pure Zig, for Linux, macOS and Zigix; the library asks for an allocator and
a `Storage` and compiles for no operating system at all. `zsearch` is the command line tool.

```sh
zig build -Doptimize=ReleaseFast          # zig-out/bin/zsearch
zsearch create notes.db --fields title,body
echo '{"key": "a1", "title": "Red apples", "body": "They keep all winter."}' | zsearch add notes.db --jsonl -
zsearch search notes.db 'title:apple* +winter -pear'
```

```zig
const zdb = @import("zig_db");
const zs = @import("zig_search");

const db = try zdb.Db.openPath(gpa, "notes.db", .{});
defer db.close();
var txn = try db.beginWrite();
errdefer txn.abort();
const ix = try zs.Index.create(&txn, "notes", .{ .fields = &.{ "title", "body" } });
var w = try zs.Writer.init(ix, &txn, gpa, .{});
defer w.deinit();
_ = try w.put("a1", &.{ "Red apples", "They keep all winter." }); // adds or replaces
_ = try w.delete("a0");
try w.finish(); // before the commit; without it the index is refused with error.Unfinished
try txn.commit(); // durable here, with whatever else the transaction changed

var r = try db.beginRead();
defer r.end();
var hits: [10]zs.Hit = undefined;
const n = try zs.find(&ix, &r, gpa, "apples winter", .{}, &hits);
for (hits[0..n]) |h| std.debug.print("{d:.3} {s}\n", .{ h.score, try ix.keyOf(&r, h.doc) });
```

With vectors, which come from elsewhere (this library makes none):

```zig
const v = try zs.Vectors.create(&ix, &txn, .{ .dim = 384 }); // before Writer.init
_ = try w.setVector("a1", &vector); // after put, which takes the old text's vector away
try v.enableGraph(&txn, .{}); // optional; quicker after loading than before

const m = try v.top(&r, gpa, &query_vector, .{}, &hits);
var both: [10]zs.hybrid.Hit = undefined;
const k = try zs.hybrid.find(&ix, &v, &r, gpa, "apples winter", &query_vector, .{}, &both);
```

```sh
zsearch create notes.db --vectors 384     # then "vector": [...] in each line of --jsonl
zsearch graph notes.db on
zsearch search notes.db 'apples winter' --vector '[0.1, ...]'
```

## Queries

| | |
|---|---|
| `red apple` | either word; more and rarer words rank higher (`Options.default = .all`, `--all`: both) |
| `"red apple"` | the words one behind the other |
| `appl*`, `"red app"*` | words that begin so; at the end of a phrase as well |
| `title:apple` | in one field; without it, in any |
| `+red -apple` | must, must not |
| `red AND apple`, `OR`, `NOT`, `( )` | in capitals. `AND` binds tighter than words side by side, those tighter than `OR` |
| `apple^2` | counts twice; also behind a phrase or a parenthesis |
| `*` | every document |

`Options.plain` (`--plain`) takes the text as words and nothing else, for what people type into a box.
A mistake in a query is an error with a name, not a guess.

A key may hold any bytes. `zsearch` prints control characters, `\`, line separators and bytes that are not
UTF-8 as `\xNN`, and in `run`, whose columns are parted by spaces, spaces too. The library returns keys as
they are.

Words are those of UAX #29 (Unicode 18, from `zig_shape`) that hold a letter or a digit, folded with
NFKC_Casefold: `STRASSE` finds `Straße`. Something like `wi-fi` is a phrase of two words. Han and
Hiragana are one term per character, so a Japanese or Chinese word is found as a phrase.
`analyzer.strip_marks` makes `cafe` find `café`.

The score is BM25 (k1 1.2, b 0.75, Lucene's idf) for each field, times the field's weight, added up. A
phrase or a prefix counts as one term, as in SQLite FTS5. Equal scores are in order of insertion.

## Vectors

One for each document, or none; `f32`, or `i8` in a quarter of the space. Without a graph a search
compares with all of them. With one it looks at a part and may miss some of the best; the scores of
those it finds are exact.

For the dot product a graph needs `max_norm`, the length no vector will exceed: the vectors are stored so
that all are equally long, and the nearest by angle are then the best by dot product. That works when
the lengths are similar and badly when they are not (see below): then search with `.exact`.

`hybrid.find` joins the best 100 of each kind by reciprocal rank fusion (k 60), or by scores stretched to
0..1 (`.fusion = .scores`), with a weight for each side.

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

## Limits and what is missing

- 2^32 - 2 documents over the life of an index; keys to 255 bytes; 16 fields; 64 MiB of text in a
  field. Terms are cut after 128 bytes. A line of text takes four times its size in memory.
- Queries: 64 KiB, 1,024 clauses (each word of a phrase is one), 32 levels. All prefixes of a query together
  may stand for 16,384 terms, and all its phrases and prefixes together match 4,194,304 times, counted in
  every field they look in (`Options.max_expansions`, `max_matches`); beyond that it is refused.
- Finish the `Writer` before searching in its own transaction. A transaction holds its changed pages in memory:
  commit now and then when adding much. `zsearch add` commits every 128 MiB of text, so it is atomic
  only below that.
- Vectors: 16,383 coordinates; no filter by words other than joining the two rankings; a graph keeps
  what it visits in memory for the length of one search.
- The text itself is not stored, so there are no excerpts.
- Not there: stemming, stop words, synonyms, spelling correction, dictionary word breaking (Thai, Khmer),
  distance between the words of a phrase, facets, sorting by anything but score, `field:( )`.
- An index made with an older Unicode version stays open; new text may then be cut or folded otherwise
  (`Index.unicodeVersion`).

`FORMAT.md` describes the records. `zsearch check` and `zs.check` read and compare all of them.

## Tests

```sh
zig build test                   # all suites; compiles for x86_64- and aarch64-freestanding
zig build test-oracle            # one of cli, unicode, oracle, model, crash, hostile, syntax, vectors
zig build fuzz -- 60 1           # damaged records and pages for 60 s from seed 1
python3 -I tools/mutate.py ZIG WORKDIR
```

`src/unicode_tables.zig`, `tests/NormalizationTest-nfc.txt`: from the Unicode Character Database, (c)
Unicode, Inc., Unicode License V3. Sources and SHA-256 are in the generators and at the head of the file.
