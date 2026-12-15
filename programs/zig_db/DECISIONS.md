# zig_db decisions

One line each: the question, the choice, why.

- **Checksum: CRC32C or xxHash?** CRC32C only. One page checksum is enough; it has hardware
  instructions on both target architectures (ARMv8 CRC, SSE4.2) and RFC 3720 anchors.
- **How does one `fsync` cover data and the metapage switch?** Self-validating commits: every
  pointer carries the writer's txn id, and recovery walks only the pages the newest meta's
  transaction wrote; a torn or missing one sends recovery to the other meta (SPEC §4, §5).
- **Stale pages from a crashed attempt with the same txn id?** Every writable open burns one txn id
  with a meta-only commit (one extra `fsync` per open, none per commit).
- **File size on Linux without `fstat`?** `lseek(SEEK_END)`. Zig's `std.os.linux` has no kernel
  `struct stat` any more, hand-rolling one is anti-pattern 7, and the brief allows `lseek`.
- **Named sub-databases?** No: a one-byte key prefix per namespace (user, vector, text) in one
  tree. One tree to validate and one root to publish.
- **Overflow values: chained or contiguous?** Contiguous runs with a header and checksum per page:
  freeing needs only the pointer and length, reading is one run of pages.
- **Freelist representation?** A page chain rewritten whole at each commit. Cost is
  O(free pages) per commit; fine while the free set stays small, which reuse keeps it.
- **Corrupted newest metapage?** Indistinguishable from a torn one: open falls back to the previous
  commit and reports it in `Db.recovery`; never silently presented as "no fallback".
- **Dirty-page spilling?** Not in v1: a transaction's dirty pages live in memory until commit, so
  aborted work never reaches the file and txn ids stay unique on disk.
- **Max key size?** 511 user bytes (512 internal). Every cell is at most a quarter of a page, so a
  split always succeeds and branches keep a fan-out of at least 7.
- **Darwin durability?** `F_FULLFSYNC` by default (`Options.sync = .full`); `.fsync` is opt-in and
  documented as weaker.
- **A commit with nothing dirty?** Writes nothing and takes no txn id.
- **A failed write or sync during commit?** The `Db` is poisoned; reopen decides which state won.
- **Underfull pages after delete?** Merge with a sibling when both fit in one page; no
  redistribution. Bounded waste, simpler code.
- **Leaf split separator?** The shortest prefix of the right page's first key that sorts above the
  left page's last key (higher branch fan-out, same correctness).
- **Fuzzer's "previous commit" after an empty transaction?** The adapter reports whether a commit
  wrote a metapage; only those move the fallback state (an empty commit has no metapage to fall
  back to).
