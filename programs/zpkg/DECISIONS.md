# zpkg: threat model and decisions

zpkg installs signed packages and updates the whole system on Zigix. The trust scheme is
[The Update Framework](https://theupdateframework.github.io/specification/v1.0.37/) 1.0.37,
unmodified. This file says what is defended, how, and what is not. "MUST" lines are checked by
tests; `MUTATIONS.md` records what happens when each check is removed.

## 1. What is protected

A machine should only ever run package contents that the holders of the targets keys signed, in a
set they published together, no older than what the machine has already seen, and it should still
boot after any interruption.

## 2. Attackers

| # | Attacker | Can | Cannot (assumed) |
|---|---|---|---|
| A1 | Malicious mirror or network | Serve any bytes for any URL, replay old files, stall, send endless data | Sign |
| A2 | Holder of the timestamp key (online, easiest to steal) | A1, plus sign timestamps | Sign snapshot, targets, root |
| A3 | Holder of timestamp and snapshot keys | A2, plus choose which signed targets versions go together | Sign targets, root |
| A4 | Fewer than a threshold of root or targets keys | Sign with those | Reach the threshold |
| A5 | Author of a hostile package that was signed by mistake | Put any bytes in the archive | Break the archive rules in section 5 |
| A6 | Power loss, crash or kill at any instant | Stop the program between any two writes, tear the last write | Change data already flushed |

Out of scope: an attacker who is already root on the machine; a threshold of root keys lost at
once (the machine needs a new trusted root by hand); firmware and the boot loader itself, as
there is no Secure Boot on Zigix; hiding *which* packages a machine downloads.

## 3. Attack by attack

| Attack | Defence |
|---|---|
| Arbitrary software (A1) | Every package's length and SHA-256 come from targets metadata signed by a threshold. The archive's bytes are hashed before anything in it is parsed |
| Rollback (A1, A2) | Versions of timestamp, snapshot and every targets role never go down; roles never vanish from snapshot (spec 5.4.3, 5.5.5). `upgrade` never picks a lower version |
| Freeze (A1) | Every role expires; the time is fixed once at the start of a refresh (5.1). An expired timestamp stops install and upgrade. The time comes from the caller; a clock earlier than the newest time this machine has recorded is refused (`error.ClockWentBack`), see section 9 |
| Fast-forward (A2, A3) | When root replaces the timestamp or snapshot keys, the stored timestamp and snapshot are dropped (5.3.11). That it is due is written down before the new root is, so a refresh that ends early does it the next time |
| Mix-and-match (A1, A2) | Snapshot fixes the version of every targets file; `zpkg-repo` also writes length and SHA-256 |
| Endless data, slow retrieval (A1) | Every download has a byte limit before it starts and a deadline. The limits are in `src/limits.zig` |
| Key compromise | Root signs a new root with the old and new thresholds (5.3.4). The loss of any one online key cannot install software: that needs the offline targets keys |
| Wrong mirror content | Only consistent snapshots are written, so a mirror caught between two releases still serves one whole release |
| Extraneous dependencies | Dependencies are read from the signed targets metadata (`custom`), not from an index beside it |
| Hostile archive (A5) | Section 5 |

## 4. Keys

- `zpkg-repo` signs with Ed25519 only, and the package client accepts Ed25519 only
  (`Policy.ed25519_only`). The TUF module also verifies ECDSA P-256/P-384, RSA-PSS and ML-DSA through
  `std.crypto`, which the conformance suite needs; fewer schemes in the client is less to attack.
- Recommended layout: root 2 of 3 and targets 1 or 2, offline; snapshot and timestamp online.
  Root and targets expire after a year, snapshot after a month, timestamp after a week.
- Every key in the tests and the test images is a throwaway, made from a public seed that says so.
  **Creating real keys and hosting a repository are operator work.** Nothing here does either.
- The first root is trusted because it is in the image. A new machine is as trustworthy as its image.

## 5. The package format

A package is an uncompressed POSIX ustar archive, `NAME-VERSION-ARCH.zpk`. The first member is
`.zpkg/manifest.json`: name, version, architecture, dependencies, and for each file its type,
mode, size and SHA-256. The other members follow in byte order of their paths, once each, exactly
as the manifest lists them.

- **Reproducible.** Owner 0/0, no names, time 0, fixed field formatting, sorted: the same input
  gives the same bytes on any machine.
- **No compression.** No decompression bombs and no decompressor among the code that sees unsigned
  bytes, HTTP's Content-Encoding included.
- **A small reader.** Regular files, directories and symbolic links. Everything else is an error, not a
  warning: hard links, devices, FIFOs, GNU and pax extensions, sparse files, base-256
  numbers, a bad checksum, bytes after the end mark, set-user-ID, set-group-ID and sticky modes.
- **Paths** MUST be relative, without empty, `.` or `..` parts, backslash, NUL or control bytes, and
  must not begin with `.zpkg` (other than the manifest). A symbolic link's target MUST be relative and,
  resolved against its directory, stay inside the package; `..` may only stand at its front, because
  behind a name that is itself a link it would climb from wherever that link leads. No member may lie under a path that is a
  link or a file.
- **Modes.** A directory's MUST be 755; it is what a generation's own directories get.
- **Configuration files** MUST NOT be larger than 4 MiB: they are copied through memory.
- **Extraction** goes to a new, empty directory that only zpkg writes, opens files with
  create-exclusive and never follows a link. Each file is hashed while written.

A regular file below `etc/` is configuration (section 7). A `system` package (kernel, base) takes
effect at the next boot; others take effect at once.

## 6. The filesystem underneath, and why nothing is committed by rename

The usual design writes a new file and renames it over the old one. On Zigix that is not atomic.
Read from the kernel source on 25 Dec 2026 (zigix-os c2c84f8, `ext2Rename` in both ext2.zig):

- ext4 is mounted without writing a journal.
- Renaming onto an existing name first removes the target, then adds the new entry, then removes the
  old one. A power cut in between leaves no target, or two names on an inode that counts one link.
- Block writes go to the disk at once, in program order; `fsync` also flushes the disk's cache.

So zpkg MUST NOT depend on rename, and does not depend on it on any system:

- **The state** is two files of 4096 bytes, `state.0` and `state.1`. Each holds a sequence number, the
  record and a SHA-256 over both. The reader takes the valid one with the higher number; the writer
  overwrites the other in place and calls `fsync`. Their blocks never move, so this touches no
  filesystem metadata. That one write is the only commit point.
- **Trusted TUF metadata** is stored the same way, one pair of files per role.
- **Everything else is new names.** Package contents, generations and downloads go to names never used
  before, are flushed, and only then named by the state.
- **The link to the running generation is not on the disk.** It is `/run/zpkg/current`, on a
  filesystem in memory, made at each boot from the state.

What this cannot repair: without a journal, a cut while files are being created can leave ext4's own
bitmaps behind its inodes. Deleting the half-made files could then free blocks that something else
has been given. Unless the kernel says that this disk is sound, zpkg therefore does not delete the remains of an
earlier, interrupted operation on its own; `zpkg gc` does, and is to be run after `e2fsck`. What an operation has
itself just written it does take back when a package turns out to be refused, so that a bad mirror cannot fill the disk.

**Leftovers that go by themselves.** `install` and `upgrade` begin with it, before the metadata is refreshed: that
needs room too. The kernel's word is `/proc/fs/ext4/MAJOR:MINOR/maps` (`src/sound.zig`), for the device that `/zpkg` is on:

- `checked`: the disk was looked at when it was mounted, and as of now no block is in use twice, or free and in use.
  Every other word, no such file, or one that is not on procfs means no. There is no setting to say otherwise, and
  no list of versions: a rollback can bring an older kernel back.
- It is read again before each name is deleted. The first "no" and the first error end it, and the operation goes on.
- What goes: downloads; packages in the store that no generation has; and a generation whose `db.json` is missing or no
  JSON, if its number is above every one that the state names and every whole one. Commits come in the order of the
  numbers, so it was never committed, or it is an update that was dropped and has been damaged since.
- What stays, for `gc`: every generation that can be gone back to, an uncommitted one that is whole, and every name
  that zpkg does not give. Nothing goes at all, and zpkg says why, if a generation that the state names is not as it
  was committed, an older one cannot be read, one lists a package that is not in the store, or a database is JSON of a
  kind this zpkg does not know. Nothing goes during a trial.
- A `remove` or `rollback` after the interruption makes a whole generation above the broken one, and then nothing goes
  by itself until `gc` has run. An operation cut off between its last write and the commit leaves a whole generation,
  which stays for `gc` too.
- One leftover at a time, each flushed. No link is followed, and no name leads out of the three folders.

If the word were wrong, a block that a live file also has could be given to the next file. zpkg could not see that
beforehand; `verify` would find it afterwards. That is why only a check of this disk since it was mounted counts.

## 7. Generations

```
/zpkg/state.0, state.1     which generation is current, which is known good, tries left
/zpkg/meta/ROLE.0, .1      trusted metadata; `+clock` and `+recovery` are zpkg's own, as no role's quoted name has a `+`
/zpkg/lock                 held by whoever changes something; mode 600, as whoever can open a file can lock it
/zpkg/store/N-NAME-VERSION/    a package's files; never changed after they are written
/zpkg/gen/N/db.json        the database: every package in generation N
/zpkg/gen/N/tree/bin/...   links into the store
/zpkg/plan/N.json          what is to be done to /etc
/run/zpkg/current          -> /zpkg/gen/N/tree
```

Install, remove, upgrade and rollback all do the same: make a new generation beside the old one
(rollback names an old one), flush it, write the state. The state holds the SHA-256 of `db.json`,
which holds the SHA-256 of each package's manifest, which holds the SHA-256 of each file; `verify`
walks that chain.

**Configuration** in `/etc` is edited by people, so it is not inside a generation. Before the commit zpkg
decides for each file and writes the decisions down: replace a file nobody changed, keep one
somebody did (the new version goes beside it as `NAME.zpkg-new`), leave a changed file on removal.
The state names that plan; it is carried out after the commit, and again from the start if interrupted.
A person's edit decides nothing after the commit, so a half-written file cannot pass for an edit.
A file whose place is taken by a directory, a link or anything else that is not a file, or below a name that
is no directory, is left out and named; the rest of the plan goes on. At boot the generation is linked before
its configuration is looked at, so that `/etc` can never keep a system from starting.

`gc` deletes nothing unless it can read what every generation it keeps needs. On a full disk the configuration that
is due may have no room. Then `gc` deletes first, keeps the plan and the generation it leads to, even if that
was given up since, and carries the plan out at the end. If there is still no room, the plan stays and `gc` says so.

## 8. Whole-system updates

A generation holding a different `system` package is not switched to; it is *tried*:

1. zpkg writes the state: target generation, known-good generation, three tries, both kernels' paths,
   lengths and SHA-256.
2. The loader reads the state from the root filesystem. While tries are left it takes one, writes
   that down **before** starting, checks the kernel's SHA-256 and that it can be started, and starts it. With
   none left, or if the kernel fails a check, it starts the known-good one and records that. A confirmed
   kernel that fails a check is treated the same way; if both fail, the EFI partition's kernel starts.
3. The first process, `zpkg-init`, makes `/run/zpkg/current` for the generation the loader chose and
   starts that generation's init. While the update is unconfirmed it also leaves a watchdog behind
   that restarts the machine if nobody confirms in time: 600 seconds, or the number in `/etc/zpkg/confirm-within`.
   It is read before a new package's configuration is in place, so a package that brings the file changes only
   later starts, not its own first trial.
4. `zpkg confirm`, run once the system is up, makes the target the known-good generation.

While an update is on trial, a Zigix kernel that has a guard for it restarts the machine after a panic or a
standstill; README, "Not supported", says what it does not notice. `confirm` ends the trial by writing `0` to
`/dev/trial`, after the confirmed state is flushed and only then: told before, a kernel that failed at that moment
would stay stopped with the update still on trial. It writes only to the character device 10:240, checked on what
it has opened; anything else at that path is left as it is. A kernel without the device is no error, and any other
failure is a message: the update is confirmed all the same.

On Zigix `zpkg` runs on one thread: the kernel ends a thread that std.Io interrupts, and the others then
wait for ever (ledger B2054ACD). Without a second thread there is no timer to cancel a request, so a
process timer ends `zpkg` when nothing has arrived for 60 seconds, or when a file takes longer in all than
elsewhere: 60 seconds for metadata, an hour for a package. That is safe at any point, being no
worse than a power cut. `zpkg-init` has an entry point of its own, because the kernel gives its first
process neither arguments nor an auxiliary vector (AD8F02FA): it executes itself once, and gets both.

The loader and `zpkg-init` are outside generations: replacing them is not covered, and a fault in
them is not recovered from. They are kept small for that reason. The kernel is read from the root
filesystem because Zigix cannot write the EFI partition; the one there remains the last resort when
the state is unreadable.

A trial needs a loader that reads the state, and the client knows of one only once it has: the loader notes
the generation it starts. On Zigix a `system` package is therefore refused until the machine has restarted
once after `zpkg init`; otherwise a first bad kernel would have no way back. Elsewhere, where no loader takes
part, `system` packages are like others.

**What the loader makes of a damaged state.** One undamaged file of a known version is enough. If the other one is
missing, or is no state, the loader writes over the only good one: a power cut during that write
loses the state and starts the EFI partition's kernel, but an attempt that is not counted could be repeated for
ever. It writes only where the disk itself holds a state of a known version at that moment, whatever the inode says,
and nothing at all if the superblock says that the filesystem has errors. A trial that cannot be counted is not
started. If an earlier attempt of it was counted, the state on the disk still names it as running, and the first
process then links its files under the known-good kernel; that lasts until the disk is repaired. On a read-only
disk `zpkg-init` never restarts the machine: nobody could confirm, and nothing would be counted.

While an update is unconfirmed, install, remove and upgrade are refused; `rollback` drops it.

## 9. Time

Expiry needs a clock. zpkg takes the time from its caller (on Zigix the kernel's clock, set by zntp).
It records the latest time at which it accepted a timestamp, and refuses to refresh with an
earlier one, so a clock set back after that cannot revive expired metadata. A clock that has always been
wrong is not detected.

## 10. Limits

All in `src/limits.zig`: metadata sizes, JSON depth, keys, signatures, roles, files per package, path
and link length, package size, packages per system, resolver steps, root versions per refresh.

## 11. Not decided here

Real keys and hosting (operator). Delta updates, package scripts (there are none: a package is
files), several repositories, building from source.
