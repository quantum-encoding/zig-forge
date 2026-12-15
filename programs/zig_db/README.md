# zig_db

An embedded key-value database in pure Zig: one file, a copy-on-write B+tree with one
writer, lock-free read snapshots and one `fsync` per commit, plus a transactional vector
index and a BM25 full-text index, with a Zig module API and a C ABI.

It runs on macOS, iOS, Linux and Zigix (static, no libc on Linux). `std` is the only
dependency. The file format, commit protocol and guarantees are in [SPEC.md](SPEC.md); the
choices behind them in [DECISIONS.md](DECISIONS.md); the fault-injection evidence in
[MUTATIONS.md](MUTATIONS.md).

## Guarantees

- **Durable on return.** After `commit()` returns, the transaction survives power loss
  (Linux `fsync`; Darwin `F_FULLFSYNC` by default, `Options.sync = .fsync` for plain `fsync`).
- **Atomic.** If power is lost during `commit()`, the reopened database holds exactly that
  transaction or exactly the one before it.
- **Corruption is detected.** Every page carries a CRC32C and the (page number, transaction
  id) its parent expects; a bad page is `error.Corrupt`, never data.
- **Snapshots.** A read transaction sees one commit for its whole life, on any thread, while
  the writer keeps committing. Pages it can still see are not reused until it ends.
- **One writer by construction.** A second `beginWrite` on the same `Db` fails with
  `error.WriterActive`. Nothing relies on file locks.

## Limits

| | |
|---|---|
| Key | 1 to 511 bytes |
| Value | 0 to 1 GiB (held in memory by the writing transaction) |
| Database | 64-bit page numbers; the filesystem is the limit |
| Writers | one per `Db`, one `Db` per file, one process |
| Readers | `Options.max_readers` at once (default 126) |
| Page size | 4096 bytes |
| Memory | shared page cache `Options.cache_pages` x 4 KiB (default 2048 = 8 MiB) |

Not in v1: approximate nearest-neighbour indexes, shrinking the file, multi-process
access, encryption, other secondary indexes, SQL, `mmap` reads.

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
| BM25, 20k docs x 60 words, 3-term query | p50 0.40 ms, p99 7.3 ms |

The crash-recovery soak (`zig build fuzz -- --seed 100000 --seeds 300 --ops 50000`):
15M operations, 1.16M commits, 143k power losses, 43k bit flips; 0 data loss, 0
undetected corruption.

## Build

```sh
zig build                       # libzig_db.a + include/zig_db.h
zig build test                  # unit, anchor, threads, C consumer, 320k fuzz operations
zig build test -Dsoak=true      # the 20M-operation soak
zig build fuzz -- --seed 7 --seeds 1 --ops 20000   # reproduce a seed
zig build mutants               # every deliberate fault must turn the fuzzer red
zig build bench                 # real file in $TMPDIR, deleted afterwards
zig build selftest              # zig-db-selftest for x86_64- and aarch64-linux-none
```

Zig 0.17.0 (patched, see the forge CLAUDE.md) and 0.16.0 both build it.
