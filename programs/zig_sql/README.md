# zig_sql

An embedded SQL database in pure Zig over zig_db: tables, indexes, constraints, joins,
subqueries, aggregates and transactions with SQLite's semantics, in one file of its own format,
with prepared statements and a command-line shell.

It is not SQLite and cannot read or write SQLite files. The rules for types, comparison and
NULL are SQLite's ([DECISIONS.md](DECISIONS.md) says why and lists every known difference); the
file layout is in [SPEC.md](SPEC.md). `std` and the in-tree [zig_db](../zig_db) are the only
dependencies. The core does no I/O of its own: storage, memory and the random seed come from the
caller, and it compiles for freestanding targets.

Audited on 2026-12-25: [AUDIT.md](AUDIT.md) says what was checked, and what was not.

## Use

```zig
const sql = @import("zig_sql");

const c = try sql.Connection.openPath(allocator, "app.db", .{}, .{});
defer c.close();
try c.exec("CREATE TABLE IF NOT EXISTS note(id INTEGER PRIMARY KEY, body TEXT NOT NULL)");

const add = (try c.prepare("INSERT INTO note(body) VALUES(:body)", null)).?;
defer add.deinit();
try add.bindValue(1, .{ .text = "never paste values into SQL" });
_ = try add.step(); // false: finished, and durable

const all = (try c.prepare("SELECT id, body FROM note ORDER BY id", null)).?;
defer all.deinit();
while (try all.step()) {
    const row = all.values(); // valid until the next step
    std.debug.print("{d} {s}\n", .{ row[0].int, row[1].text });
}
```

After an error, `c.errorMessage()` explains it. `Connection.init` takes a zig_db database already
open over any storage. Use one connection per thread; several connections, in several processes
too, may read while one writes.

```sh
zig build                                  # zig-out/bin/zig-sql
zig-out/bin/zig-sql app.db                 # statements and dot-commands (.help) from standard input
zig-out/bin/zig-sql -header -mode column app.db "SELECT * FROM note"
```

## Supported

- CREATE/DROP TABLE, INDEX and VIEW, CREATE TABLE AS, REINDEX, VACUUM.
- INSERT (VALUES, SELECT, DEFAULT VALUES, OR ABORT/FAIL/IGNORE/REPLACE/ROLLBACK, ON CONFLICT DO
  NOTHING/UPDATE), UPDATE, DELETE.
- SELECT: inner, cross, natural and left joins, USING, subqueries in FROM and in expressions
  (correlated ones too), EXISTS, IN, GROUP BY, HAVING, DISTINCT, UNION [ALL], INTERSECT, EXCEPT,
  ORDER BY with NULLS FIRST/LAST, LIMIT and OFFSET, VALUES, WITH (not recursive).
- PRIMARY KEY, UNIQUE, NOT NULL, CHECK, DEFAULT, AUTOINCREMENT, FOREIGN KEY with every action and
  DEFERRABLE INITIALLY DEFERRED; ON CONFLICT clauses on constraints.
- BEGIN [IMMEDIATE], COMMIT, ROLLBACK, SAVEPOINT, RELEASE, ROLLBACK TO; schema changes roll back too.
- Parameters `?`, `?1`, `:name`, `@name`, `$name`. EXPLAIN. The collations BINARY, NOCASE, RTRIM.
- count, sum, total, avg, min, max, group_concat, string_agg, with DISTINCT and FILTER.
- abs, changes, char, coalesce, concat, concat_ws, glob, hex, ifnull, iif, instr,
  last_insert_rowid, length, like, likelihood, likely, lower, ltrim, max, min, nullif,
  octet_length, quote, random, randomblob, replace, round, rtrim, sign, substr, total_changes, trim,
  typeof, unhex, unicode, unlikely, upper, zeroblob.
- PRAGMA foreign_keys, table_info, integrity_check.

## Not supported

Each of these is an error, never silently wrong: triggers; TEMP objects; ALTER TABLE; ATTACH; RIGHT
and FULL JOIN; WITH RECURSIVE, and WITH before INSERT, UPDATE or DELETE (INSERT INTO t WITH ...
SELECT works); window functions; row
values; RETURNING; UPDATE ... FROM; ORDER BY and LIMIT on UPDATE and DELETE; partial and expression
indexes; generated columns; STRICT and virtual tables; table-valued functions; date and time, JSON,
math and printf functions; CURRENT_TIME and its kin; ORDER BY inside an aggregate; an aggregate over
an outer query's columns alone; MATCH and REGEXP; user-defined functions and collations. There is no
C API.

## Limits

`sql.Limits` bounds what a statement may use; the defaults:

| | |
|---|---|
| statement text | 16 MiB |
| nesting, height of an expression | 400, 1000 |
| SELECT inside SELECT, views expanded | 48 |
| columns, tables in a join | 2000, 64 |
| text or blob | 64 MiB |
| memory per statement | 1 GiB |
| foreign key actions, one setting off the next | 64 |

The deepest statement needs a stack of 2 MiB (8 in a Debug build); with less, lower `parse_depth`,
`expr_height` and `select_depth`. Sorting, grouping and hash joins work in memory; over the limit the statement fails.
`c.interrupt.store(true, .monotonic)` from any thread stops a running statement.

The planner reads a table by rowid, by the leading columns of one index, or through a hash table
built for the query. It does not combine two indexes, use an index for OR, or read an index
without its table. FROM subqueries and views are computed in full before they are joined.

## Evidence

| anchor | where | result |
|---|---|---|
| sqllogictest, 8 scripts kept in the tree | `zig build test` | 1,372 records passed, 0 failed, 3 for other engines |
| sqllogictest, the whole corpus: all 622 scripts of github.com/gregrahn/sqllogictest at c93ac416 | `tools/slt.sh` | 5,939,851 records passed, 28 failed, 1,480,834 for other engines |
| answers of sqlite3 3.55.0 to 397 hand-written statements | `zig build test` | all the same |
| answers of sqlite3 3.55.0 to 814 generated statements | `zig build test` | all the same |
| new generated statements against sqlite3 | `tools/diff.py` | seeds 310000 to 310999: 95,406 the same, 14 the same but for which of two equal values is shown, 0 different |
| power loss on a simulated disk that tears and reorders writes | `zig build test` | every reopened database is a committed state and passes integrity_check |
| random statements, tampered catalogs, rows and indexes, memory running out at every allocation | `zig build test` | no crash, no leak, no damage |
| constraints, foreign keys, upserts, savepoints, views and odd values against sqlite3 3.55.0, every table compared after every change | `tools/fuzz2.py` | 700 scripts (100 seeds from each of 5000, 100700, 105000, 205000, 305000, 600000, 700000): 199,300 statements the same, 1 the same but for order, 0 different |
| every pair of parent and child column types, with and without an index | `zig build test` | the parent finds each child it accepted |
| five processes writing one file, killed 1,127 times, and one reading | `tools/processes.py` | every committed move there once, every sum right |
| the deepest statements the limits allow | `zig build test` | they fit in a stack of 8 MiB in Debug, 2 MiB optimised |
| 64 deliberate faults, and 44 guards switched off clause by clause | `tools/mutate.py`, [MUTATIONS.md](MUTATIONS.md) | all caught or shown to change nothing; 24 only after tests were added for them |

sqllogictest runs as the engine it calls `sqlite`. The 28 failures of the corpus are in four scripts of
`evidence/`: `slt_lang_createtrigger` (20) and `slt_lang_droptrigger` (3), which need triggers;
`slt_lang_createview` (4), which needs TEMP views; and one record of `slt_lang_aggfunc` that wants no
rows from a `sum()` whose integers overflow, where zig_sql, like SQLite, reports the overflow.

```sh
zig build test                  # all of the above but the corpus, diff.py and mutate.py
zig build test -Dsoak=true -Doptimize=ReleaseSafe -Dseed=1000   # long crash and fuzz loops
zig build slt-tool && tools/slt.sh zig-out/bin/zig-sql-slt path/to/sqllogictest/test results 4
python3 -I tools/diff.py --zig zig-out/bin/zig-sql --seed 1 --scripts 200
python3 -I tools/fuzz2.py --help
python3 -I tools/processes.py zig-out/bin/zig-sql 30
python3 -I tools/mutate.py path/to/zig
```

Built and run on x86_64 Linux with the forge's Zig 0.17.0. The unit tests also pass with Zig 0.16.0,
and on an arm64 Mac. Not run on Zigix; the core compiles for x86_64 and aarch64 without an operating
system. No performance measurements have been made.
