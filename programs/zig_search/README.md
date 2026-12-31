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
the lengths are similar and badly when they are not (see [the tests](docs/TESTING.md)): then search with `.exact`.

`hybrid.find` joins the best 100 of each kind by reciprocal rank fusion (k 60), or by scores stretched to
0..1 (`.fusion = .scores`), with a weight for each side.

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

## Tests and details

`zig build test` runs the tests.

- [How it is tested, and against what](docs/TESTING.md)
