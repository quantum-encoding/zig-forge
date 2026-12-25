# zig_db decisions

One line each: the question, the choice, why.

- **Checksum: CRC32C or xxHash?** CRC32C only. One page checksum is enough; it has hardware
  instructions on both target architectures (ARMv8 CRC, SSE4.2) and RFC 3720 anchors.
- **How does one `fsync` cover data and the metapage switch?** Self-validating commits: every
  pointer carries the writer's txn id, and recovery walks only the pages the newest meta's
  transaction wrote; a torn or missing one sends recovery to the other meta (SPEC §4, §5).
- **Stale pages from a crashed attempt with the same txn id?** Every writable open burns one txn id
  with a meta-only commit (two `fsync`s per open, the first for the adopted commit, none per commit).
- **Adopted commit: sync it, or write it again?** Write its own pages again, then sync. After a failed
  `fsync` Linux keeps the pages readable and marks them clean, so a later `fsync` reports success for
  data the medium never got. The cost is that of the last transaction, once per writable open.
- **File size on Linux without `fstat`?** `lseek(SEEK_END)`. Zig's `std.os.linux` has no kernel
  `struct stat` any more, hand-rolling one is anti-pattern 7, and the brief allows `lseek`.
- **Named sub-databases?** No: a one-byte key prefix per namespace (user, vector, text, `zig_search`'s
  `ns_search`) in one tree. One tree to validate and one root to publish.
- **Overflow values: chained or contiguous?** Contiguous runs with a header and checksum per page:
  freeing needs only the pointer and length, reading is one run of pages.
- **Freelist representation?** A page chain rewritten whole at each commit. Cost is
  O(free pages) per commit; fine while the free set stays small, which reuse keeps it.
- **A small file without a valid metapage: new, or somebody else's?** New only if its bytes are what
  a creation cut short leaves: the first metapage is the same in every version, so this can be
  compared exactly. Taking any file of up to two pages for new, as before, overwrote small foreign files.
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
- **Where to split a leaf?** Nearest to half, except when the new cell is the last of its page: then
  it starts the next page alone and the old one stays full, so keys written in order fill their pages.
- **Leaf split separator?** The shortest prefix of the right page's first key that sorts above the
  left page's last key (higher branch fan-out, same correctness).
- **Fuzzer's "previous commit" after an empty transaction?** The adapter reports whether a commit
  wrote a metapage; only those move the fallback state (an empty commit has no metapage to fall
  back to).
- **Page cache shared across threads without blocking readers?** A direct-mapped cache keyed by
  (pgno, txn) whose slots are taken with a try-lock; a busy slot is a miss and the reader reads
  the file. (pgno, txn) names immutable content, so nothing is ever invalidated.
- **Sorting in the library?** A small heapsort (`src/sort.zig`) instead of `std.mem.sort` and
  hash maps in the text index: together they were 40% of the library's LLVM IR (94k lines
  down to 56k), and compile time is a requirement.
- **Big values in cursor scans?** One read per overflow run, plus a 16-page readahead window for
  cursors; window bytes are verified like any page before use.
- **Self-test ELF layout?** No RELRO (LLD emits an empty `.got` as a zero-file-size PT_LOAD
  that Rosetta's loader rejects, and minimal loaders may too) and no stack-size note (so Zig's
  startup makes no `prlimit64` call). `strace` then shows only the allowed syscalls.
- **`size()` (lseek) on every open?** Only when neither metapage is valid, to tell a new file
  from a corrupt one; a normal open makes no `lseek`.
- **Self-test memory without `munmap`?** A size-class allocator over anonymous `mmap` that
  recycles freed blocks and never unmaps.

## Several processes (SPEC §12)

- **Reader table in shared memory, or locks as the table?** Locks. A read transaction on commit *T*
  is a shared lock on byte `PIN + T`; the writer asks the kernel for the lowest locked byte. LMDB's
  mapped table needs robust mutexes, slot clean-up after a kill, and pid checks that pid reuse
  defeats; a lock needs none of it, because the kernel ends it with the process. Cost: about four
  system calls per read transaction, none per `get`.
- **OFD locks or POSIX `fcntl` locks?** OFD. POSIX locks vanish when *any* descriptor of the file is
  closed anywhere in the process and do not exclude two `Db`s in one process. Linux has OFD locks
  since 3.15; Darwin's SDK exposes the same commands and they were tested here.
- **Lock the database file or a lock file?** The database file, so hard links and symlinks cannot give
  two writers two different locks (a known way to corrupt SQLite files). Only the record lives in the
  side file, and a live nonce ties it to the locks, so a stale or foreign side file is detected.
- **Why a side file at all?** Two facts must outlive a dead writer: which commit is known durable, and
  whether pages were being written. Metapages cannot say the first (a metapage is readable by other
  processes before its `sync` returns), and in the database file the record would add a page to every
  `fsync`.
- **Map the lock file?** No. `pread`/`pwrite` of 256 bytes is cheap, cannot raise `SIGBUS`, and works
  where shared mappings are not coherent.
- **Interrupted commit: finish it or drop it?** Drop it while others live: the previous commit is
  known durable, the attempt is not, and after a failed `fsync` Linux may report the next one as
  successful without the data.
- **Freed-at tags in the freelist, or treat every page as freed just now after a hand-off?** Tags.
  Without them two writers taking turns under a steady stream of overlapping readers never reuse a
  page and the file grows without bound. They sit where version 1 readers do not look, so the format
  version stays 1 and files move both ways.
- **Default mode?** `.shared`: opening one file twice used to be an undetected way to corrupt it.
  `.exclusive` keeps the old per-transaction cost and still refuses a second process.
- **Block in `beginWrite`?** No: it fails at once, as before. `beginWriteWait` polls with a deadline;
  a blocking lock call could not honour one on Linux.
- **Unknown filesystem?** Refuse by an allow-list on Linux. A lock test alone passes on network mounts
  where another host's cache is not coherent.
- **`read_only` no longer creates a missing file.** It fails with `error.FileNotFound`.
- **Detecting fork?** `getpid` at begin and commit. Two live processes never share a pid, so at most
  one can pass the check for a given open file, and that is what the exclusion needs.

## Shrinking (SPEC §13)

- **Move pages in place, or copy into a new file and rename?** In place. A rename leaves every other
  process on the old inode, needs twice the space, and loses writes made meanwhile.
- **Trim at every commit?** No, only in `compact`: cutting and regrowing the file costs metadata
  writes in each `fsync`, and steady workloads reuse the space anyway.
- **Which pages go where?** Lowest free page first, values in overflow runs before single pages
  (single pages would break up the runs). No attempt to repack half-empty tree pages.
- **Truncate before or after the commit is durable?** Either is crash-safe; after, because then a
  failed commit has changed nothing.
- **A failed truncation?** Reported in the result, not as an error: the commit is durable and the
  database correct, only longer.

## Approximate vector search (SPEC §14)

- **HNSW or clustering (IVF)?** HNSW: no training pass, no rebuild as data drifts, and single inserts
  and deletes fit a transaction. It costs more per insert and one record per vector.
- **Where do the vectors live?** Only in the exact index. The graph holds ids, so the two cannot
  disagree about a vector, scores are the same, and the graph can be dropped at any time.
- **Off by default?** Yes. Up to tens of thousands of vectors the exact scan is fast enough and is
  exact.
- **Cosine only?** Yes. The graph rests on the nearest neighbours of a point being near each other,
  which the dot product of unnormalised vectors does not give. Normalise for a dot-product ranking.
- **Random layers?** Derived from the id: reproducible, no state. Someone choosing ids can force tall
  nodes; the layer limit bounds what that costs.
- **Find and clear every link to a removed vector?** No, that needs a full scan or reverse links.
  Dangling links cost one failed lookup each and go when the list is next rewritten.
- **An older version writing to an index with a graph?** Made impossible by the longer config record.
