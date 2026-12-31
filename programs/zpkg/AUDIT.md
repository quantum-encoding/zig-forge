# zpkg: independent audit

25 December 2026, by a session that wrote none of the code before it. Audited: `4be92a81`, and the
author's change to the loader after it, `be5636fb`; the fixes are in the commits that touch `programs/zpkg`. Zig 0.17.0-p2, on x86_64 Linux (Debian 12) unless something else is said.

## Verdict

**Promote, for exactly this:** the module `src/root.zig` as TUF 1.0.37 client for one repository with Ed25519 keys;
the package format, reader and writer; generations, configuration and rollback on a filesystem that keeps what
`fsync` promised; and, for a boot loader, `src/boot.zig`, `src/state.zig` and `src/ext4.zig`. With the programs
`zpkg` and `zpkg-repo` around it.

**Not promoted:** `src/init.zig`, which only tests inside Zigix can judge and this audit only read; signatures other
than Ed25519 as something to rely on (the conformance suite covers them, no package repository may use them); anything
under "Not supported" in the README. That a machine keeps its *filesystem* over a power cut is Zigix's to give, not
zpkg's: see docs/TESTING.md, "Inside Zigix".

## What was there, run again

| Claim at `4be92a81` | Found |
|---|---|
| `zig build test`: 45 of 45 | 45 of 45, fresh cache |
| tuf-conformance v2.5.0: 119 of 119 | 119 of 119, suite fetched again, digest as recorded |
| `end-to-end.py`: 41 of 41 | 41 of 41 with GNU tar 1.35 built from source and OpenSSL 3.0.22. GNU tar 1.34 fills two header fields differently, and one check says so |
| "TUF 1.0.37", "no C, no dependencies outside this repository" | Specification fetched again, same digest; read clause by clause against `src/tuf.zig` |
| 84 mutations, 84 red | See MUTATIONS.md for the present list |

**Anchors.** RFC 8032, the specification, semver.org and GNU tar 1.35 were fetched again; all digests are those in
`tests/vectors/SOURCES.md`. `gnu.tar`, the 64 hostile archives, `glob.txt`, `rfc8032.txt`, `openssl-root.json` and
`tests/data.zig` were made again and are the same byte for byte. The two filesystem images differ from a new run in 8 and 4
bytes, their lists in none. No test is a bare round trip.

## New here

| Tool | What it does | Result |
|---|---|---|
| `src/walk.zig` | A second simulated disk, of another design than `crashfs.zig`: each sector, length and name survives on its own, in no order, and what was never written reads as rubbish. Random machines live through installs, removals, upgrades, rollbacks, `gc`, restarts and edits in `/etc`, with power cuts, full disks and failed writes at any change, during recovery too. After each step: the old system or the new, `verify` clean, `/etc` as the generation wants it, edits kept | 10,474 lives in 300 s on the final code, clean. On the way there it found missing flushes, see below |
| `tools/differential.py` `tuf` | Repositories that change over many refreshes, well signed and mostly slightly wrong, judged by zpkg and python-tuf 7.0.0 | 7,549 repositories, 27,365 refreshes: zpkg took nothing that python-tuf refused; 224 differences, each of a kind listed below |
| ... `tar` | Archives with altered headers, against CPython's `tarfile` | 107,607 archives, no difference in what zpkg takes |
| ... `canonical` | Against securesystemslib 1.5.0 | 192,246 documents, no difference |
| ... `pattern` | Path patterns, against python-tuf | 383,428, no difference |
| ... `image` | ext2, ext3 and ext4 by mke2fs with random files, holes and deleted names | 1,263 images, no difference |
| `src/edge_tests.zig` | 16 cases, each red on the source of `4be92a81` | green |
| `src/rule_tests.zig` | 18 tests for single rules that the quick suites did not look at, see MUTATIONS.md, and the loader's below. The code was right in each | green; also in ReleaseFast |
| ... loader | `boot.choose` on an e2fsprogs image with random state files, kernels, marks of damage, refused and cut-off writes. An attempt is counted before it starts, no more than three follow each other, only a state file is written over, a sound known-good kernel starts | 4,000 machines in each `zig build test` |
| `zig build fuzz` | The author's fuzzer | 3,934,000 rounds in 300 s before the last merge and 2,151,000 in 120 s on the final code, clean |
| `tools/slow-server.py` | A server that sends a byte each two seconds, in the head, the body, or never; the single-threaded build for Zigix | Each request ends after 59 s of the 60 it has |
| `tools/mutations.txt`, `a-` | 59 mutations of this audit's own, beside the author's 96 | All 155 red. At least ten of the 59 had survived every suite; each has a test now |

## The specification, clause by clause

Section 5 of TUF 1.0.37 against `src/tuf.zig` and `src/client.zig`.

| Clause | In zpkg |
|---|---|
| 5.1 time fixed at the start | The caller gives it once; a clock behind the last accepted refresh is refused as well |
| 5.2 trusted root | From the image, checked against its own keys at `init` and each load; its expiry does not matter here |
| 5.3.3 to 5.3.9 root chain | One version at a time, each at most 512 KiB, at most 256; old and new threshold; exactly N+1; kept before the next one is asked for |
| 5.3.4 one signature for each key | By key, not only by key id; two signatures with one key id are refused (4.2.1) |
| 5.3.10, 5.3.11 expiry, then recovery | In that order; what is due survives an interruption |
| 5.4 timestamp | Signatures, version, listed snapshot version, expiry, then kept. **Deviation:** for an equal version the kept file is used and the refresh goes on, where the text ends the cycle. A refresh that ended after the timestamp could otherwise never complete |
| 5.5 snapshot | Hash and length before anything is parsed, signatures, version, no listed role goes back or away, expiry, then kept |
| 5.6.1 to 5.6.6 targets | The same, for delegated roles too, with the delegating role's keys |
| 5.6.7 delegations | Pre-order, each role once, at most 32 roles; a terminating delegation ends the search; a role that cannot be had ends it with an error |
| 5.7 target | At most the signed length arrives, exactly that and the signed hashes are accepted; the file is unpacked only then |

## What changed

Each with a test that failed first, but for the last sentence, about Zigix' timer: that change was only read and
compiled.

- A refresh that ends early finishes the specification's step 5.3.11 the next time. The client's own records can
  never have the name of a delegated role.
- One key counts once towards a threshold, however its PEM is written.
- `spec_version` must be a version, a listed length must be the length, and `?` in a path pattern is one character.
- The newest state and its name are flushed before anything builds on it or the older one is overwritten, and configuration that an
  interrupted run had placed or deleted is flushed by the run that carries on.
- Something else in the place of a configuration file no longer stops zpkg: it is left out and named. At boot the
  generation is linked before its configuration is looked at.
- What a refused package left on the disk is taken back. `gc` deletes nothing when it cannot read what it must keep.
- `verify` compares the whole target of a generation's links and sees what a generation has besides.
- The resolver needs no stack for long chains. Directories have mode 755 whatever the umask, configuration files a
  size limit, the lock file mode 600.
- `zpkg-repo publish` goes on after a publication that was interrupted. On Zigix a request without a working timer fails.

## After the audit

By another session, on 26 Dec 2026, each with tests and mutations of its own:

- A full disk is called that, and is no failed download. `gc` works on one though configuration is still due.
- `install` and `upgrade` delete the leftovers of interrupted operations where the kernel vouches for the disk:
  DECISIONS.md section 6.

A second auditor then attacked that code, with tests (`src/attack_tests.zig`), a simulator at the level of blocks
(`src/second_tests.zig`) and a script that kills and cuts zpkg on a real ext4 (`tools/leftovers-real.py`). It had 15
findings, none of them a wrong deletion by `install` or `upgrade`. All are mended, and each has a test that was red before:

| | Found | Now |
|---|---|---|
| 1 | "The disk is full" sent people to `gc` without `e2fsck`, which on a damaged disk destroys files in use | The message names `e2fsck`; `gc` asks the kernel, and refuses unless told `--even-if-damaged` |
| 2 | An operation that failed before its commit left a whole generation that only `gc` took | Everything is read and checked before the first write, and what fails later is taken back |
| 3 | `gc` finished the plan of an update that had been given up, so the old system ran with the new `/etc` | Such a plan is undone; `/etc` belongs to the generation that runs |
| 4 | A generation's number could be given twice | The state keeps the highest |
| 5 | `gc` cut off inside a generation left half of one, which looked like a damaged one | What was never committed is known by its number: a leftover, whole or not |
| 6 | Without a free inode `gc` could not make its lock file | It locks a folder |
| 7 | What a person changed in `/etc` while configuration was due was overwritten without a word | It is kept in `/var/lib/zpkg/saved`, and zpkg says where |
| 8 | With a damaged package database there was no way back | `zpkg rollback` works without it, and names the generation |
| 9 | What `gc` had deleted could come back after a power cut, with blocks that a later write had taken | Deletions are flushed before the next write. What another program writes before that is a limit: README, "Not supported" |
| 10 | After going back from a damaged database, `gc` stopped at it for good | `gc` goes on, keeps whatever that generation may need, and says so |
| 11 | An empty `/proc` counted as a kernel that never says anything of a disk | It counts as not known, and nothing is deleted |
| 12 | A flush on a read-only disk was no "read-only" | It is |
| 13 | Before the restart after 10, every change was refused, with advice that did not help | Changes go through, take effect with the restart, and zpkg says so |
| 14 | A new configuration file that a power cut left with its length but not its content was called a person's | Zeros behind the old content are zpkg's own; what is said is true in any case |
| 15 | The mend of 14 took half of a new version of the same length for a person's | It is known as zpkg's own |

What the second auditor writes of it (26 Dec 2026, `199fd7b6`):

> Read: the change to `src/` against main, and each later version's difference. Found: 15 faults or misleading messages,
> each mended by the author. The auditor's tests are in `src/attack_tests.zig`; finding 12 (a read-only file system) was
> only read. Run on `199fd7b6`: the complete suite (166 of 166); a simulator with its own second implementation of what may
> be deleted (`src/second_tests.zig`, 80,145 lives); a fuzzer of one configuration file through versions, cuts, full disks
> and edits (121,201 lives); real ext4 on Debian with a stand-in for the kernel's word that the disk is sound, taking turns
> with the older zpkg `39e5c407` (1,488 lives, 37,200 runs, 13,194 kills, 8,092 power cuts, 1,227 full disks). None of these
> found a fault. Of the auditor's 22 mutations (`tools/attack-mutations.txt`) the quick suites catch 13, on `bd733e97`; the
> 9 others survive on `199fd7b6` too. The fuzzer catches two of those (`c-left-sector`, `c-left-whole`); seven have no
> test that fails: `c-back-order`, `c-gc-end-flush`, `c-save-half`, `c-left-begun`, `c-put-cut-flush`, `c-rollback-error`,
> `c-keep-kernel`. Not run by the auditor: anything inside Zigix or with its kernel, aarch64, zig-lens, and the author's own
> mutation list on this version. Known limit: blocks freed by a `gc` that was killed can go to other programs' files before
> zpkg runs again.

Since then six of the nine have tests that fail (`src/due_tests.zig`), and are in `tools/mutations.txt`. Three survive because
they change nothing that a test could see: `c-gc-end-flush` (what comes next flushes before its first write anyway),
`c-put-cut-flush` (whatever a power cut leaves without that flush is still known as zpkg's own) and `c-back-order` (whatever is
left of a failed operation, in either order, is a leftover for the next).

Two more things came up after that:

- The complete list of mutations was run again, and 37 of 321 survived or did not compile. zpkg was right in each place, but
  the simulated disks were too kind: the power never failed between a change and its flush. MUTATIONS.md has the list.
- Another session's audit of `std.json` found that keys picked to share one place in its map make reading quadratic. zpkg
  read the next root before it checked its signatures, and 512 KB took some 4 seconds. An object has at most 8,192 keys now,
  which makes it 0.5 at most; metadata that its parent gives no hashes for is at most 512 KB long.

It also found that `tools/mutate.py` took any printed line for a failed test, so that a change of a comment came out as
caught. Every result from then was thrown away; see MUTATIONS.md.

## Where zpkg is stricter than python-tuf

Refused by zpkg, taken by python-tuf 7.0.0: a name twice in one JSON object, one key under two ids, a key id that is not
the key's digest, `true` as a number, `spec_version` "1", and a stored file that no longer has the listed digest.
The other way round there was nothing.

## Not checked

- Zigix itself. The runs there are the author's; none was repeated. aarch64 was compiled, not run.
- `src/init.zig` and the Zigix half of `src/fetch.zig` beyond the slow server above and reading.
- `std.crypto`, `std.json` and `http_sentinel`, which are taken as they are.
- Real keys, hosting, and how an operator keeps either.
- Disks that report a failed flush and then forget it.

## Known limits

- The loader and `zpkg-init` cannot be rolled back.
- On Zigix a trial kernel that stops after the loader has handed over stays stopped until somebody restarts the
  machine, unless the kernel's guard for trials notices it: see README, "Not supported".
- A configuration file's mode is that of the first installation; an upgrade replaces its content only.
- The loader reads its state only when each slot is one piece on the disk, which is how zpkg writes it.
- A description, path or link target has no control character and none that breaks a line or changes the order in which
  text is read: U+0080 to U+009F, U+061C, U+200E, U+200F, U+2028 to U+202E, U+2066 to U+2069. Others that show nothing,
  U+200B for example, are taken.
- One package with a description that is refused stops installs and updates of all packages: the whole list is refused, and
  zpkg names the package and the field. In the database of what is installed it counts as damage, with the same words.
- A root is refused if its repository's name is not 1 to 256 characters of printable ASCII, or if a role has a key id that
  is not, or has a space. A machine that trusts such a root has to be set up anew.
