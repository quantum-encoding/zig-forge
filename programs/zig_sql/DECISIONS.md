# zig_sql decisions

## SQLite's semantics, not strict typing

Any column holds any value; the declared type gives it an affinity, and comparison,
arithmetic, NULL logic, casts and conflict handling follow SQLite. Why:

- The two outside anchors, sqllogictest and the sqlite3 program, test exactly these rules. A
  dialect of our own could only be checked against our own opinion of it.
- Programs and people already know the rules, and they are documented to the last corner
  (https://sqlite.org/datatype3.html).
- The cost is SQLite's leniency: a misspelt type or a text in a number column is accepted.
  STRICT tables could be added later without changing anything else.

Our own file format. SQLite's would have meant its pager and journal instead of zig_db's.

## Every known difference from SQLite 3.55

Different on purpose:

- **Foreign keys are enforced by default.** SQLite needs `PRAGMA foreign_keys=ON`. The pragma
  exists here too and can turn them off.
- **COMMIT and ROLLBACK fail while a SELECT of the same transaction is unfinished.** SQLite
  commits under it, or makes it fail.
- **A SELECT outside a transaction reads one snapshot from its first row to its last**, even
  while the same connection writes. In SQLite it may or may not see those writes.
- **A transaction that has read, and then writes after another connection committed, fails**
  with Busy at the write, as SQLite does in WAL mode.

- **Error messages** follow SQLite's wording where it was simple to; the text is not a promise.
- **EXPLAIN** prints this planner's own plan as (id, parent, detail). `EXPLAIN` and
  `EXPLAIN QUERY PLAN` are the same.
- **WITHOUT ROWID** is accepted and its rules hold (the key is NOT NULL, there is no rowid to
  name), but the table is stored like any other.
- **AUTOINCREMENT** keeps its counter out of sight: there is no `sqlite_sequence` table.
- **ANALYZE does nothing**; the planner sizes tables by their span of rowids.
- **`rootpage`** in `sqlite_schema` is the object's id.
- **`PRAGMA table_info`** shows `(expression)` for any default.
- An **unknown setting name** in PRAGMA does nothing, as in SQLite, and that includes most of
  SQLite's own pragmas.
- **`changes()`** counts a row once. SQLite also counts one that the same statement had removed
  before reaching it: by a cascade, or by a REPLACE conflict in a WITHOUT ROWID table. DROP TABLE
  sets it in SQLite and leaves it alone here. **`total_changes()`**: SQLite also counts what
  foreign-key actions did in a statement that then failed.
- **Names**: only `main` as a schema name.

Refused with an error rather than half done: see "Not supported" in the README.

One place where SQLite disagrees with itself: a condition on a column of a UNION ALL subquery whose
parts have different affinities. SQLite's push-down optimisation moves the condition into the parts and
compares under each part's own affinity; without it, it uses the column's. zig_sql always
does the latter, and the differential test asks sqlite3 with that optimisation off.

Where SQL leaves the choice open, results may differ from SQLite's: row order without ORDER
BY, the order in which an UPDATE OR IGNORE, REPLACE or FAIL visits its rows and so which of them
win, the row a bare column of an aggregate query comes from (except beside a single min() or
max()), rows that tie in an ORDER BY with LIMIT, and which of two equal values stands for both
(1 or 1.0) in UNION, DISTINCT and GROUP BY.

## Shorter ones

- **Tree-walking or bytecode?** Bound expression trees and pull iterators. A byte-code machine
  makes sense when its programs are cached; here preparing is cheap and the code half the size.
- **Statement rollback, when zig_db only has whole transactions?** An undo log of old values,
  kept only inside BEGIN. Savepoints are marks in the same log.
- **Foreign keys: SQLite's violation counters?** No: a list of suspects, looked at again when
  the statement or transaction ends. Counters must be adjusted exactly right by every change;
  a suspect too many costs a lookup and nothing else, also after ROLLBACK TO.
- **Do index lookups replace their conditions?** Only a hash join does, because its equality is
  exact. Every other access path merely narrows, and the condition is still checked. A planner
  mistake in a bound can lose speed, or rows the tests would miss, but cannot add wrong rows.
- **Index keys over zig_db's 511-byte limit?** Cut, flagged, and verified against the row, not
  refused: SQLite has no such limit.
- **Hash join or automatic index?** A hash table built on first use, when an equality has no
  index. It is dropped when the data changes.
- **Statistics?** None are kept. Rowid span as table size, fixed guesses for conditions. Greedy
  join order; every start is tried with up to eight tables.
- **Reals as text**: SQLite's algorithm, ported from its public-domain source, because "nearest
  17 digits, shortened when it still round-trips" is a rule only the same steps reproduce.
- **random()** uses a seedable generator, not the system's: tests repeat, and the core needs no
  operating system. It is not for secrets.
- **Memory**: a budget per statement. A sort over it fails with an error; nothing spills to disk.
