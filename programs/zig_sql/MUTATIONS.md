# Mutation tests

Each mutation breaks one rule in a copy of the source, runs the whole suite (`zig build test`), and
records what turned red. One that does not compile, or that merely runs out of memory, does not
count as caught; `limit-nodes` alone is expected to use a lot of it, because it removes the bound.
Reproduce with:

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig            # all; or name some
```

The script caps every process at 4 GB of address space and stops everything it started when it is
stopped.

Recorded 25 Dec 2026 with Zig 0.17.0 (patched forge toolchain): 40 mutations, all red in their last
run. They did not all go red the first time:

- Five survived the first run, each a gap in the tests: `key-zero-byte`, `left-join-where`,
  `index-affinity`, `sort-skip-join` (a bug that had been found by tools/diff.py and fixed without a
  test) and `group-minmax-row`. A two-column key test and new statements in
  `src/testdata/scripts/queries.sql`, answered by sqlite3, now catch them. The engine was right in
  all five.
- `fk-parent` first did not compile; the list was at fault.
- `hash-null` (NULL keys put into a hash join's table) survived because it changes no result: the
  probing side refuses NULL as well. `hash-chain` took its place.

The five and the replacements were run again after the tests were added; the others were not, and
only tests were added in between.

| mutation | file | result | tests red |
|---|---|---|---|
| `affinity-compare`: text is not converted when compared with a number | `src/value.zig` | red | golden: generated statements; golden: values, operators, functions |
| `affinity-store`: a real with an integer value stays real in an INTEGER column | `src/value.zig` | red | golden: generated statements |
| `int-real-order`: integers are rounded when compared with reals | `src/value.zig` | red | comparison is exact across integers and reals; key order is value order for every pair |
| `nocase`: NOCASE compares bytes | `src/value.zig` | red | golden: foreign keys; golden: queries; golden: values, operators, functions; key order is value order for every pair |
| `key-rest`: index keys drop what a double cannot hold | `src/codec.zig` | red | golden: generated statements; key order is value order for every pair |
| `key-zero-byte`: a NUL inside a key is not escaped | `src/codec.zig` | red | key order of two columns: the first decides before the second |
| `record-bounds`: a record's text may run past its end | `src/codec.zig` | red | damaged records are refused, never read past their end; hostile: tampered rows, entries and catalogs give errors, not crashes |
| `null-and`: NULL AND 0 is NULL | `src/eval.zig` | red | golden: generated statements; golden: queries |
| `null-not-in`: NOT IN ignores a NULL in the list | `src/eval.zig` | red | golden: generated statements; golden: queries; sqllogictest scripts |
| `in-set-null`: IN (SELECT ...) ignores a NULL among the rows | `src/exec.zig` | red | sqllogictest scripts |
| `int-overflow`: integer addition wraps | `src/eval.zig` | red | golden: values, operators, functions |
| `sum-overflow`: sum() of integers never reports an overflow | `src/agg.zig` | red | golden: values, operators, functions |
| `sum-error-term`: sums of reals are not compensated | `src/agg.zig` | red | golden: values, operators, functions |
| `like-escape`: LIKE ignores ESCAPE | `src/func.zig` | red | golden: values, operators, functions; patterns |
| `left-join-pad`: LEFT JOIN drops rows without a match | `src/exec.zig` | red | golden: generated statements; golden: queries |
| `left-join-where`: WHERE narrows the right table of a LEFT JOIN before the join | `src/optimize.zig` | red | golden: queries |
| `range-inclusive`: an index range leaves out its inclusive upper bound | `src/exec.zig` | red | golden: queries |
| `index-collation`: an index is used whatever its collation | `src/optimize.zig` | red | planner: the access path each condition gets |
| `index-affinity`: an index is used whatever the comparison converts | `src/optimize.zig` | red | golden: queries |
| `sort-skip-join`: a join is taken as sorted by keys of its later tables | `src/optimize.zig` | red | golden: queries |
| `sort-skip-cut`: an index with cut keys still replaces a sort | `src/optimize.zig` | red | api: keys too long for the store are cut and still right |
| `group-minmax-row`: a bare column beside max() comes from the first row | `src/agg.zig` | red | golden: queries |
| `distinct-agg`: DISTINCT inside aggregates is ignored | `src/agg.zig` | red | golden: generated statements; golden: queries |
| `unique`: UNIQUE is not checked | `src/dml.zig` | red | a table, rows, a query; api: keys too long for the store are cut and still right; crash: every reopened database is a committed state; golden: constraints, conflicts, upsert and 1 more |
| `unique-cut`: two cut keys with the same start clash | `src/dml.zig` | red | api: keys too long for the store are cut and still right |
| `not-null`: NOT NULL is not checked | `src/dml.zig` | red | golden: constraints, conflicts, upsert; golden: generated statements |
| `check`: CHECK constraints are not enforced | `src/dml.zig` | red | golden: constraints, conflicts, upsert; golden: generated statements; hostile: tampered rows, entries and catalogs give errors, not crashes |
| `fk-child`: a child without a parent is accepted | `src/dml.zig` | red | golden: foreign keys |
| `fk-parent`: a parent with children may be deleted | `src/dml.zig` | red | golden: foreign keys |
| `fk-deferred`: deferred foreign keys are not checked at COMMIT | `src/conn.zig` | red | golden: foreign keys |
| `index-stale`: UPDATE leaves the old index entry | `src/dml.zig` | red | a table, rows, a query; crash: every reopened database is a committed state; golden: constraints, conflicts, upsert; golden: foreign keys and 2 more |
| `undo`: a failed statement inside BEGIN is not undone | `src/conn.zig` | red | golden: generated statements; golden: transactions and savepoints |
| `undo-order`: undo restores the oldest change first and loses it | `src/store.zig` | red | golden: foreign keys; golden: transactions and savepoints; hostile: random statements; hostile: running out of memory anywhere leaks nothing and keeps the database whole |
| `autocommit-split`: every statement inside BEGIN commits by itself | `src/conn.zig` | red | api: a SELECT in progress and changes on the same connection; api: two connections: snapshots, busy writers, schema news; crash: every reopened database is a committed state; golden: constraints, conflicts, upsert and 3 more |
| `lost-update`: a transaction writes over commits it has not seen | `src/conn.zig` | red | api: two connections: snapshots, busy writers, schema news |
| `schema-stale`: a prepared statement keeps its old plan | `src/conn.zig` | red | api: a prepared statement survives schema changes |
| `limit-depth`: SELECT nesting is not bounded by its limit | `src/bind.zig` | red | hostile: limits hold |
| `limit-nodes`: view expansion is not bounded | `src/bind.zig` | red | hostile: limits hold |
| `rowid-bound`: a real rowid bound is rounded the wrong way | `src/exec.zig` | red | golden: queries |
| `hash-chain`: a hash join finds only the first of several equal rows | `src/exec.zig` | red | golden: queries |
