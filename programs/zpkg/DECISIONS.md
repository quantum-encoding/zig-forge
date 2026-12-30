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
  Root expires after a year, targets after 90 days, snapshot after a month, timestamp after a week. The holder of
  the online keys can hide newer targets until those shown expire, so their life is the bound on that.
- `zpkg-repo sign` runs apart from the server. The version and the end are the signer's, everything else has to be what
  `propose` would have written: compared as canonical JSON, so a field nobody thought of is refused too.
- No command reads two root keys. What is signed is what was shown: `--yes` takes its digest, and files may change meanwhile.
- A root names its repository (`x-zpkg-repository`; TUF has no such field), and each new root has to name the same one.
  The other files have no name in them, so each repository has keys of its own: `zpkg-repo sign-root` asks for
  the roots of the others and refuses keys in common. A root without a name, made before there were names, still works, and is followed only by
  roots without one. To gain a name a repository starts with a new first root, which each machine is given by hand.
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
earlier, interrupted operation on its own; `zpkg gc` does, and is to be run after `e2fsck`.

**Who may delete, on whose word.** The kernel's word is described below. It has three values here: sound, not sound, and
none, where the kernel is one that never says anything about a disk. Without a procfs at `/proc` that is not known, and
counts as "not sound".

| | sound | not sound | none |
|---|---|---|---|
| Leftovers, by themselves | yes | no | no |
| What a failed operation has itself just made | yes | no, it is a leftover then | yes |
| `gc` | yes | refused, and `e2fsck` is named | yes, with a line that names `e2fsck` |
| `gc --even-if-damaged` | yes | yes | yes |

An operation reads all it will need of what is installed before it writes anything. What it makes after that, downloads,
packages, a generation, a plan, is on a list until the commit; if it fails before the commit, all on the list goes, the
newest first. From the commit on nothing does, whether or not the write of the state reported an error.

**Deletions are flushed before anything is written.** Otherwise a power cut could bring a name back whose blocks are another
file's by then. That holds for a zpkg that was killed in the middle of deleting, too: so every run flushes the whole
filesystem (`syncfs`) before its first write, the metadata's included, and again after it has deleted something itself. Where a kernel
has no `syncfs`, it flushes the folders `gen`, `store`, `plan` and `dl`; on Zigix any flush empties the disk's cache.
What other programs write in between is beyond zpkg.

**A generation is deleted** in this order: its links, flush, `db.json`, flush, its folder. Until `db.json` is gone it can
still be gone back to, as `rollback` makes the links anew. After that its folder is empty, and an empty one may go
whatever its number.

**Leftovers that go by themselves.** `install` and `upgrade` begin with it, before the metadata is refreshed: that
needs room too. The kernel's word is `/proc/fs/ext4/MAJOR:MINOR/maps` (`src/sound.zig`), for the device that `/zpkg` is on:

- `checked`: the disk was looked at when it was mounted, and as of now no block is in use twice, or free and in use.
  Every other word, no such file, or one that is not on procfs means no. There is no setting to say otherwise, and
  no list of versions: a rollback can bring an older kernel back.
- It is read again before each name is deleted. The first "no" and the first error end it, and the operation goes on.
- What goes: downloads; packages in the store that no generation has; empty folders of generations; every generation,
  whole or not, above the highest number that was ever committed (section 7), unless `/run/zpkg/current` points to it.
  Where the highest number is not known: a generation whose `db.json` is missing or no JSON, if its number is above
  every one that the state names and every whole one. Commits come in the order of the numbers.
- What stays, for `gc`: every generation that was committed and can be gone back to, and every name
  that zpkg does not give. Nothing goes at all, and zpkg says why, if a generation that the state names is not as it
  was committed, an older one cannot be read, one lists a package that is not in the store, or a database is JSON of a
  kind this zpkg does not know. Nothing goes during a trial.
- A `remove` or `rollback` after the interruption makes a whole generation above a broken one, and then nothing goes
  by itself until `gc` has run.
- One leftover at a time, each flushed. No link is followed, and no name leads out of the three folders.

If the word were wrong, a block that a live file also has could be given to the next file. zpkg could not see that
beforehand; `verify` would find it afterwards. That is why only a check of this disk since it was mounted counts.

## 7. Generations

```
/zpkg/state.0, state.1     which generation is current, which is known good, tries left
/zpkg/meta/ROLE.0, .1      trusted metadata; `+clock` and `+recovery` are zpkg's own, as no role's quoted name has a `+`
/zpkg/store/N-NAME-VERSION/    a package's files; never changed after they are written
/zpkg/gen/N/db.json        the database: every package in generation N
/zpkg/gen/N/tree/bin/...   links into the store
/zpkg/plan/N.json          what is to be done to /etc
/zpkg/dl/N.zpk             a download; the folder is locked by whoever changes something
/run/zpkg/current          -> /zpkg/gen/N/tree
/var/lib/zpkg/saved/N/PATH what a person had changed in /etc while configuration was due
```

**The lock** is on the folder `/zpkg/dl`, so that `gc` needs no new file on a disk without a free inode. Its mode is 700,
as whoever can open something can lock it. `/zpkg/lock`, which older versions made, is locked too where it exists.

Install, remove, upgrade and rollback all do the same: make a new generation beside the old one
(rollback names an old one), flush it, write the state. The state holds the SHA-256 of `db.json`,
which holds the SHA-256 of each package's manifest, which holds the SHA-256 of each file; `verify`
walks that chain.

**Going back never needs the generation gone back from.** If its database cannot be read, `rollback` says that it cannot
list every change, takes its system for another one, so that where a loader takes part a restart is needed, and
counts every file in `/etc` that differs as a person's. The generation is marked as given up, and never becomes the one
"before": that is what the state had there, if it can be read, or else the one gone back to. In the latter
case there is no trial, as there would be nothing else to fall back on. What is installed before the restart takes effect
with it, on trial. Everything else that builds on a generation needs it whole.

**No number is given twice.** The state keeps the highest number of any generation that was committed. A new one gets the
next after that, after every folder in `gen` and after every number that the state names.
- It is in five bytes of the state that were always zero, 39 bits and one more, and the state's SHA-256 covers them, as it
  did before. Older versions of zpkg and of the loader read such a state, ignore the bytes and write zero, which means "not known".
- At the next commit it is counted anew, from all generations there and all that the state names.
- If only one of the two state files can be read, the other may have been the newer one and have named a higher
  number. The one more bit says so, also after the file has been written again, until the next commit counts anew.

**Configuration** in `/etc` is edited by people, so it is not inside a generation. Before the commit zpkg
decides for each file and writes the decisions down: replace a file nobody changed, keep one
somebody did (the new version goes beside it as `NAME.zpkg-new`), leave a changed file on removal.
The state names that plan; it is carried out after the commit, and again from the start if interrupted.

**`/etc` belongs to the generation that should be running.** It is due while the state names a plan, or while the
configuration that is there is another generation's. Every operation that changes something settles that first, `gc` at the
end if there was no room before, and `status` says so.
- A plan that leads to the running generation is carried out. One whose generation was given up or dropped is undone, from
  the same plan and the packages of the generation whose configuration was there. That takes no second plan and no commit.
- A file is replaced in place: first what is longer than what is there, flushed, then the beginning, flushed, then it is
  cut to length. So a full disk is noticed before anything is written over, and the file is whole again: the old one or the
  new one. A power cut can leave parts of both until the plan is carried out again, before anything reads `/etc`.
- Without a free block or inode a plan may have to wait. Each file is then the one or the other, the plan stays, and
  the machine starts.
- After `rollback` of an update that is running, `/etc` stays that system's until the restart.

**What a person changes while configuration is due** is told from both versions, and from every mixture of the two that a
power cut can leave. Before such a file is replaced, it is copied to `/var/lib/zpkg/saved/N/`, a new N in each run, and the place
is printed. The folders are root's alone; the copy has the file's owner and mode before the first byte is in it, as it may
be `shadow` or a host key. No earlier copy is written over. If it cannot be copied, the file is not replaced, and that is said.
A file that was to be deleted and has been changed just stays. zpkg never deletes a copy; `status` counts them. Zeros where a
power cut kept content from being flushed are known as zpkg's own. Other rubbish from a disk cannot be told from an edit, and is copied
too: one copy too many rather than one too few.

A file whose place is taken by a directory, a link or anything else that is not a file, or below a name that
is no directory, is left out and named; the rest of the plan goes on. At boot the generation is linked before
its configuration is looked at, so that `/etc` can never keep a system from starting.

`gc` deletes nothing unless it can read the current generation. Another one that it has to keep and cannot read, because it
still runs, say, stays, and so does every package that a link of that generation leads to, and the kernel that the state names for
it; without a single link, every package stays. `gc` says so. On a full disk the configuration that
is due may have no room. Then `gc` deletes first, keeps the plan and the generation it leads to, even if that
was given up since, and settles the configuration at the end. If there is still no room, the plan stays and `gc` says so.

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

While an update is unconfirmed, install, remove and upgrade are refused; `rollback` drops it. That takes no room on the
disk: the configuration follows at the restart.

## 9. Time

Expiry needs a clock. zpkg takes the time from its caller (on Zigix the kernel's clock, set by zntp).
It records the latest time at which it accepted a timestamp, and refuses to refresh with an
earlier one, so a clock set back after that cannot revive expired metadata. A clock that has always been
wrong is not detected.

## 10. Limits

All in `src/limits.zig`: metadata sizes, JSON depth, keys of one JSON object, keys, signatures, roles, files per package, path
and link length, package size, packages per system, resolver steps, root versions per refresh.

An object has at most 8,192 keys, counted before anything is put into a map: whoever picks keys that all share one place in
std's map makes the reader pay for their square. A root is parsed before its signatures can be checked, and so is any
metadata that its parent gives no hashes for; the latter is at most 512 KB long. `zpkg-repo` always writes hashes, and signs no
more than 8,192 packages.

## 11. Not decided here

Real keys and hosting (operator). Delta updates, package scripts (there are none: a package is
files), several repositories, building from source.
