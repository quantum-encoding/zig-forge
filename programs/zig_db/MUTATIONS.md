# zig_db mutation record

Each entry breaks one thing on purpose and shows the test that guards it turning red.
Reverting turns it green again. Recorded 2026-12-15 on an Apple M5 Max, macOS 27.2,
Zig 0.17.0 (patched).

## Engine faults vs the crash-recovery fuzzer

`zig build mutants` builds `zig-db-fuzz` once per fault (`-Dmutation=<name>`,
`src/mutation.zig`), runs `--seed 1 --seeds 200 --ops 20000` and requires exit code 1.
The unmutated fuzzer passes the same 200 seeds (4M operations).

| Mutation | What it breaks | First failure (seed, op) | Fuzzer verdict |
|---|---|---|---|
| `skip_fsync` | `commit()` never syncs | 1, 119 | recovered state is neither the last commit nor the in-flight one |
| `meta_after_fsync` | metapage written after the sync: `commit()` returns before it is durable | 1, 119 | recovered state is neither the last commit nor the in-flight one |
| `skip_checksum` | pages accepted without their CRC32C | 1, 3705 | bit flip in an overflow page returned wrong data instead of `error.Corrupt` |
| `reuse_reader_pages` | the writer ignores open readers when reusing freed pages | 1, 249 | a reader's snapshot read a reused page (`error.Corrupt` with no power loss) |
| `same_meta_slot` | every commit overwrites the current metapage | 1, 305 | a torn metapage left no valid meta: reopen failed |
| `no_txn_burn` | writable open does not burn a txn id, so a crashed attempt's id is reused | 16, 301 | a stale page from the crashed attempt passed validation: wrong state recovered |

`reuse_reader_pages` is caught later than without the shared page cache (op 82 before):
a cached (pgno, txn) copy masks the reused page until it is evicted, then the reader
reads the overwritten page and its txn check fails.

Reproduce any row: `zig build fuzz -Dmutation=<name> -- --seed <seed> --seeds 1 --ops 20000`.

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
