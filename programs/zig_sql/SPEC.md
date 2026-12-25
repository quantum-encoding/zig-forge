# zig_sql file format 1

A zig_sql database is a zig_db database (../zig_db/SPEC.md: pages, checksums, commits,
locking, recovery) whose user keys are laid out as below. It is not an SQLite file and
nothing reads it as one. Integers in keys are big-endian, integers in records little-endian.

## 1. Keys

| key | value |
|---|---|
| `M` `f` | `zig_sql format 1`; written by the first schema change |
| `M` `c` | u64 schema counter, raised by every schema change |
| `M` `n` | u64 id of the next table, index or view |
| `M` `a` id | u64 highest rowid an AUTOINCREMENT table has used |
| `M` `k` id | empty; the index with this id holds, or held, a cut key (section 4) |
| `C` id | catalog record (section 2) |
| `T` id rowid | the row's record (section 3) |
| `I` id columns rowid | empty; one index entry (section 4) |

Every id is a u32. A rowid is an i64 with its sign bit flipped, so that keys sort as numbers.

A database with keys but without `M f`, or with another text there, is refused.

## 2. Catalog

A record of five values: type (`table`, `index`, `view`), name, table name, the CREATE
statement (NULL for the index of a PRIMARY KEY or UNIQUE clause), and for such an index its
place among the table's constraint indexes, from 1. Opening parses the statements again. An
object's id is larger than the ids of the objects it needs.

## 3. Records

A varint count of values, then for each a tag byte and its payload:

| tag | value |
|---|---|
| 0 | NULL |
| 1, 2, 3, 4 | integer of 1, 2, 4, 8 bytes |
| 5 | real, 8 bytes; NaN is refused |
| 6, 7 | the integers 0 and 1 |
| 8, 9 | text, blob: varint length, then the bytes |
| 16 to 255 | text of (tag - 16) bytes |

Varints are LEB128, at most 10 bytes. The INTEGER PRIMARY KEY column is stored as NULL: the
key has it. A record with fewer values than its table has columns is corrupt.

## 4. Index entries

Each column is encoded so that comparing keys as bytes compares the values as SQL does:

| value | bytes |
|---|---|
| NULL | `05` |
| number | `15`, then the largest double not above it, then the exact distance to it as a u16 |
| text | `25`, the bytes under the column's collation, end mark |
| blob | `35`, the bytes, end mark |

The double's bits are flipped (all of them when negative, else the sign bit) to sort as a
number. Equal numbers, 1 and 1.0, encode alike; integers beyond 2^53 stay distinct. In text and
blobs a `00` byte is written `00 FF`, and the end mark is `00 01`. NOCASE folds A to Z, RTRIM
drops trailing spaces.

Columns are stored ascending whatever the statement says about DESC. When they take more than
480 bytes the key is cut there and `M k` is set: such entries still lead to their rows, and
every condition and uniqueness check then compares the row itself, but the index is no longer
used to avoid a sort.
