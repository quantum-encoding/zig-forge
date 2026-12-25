# zig_db

An embedded key-value database in pure Zig: one file, a copy-on-write B+tree with one
writer, read snapshots and one `fsync` per commit, plus a transactional vector index (exact and
approximate) and a BM25 full-text index, with a Zig module API and a C ABI.

It runs on macOS, iOS, Linux and Zigix (static, no libc on Linux). `std` is the only
dependency. The file format, commit protocol and guarantees are in [SPEC.md](SPEC.md); the
choices behind them in [DECISIONS.md](DECISIONS.md); the fault-injection evidence in
[MUTATIONS.md](MUTATIONS.md); what an audit found and did not look at in [AUDIT.md](AUDIT.md).

## Guarantees

- **Durable on return.** After `commit()` returns, the transaction survives power loss
  (Linux `fsync`; Darwin `F_FULLFSYNC` by default, `Options.sync = .fsync` for plain `fsync`).
- **Atomic.** If power is lost during `commit()`, the reopened database holds exactly that
  transaction or exactly the one before it.
- **Corruption is detected.** Every page carries a CRC32C and the (page number, transaction
  id) its parent expects; a bad page is `error.Corrupt`, never data.
- **Other files are left alone.** Opening a file that is neither a database nor a creation cut
  short fails with `error.NotADatabase` and does not change it.
- **Snapshots.** A read transaction sees one commit for its whole life, on any thread, while
  the writer keeps committing. Pages it can still see are not reused until it ends.
- **One writer at a time.** A second `beginWrite`, on the same `Db` or in another process,
  fails with `error.WriterActive`; `beginWriteWait(ms)` waits for its turn.
- **Several processes.** Any number of processes read while one writes. A process that is
  killed at any moment leaves nothing to clean up: its locks end with it, its unfinished
  commit is dropped, and no reader ever sees it.

## Limits

| | |
|---|---|
| Key | 1 to 511 bytes |
| Value | 0 to 1 GiB (held in memory by the writing transaction) |
| Database | 64-bit page numbers; the filesystem is the limit |
| Writers | one write transaction at a time per file, in any process |
| Readers | `Options.max_readers` at once per `Db` (default 126), in any number of processes |
| Page size | 4096 bytes |
| Memory | shared page cache `Options.cache_pages` x 4 KiB (default 2048 = 8 MiB) |

Not supported: encryption, other secondary indexes, SQL, `mmap` reads.

## Several processes

`openPath` shares the file by default, through byte-range locks on the database file and a
small `app.db-lock` file beside it ([SPEC.md](SPEC.md) section 12).

- `Options.access = .exclusive` keeps every other process out (`error.Locked`), needs no
  lock file and takes no lock per transaction. `.unlocked` takes no locks: then you
  guarantee one `Db` per file, as before.
- Network, FUSE and unknown filesystems are refused with `error.LockingUnsupported`.
- After `fork`, the child opens its own `Db`; an inherited one fails with `error.Forked`.
- Open a file by one name. Through another link the lock file does not match and open fails
  with `error.LockFileMismatch`.
- A snapshot held open, even by a stopped process, keeps its pages from being reused, so the
  file grows meanwhile.
- zig_db versions before 0.2.0 take no locks. Do not mix them on a file that is open.

## Shrinking the file

Free pages are reused, but the file only gets shorter when asked:

```zig
const r = try db.compact(.{}); // r.pages_before, r.pages_after, r.blocked_by_readers
```

It moves live pages towards the start in ordinary transactions and truncates the file. Readers
keep going; a snapshot older than the moves holds its pages, so run it again when that ends.
It does not merge half-empty pages, and a large value moves only if a long enough run of free
pages lies before it.

## Approximate vector search

The exact scan reads every vector. Beside it an index can keep an HNSW graph, built and
updated in the same transactions:

```zig
try emb.enableAnn(&w, .{}); // M 16, ef_construction 128; add and remove maintain it
const n = try emb.searchAnn(&r, &query, 64, &hits); // ef 64: larger finds more, slower
```

Cosine only. Scores are exact; what can be missing is a hit. Recall@10 is the share of the
exact scan's ten best that the graph search returned, over 200 queries not in the index:
100,000 vectors of 384 dimensions, `i8`, M 16, ef_construction 128, database in memory,
one thread on a 16-thread x86_64 Linux machine that was also running builds, so take the times as
rough.

| synthetic data | exact scan p50 | ef 16 | ef 64 | ef 128 | ef 512 |
|---|---|---|---|---|---|
| 24 hidden factors plus noise (closest to real embeddings) | 32 ms | 0.699, 1.2 ms | 0.950, 3.0 ms | 0.996, 5.2 ms | 1.000, 16 ms |
| 1,000 clusters | 29 ms | 0.965, 0.9 ms | 1.000, 1.8 ms | 1.000, 3.4 ms | 1.000, 15 ms |
| independent Gaussian noise | 21 ms | 0.023, 0.8 ms | 0.073, 2.6 ms | 0.139, 5.0 ms | 0.399, 19 ms |

`f32` gives the same recall within 0.01 on the first two. **On data without structure the graph fails**, as the
last row shows: measure recall on your own vectors (`search` is the ground truth) before relying on
it. Building took 3 to 8 minutes, an added vector 4 to 8 ms, and the graph 35 MiB. Below some ten
thousand vectors the exact `i8` scan is about as fast: use that. No real embedding set has
been measured. Reproduce with `zig build ann-bench -- 100000 384`.

## Zig

```zig
const zdb = @import("zig_db");

const db = try zdb.Db.openPath(allocator, "app.db", .{});
defer db.close();

var w = try db.beginWrite();
try w.put("user/1", "ada");
try w.commit(); // durable here

var r = try db.beginRead();
defer r.end();
const v = try r.get("user/1"); // ?[]const u8, valid until the next call on `r`
var c = r.cursor();
defer c.deinit();
var e = try c.seek("user/");
while (e) |kv| : (e = try c.next()) {
    if (!std.mem.startsWith(u8, kv.key, "user/")) break;
}

// Vector index: exact SIMD scan, f32 or i8, cosine or dot.
var w2 = try db.beginWrite();
const emb = try zdb.vector.Index.create(&w2, "emb", 384, .i8);
try emb.add(&w2, 42, &vec);
// Full-text index: Unicode-aware tokeniser, BM25.
const notes = try zdb.text.Index.init("notes");
try notes.add(&w2, 7, "Swift apps embed zig_db through the C ABI");
try w2.commit();
```

`Db.open(allocator, storage, options)` takes any `Storage` (positional read/write, sync,
size, truncate): `FileStorage`, `MemStorage`, `SimBlockDevice`, or the host's own.

## C

`include/zig_db.h` and `zig-out/lib/libzig_db.a`. The header states who frees what: handles
are freed by `zdb_close`, `zdb_commit`/`zdb_abort` and `zdb_cursor_close`; returned keys and
values point into library memory until the next call on the same transaction or cursor.
`tests/c_smoke.c` is a complete example.

## Measured

### Version 0.2.0 against 0.1.0

Same benchmark source, seven interleaved runs each, medians with the range in brackets. Intel
i7-11800H, Linux, ext4 on NVMe, load average about 2, ReleaseFast, Zig 0.17.0.

| | 0.1.0 | 0.2.0 |
|---|---|---|
| begin read, one get, end | 0.23 us [0.23 to 0.28] | **shared (default) 1.31 us** [1.26 to 1.53]; exclusive 0.32 us [0.31 to 0.35] |
| empty write transaction | 0.06 us | **shared 0.97 us** [0.96 to 1.1]; exclusive 0.14 us |
| random gets, one read transaction | 1.06M/s [0.95M to 1.06M] | 1.00M/s [0.95M to 1.06M] |
| range scan | 20.1M/s [14.5M to 20.3M] | 18.5M/s [18.2M to 19.8M] |
| sequential puts, 10k per commit | 1.22M/s [0.86M to 1.60M] | 1.42M/s [1.25M to 1.62M] |
| one put per commit, `fsync`, p50 | 2.09 ms [2.03 to 3.02] | 2.05 ms [2.02 to 2.10] |
| vector exact scan i8, 10k x 384, p50 | 1.47 ms | 1.51 ms |
| BM25, 3-term query, p50 | 0.22 ms | 0.21 ms |

Sharing the file costs about a microsecond per transaction, for the locks; `.exclusive` avoids
nearly all of it. Gets and scans have medians 6% and 8% lower, inside the spread of the runs. On macOS
(heavily loaded machine, five pairs) a shared read transaction took 3.6 us against 0.54, and a
commit with plain `fsync` 0.124 ms against 0.107 at the median. A writable open does two
`fsync`s and writes the pages of the last commit once more.

### Version 0.1.0 on macOS

Apple M5 Max, macOS 27.2, ReleaseFast, Zig 0.17.0, on a shared machine (load average 15 to
25 during the runs), APFS file in `$TMPDIR`. Darwin's `fsync` only hands data to the drive;
`F_FULLFSYNC` makes the drive flush its cache, and is what `commit()` uses by default.

| | |
|---|---|
| sequential puts, 10k per commit | 884k puts/s |
| random puts, 10k per commit | 860k puts/s |
| random gets, one read transaction | 523k gets/s (200k keys, 35 MiB file) |
| range scan | 13.9M entries/s |
| one put per commit, `F_FULLFSYNC` | 209 commits/s, p50 4.1 ms, p99 11.3 ms |
| one put per commit, `fsync` | 5019 commits/s, p50 0.11 ms, p99 2.0 ms |
| vector search, 10k x 384 dims, k = 10 | f32 p50 13.4 ms; i8 p50 4.8 ms |
| `compact` after deleting 90% of 200k keys | 65.8 to 8.4 MiB in 57 ms (`fsync`) |
| BM25, 20k docs x 60 words, 3-term query | p50 0.40 ms, p99 7.3 ms |

The crash-recovery soak (`zig build fuzz -- --seed 100000 --seeds 300 --ops 50000`):
15M operations, 1.17M commits, 145k power losses, 44k bit flips; 0 data loss, 0
undetected corruption (x86_64 Linux, 25 December 2026).

## Build

```sh
zig build                       # libzig_db.a + include/zig_db.h
zig build test                  # unit, anchor, crash sweep, hostile files, threads, processes, C consumer, 500k fuzz operations
zig build test -Dsoak=true      # the 20M-operation soak
zig build fuzz -- --seed 7 --seeds 1 --ops 20000   # reproduce a seed
zig build proc -- 60 1          # real processes, real kills, for 60 s with seed 1
zig build linux-tests           # the fuzzer and the process test as static Linux binaries
zig build mutants               # every deliberate fault must turn the fuzzer red
zig build bench                 # real file in $TMPDIR, deleted afterwards
zig build ann-bench -- 10000 384  # recall and latency of the approximate search
zig build selftest              # zig-db-selftest for x86_64- and aarch64-linux-none
```

Zig 0.17.0 (patched, see the forge CLAUDE.md) and 0.16.0 both build it.
