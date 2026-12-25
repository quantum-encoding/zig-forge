# zig_search records, format 1

An index is a set of records in a [zig_db](../zig_db) file, which supplies pages, checksums,
commits, recovery and locks. Several indexes and other data can share one file.

Every key is `03 | length of the name | name | kind | ...` (`03`: `zig_db.ns_search`). *Term* below is
one byte, the number of the field, and the term itself, 1 to 128 bytes of UTF-8 without a zero byte.
Numbers are LEB128 varints unless a type is given.

| kind | rest of the key | value |
|---|---|---|
| `c` | | u8 1 (the format), u8 flags (1: accents removed), u8 length and Unicode version, u8 number of fields, each u8 length and name |
| `s` | | documents, next document number, then the number of words in each field. Missing while a `Writer` has unfinished changes |
| `k` | document key | u32 BE document number |
| `d` | document u32 BE | u8 length and document key; for each field: words, distinct terms, then the terms ascending, each u8 bytes shared with the one before, u8 bytes that follow, those bytes |
| `t` | term | u8 0, length of the block, the block, its positions; or u8 1, documents, blocks, last document |
| `p` | term, 0, last document u32 BE | one block |
| `q` | term, 0, last document u32 BE | the positions of that block |
| `v` | | u8 1 (f32) or 2 (i8), u8 0 (cosine) or 1 (dot product), f32 LE greatest length or 0, dimension. Only if the index keeps vectors |

The vectors are a zig_db vector index (its SPEC.md, §9 and §14) called `zig_search/` and the index's name,
with the document's number as id. With a greatest length M each has one more coordinate,
sqrt(M² - |x|²).

A term is kept whole in its `t` record while block and positions together take at most 160 bytes.

The term `FF 2A` (field 255, `*`) lists every document, with frequency and length 1 and no positions.

**Block**: 1 to 128 documents, ascending. u8 count - 1; three u8 bit widths; first document;
last - first; least length; u8 n (1 to 4) and n impacts (frequency, length); then three arrays packed
from the low bit up, each beginning on a byte: gaps - 1, frequencies - 1, lengths - least length. The length
is that of the document's field in words. Each document is dominated by one impact: at least its
frequency, at most its length.

**Positions**: for each document of the block, as many numbers as its frequency: the first position,
then the distance from each to the next. The first word of a field has position 0.

Document numbers count up from 0, are never used again, and stay with a key while it is replaced.
