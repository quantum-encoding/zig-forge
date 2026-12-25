# Audit of zig_db, 25 December 2026

By an agent that did not write it. Started from zig-forge `27b3283e`; the fixes are in the commits from
`176bf0eb` on `task/audit-sql`. Run on x86_64 Linux (Debian 12, ext4) and, where it says so, on an arm64
Mac (macOS 27.3, APFS), with Zig 0.17.0, the forge's patched build.

## Verdict

**Promote**, for exactly this: the key-value database through its Zig module or C ABI, on x86_64 Linux and
arm64 macOS, on a local disk whose `fsync` (`F_FULLFSYNC`) keeps its word, by any number of processes; with its exact vector search and its BM25 text
index. Not promoted: iOS (it compiles; nothing was run there), Zigix, and the
recall and speed of the approximate vector search, which are the author's own measurements.

## The four rules

1. **Anchors.** CRC32C against RFC 3720 B.4 (fetched again, sha256
   `0c014dbc041bfc2308c1990387aabffdb21050c3ec140c96522c12005b572db3`), BM25 against SQLite FTS5 (recorded
   again: the same numbers). The B+tree had only the author's own model; it now has SQLite
   (`tools/sqlite_diff.py`). The file format is the program's own, so nothing outside can anchor it:
   `src/verify.zig` reads it from SPEC.md alone, with its own bit-by-bit CRC, and judges every image.
2. **Name.** A database; the first sentence says what it is not (SQL).
3. **build.zig** has the module, the static library, the header and `zig build test`.
4. **README.** Agrees with the source. The soak it quotes was run again: 15 million operations, 1,167,431
   commits, 144,794 power losses, 43,655 bit flips, no data lost and no corruption undetected. Benchmarks and
   `ann-bench` were not run again.

## What was done

- All of `src/` was read against SPEC.md, and the commit, recovery, reuse and locking rules against what
  Linux promises for `fsync`, `pwrite` and OFD locks.
- `src/crashsweep.zig`, a crash simulator of the auditor's own: one workload, power lost at **every** storage
  call, each 512-byte sector of what was not synced landing or not on its own; then every `sync` failing
  once the way Linux reports it (the pages stay readable and are never written again), within one
  process and with another one taking over.
- `src/audit_main.zig`: files whose checksums are right and whose structure is not. 600,000 in
  ReleaseFast, 66,500 in ReleaseSafe and 8,000 in Debug end in an error or an answer, with 4 GB of memory at most
  for the last 604,000.
- The B+tree against SQLite: 2.4 million random operations, every answer and the final contents equal, the
  tree's rules checked by `verify.zig`.
- Real processes on a real file: killed, stopped, forked, linked, handing the writer over (`zig build proc`).
- On macOS: all 92 unit tests, the real processes (488 kills, 13,543 commits), 2,000 hostile files, and
  160,000 operations of the crash fuzzer with 1,513 power losses. Built with ReleaseSafe on the Linux machine.
- Mutations: see below.

## What was fixed

Each with a test that failed before.

- Opening for writing writes the adopted commit again before it builds on it, not only syncs it: after a
  failed `fsync` a second one proves nothing.
- A handle whose abort could not put its pages back takes no more writes.
- Stricter checks of pages, metapages, free lists, text and vector records: bounded memory and time for any file.
- The C ABI refuses open flags it does not know.
- It builds with Zig 0.16.0 again.

## The unexplained flaky test (work item B61A759B)

The test of page reuse across writer hand-offs bounded the size of the file, and the size depended on
when a reader process was scheduled: a snapshot rightly keeps its pages, so a reader that got no processor
time let the file grow, from 53 pages to between 149 and 426. No page was lost or used twice in any of
those runs. The test now makes the reader and the writers take turns: 102 pages after 100 hand-offs and 102
after 600.

## Mutations

The auditor's own, besides the author's list ([MUTATIONS.md](MUTATIONS.md) has both): 21 faults in the
write path, and 176 guards switched off clause by clause in `page`, `db`, `share`, `compact`, `ann`, `text`,
`vector` and `locks`. Of the faults 14 were caught at once and 5 after tests were added; 2 change
nothing. Of the guards 76 were caught at once and 68 after tests were added; the other 32 need real
processes or another kernel, or repeat a check made before, and are listed one by one.

## Not checked

- iOS, Zigix, aarch64 Linux, x86_64 macOS, big-endian and 32-bit machines: at most compiled.
- A real power cut on real hardware, and disks that lie about `fsync`. The simulator assumes 512-byte sectors
  are written whole.
- Filesystems other than ext4 and APFS.
- Speed, and the recall of the approximate search on real data.
- A hostile process that has the database or its lock file open for writing: it can destroy the data, as with
  any file.
