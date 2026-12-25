# Audit of zig_sql, 25 December 2026

By an agent that did not write it. Started from zig-forge `27b3283e`; the fixes are in the commits after
`176bf0eb` on `task/audit-sql`. Everything ran on x86_64 Linux with Zig 0.17.0 (the forge's patched
build), and all 62 unit tests on an arm64 Mac (macOS 27.3) too; "sqlite3" is 3.55.0, built from the amalgamation whose hash sqlite.org publishes.

## Verdict

**Promote**, for exactly this: an embedded SQL database, read and written by zig_sql alone, with the
statements the README lists under "Supported", SQLite's rules for types, NULL, comparison and
conflicts, and the differences DECISIONS.md lists. Not promoted: iOS and Zigix (nothing was
run there), and reading or writing SQLite files (it does neither).

## The four rules

1. **Anchors.** The eight sqllogictest scripts in the tree hash to what SOURCES.md says and equal
   the files of a fresh clone at c93ac416. The golden answers were recorded again with sqlite3 3.55.0:
   byte for byte the same. Without any round-trip test, those two and the comparisons below cover every
   statement kind.
2. **Name.** It is an SQL engine; the first sentence says it has a format of its own.
3. **build.zig** has the module, the shell and `zig build test`.
4. **README.** Every number was produced again: the whole corpus (622 scripts: 5,939,851 passed, 28
   failed, 1,480,834 for other engines), `tools/diff.py` on seeds 310000 to 311001 (0 different), the
   statement counts. The list of unsupported things was tried; one line was unclear and is fixed.

## What was done

- All of `src/` was read, against SQLite's documentation for types, NULL, conflict clauses, foreign keys and
  upsert, and for bounds, overflow, error paths and lifetimes.
- `tools/fuzz2.py`, a second comparison with sqlite3, for what the first leaves out: foreign keys with
  every action, savepoints, upserts, conflict clauses, views, WITH, CREATE TABLE AS, odd text and
  numbers. It compares every table after every change. The last run: 700 scripts, 199,300 statements,
  0 different.
- All 1,440 combinations of parent type, child type, index, action and value for a foreign key.
- Integer limits, shifts, division, NULL logic, casts, collations, number text, parameters, and 1,582
  calls of text functions on text with NULs: side by side.
- `src/audit_fuzz.zig`: statements cut up and put together, and databases with every feature whose
  records were altered below the SQL layer. ReleaseSafe: 900 seeds of 1,500 statements and 120,000
  altered databases without a crash, a leak, or damage that no one did.
- `tools/processes.py`: five shells moving amounts in one file, each killed within 0.4 s and started
  again, and a reader. 1,127 kills, 9,956 committed transactions in 50 s: each there once, the sums right
  in every snapshot.
- The deepest statements the limits allow, in Debug, ReleaseSafe and ReleaseFast, on stacks of 64, 8,
  2 and 1 MiB.
- 25 faults of the auditor's own and 44 guards switched off clause by clause, besides the author's 40.

## What was fixed

Each with a test that failed before.

- Foreign keys: a parent finds children whose column has another type; rows changed by SET DEFAULT are
  checked again; actions run in SQLite's order; INSERT OR FAIL keeps rows only if their keys hold.
- An upsert's named key decides before other keys; `changes()` after a failure; AUTOINCREMENT passes
  over the rowids of skipped rows; `sign()`, `unhex()`, and `substr()`,
  `trim()` and `replace()` of text with a NUL in it; WITH in CREATE TABLE AS and CREATE VIEW.
- Binding a parameter again, and recompiling after a schema change, held on to the old memory.
- A damaged catalog counter could give two tables one id. `integrity_check` tried to write when an
  index had lost a mark; it reports that.
- The shell found the end of a statement wrongly after comments like `/*/` and `/* a */*`.
- It builds with Zig 0.16.0 again.

## Mutations

Of the auditor's 25 faults, 18 were caught at once, 6 after tests were added, and one showed a
redundant condition, which is gone. Of the 44 guards, 26 were caught at once, 13 after tests were
added, 3 were redundant and are gone, and 2 change nothing: skipping an empty index lookup only saves
work, and an index entry of exactly 13 bytes cannot be valid.

## Not checked

- iOS, Zigix, 32-bit or big-endian machines; nothing was measured for speed. On macOS only the unit
  tests ran, which include the golden answers but not the sqllogictest corpus.
- Time: a statement can be made to run for very long. `interrupt` stops it; there is no limit of its
  own.
- Planner quality. A slow plan is not a wrong answer and was not looked for.
- sqllogictest and the comparisons share SQLite's judgement: where SQLite departs from the SQL
  standard, so does this.
