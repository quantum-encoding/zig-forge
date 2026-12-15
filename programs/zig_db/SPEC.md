# zig_db v1 — specification

The tests are written against this file. Where code and SPEC disagree, one of them is a bug.

## 1. Model

- One file, an array of 4096-byte pages. Pages 0 and 1 are the two metapages; every other page is
  a branch, leaf, overflow or freelist page, or free.
- One copy-on-write B+tree of byte-string keys to byte-string values. A committed page is never
  written again while any committed state or open reader can still reach it.
- One writer transaction at a time per `Db` (a second `beginWrite` fails with `error.WriterActive`).
  Read transactions are snapshots: each pins the commit it started on and takes no lock.
- Single process. Nothing relies on `fcntl`/`flock` or `O_EXCL`; opening the same file twice for
  writing is the caller's bug and is not detected.

## 2. Storage interface

The engine touches storage only through `Storage` (`src/storage.zig`):

| op | meaning |
|---|---|
| `read(buf, off)` | fill `buf` from `off`; bytes past the end of the file read as zero |
| `write(buf, off)` | write `buf` at `off`, extending the file if needed |
| `sync()` | make every completed `write` durable (see §6) |
| `size()` | current length in bytes |
| `truncate(len)` | set the length |

Implementations: `FileStorage` (real file: `openat`, `pread`/`pwrite`, `fsync` or `F_FULLFSYNC`,
`ftruncate`, `lseek`, `close`), `SimBlockDevice` (deterministic fault injection, §8), and anything a
host supplies. `mmap` is not used.

## 3. Page format

All integers little-endian. Every page starts with a 32-byte header:

| off | size | field |
|---|---|---|
| 0 | 4 | `checksum`: CRC32C (Castagnoli) of bytes 4..4096 |
| 4 | 1 | `kind`: 1 meta, 2 branch, 3 leaf, 4 overflow, 5 freelist |
| 5 | 1 | `flags` (0) |
| 6 | 2 | `count`: cells (branch, leaf), pgnos (freelist), data bytes (overflow) |
| 8 | 8 | `pgno`: the page's own number |
| 16 | 8 | `txn`: id of the transaction that wrote it |
| 24 | 8 | `aux`: branch/leaf: `upper` u16 + `frag` u16; freelist: next pgno (0 = end); overflow, meta: 0 |

A page is accepted only if its checksum matches AND its `kind`, `pgno` and `txn` equal what the
pointer that led to it expects. Anything else is `error.Corrupt`. The (`pgno`, `txn`) check is what
rejects a stale page whose write was lost: its checksum is valid, its `txn` is not.

**Branch and leaf** are slotted pages: a `u16` slot array (cell offsets, in key order) grows up from
byte 32, cells grow down from 4096 (`upper`), `frag` counts bytes of dead cells.

- Leaf cell: `klen u16 | vlen u32 | flags u8 | key | payload`. Payload is the value inline, or with
  flag `BIG` (1) a 16-byte overflow pointer `pgno u64 | txn u64` and the value in overflow pages.
- Branch cell: `klen u16 | child_pgno u64 | child_txn u64 | key`. Cell 0 always has `klen = 0` and
  stands for minus infinity; key *i* is the smallest key that can be in child *i*.
- Every cell is at most 1016 bytes (a quarter of the 4064-byte body), so a split always finds a
  point where both halves fit. A leaf value goes to overflow pages when `7 + klen + vlen > 1016`.

**Overflow**: a value of `vlen` bytes occupies `ceil(vlen / 4064)` *contiguous* pages; each has a
header (`count` = data bytes in that page, `txn` = the writing transaction) and its own checksum.
Freeing a value needs only the pointer and `vlen`.

**Freelist**: a chain of pages, each holding up to 508 `u64` free pgnos; `aux` links to the next.
The whole chain is written by one transaction, so every page in it carries that `txn`.

**Meta** (pages 0 and 1, header `pgno` = slot, `txn` = commit id):

| off | size | field |
|---|---|---|
| 32 | 8 | magic: the bytes `ZIGDBv1` and a 0 byte |
| 40 | 4 | format version = 1 |
| 44 | 4 | page size = 4096 |
| 48 | 16 | root pointer: `pgno`, `txn` (pgno 0 = empty tree) |
| 64 | 16 | freelist head: `pgno`, `txn` (pgno 0 = empty) |
| 80 | 8 | number of pgnos in the freelist |
| 88 | 8 | `page_count`: pages `[0, page_count)` are owned by the database |
| 96 | 8 | number of keys in the tree |

## 4. Commit protocol (one `fsync`)

A write transaction keeps its dirty pages in memory until commit. `commit()`:

1. Rewrites the freelist chain (pages freed by this transaction, pages freed earlier and not yet
   reused, minus the pages the new chain itself occupies).
2. Writes every dirty page (`txn` = this transaction's id, checksummed), then the new metapage into
   the slot that does **not** hold the current meta.
3. Calls `sync()` once. When it returns, `commit()` returns.

If any write or the sync fails, the `Db` is poisoned: every later write transaction fails with
`error.Poisoned`; reopen to continue. Readers already open keep their snapshot.

A transaction with no dirty pages commits without I/O. Opening a database for writing performs one
meta-only commit (no data pages) that burns a transaction id; see §5 for why.

## 5. Recovery rule

On open, each metapage slot is a candidate if its checksum, magic, version, page size, `pgno`
and `kind` are valid. Candidates are tried newest `txn` first. A candidate meta with id *W* is
**accepted** if every page *written by transaction W* that it reaches validates:

- walk the tree from the root, descending only into pointers whose `txn` is *W*; each such page,
  and each overflow run a leaf points to with `txn` *W*, must pass the §3 checks;
- if the freelist head's `txn` is *W*, every page of the chain must pass and the count must match;
- no pointer may carry a `txn` greater than *W*, a pgno below 2, or a pgno at or past `page_count`.

Pages with `txn` < *W* are not read: they were made durable by an earlier commit that returned, and
nothing reachable from a committed meta is ever overwritten (§7). So validation costs the size of
the last transaction, not the size of the database.

Transaction ids are never reused for page writes. A crashed commit may leave pages with id
*W* on disk, and the recovered state is *W−1*, so the next transaction would be *W* again and a lost
write could resurrect a page of the crashed attempt that passes every check. The meta-only commit
at writable open takes id *W* durably before any data page is written; the first real transaction
is *W+1*.

If no slot is a valid candidate and the file is at most 2 pages long, no commit ever completed: the
file is initialised as an empty database. If no slot is valid and the file is longer,
`error.Corrupt`.

`Db.recovery` reports what open saw: whether the newest-looking slot was rejected and why.

## 6. Durability guarantee

- After `commit()` returns success, the transaction survives power loss, provided `sync()` means
  the medium has it: on Linux `fsync`; on macOS and iOS `fcntl(F_FULLFSYNC)` by default
  (`Options.sync = .full`), because Darwin's `fsync` only hands data to the drive's cache.
  `.sync = .fsync` uses plain `fsync` on Darwin and weakens the guarantee to "survives a process or
  kernel crash, not necessarily power loss".
- If power is lost during `commit()`, after reopen the database holds exactly that transaction or
  exactly the one before it, never a mix and never anything older.
- A corrupted page (any flipped bit) is reported as `error.Corrupt` when read, never returned as
  data. A corrupted *newest metapage* cannot be told apart from a torn one: open falls back to the
  previous commit and says so in `Db.recovery`; pages of that commit that were since reused read as
  `error.Corrupt`.

## 7. Page reuse

A page freed by transaction *T* (it was reachable in *T−1* and is not in *T*) may be handed out by
transaction *W* only if *T* ≤ *W−1* (so a crash in *W* falls back to a state that does not use it)
and *T* ≤ the oldest snapshot any open reader holds. Pages a transaction allocates and frees again
itself are reusable at once. The freelist on disk is the set of every page not reachable from that
commit; the per-reader holdback lives in memory only (a reopened database has no readers).

Readers register in a fixed table of atomic slots (`Options.max_readers`, default 126): a reader
claims a slot, stores the commit id it read, then re-reads the current commit id and retries if it
moved. The writer reads the table once at `beginWrite`.

## 8. SimBlockDevice (fault model)

A deterministic in-memory `Storage` driven by a seeded PRNG. It keeps the durable image and the
ordered log of writes since the last `sync`; reads see both. It can:

- lose power at the *n*-th `write`/`sync` call: that call and every later one fail;
- produce the surviving image: the durable image plus each pending write independently dropped,
  kept, or torn (a byte prefix of a page lands, or a subset of the pages of a multi-page write),
  applied in a shuffled order;
- flip a chosen or random bit in a chosen or random page.

The oracle is an ordered map with the same transaction semantics. After a crash, the reopened
database must equal the oracle as of the last commit that returned, or the in-flight one; after a
bit flip, every read must return oracle data or `error.Corrupt`.

## 9. API (`src/root.zig`, C ABI in `include/zig_db.h`)

`Db.open(allocator, storage, options)`, `Db.openPath(allocator, path, options)`, `Db.close`;
`Db.beginRead`, `Db.beginWrite`; `Txn.get/put/delete/cursor/commit/abort/end`;
`Cursor.first/last/seek/next/prev`; `vector.Index` (`create/add/remove/search`), `text.Index`
(`add/remove/search`). A value slice returned by `get` or a cursor stays valid until the next call
on the same transaction or cursor.

## 10. Limits

| limit | value |
|---|---|
| page size | 4096 bytes, fixed |
| key | 1..511 bytes (user keys; 512 internal with a 1-byte namespace) |
| value | 0..1 GiB; held in memory by the writing transaction |
| database | pgnos are 64-bit; the practical limit is the filesystem |
| writers | one per `Db`; one `Db` per file per process; one process |
| readers | `Options.max_readers` concurrent read transactions (default 126) |
| transaction size | bounded by memory: dirty pages are not spilled before commit |

## 11. Not in v1

Approximate nearest-neighbour indexes, file compaction (the file never shrinks; free pages are
reused), multi-process access, encryption, secondary indexes beyond the vector and text indexes,
SQL, `mmap` reads, dirty-page spilling, nested transactions, named sub-databases (namespaces are
key prefixes, §9).
