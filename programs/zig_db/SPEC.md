# zig_db v1 — specification

The tests are written against this file. Where code and SPEC disagree, one of them is a bug.

## 1. Model

- One file, an array of 4096-byte pages. Pages 0 and 1 are the two metapages; every other page is
  a branch, leaf, overflow or freelist page, or free.
- One copy-on-write B+tree of byte-string keys to byte-string values. A committed page is never
  written again while any committed state or open reader can still reach it.
- One writer transaction at a time per `Db` (a second `beginWrite` fails with `error.WriterActive`).
  Read transactions are snapshots: each pins the commit it started on and takes no lock.
- Several processes may have one file open: any number read while one writes (§12). `Db.open` over a
  caller's `Storage`, and `openPath` with `.access = .unlocked`, take no locks: there the caller
  guarantees that one `Db` at a time uses the file.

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

A branch or leaf read from the file must also be sound: every cell inside the page and apart from
the others, cell sizes plus `frag` equal to 4096 - `upper`, and every pointer in it with a pgno of 2
or more and a `txn` from 1 up to the page's own. Walks are bounded by the length of the file, a
writable open refuses a `page_count` above the pages in the file plus those on the freelist, and a
cursor gives up with `error.Corrupt` when a leaf does not continue the key order.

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

Before that commit is written, the adopted commit itself is made durable: every page it wrote
(tree, overflow, freelist) and its metapage are written again, unchanged, and synced. Its writer may
have been killed (with the power still on) before its `sync` returned, or have seen the `sync` fail.
The commit then reads back whole from the operating system's cache, and after a failed `fsync` Linux
considers those pages written, so that another `sync` alone would not write them. The id-burning
commit overwrites the metapage of the commit before, the last one the medium certainly has.

**No valid candidate.** Creating a database writes metapage 0 with `txn` 1, syncs, and only then
writes page 1 (the id-burning commit above). Metapage 0 of `txn` 1 is the same 4096 bytes in every
version, all zero past its fields (the last byte that is not is at 88). So a creation cut short by a power loss or a kill
leaves one of these, and nothing else:

| the file | how it opens |
|---|---|
| is empty, or at most one page long: the first *k* bytes of that metapage (*k* may be 0), then only zeros | an unfinished creation: initialised as an empty database (`error.ReadOnly` when opened read-only) |
| has all bytes of that metapage that are not zero, even if it ends right after them | metapage 0 is valid |
| has metapage 0 whole, and page 1 absent, torn or whole | metapage 0 or 1 is valid |

Any other file of at most two pages is `error.NotADatabase`, and a longer one is
`error.NotADatabase` without the magic in either slot and `error.Corrupt` with it. A refused file is
not changed. (A file of 1 to 4096 zero bytes cannot be told from a creation cut short. With
`.sync = .fsync` on Darwin, a power loss may also reorder the two writes; if that tears both pages,
the file is refused. §6 promises nothing for that case.)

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
| writers | one write transaction at a time per file, across all processes (§12) |
| readers | `Options.max_readers` concurrent read transactions per `Db` (default 126); any number of processes |
| transaction size | bounded by memory: dirty pages are not spilled before commit |

## 11. Not supported

Encryption, secondary indexes beyond the vector and text indexes,
SQL, `mmap` reads, dirty-page spilling, nested transactions, named sub-databases (namespaces are
key prefixes, §9).

## 12. Several processes

`openPath` takes `Options.access`:

| access | meaning |
|---|---|
| `.shared` (default) | any number of processes; one write transaction at a time among them |
| `.exclusive` | this `Db` is the only one; others fail with `error.Locked`. No lock file, and no lock taken per transaction |
| `.unlocked` | no locks at all: the caller guarantees one `Db` per file (the only mode for `Db.open`) |

### 12.1 Where the state lives

Liveness is kept only in **open file description (OFD) byte-range locks on the database file
itself**. The kernel drops them when the last descriptor of an open file goes away, however the
process ended, so there is no reader table to clean, no pid to test and no stale lock to break. The
locked bytes are far past any data (offsets from 2^61) and are never written:

| bytes | lock | held by |
|---|---|---|
| `INIT` = 2^61 | exclusive | a process while it opens the database |
| `WRITER` = 2^61 + 1 | exclusive | the open write transaction |
| `SESSION` = 2^61 + 2^40 + *nonce* (nonce < 2^40) | shared | every shared `Db`, for its life |
| the whole `SESSION` range | exclusive | an exclusive `Db`, for its life |
| `PIN` = 2^62 + *T* | shared | a `Db` with at least one open read transaction on commit *T* |

Because the locks belong to the inode, two names for one file (links) still exclude each other.

What must outlive a dead process, namely which commit is durable and whether one was in flight, is
in the **lock file** `<path>-lock`: two 128-byte records at offsets 0 and 128, written alternately.

| off | size | field |
|---|---|---|
| 0 | 8 | magic: the bytes `ZIGDBlk1` |
| 8 | 8 | session nonce |
| 16 | 8 | `seq`; the record lives in slot `seq & 1` |
| 24 | 8 | `inflight`: 0, or the transaction id a writer began writing pages for |
| 32 | 8 | published commit id |
| 40 | 16 | published root pointer |
| 56 | 8 | published key count |
| 64 | 8 | published `page_count` |
| 124 | 4 | CRC32C of bytes 0..124 |

The current record is the valid one with the highest `seq`. A valid record with another nonce means
the lock file serves another session: `error.SessionLost`. The lock file is read and written with
`pread`/`pwrite`, never mapped, never synced, and holds nothing needed after every process is gone.
It is not deleted on close (deleting it would race with an opener); removing it while no process has
the database open is harmless.

### 12.2 Opening

Under the `INIT` lock (waiting up to 30 s for another opener, then `error.Locked`):

1. Refuse an unsuitable filesystem (§12.6).
2. If no other open file holds a lock in the `SESSION` range, this is the first process: recover
   from the metapages (§5), burn a transaction id if writable, choose a random nonce, write a fresh
   record. Whatever an earlier session or a crash left in the lock file is ignored. A read-only
   first process cannot burn an id, so it publishes with `inflight` set and the first writer does it.
3. Otherwise the record must be valid and its nonce must be locked by another open file; if not, the
   lock file beside this name is not the live one (the file was opened through another link, or the
   lock file was deleted): `error.LockFileMismatch`. Processes do not take `INIT` to leave, so if by
   then nobody holds a session any more, this is a first open after all (step 2).
4. Lock `SESSION` + nonce, release `INIT`.

### 12.3 Reading

`beginRead` reads the record, takes a shared lock on `PIN` + *T* for its commit *T* (once per `Db`
and commit, counted in memory), then reads the record again; if the commit moved, it unpins and
retries. A snapshot is therefore always a *published* commit, which is one whose `sync` returned:
no process sees a transaction that a power loss could still take back.

### 12.4 Writing

`beginWrite` takes `WRITER` without waiting (`error.WriterActive` if another process has it;
`beginWriteWait` retries until a deadline). Then:

1. If the record has `inflight` set, a writer died or failed during its commit: §12.5.
2. If the published commit is not the one this `Db` last saw, reload the metapage with that id and
   its freelist.
3. The oldest snapshot is the lowest locked byte in `PIN` .. `PIN` + *current* (asked with
   `F_OFD_GETLK`, repeatedly narrowed until nothing lower is found) and this `Db`'s own readers.
   Pages freed at or before it may be reused (§7).

`commit` writes a record with `inflight` = its id **before** the first page write, and after `sync`
returns writes a record that publishes the new commit and clears `inflight`. Only then does it
return and release `WRITER`.

Why a reader cannot lose its pages: a writer that scanned the pins before the reader's lock existed
had a current commit *C*, and reuses only pages freed at or before *C*, which are invisible to *C*
and everything later. If the reader's second look still shows *T*, then no commit after *T* was
published before the pin, so *C* <= *T* for every writer that missed the pin.

**Freed-at tags.** A writer in another process must know when each free page was freed, or it could
reuse none of them while any older reader exists. In shared mode freelist pages carry tags in body
space that format version 1 leaves zero; readers of version 1 ignore them:

- last 8 bytes = `ZDBFREE1`: up to 507 pgnos, all reusable at once;
- last 8 bytes = `ZDBFREE2`: up to 338 pgnos in the usual place, then at body offset 2704 one `u32`
  per pgno: the page was freed by the commit that wrote this freelist minus that age;
- anything else: a page written without tags; its pgnos count as freed by the commit that wrote it.

### 12.5 When a process dies

- **A reader dies**: the kernel drops its pin; the next write transaction can reuse the pages.
- **A writer dies before its commit wrote anything**: the kernel drops `WRITER`; nothing to repair.
- **A writer dies, or fails, during its commit** (`inflight` set): the published commit *N* is intact,
  since the attempt wrote only free pages and the other metapage. The next writer makes *N* durable as
  in §5 and writes *N*'s state
  as a meta-only commit under an id above every id in the record and in either metapage, syncs, and
  publishes it. The attempt is discarded: `commit` never returned success for it. Readers keep
  reading *N* meanwhile and need no repair.
- **Every process dies**: the next open is a first open (§12.2) and recovers as after a power loss. It
  may then find the interrupted commit complete and keep it.
- **A process is stopped, not dead**: its locks hold. Writers wait or fail with `error.WriterActive`,
  a stopped reader keeps its pages from being reused; nothing is broken by a timeout.
- **Pid reuse** cannot matter to locks or pins: no pid is stored anywhere shared.
- **Fork.** A child shares the parent's open files, and so its locks. In a child every `begin` and
  `commit` on an inherited `Db` fails with `error.Forked`; `end`, `abort` and `close` release memory
  and descriptors but leave the parent's locks alone. The child opens its own `Db`. Descriptors are
  close-on-exec. A child that neither execs nor closes keeps a dead parent's locks alive, which
  blocks writers but never corrupts.

### 12.6 Where it refuses

Sharing needs coherent `pread`/`pwrite` and working OFD locks among all users of the file. Open fails
with `error.LockingUnsupported` when:

- the filesystem of the database or the lock file is not known to be local: on Linux anything but
  ext2/3/4, XFS, Btrfs, F2FS, tmpfs, ramfs, overlayfs, ZFS, bcachefs, exFAT, FAT or NTFS; on Darwin
  any mount without `MNT_LOCAL`;
- the kernel does not know the OFD commands;
- a second open file does not see the `INIT` lock the first one holds (locks that always succeed).

`.unlocked` skips all of it for a caller who knows better. A zig_db from before this section takes no
locks: do not run one against a file that newer processes have open.

## 13. Shrinking the file

Ordinary commits reuse free pages and never shorten the file. `Db.compact` moves live pages from the
end of the file into free pages nearer the start and cuts the end off, as a series of ordinary write
transactions; other writers may run between them and readers never stop.

Each round is one transaction with id *W*:

1. **Move.** With *L* pages in use, every tree page at or past a cut just above *L* is copied to the
   lowest reusable page below the cut, and its parents with it (copy on write, §4). A value in
   overflow pages moves to the lowest free run that holds all of it. A round holds at most
   `max_pages` pages in memory and stops moving before it would have to extend the file.
2. **Trim.** If the last pages of the file are all *reusable* (freed by a commit *T* <= *W-1* that
   no snapshot in any process predates, §7 and §12.4), the new metapage's `page_count` ends before
   them and the freelist does not list them. Pages freed by *W* itself, or still visible to some
   snapshot, stop the trim; a later round takes them.
3. Commit as in §4, publish, and then, **still holding the writer lock**, truncate the file to
   `page_count` pages.

It ends when neither kind of move, nor a trim, makes the file shorter. An open snapshot older than the
moves keeps the old copies in place: `compact` reports `blocked_by_readers` and can be run again.

Why this is safe:

- A trimmed page is not reachable from commit *W-1* (it was free there and reusable), so a crash at any
  point, including one that makes the truncation durable but not *W*, falls back to a state that does
  not need it. *W-1* may then claim more pages than the file has: they are free, read as zero, and
  come back when written.
- No snapshot can see a trimmed page; that is what "reusable" means.
- A later transaction that grows the file again writes the new pages before its `sync`; if the medium
  reorders the truncation after them, the missing pages fail that transaction's validation (§5).
- Truncating after releasing the writer lock could cut off pages another process has just written, so
  a process that dies between commit and truncation leaves a longer file, which is harmless; the next
  `compact` cuts it.

## 14. Approximate vector search

`vector.Index.enableAnn` adds an HNSW graph (Malkov and Yashunin, arXiv:1603.09320) to a vector
index; the exact scan stays and is unaffected. The graph is ordinary records in the tree, changed in
the same transaction as the vectors, so §4 to §7 and §12 cover it with no rules of its own.

- **Config record** `01 | len | name | 00`: the 13 bytes it had, then, only when a graph exists,
  `version u8 = 1 | M u8 | ef_construction u16 | entry layer u8 (0xff: empty) | entry id u64`. Versions
  before 0.2.0 require exactly 13 bytes and report `error.Corrupt` for an index that has a graph:
  they would change the vectors and leave the graph behind. Other data in the file is unaffected.
- **Node record** `01 | len | name | 02 | id u64 BE`: `top layer u8`, then per layer from 0 up
  `count u8 | count x id u64`. At most `2M` links on layer 0 and `M` above, 2 <= `M` <= 32.
- The layer a vector reaches is computed from its id (geometric, ratio 1/M, at most 15), so equal
  histories build equal graphs.
- **Insert** searches with `ef_construction` candidates, links to `M` chosen by the paper's Algorithm
  4 (with pruned candidates filling the rest), and links back; a neighbour over its limit chooses
  again.
- **Remove** takes the id out of every neighbour it links to and lets each choose again among its own
  links and the removed node's. Links that point only *to* the removed node stay behind; a search
  skips ids whose vector is gone, and an id that comes back makes them valid again. Replacing a
  vector removes and inserts.
- **Search** is cosine only, starts at the entry point, and keeps max(`ef`, k) candidates on layer 0. It
  returns true scores, equal to the exact scan's for the same ids, best first, ties by smaller id. It
  can miss vectors; the README has measured recall.
- A failure part way through an insert, removal or build marks the transaction failed: it can only be
  aborted.
- **Hostile records**: counts, layers and lengths are checked against the parameters; a search expands
  each node at most once, so cycles end; a NaN score sorts last.
