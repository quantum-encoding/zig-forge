# zig_db mutation record

Each entry breaks one thing on purpose and shows the test that guards it turning red.
Reverting turns it green again. Recorded 2026-12-15 on an Apple M5 Max, macOS 27.2,
Zig 0.17.0 (patched).

## Engine faults vs the crash-recovery fuzzer

`zig build mutants` builds one fuzzer that takes the fault as an argument
(`-Dmutation=selectable`, `src/mutation.zig`), runs every fault and requires exit code 1.
Here: `--seed 1 --seeds 200 --ops 20000`. The unmutated fuzzer passes the same 200 seeds
(4M operations, 38,278 power losses, 4,612 compactions). Recorded again on 2026-12-23, when
the workload gained `compact`.

| Mutation | What it breaks | First failure (seed, op) | Fuzzer verdict |
|---|---|---|---|
| `skip_fsync` | `commit()` never syncs | 1, 119 | recovered state is neither the last commit nor the in-flight one |
| `meta_after_fsync` | metapage written after the sync: `commit()` returns before it is durable | 1, 119 | recovered state is neither the last commit nor the in-flight one |
| `skip_checksum` | pages accepted without their CRC32C | 1, 6201 | a bit flip in a page returned wrong data instead of `error.Corrupt` |
| `reuse_reader_pages` | the writer ignores open readers when reusing freed pages | 1, 249 | a reader's snapshot read a reused page (`error.Corrupt` with no power loss) |
| `same_meta_slot` | every commit overwrites the current metapage | 1, 305 | a torn metapage left no valid meta: reopen failed |
| `no_txn_burn` | writable open does not burn a txn id, so a crashed attempt's id is reused | 16, 301 | a stale page from the crashed attempt passed validation: wrong state recovered |
| `trim_pending_pages` | `compact` cuts off pages a snapshot or the previous commit still uses | 1, 4317 | `error.Corrupt` with no power loss |
| `truncate_short` | `compact` ends the file one page early | 1, 3389 | `error.Corrupt` with no power loss |

`reuse_reader_pages` is caught later than without the shared page cache (op 82 before):
a cached (pgno, txn) copy masks the reused page until it is evicted, then the reader
reads the overwritten page and its txn check fails.

Reproduce any row:
`zig build fuzz -Dmutation=selectable -- --mutation <name> --seed <seed> --seeds 1 --ops 20000`.

## Multi-process faults (SPEC §12, §13)

`zig build mutants` runs these too. "Simulated" is
`zig-db-fuzz --multi 1 --seed 1 --seeds 400 --ops 3000`: four processes over a simulated
kernel and disk, killed, closed or interleaved at any call, with power losses. "Real" is
`zig-db-proc 15`: real processes, files, links, forks and SIGKILLs. The unmutated code
passes both.

| Mutation | What it breaks | Simulated (seed, step) | Real |
|---|---|---|---|
| `ignore_foreign_pins` | the writer does not ask for other processes' snapshots | 1, 71: snapshot reads `Corrupt` | red: pages reused under a stopped reader |
| `reuse_reader_pages` | the writer ignores its own process's snapshots | 1, 47: snapshot reads `Corrupt` | not run |
| `no_pin_recheck` | `beginRead` does not look at the record again after pinning | 1, 310: stale snapshot | green: the window is a few microseconds |
| `no_inflight_mark` | a commit does not announce itself before writing pages | 1, 2770: wrong state after a power loss | green: needs a power loss |
| `publish_before_sync` | other processes see a commit before its `sync` | 1, 1643: `Corrupt` | red |
| `no_writer_lock` | a write transaction ignores another process's | 1, 62: two writers at once | red |
| `no_handoff_reload` | the writer keeps its own view after another one committed | 1, 20: wrong state | red |
| `ignore_free_tags` | loaded free pages count as reusable at once | 1, 80: snapshot reads `Corrupt` | red |
| `no_takeover_burn` | recovery from a dead writer reuses its transaction id | 2, 819: wrong state after a power loss | green: needs a power loss |
| `trim_pending_pages` | `compact` cuts off pages a snapshot still uses | 1, 399: snapshot reads `Corrupt` | not run |
| `truncate_after_unlock` | `compact` truncates after giving up the writer lock | 11, 2847: `Corrupt`, another writer's pages were cut off | not run |
| `truncate_short` | `compact` ends the file one page early | 1, 36: `Corrupt` | not run |
| `burn_before_sync` | recovery overwrites the older metapage before the commit it adopted is durable | rare in the simulation; unit test "a commit whose writer was killed before its sync": reopen reports `Corrupt` | needs a power loss |
| `trust_cached_commit` | recovery syncs the commit it adopted without writing its pages again | unit test "crash sweep: every sync ..." (`crashsweep.zig`): a sync fails once, the file is opened again in the same boot, the power goes: `NotADatabase` | needs a failing disk |
| `trust_stale_lock_file` | open trusts a lock file nobody holds | not modelled | red: opened through a hard link |
| `skip_fork_check` | a forked child may use its parent's handle | not modelled | red |
| `skip_lock_probe` | open does not test that locks exclude | unit test "a filesystem whose locks exclude nobody is refused" | needs such a filesystem |

Two defects this harness found in the code itself:

- Version 0.1.0 and the first multi-process version could lose the database when a writer was
  killed before its `sync`, the next open adopted its commit from the cache, and power failed
  during that open (seed 1044, step 1977, `Corrupt`). `burn_before_sync` brings it back.
- The last other process leaving while one opens made the open fail with `LockFileMismatch`.
  The real processes found this one; the simulator now closes and kills processes in the
  middle of another's call and fails on the old code at seed 2, step 1237.

## Approximate vector index

`zig build mutants` runs the unit tests named "ann: re..." with each fault.

| Mutation | What it breaks | Test that turns red |
|---|---|---|
| `ann_no_backlinks` | neighbours do not link back to a new vector | "recall@10 over 3000 clustered vectors" and both removal tests |
| `ann_keep_links` | removal leaves the links to the removed vector | "removal takes the links to the removed vectors with it": 50% stale links instead of 0.7% |

`ann_keep_links` first survived: the only test then also re-added vectors, which cleaned the
lists up before they were checked. The removal test was written for it.

## Task 0: the harness fails broken toy stores

`src/toy.zig` test "task 0: the harness fails every broken toy store" (part of
`zig build test`); the crash-safe toy passes seeds 1 to 6.

| Toy mode | What it breaks | Caught |
|---|---|---|
| `in_place` | always writes slot 0: a torn commit destroys the only copy | seed 1, op 170 |
| `no_sync` | never syncs | seed 1, op 224 |
| `no_checksum` | trusts whatever bytes the newest slot holds | seed 1, op 170 |

## External anchors

`python3 -I tools/mutate_anchors.py <zig> <cache>` applies each change, runs the anchor
test, restores the file and runs it again.

| Mutation | Anchor test | Result |
|---|---|---|
| CRC32C table polynomial 0x82F63B78 -> 0xEDB88320 (CRC-32/IEEE) | RFC 3720 B.4 vectors on the table path | red, then green after revert |
| ARMv8 path uses `crc32x` (IEEE) instead of `crc32cx` | RFC 3720 B.4 vectors on the selected path | red, then green after revert |
| CRC final inversion dropped | RFC 3720 B.4 vectors on the selected path | red, then green after revert |
| BM25 tf numerator loses `(k1 + 1)` | BM25 matches SQLite FTS5 | red, then green after revert |
| BM25 length normalisation inverted (`avgdl / dl`) | BM25 matches SQLite FTS5 | red, then green after revert |
| FTS5 idf floor removed | BM25 matches SQLite FTS5 | red, then green after revert |
| document frequency counted per query instead of per term | BM25 matches SQLite FTS5 | red, then green after revert |
| tokeniser ASCII case folding off | BM25 matches SQLite FTS5 | red, then green after revert |

The x86_64 SSE4.2 path (`crc32q`) passes the RFC 3720 vectors under Rosetta both when the
target has SSE4.2 (`-mcpu=x86_64_v2`) and when CPUID selects it at run time (baseline).

## Anchors that are not mutation-tested here

- The Lucene idf variant (the default ranking) differs from the anchored FTS5 variant
  only in `ln(1 + r)` vs `ln(r)`; its formula is checked by inspection against Lucene's
  `BM25Similarity.idf`, not by an external golden.
- Vector scores are checked against a scalar f64 recomputation written here (a drift
  lock, not an external anchor).

## Creation cut short, or a foreign file (SPEC §5)

`zig build mutants` runs the unit tests named "creation: ..." with each fault. Recorded 2026-12-25 on
x86_64 Linux; without a fault all of them pass.

| Mutation | What it breaks | Tests red |
|---|---|---|
| `create_over_any_small` | any file of up to two pages without a valid metapage is made a new database (the behaviour before this check) | foreign files of 1 to 8192 bytes; one wrong byte; small damaged databases; `openPath` in every mode |
| `create_over_empty_only` | only an empty file counts as an unfinished creation | every torn or short first page; power lost at every write and sync |
| `create_over_torn_garbage` | a file that begins like the first metapage counts, whatever follows | 4: torn pages of zeros no longer recover, and foreign files are taken |
| `create_over_long` | so does one that reaches into the second page | foreign files of 1 to 8192 bytes |

## From the audit of 25 December 2026

Chosen by the auditor, not the author. x86_64 Linux, ReleaseSafe. "Added" marks a test written because
the fault survived.

| Fault in `src/db.zig` | Caught by |
|---|---|
| the handle goes on after a commit that failed | added: "a handle whose commit failed takes no more writes" |
| a transaction that failed half way may commit | "text: an update that fails part way cannot be committed" |
| abort keeps the free pages it took | added: "aborted transactions give back the free pages they took" |
| a page copied on write is not freed | "overwrite workload reuses freed pages" |
| deleting a long value keeps its pages | "compact: the file shrinks to what it holds" |
| pages freed by a commit are reusable in it | "compact: an open snapshot keeps its pages" |
| the pages of the previous free list are forgotten | "overwrite workload reuses freed pages" |
| dirty pages are written without a checksum | "real file survives close and reopen" |
| underfull pages are never merged | "compact: the file shrinks to what it holds" |
| merged branches lose the key between them | "compact: the file shrinks to what it holds" |
| merging forgets the room that key takes | added: "branches with separators as long as keys" |
| a root with one child stays | added: "a tree that lost its entries is one leaf again" |
| delete does not count | "thousands of keys split and merge" |
| a run of free pages may have a gap | "overwrite workload reuses freed pages" |
| an unfinished commit is not noticed | "simulated processes share a file" |
| pages of the snapshot before the oldest are reused | "a reader holds its pages" |
| a forked child may finish its parent's commit | `zig-db-proc`, "fork" |
| freed pages count as older than they are | `zig-db-fuzz --multi 1`, seed 1 |
| the free list is not checked for a page named twice | added: "a free list that names a page twice" |
| a takeover ignores the id in the other metapage | nothing: see below |
| a takeover ignores the id of the commit cut short | nothing: see below |

The last two change no result in 300 seeds of the multi-process fuzzer. A takeover writes no data pages, so
nothing on the disk can name the id it skipped; the code is a second line of defence.

### Guards, one clause at a time

Every `if (...) return` or `break` in `page`, `db`, `share`, `compact`, `ann`, `text`, `vector` and `locks`
that ends in an error or a refusal: each clause removed in turn, each `>` moved by one. 176 in all, against the unit tests.

- 76 red at once.
- 68 red after tests were added that break one rule at a time: "page: each rule of ...", "recovery: a commit
  that breaks one rule ...", "a damaged page of an older commit ...", "transaction ids end ...", "text:", "vector:"
  and "ann: each rule of the stored records ...".
- 32 stay green in the unit tests:

| How many | What | Why |
|---|---|---|
| 2 | the fork check, the check of a stale lock file | need real processes: `skip_fork_check` and `trust_stale_lock_file` above are red in `zig-db-proc` |
| 3 | filesystem questions the kernel does not answer | need another kernel |
| 6 | a page number past the largest | every pointer was compared with the page count before |
| 2 | the file grows past the largest page number | needs 2^50 pages |
| 6 | a cell that does not fit after a split or merge | the split counted the bytes |
| 3 | a free page out of range at commit | loading the list refused it |
| 1 | the root outside the file when a commit is adopted | reading that page fails its checksum |
| 3 | `delete` finds no key, a graph node is gone, a commit just checked fails when written again | the caller looked a moment before |
| 6 | limits on loops, memory and ids moved by one | nothing sound comes that near |
