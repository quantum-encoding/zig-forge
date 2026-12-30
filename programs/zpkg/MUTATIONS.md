# Mutation tests

Each mutation breaks one rule in the source, runs the suites and records which tests turned red. One
that does not compile is a mistake in the list, not a catch. The list is `tools/mutations.txt`. Reproduce with:

```sh
tools/tuf-conformance.sh WORKDIR/conf     # once: fetches the suite
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig WORKDIR/mut WORKDIR/conf [mutation-id ...]
```

The suites that take seconds run first, as one program (`src/quick_tests.zig`; `QUICK=1` in the environment
stops there); then, for the TUF files, the conformance suite; then power cuts, random lives and 20,000 fuzz
rounds. A mutant stops at the first stage that catches it, so "tests red" is not every test that would.

Recorded 26 Dec 2026 with Zig 0.17.0-p2 on Linux, on `764bd882`: 322 mutations in one complete run over four machines, 321 red.
The one left is `check-comment`, which changes a comment and **has to survive**: else the tool sees red where nothing
is. A mutant may loop or ask for memory without end; each program gets 6 GiB and 15 minutes, and one that has to be
stopped counts as "unclear", not as caught.
`json-keys`, `json-keys-each`, `unhashed-limit`, `unhashed-fetcher` and `repo-keys` ran once more on `2e44012e`, where one of their
tests picks its keys faster: 5 red. No other test and nothing in the program differs.

228 are by zpkg's author and by who came after; 59 by its first auditor (`a-`); 19 came with that auditor's findings and
the second's (`b-`); 16 are the second auditor's own (`c-`). Those in `src/trial.zig` and `src/sound.zig` need Linux:
elsewhere their tests are skipped.

The 16 that came with the signer's own machine and the drafted root (`offline-*`, `root-*`, `digest-name`, `two-roles`,
`shared-identity`, `cosign-twice`) ran on 30 Dec 2026 on macOS with `QUICK=1`: 16 red. They are not in the table below.

## What the last round showed

Until then a printed line counted as a failed test, so some that were recorded as red had never been caught. With that
mended, 37 of 321 **survived** (31) or did not compile (6), besides `check-comment`. The code was right in every place; the tests were not good enough:

- **No power failed between a change and its flush.** `src/crashfs.zig` counted changes only, so what was changed last was
  always flushed before the cut, and most rules about flushing could be broken unseen. Flushes count now.
- **Each cut had the same luck.** What is lost is drawn at random, and it was drawn alike for every place of the cut.
- **`src/walk.zig` flushed more than is promised**: all names, where `syncAll` promises those in the folders it is given.
- **A full disk took all of a write or nothing.** It takes what there is room for now.
- The rest had no test of its own, among them two about deletion: `b-booted` (the running system's own packages, when its
  database is gone) and `b-ask-top` (another disk mounted below a leftover).

Four were taken out, since they change nothing. `b-above-good`, `b-above-booted` and `b-above-config`: those three have
been read as whole by then, and count for that. `left-short`: a file that is shorter is refused by the comparison after it
as well. `sound-magic` now breaks both checks for `/proc`; the second alone, of the file itself, only matters if something is
mounted inside `/proc`, and no test does that.

## The auditor's

Before `src/rule_tests.zig` was written, 40 of the 58 passed the suites that take seconds, or did not compile.
At least nine of those **survived** the conformance suite and everything after it as well: `a-keyid-twice`,
`a-threshold-zero`, `a-role-twice`, `a-role-top-level`, `a-paths-and-prefixes`, `a-timestamp-same-expired`,
`a-snapshot-own-copy`, `a-targets-own-copy` and `a-targets-own-expiry`. That run was stopped there, so for some of
the rest it is not known. The code was right in each place. The suites that take seconds now catch 35 of the 40;
the other five are about what is flushed, which only the simulated disks can tell. One of those five,
`a-state-unflushed`, **survived** the first complete run: no test let `gc` follow a flush that had failed. One in
`src/walk.zig` does. The rule is needed; without it `gc` can delete a plan that the state before still names.
`a-slot-name-unflushed` is the 59th, written with the code it breaks.

## The author's

These rounds were before the audit. The first had 79 mutations: 65 red, 2 that did not compile, and 12 that
**survived**. The code was right in all 12 places and nothing would have noticed if it had not been:

- `fast-forward`, `snapshot-version`, `targets-version`, `keyid`: the conformance suite passes without these
  checks. They have tests of their own (`src/client_tests.zig`).
- `target-length`: the digest refused the download as well. `target-limit` was added beside it.
- `json-depth`: nothing nested deeply enough.
- `link-behind-name`: no archive had a link that leaves the root through another link. One has now.
- `below-link`, `manifest-order`: the archives were refused, but by the filesystem, half unpacked. The
  test asks for the manifest's refusal.
- `ext4-links`, `ext4-bounds`, `boot-slot`: no file posed as a directory, none went on behind the end of the
  filesystem, and nobody looked whether the loader leaves the newest state alone.

The third ran all 83 on the code as it is: 81 red. `trial` no longer applied, because its line had been
reworded, and `loader-unseen` **survived**, because installs are refused earlier. It has a test with `remove`
and `rollback` now. After that the 14 of `src/client.zig` ran once more, all red; the other 69 were red already.
`read-only-link` came last, with the code it breaks; the then 15 of `src/client.zig` ran again with it, all red.

| mutation | file | result | tests red |
|---|---|---|---|
| `check-comment`: nothing but a comment is different: it has to survive | `src/client.zig` | SURVIVED | 0:  |
| `threshold`: one good signature is enough, whatever the threshold | `src/tuf.zig` | red | 2: one key under two ids does not meet a threshold of two; one key in two spellings of its PEM is one key |
| `one-key-two-ids`: a key listed under two ids counts twice | `src/tuf.zig` | red | 2: one key under two ids does not meet a threshold of two; one key in two spellings of its PEM is one key |
| `capital-hex`: a key spelt otherwise counts as another | `src/tuf.zig` | red | 2: one key under two ids does not meet a threshold of two; one key in two spellings of its PEM is one key |
| `two-signatures-one-id`: two signatures with one key id are accepted | `src/tuf.zig` | red | 1: conformance: test_duplicate_sig_keyids |
| `wrong-type`: metadata of another role is accepted | `src/tuf.zig` | red | 1: conformance: test_incorrect_metadata_type |
| `root-old-keys`: a new root need not be signed by the old one | `src/tuf.zig` | red | 3: conformance: test_root_rotation[1-of-1-key-rotation-fail-not-signed-with-old-key]; conformance: test_root_rotation[3-of-5-one-key-rotate-fails-not-signed-with-3-old-keys]; conformance: test_root_rotation[2-of-3-threshold-decr-to-1-of-3-fails-old-threshold-not-eached] |
| `root-own-keys`: a new root need not be signed by itself | `src/tuf.zig` | red | 3: conformance: test_root_rotation[1-of-1-key-rotation-fail-not-signed-with-new-key]; conformance: test_root_rotation[3-of-5-one-key-rotate-fails-not-signed-with-3-new-keys]; conformance: test_root_rotation[1-of-3-threshold-bump-to-2-of-3-fails-new-threshold-not-reached] |
| `root-version`: a new root may have any version | `src/tuf.zig` | red | 1: conformance: test_url_and_metadata_version_mismatch[root] |
| `root-expiry`: an expired root is trusted | `src/tuf.zig` | red | 1: spec 5.3.11 holds when the refresh that brought the new keys did not get to it |
| `fast-forward`: old timestamp and snapshot stay after their keys were replaced | `src/tuf.zig` | red | 3: a stolen snapshot key is replaced: the versions its thief ran up do not lock the machine out; spec 5.3.11 holds when the refresh that brought the new keys did not get to it; a key taken away and given back in later roots has been replaced all the same |
| `timestamp-rollback`: an older timestamp is accepted | `src/tuf.zig` | red | 1: conformance: test_new_timestamp_version_rollback |
| `timestamp-expiry`: an expired timestamp is accepted | `src/tuf.zig` | red | 1: a mirror that lies: altered package, other package, old metadata, expired metadata, clock set back |
| `snapshot-pinned-rollback`: a timestamp may name an older snapshot | `src/tuf.zig` | red | 2: conformance: test_snapshot_rollback[basic]; conformance: test_snapshot_rollback[with |
| `snapshot-check`: the snapshot need not have the digest the timestamp gives | `src/tuf.zig` | red | 2: spec_version is a version, and a listed length is the length; metadata without hashes in its parent is short, whatever the fetcher says |
| `snapshot-version`: the snapshot may have another version than the timestamp says | `src/tuf.zig` | red | 1: signed metadata whose versions disagree, or go back, is refused |
| `targets-rollback`: a snapshot may list an older targets file | `src/tuf.zig` | red | 1: signed metadata whose versions disagree, or go back, is refused |
| `targets-dropped`: a snapshot may drop a targets file it had | `src/tuf.zig` | red | 1: conformance: test_targets_role_removal |
| `snapshot-expiry`: an expired snapshot is accepted | `src/tuf.zig` | red | 1: conformance: test_snapshot_expired |
| `targets-check`: targets need not have the digest the snapshot gives | `src/tuf.zig` | red | 1: conformance: test_targets_hash_mismatch |
| `targets-version`: targets may have another version than the snapshot says | `src/tuf.zig` | red | 2: signed metadata whose versions disagree, or go back, is refused; stored metadata is used only when it is what is listed |
| `targets-expiry`: expired targets are accepted | `src/tuf.zig` | red | 1: conformance: test_targets_expired |
| `delegation-paths`: a delegated role may speak for any path | `src/tuf.zig` | red | 10: conformance: test_graph_traversal[two-level-ignores-all-branches-not-matching-paths]; conformance: test_graph_traversal[three-level-ignores-all-branches-not-matching-paths]; conformance: test_graph_traversal[two-roles-delegating-to-a-third-different-paths]; and 7 more |
| `terminating`: a terminating delegation does not end the search | `src/tuf.zig` | red | 2: conformance: test_graph_traversal[two-level-terminating-ignores-all-but-roles-descendants]; conformance: test_graph_traversal[three-level-terminating-ignores-all-but-roles-descendants] |
| `glob-slash`: a star matches slashes | `src/tuf.zig` | red | 1: path patterns agree with CPython's glob, the specification's examples among them |
| `glob-question`: a question mark matches a slash | `src/tuf.zig` | red | 2: path patterns agree with CPython's glob, the specification's examples among them; a question mark in a path pattern is one character, not one byte |
| `target-digest`: a download need not have the signed digest | `src/tuf.zig` | red | 2: a mirror that lies: altered package, other package, old metadata, expired metadata, clock set back; a package that is refused leaves nothing on the disk, however often it is offered |
| `target-length`: a download may be longer than signed | `src/tuf.zig` | red | 1: a download longer than signed is refused, by a fetcher with limits and by one without |
| `keyid`: a key id need not be the digest of its key | `src/keys.zig` | red | 1: one key under two ids does not meet a threshold of two |
| `signature`: any well-formed Ed25519 signature is good | `src/keys.zig` | red | 2: RFC 8032 section 7.1: public keys, signatures, verification; OpenSSL's signature over CPython's canonical JSON is accepted, and nothing altered is |
| `canonical-order`: canonical JSON keeps the keys in the order found | `src/json.zig` | red | 1: OpenSSL's signature over CPython's canonical JSON is accepted, and nothing altered is |
| `json-depth`: no bound on nesting | `src/json.zig` | red | 1: JSON nested deeper than the limit is refused |
| `leap-day`: every fourth year is a leap year | `src/time.zig` | red | 1: dates: the specification's example, and instants as POSIX date gives them |
| `path-dotdot`: a path may have .. in it | `src/tar.zig` | red | 1: CPython's hostile archives: each is refused, for its reason, and nothing lands outside |
| `path-empty-part`: a path may be absolute or have empty parts | `src/tar.zig` | red | 1: CPython's hostile archives: each is refused, for its reason, and nothing lands outside |
| `path-control`: a path may have control bytes and backslashes | `src/tar.zig` | red | 1: CPython's hostile archives: each is refused, for its reason, and nothing lands outside |
| `link-absolute`: a link may be absolute | `src/tar.zig` | red | 1: CPython's hostile archives: each is refused, for its reason, and nothing lands outside |
| `link-outside`: a link may climb above the root | `src/tar.zig` | red | 1: CPython's hostile archives: each is refused, for its reason, and nothing lands outside |
| `link-behind-name`: a link may climb behind a name | `src/tar.zig` | red | 1: CPython's hostile archives: each is refused, for its reason, and nothing lands outside |
| `tar-checksum`: the header's checksum is not looked at | `src/tar.zig` | red | 1: CPython's hostile archives: each is refused, for its reason, and nothing lands outside |
| `tar-magic`: any magic will do | `src/tar.zig` | red | 1: CPython's hostile archives: each is refused, for its reason, and nothing lands outside |
| `tar-devices`: device numbers are ignored | `src/tar.zig` | red | 1: CPython's hostile archives: each is refused, for its reason, and nothing lands outside |
| `tar-type`: unknown kinds of member are files | `src/tar.zig` | red | 1: CPython's hostile archives: each is refused, for its reason, and nothing lands outside |
| `tar-setuid`: set-user-ID passes | `src/tar.zig` | red | 1: CPython's hostile archives: each is refused, for its reason, and nothing lands outside |
| `tar-padding`: padding may hold anything | `src/tar.zig` | red | 1: CPython's hostile archives: each is refused, for its reason, and nothing lands outside |
| `tar-behind-nul`: bytes behind a name's end are ignored | `src/tar.zig` | red | 1: CPython's hostile archives: each is refused, for its reason, and nothing lands outside |
| `tar-trailing`: bytes after the end mark are ignored | `src/tar.zig` | red | 1: CPython's hostile archives: each is refused, for its reason, and nothing lands outside |
| `tar-split`: long paths are cut one part early | `src/tar.zig` | red | 1: GNU tar's archive unpacks to what CPython hashed, and building it again gives GNU tar's bytes |
| `content-digest`: a file's digest is not compared when unpacking | `src/package.zig` | red | 1: CPython's hostile archives: each is refused, for its reason, and nothing lands outside |
| `extra-member`: members behind the manifest's last are ignored | `src/package.zig` | red | 1: CPython's hostile archives: each is refused, for its reason, and nothing lands outside |
| `member-match`: a member may have another path or target than the manifest's | `src/package.zig` | red | 1: CPython's hostile archives: each is refused, for its reason, and nothing lands outside |
| `member-mode`: a member may have another mode | `src/package.zig` | red | 1: CPython's hostile archives: each is refused, for its reason, and nothing lands outside |
| `below-link`: a file may lie below a link or a file | `src/manifest.zig` | red | 1: CPython's hostile archives: each is refused, for its reason, and nothing lands outside |
| `manifest-order`: files may be listed twice and in any order | `src/manifest.zig` | red | 1: CPython's hostile archives: each is refused, for its reason, and nothing lands outside |
| `prerelease`: a pre-release is taken unasked | `src/version.zig` | red | 1: resolver: backtracks from the newest, says who asked, prefers what is there |
| `signed-info`: the archive's manifest may differ from the signed description | `src/client.zig` | red | 2: signed metadata and archive must describe the same package; a package that is refused leaves nothing on the disk, however often it is offered |
| `clock`: the clock may go back | `src/client.zig` | red | 1: a mirror that lies: altered package, other package, old metadata, expired metadata, clock set back |
| `conflict`: two packages may have one file | `src/client.zig` | red | 1: two packages with one file are refused; a shared directory is not |
| `config-edited`: an edited configuration file is overwritten | `src/client.zig` | red | 2: configuration a person changed is kept, with the new version beside it; the place beside an edited file is taken by a link: the link is not followed, nor in the way |
| `generation-sync`: a generation's directory of links is not flushed | `src/client.zig` | red | 6: after a change whose flush failed, /etc is not touched before the state is safe; gc after a flush that failed deletes nothing that the state before it needs; lives of 400 machines, with power cuts, full disks and failed writes; and 3 more |
| `generation-entry-sync`: a generation's entry is not flushed | `src/client.zig` | red | 6: after a change whose flush failed, /etc is not touched before the state is safe; lives of 400 machines, with power cuts, full disks and failed writes; power cut at every change: install; and 3 more |
| `store-sync`: a package's entry in the store is not flushed | `src/client.zig` | red | 4: after a change whose flush failed, /etc is not touched before the state is safe; lives of 400 machines, with power cuts, full disks and failed writes; power cut at every change: install; and 1 more |
| `plan-sync`: the plan's entry is not flushed | `src/client.zig` | red | 7: after a change whose flush failed, /etc is not touched before the state is safe; lives of 400 machines, with power cuts, full disks and failed writes; power cut at every change: activation of a trial; and 4 more |
| `unpack-sync`: unpacked files are not flushed | `src/package.zig` | red | 6: after a change whose flush failed, /etc is not touched before the state is safe; gc after a flush that failed deletes nothing that the state before it needs; lives of 400 machines, with power cuts, full disks and failed writes; and 3 more |
| `trial`: a system update takes effect at once | `src/client.zig` | red | 36: a system update waits for its boot, and stays once confirmed; the kernel hears of a confirmation that a power cut cannot undo, and of no other; a kernel that does not take the word leaves the update confirmed; and 33 more |
| `confirm-unbooted`: an update can be confirmed before it ran | `src/client.zig` | red | 2: a system update waits for its boot, and stays once confirmed; the kernel hears of a confirmation that a power cut cannot undo, and of no other |
| `tries`: tries are not counted | `src/state.zig` | red | 18: a system update that is never confirmed is given up after three boots; loader: three attempts at a trial, each written down first, then back for good; loader: one state file is enough, and the attempts are counted in it; and 15 more |
| `slot-digest`: a slot's digest is not looked at | `src/slots.zig` | red | 6: loader: a damaged kernel, a damaged state, a disk that does not take writes; loader: a state that may not have been the newest says so when it is written again; loader: whatever the state files, the kernels and the disk are like; and 3 more |
| `slot-newest`: the newest slot is overwritten | `src/slots.zig` | red | 1: one state file is enough, whichever it is, and the next change makes the other one again |
| `slot-sync`: a slot is not flushed | `src/slots.zig` | red | 2: the kernel hears of a confirmation that a power cut cannot undo, and of no other; a kernel that does not take the word leaves the update confirmed |
| `ext4-links`: a link is walked through as if it were a directory | `src/ext4.zig` | red | 1: ext4 and ext2 made by mke2fs: every file, its content and its blocks as debugfs has them |
| `ext4-bounds`: a block number beyond the disk is used | `src/ext4.zig` | red | 1: a file that goes on behind the end of the filesystem is not read, nor found for writing |
| `ext4-unwritten`: holes behind an extent are read as its next blocks | `src/ext4.zig` | red | 1: ext4 and ext2 made by mke2fs: every file, its content and its blocks as debugfs has them |
| `ext4-whole`: a file in pieces passes for one in one piece | `src/ext4.zig` | red | 1: ext4 and ext2 made by mke2fs: every file, its content and its blocks as debugfs has them |
| `boot-digest`: the kernel's digest is not looked at | `src/boot.zig` | red | 2: loader: a damaged kernel, a damaged state, a disk that does not take writes; loader: whatever the state files, the kernels and the disk are like |
| `boot-uncounted`: a trial starts although the attempt could not be written down | `src/boot.zig` | red | 4: loader: a damaged kernel, a damaged state, a disk that does not take writes; loader: a state file whose blocks are another file's is not written; loader: nothing is written to a filesystem marked as damaged; and 1 more |
| `boot-slot`: the loader overwrites the newest state | `src/boot.zig` | red | 2: loader: three attempts at a trial, each written down first, then back for good; loader: whatever the state files, the kernels and the disk are like |
| `boot-give-up`: a trial without tries is started again | `src/state.zig` | red | 5: a system update that is never confirmed is given up after three boots; loader: three attempts at a trial, each written down first, then back for good; loader: one state file is enough, and the attempts are counted in it; and 2 more |
| `target-limit`: the fetcher is not told the signed length | `src/tuf.zig` | red | 1: a download longer than signed is refused, by a fetcher with limits and by one without |
| `ext4-bounds-pointer`: the same, for the block pointers of ext2 | `src/ext4.zig` | red | 1: a file that goes on behind the end of the filesystem is not read, nor found for writing |
| `loader-unseen`: a system package goes in untried before the loader has read the state | `src/client.zig` | red | 1: nor is one taken away before the loader has read the state |
| `loader-unseen-late`: a system package is downloaded before it is refused | `src/client.zig` | red | 38: a system update waits for its boot, and stays once confirmed; the kernel hears of a confirmation that a power cut cannot undo, and of no other; a kernel that does not take the word leaves the update confirmed; and 35 more |
| `read-only-link`: a disk that cannot be written makes activation fail | `src/client.zig` | red | 1: on a read-only disk a generation is linked, and its configuration waits |
| `boot-one-lost`: one missing state file makes the loader ignore the other | `src/boot.zig` | red | 1: loader: one state file is enough, and the attempts are counted in it |
| `boot-one-left`: with one state file left, attempts are not counted | `src/boot.zig` | red | 6: loader: a damaged kernel, a damaged state, a disk that does not take writes; loader: one state file is enough, and the attempts are counted in it; loader: a state file whose blocks are another file's is not written; and 3 more |
| `boot-anywhere`: the loader writes the state where the inode points, whatever is there | `src/boot.zig` | red | 1: loader: a state file whose blocks are another file's is not written |
| `boot-other-version`: the loader overwrites a state of an unknown version | `src/boot.zig` | red | 2: loader: a newer state of an unknown version leaves the older one in force; loader: whatever the state files, the kernels and the disk are like |
| `boot-errors`: the loader writes to a filesystem marked as damaged | `src/boot.zig` | red | 2: loader: nothing is written to a filesystem marked as damaged; loader: whatever the state files, the kernels and the disk are like |
| `boot-errors-bit`: the wrong bit is taken for the mark of damage | `src/ext4.zig` | red | 2: loader: nothing is written to a filesystem marked as damaged; loader: whatever the state files, the kernels and the disk are like |
| `boot-unusable`: a kernel that cannot be started is started | `src/boot.zig` | red | 1: loader: a kernel that it cannot start counts as damaged, on trial or confirmed |
| `boot-back-unsaved`: going back from a damaged confirmed kernel is not written down | `src/boot.zig` | red | 2: loader: a damaged kernel, a damaged state, a disk that does not take writes; loader: a kernel that it cannot start counts as damaged, on trial or confirmed |
| `boot-unknown-newer`: a newer state of an unknown version hides the older one | `src/boot.zig` | red | 1: loader: a newer state of an unknown version leaves the older one in force |
| `boot-superseded`: the client is left with a newer state that the loader did not go by | `src/boot.zig` | red | 1: loader: a newer state of an unknown version leaves the older one in force |
| `one-state-file`: without the second state file the machine counts as not set up | `src/client.zig` | red | 2: one state file is enough, whichever it is, and the next change makes the other one again; a state file is made anew only when what a killed zpkg had deleted is gone for good |
| `half-set-up`: a setup that was cut off in its first write cannot be repeated | `src/client.zig` | red | 1: power cut at every change: init |
| `a-length-short`: metadata shorter than listed is accepted | `src/tuf.zig` | red | 1: spec_version is a version, and a listed length is the length |
| `a-spec-digits`: any text may follow the major version of the specification | `src/tuf.zig` | red | 1: spec_version is a version, and a listed length is the length |
| `a-keyid-twice`: a role may list one key id twice | `src/tuf.zig` | red | 1: a role lists each key once and needs at least one |
| `a-threshold-zero`: a threshold may be zero | `src/tuf.zig` | red | 1: a role lists each key once and needs at least one |
| `a-role-twice`: one role may be delegated to twice | `src/tuf.zig` | red | 1: a delegation has a name of its own and one kind of paths |
| `a-role-top-level`: a delegated role may bear the name of a top-level role | `src/tuf.zig` | red | 1: a delegation has a name of its own and one kind of paths |
| `a-paths-and-prefixes`: a delegation may have both kinds of paths, or none | `src/tuf.zig` | red | 1: a delegation has a name of its own and one kind of paths |
| `a-timestamp-same-expired`: the same timestamp again is taken though it has expired | `src/tuf.zig` | red | 1: stored metadata that is still the newest expires all the same |
| `a-snapshot-own-copy`: the stored snapshot need not be the one listed | `src/tuf.zig` | red | 1: stored metadata is used only when it is what is listed |
| `a-targets-own-copy`: the stored targets need not be the ones listed | `src/tuf.zig` | red | 1: stored metadata is used only when it is what is listed |
| `a-targets-own-version`: the stored targets may have another version than the one listed | `src/tuf.zig` | red | 1: stored metadata is used only when it is what is listed |
| `a-targets-own-expiry`: the stored targets may have expired | `src/tuf.zig` | red | 1: stored metadata that is still the newest expires all the same |
| `a-recovery-marker`: nothing remembers that step 5.3.11 is still to do | `src/tuf.zig` | red | 1: spec 5.3.11 holds when the refresh that brought the new keys did not get to it |
| `a-recovery-done`: step 5.3.11 is done again at each refresh | `src/tuf.zig` | red | 1: spec 5.3.11 holds when the refresh that brought the new keys did not get to it |
| `a-timestamp-signed`: a timestamp needs no signatures | `src/tuf.zig` | red | 1: timestamp, snapshot and targets count only when their role's key signed them |
| `a-snapshot-signed`: a snapshot needs no signatures | `src/tuf.zig` | red | 1: timestamp, snapshot and targets count only when their role's key signed them |
| `a-targets-signed`: targets need no signatures | `src/tuf.zig` | red | 1: timestamp, snapshot and targets count only when their role's key signed them |
| `a-sha512`: a listed SHA-512 is not compared | `src/tuf.zig` | red | 1: every digest listed must match, and one of a known kind must be listed |
| `a-no-hash`: hashes of unknown kinds only are as good as a match | `src/tuf.zig` | red | 1: every digest listed must match, and one of a known kind must be listed |
| `a-delegation-visits`: a search visits any number of roles | `src/tuf.zig` | red | 1: a search for a target ends after 32 delegated roles |
| `a-slot-name`: a long role name is a file name as it is | `src/tuf.zig` | red | 1: a role's name of any length fits a file name |
| `a-key-kind`: an elliptic curve key may say that it is something else | `src/keys.zig` | red | 1: an elliptic curve key says that it is one, and only Ed25519 counts for a package repository |
| `a-ed25519-only`: a package repository may use any scheme | `src/keys.zig` | red | 1: an elliptic curve key says that it is one, and only Ed25519 counts for a package repository |
| `a-dir-mode`: a directory may ask for any mode | `src/manifest.zig` | red | 1: a directory's mode is the one directories get |
| `a-config-size`: a configuration file may be larger than zpkg copies | `src/manifest.zig` | red | 1: a configuration file larger than zpkg copies is refused before anything is installed |
| `a-reserved`: a package may bring files of zpkg's own directory | `src/manifest.zig` | red | 1: a package brings nothing of zpkg's own, needs each other package once, and is of a size |
| `a-parent`: a file's directory need not be listed | `src/manifest.zig` | red | 1: CPython's hostile archives: each is refused, for its reason, and nothing lands outside |
| `a-depends-twice`: one package may be needed twice | `src/manifest.zig` | red | 1: a package brings nothing of zpkg's own, needs each other package once, and is of a size |
| `a-total`: the files together may be of any size | `src/manifest.zig` | red | 1: a package brings nothing of zpkg's own, needs each other package once, and is of a size |
| `a-utf8`: a path need not be UTF-8 | `src/tar.zig` | red | 1: CPython's hostile archives: each is refused, for its reason, and nothing lands outside |
| `a-header-end`: the last bytes of a header are not looked at | `src/tar.zig` | red | 1: CPython's hostile archives: each is refused, for its reason, and nothing lands outside |
| `a-second-zero`: one block of zeroes ends an archive | `src/tar.zig` | red | 1: CPython's hostile archives: each is refused, for its reason, and nothing lands outside |
| `a-dir-slash`: a directory's name need not end in a slash | `src/tar.zig` | red | 1: a directory's name in an archive ends in a slash |
| `a-dir-size`: a directory or link may have content | `src/tar.zig` | red | 1: CPython's hostile archives: each is refused, for its reason, and nothing lands outside |
| `a-slot-length`: a slot's length is believed | `src/slots.zig` | red | 1: lengths in a slot and in a state are not believed |
| `a-slot-dir-sync`: the first writing of a slot does not flush its directory | `src/slots.zig` | red | 2: lives of 400 machines, with power cuts, full disks and failed writes; what a slot was given lasts from then on, also in a file that had to be made |
| `a-manifest-digest`: the manifest in the store is believed | `src/client.zig` | red | 2: a manifest in the store is the one that was installed, and a file's mode is part of it; attack: an operation that fails each time does not leave a package each time |
| `a-plan-digest`: a plan is carried out whatever is in it | `src/client.zig` | red | 1: a plan for /etc is carried out only as it was committed |
| `a-skipped`: a configuration file that cannot be placed stops everything | `src/client.zig` | red | 1: /etc holds a file where a package has a directory: installed, said, and not stuck |
| `a-verify-mode`: verify does not compare modes | `src/client.zig` | red | 1: a manifest in the store is the one that was installed, and a file's mode is part of it |
| `a-verify-target`: verify does not compare where a generation's links lead | `src/client.zig` | red | 1: verify sees a program added to the running generation, and a link that only ends as it should |
| `a-verify-extra`: verify does not see what a generation has besides | `src/client.zig` | red | 1: verify sees a program added to the running generation, and a link that only ends as it should |
| `a-gc-booted`: gc forgets the generation that runs, and the one whose configuration is there | `src/client.zig` | red | 6: gc keeps the generation that runs when the state has gone back from it; gc frees a full disk on which the last operation's configuration is still due; an update given up half way through /etc is undone, with any room on the disk or none; and 3 more |
| `a-old-build`: a system package of an older build is no change of system | `src/client.zig` | red | 35: a system update waits for its boot, and stays once confirmed; the kernel hears of a confirmation that a power cut cannot undo, and of no other; a kernel that does not take the word leaves the update confirmed; and 32 more |
| `a-rollback-checked`: rollback to a generation whose files changed | `src/client.zig` | red | 1: rollback to an older generation wants its packages as they were installed |
| `a-resolver-steps`: the resolver goes on for as long as it takes | `src/resolve.zig` | red | 1: resolver: nothing gets older, and a search without end is given up |
| `a-resolver-older`: a package may be replaced by an older one | `src/resolve.zig` | red | 1: resolver: nothing gets older, and a search without end is given up |
| `a-kernel-size`: a kernel of any size is asked memory for | `src/boot.zig` | red | 1: loader: a kernel is as long as recorded, and no longer than a kernel may be |
| `a-kernel-inode-size`: a kernel file may have another size than recorded | `src/boot.zig` | red | 1: loader: a kernel is as long as recorded, and no longer than a kernel may be |
| `a-state-path`: a state's kernel path may be longer than its field | `src/state.zig` | red | 1: lengths in a slot and in a state are not believed |
| `a-slot-unflushed`: a slot is written though the newest may not be flushed | `src/slots.zig` | red | 1: the kernel hears of a confirmation that a power cut cannot undo, and of no other |
| `a-state-unflushed`: an operation builds on a state that may not be flushed | `src/client.zig` | red | 1: after a change whose flush failed, /etc is not touched before the state is safe |
| `a-config-gone`: a deletion that a run before this one did is not flushed | `src/client.zig` | red | 3: after a change whose flush failed, /etc is not touched before the state is safe; lives of 400 machines, with power cuts, full disks and failed writes; what is carried on with after an error is as safe as what had none |
| `a-config-dirs`: only the directory a configuration file is in is flushed | `src/client.zig` | red | 3: after a change whose flush failed, /etc is not touched before the state is safe; gc after a flush that failed deletes nothing that the state before it needs; what is carried on with after an error is as safe as what had none |
| `a-pattern-byte`: a question mark is one byte | `src/tuf.zig` | red | 1: a question mark in a path pattern is one character, not one byte |
| `a-owner`: an archive's owner and time are not looked at | `src/tar.zig` | red | 1: an archive's owner and time are numbers |
| `a-slot-name-unflushed`: the name of the newest slot is taken for flushed | `src/slots.zig` | red | 1: the kernel hears of a confirmation that a power cut cannot undo, and of no other |
| `trial-early`: the kernel hears of a confirmation before it is flushed | `src/client.zig` | red | 2: the kernel hears of a confirmation that a power cut cannot undo, and of no other; a kernel that does not take the word leaves the update confirmed |
| `trial-anyway`: the kernel hears of a confirmation that could not be saved | `src/client.zig` | red | 1: the kernel hears of a confirmation that a power cut cannot undo, and of no other |
| `trial-fatal`: a kernel that refuses makes the confirmation fail | `src/client.zig` | red | 1: a kernel that does not take the word leaves the update confirmed |
| `trial-untold`: the kernel is not told | `src/client.zig` | red | 2: the kernel hears of a confirmation that a power cut cannot undo, and of no other; a kernel that does not take the word leaves the update confirmed |
| `trial-link`: a link in the device's place is followed | `src/trial.zig` | red | 1: the trial device: a file, a link, a pipe and a directory in its place |
| `trial-kind`: a file or a pipe in the device's place is written to | `src/trial.zig` | red | 1: the trial device: a file, a link, a pipe and a directory in its place |
| `trial-major`: any device of that minor number is written to | `src/trial.zig` | red | 1: the trial device: another device in its place |
| `trial-minor`: any device of that major number is written to | `src/trial.zig` | red | 1: the trial device: another device in its place |
| `trial-none`: a kernel without the device is an error | `src/trial.zig` | red | 1: the trial device: the one with its number is written to, and none is no error |
| `trial-refused`: a device that refuses is not noticed | `src/trial.zig` | red | 1: the trial device: the one with its number is written to, and none is no error |
| `full-download`: a full disk is a failed download | `src/client.zig` | red | 1: a disk that is full is said to be, whatever was being written, and gc gets through |
| `full-download-end`: a disk that is full at the end of a download is not named | `src/client.zig` | red | 1: a disk that is full is said to be, whatever was being written, and gc gets through |
| `full-metadata`: a disk too full for metadata is not named | `src/client.zig` | red | 3: a disk that is full is said to be, whatever was being written, and gc gets through; whatever the last name on the disk was for, a change that fails leaves nothing behind, five times over; setting up on a full disk says so |
| `full-gc-generation`: gc forgets the generation that the plan leads to | `src/client.zig` | red | 1: a full disk's gc keeps what tells zpkg's own writing from a person's, also of an update given up since |
| `full-gc-plan`: gc deletes a plan that is due | `src/client.zig` | red | 5: gc frees a full disk on which the last operation's configuration is still due; an update given up half way through /etc is undone, with any room on the disk or none; a full disk does not keep an update from being dropped; until the restart it keeps its configuration; and 2 more |
| `full-gc-untold`: nobody hears that the configuration is still due | `src/client.zig` | red | 2: gc frees a full disk on which the last operation's configuration is still due; an update given up half way through /etc is undone, with any room on the disk or none |
| `free-asked-once`: the kernel is asked before the first deletion only | `src/client.zig` | red | 4: leftovers go, each flushed, and what can be gone back to stays; nothing goes unless the kernel says yes, and nothing more once it no longer does; the kernel is asked about each folder that a name goes from: another disk may be mounted there; and 1 more |
| `free-on-trial`: leftovers go during a trial | `src/client.zig` | red | 1: nothing goes during a trial |
| `free-old-broken`: a damaged generation of any age is a leftover | `src/client.zig` | red | 1: a generation that cannot be read is a leftover only if it is the newest of all |
| `number-failed`: a number that was given up is given again | `src/client.zig` | red | 1: a number that was given up is not given again where the state does not know the highest |
| `free-whole-above`: a damaged generation below a whole one that the state does not name is a leftover | `src/client.zig` | red | 1: a generation that cannot be read is a leftover only if it is the newest of all |
| `free-other-json`: a database that is JSON of another kind counts as half written | `src/client.zig` | red | 1: nothing goes while something is there that zpkg does not understand |
| `free-named`: what the state names need not be as it was committed | `src/client.zig` | red | 1: nothing goes while something is there that zpkg does not understand |
| `free-foreign-gen`: something else among the generations is passed over | `src/client.zig` | red | 2: nothing goes while something is there that zpkg does not understand; attack: names that are numbers in another spelling, and things of another kind, stay |
| `free-used`: packages of generations that can be gone back to are leftovers | `src/client.zig` | red | 16: on a disk that is not sound a change that fails deletes nothing; the next sound one frees it; leftovers go, each flushed, and what can be gone back to stays; a generation that cannot be read is a leftover only if it is the newest of all; and 13 more |
| `free-folder-link`: a folder that is a link is looked into | `src/client.zig` | red | 2: a folder that is a link is not looked into; attack: nothing goes where a folder or a database is a link or of another kind |
| `free-store-name`: a name in the store may lead elsewhere | `src/client.zig` | red | 1: no name leads out of the three folders, and no link is followed |
| `free-inner-name`: a name in a leftover may lead elsewhere | `src/client.zig` | red | 1: no name leads out of the three folders, and no link is followed |
| `free-dl-name`: whatever is among the downloads goes | `src/client.zig` | red | 2: no name leads out of the three folders, and no link is followed; attack: names that are numbers in another spelling, and things of another kind, stay |
| `free-follow`: a link in a leftover is followed | `src/client.zig` | red | 17: gc keeps the present and the previous generation, and nothing else; whatever the last name on the disk was for, a change that fails leaves nothing behind, five times over; on a disk that is not sound a change that fails deletes nothing; the next sound one frees it; and 14 more |
| `free-unflushed`: a deletion is not flushed | `src/client.zig` | red | 1: leftovers go, each flushed, and what can be gone back to stays |
| `free-go-on`: after a deletion that failed the next one is tried | `src/client.zig` | red | 3: nothing goes unless the kernel says yes, and nothing more once it no longer does; a deletion that fails is the last; where the kernel ends a deletion half way, what went does not come back once this run has written |
| `sound-word`: any word that begins like the right one will do | `src/sound.zig` | red | 1: the maps' word: one means yes, and it is read again each time |
| `sound-magic`: a file on any filesystem speaks for the kernel | `src/sound.zig` | red | 2: attack: where /proc is an empty folder it is not known that the kernel never says anything; the maps' word counts only from the kernel, and for one filesystem |
| `sound-own-device`: the file may be on the filesystem that it speaks of | `src/sound.zig` | red | 2: the maps' word counts only from the kernel, and for one filesystem; the maps' word is not found through links, nor in what is no file |
| `sound-link`: links are followed on the way to the file | `src/sound.zig` | red | 1: the maps' word is not found through links, nor in what is no file |
| `sound-other-device`: a second filesystem is asked about as well | `src/sound.zig` | red | 1: the maps' word counts only from the kernel, and for one filesystem |
| `free-missing`: a generation that lists a package which is not there counts as whole | `src/client.zig` | red | 1: a generation that lists a package which is not there keeps everything; one without packages does not |
| `free-number`: a new package may move into a folder that is there | `src/client.zig` | red | 3: a damaged new kernel is given up at once; rollback drops a waiting or running trial; half a leftover is never taken for a package's own, wherever the deletion was cut; attack: whichever file of the running generation is damaged, and how, the way is back, then forward |
| `b-dl-kind`: a folder among the downloads is a leftover | `src/client.zig` | red | 1: attack: names that are numbers in another spelling, and things of another kind, stay |
| `b-booted`: a damaged generation that runs, or whose configuration is there, does not stop it | `src/client.zig` | red | 1: where the running generation is gone from the disk nothing goes by itself: its packages may be in use |
| `b-spelling`: a number may begin with a zero | `src/client.zig` | red | 1: attack: names that are numbers in another spelling, and things of another kind, stay |
| `b-sign`: a number may have a sign or a line in it | `src/client.zig` | red | 1: attack: names that are numbers in another spelling, and things of another kind, stay |
| `b-gen-kind`: a generation that is no folder is passed over | `src/client.zig` | red | 1: attack: names that are numbers in another spelling, and things of another kind, stay |
| `b-store-kind`: a file in the store is a leftover | `src/client.zig` | red | 2: no name leads out of the three folders, and no link is followed; attack: names that are numbers in another spelling, and things of another kind, stay |
| `b-db-kind`: a database that is no file, or too long, is half written | `src/client.zig` | red | 1: attack: nothing goes where a folder or a database is a link or of another kind |
| `b-unreadable`: a database that cannot be opened is half written | `src/client.zig` | red | 1: a database that is there and cannot be opened is no leftover's |
| `b-top-folder`: zpkg's own folder may be a link | `src/client.zig` | red | 1: attack: nothing goes where a folder or a database is a link or of another kind |
| `b-gen-folder`: the folder of the generations may be a link | `src/client.zig` | red | 1: attack: nothing goes where a folder or a database is a link or of another kind |
| `b-count`: a deletion that stopped counts all | `src/client.zig` | red | 2: a deletion that fails is the last; where the kernel ends a deletion half way, what went does not come back once this run has written |
| `b-first-word`: the first question is not asked | `src/client.zig` | red | 3: leftovers go, each flushed, and what can be gone back to stays; nothing goes unless the kernel says yes, and nothing more once it no longer does; where the kernel ends a deletion half way, what went does not come back once this run has written |
| `b-proc-length`: what follows the word does not matter | `src/sound.zig` | red | 1: the maps' word: one means yes, and it is read again each time |
| `b-sound-regular`: what speaks for the kernel need not be a file | `src/sound.zig` | red | 1: the maps' word is not found through links, nor in what is no file |
| `b-above-failed`: failed does not count for the newest number | `src/client.zig` | red | 1: a generation that cannot be read is a leftover only if it is the newest of all |
| `b-plan-first`: leftovers go before the configuration that is due | `src/client.zig` | red | 1: configuration that was due is finished once, though the network then fails twice |
| `b-store-first`: packages go before the generations that list them | `src/client.zig` | red | 2: a deletion that fails is the last; where the kernel ends a deletion half way, what went does not come back once this run has written |
| `b-gc-skipped`: what found no place is named twice by gc | `src/client.zig` | red | 1: gc names a file that found no place once, though it tried twice |
| `b-ask-top`: the kernel is asked about zpkg's folder only | `src/client.zig` | red | 1: the kernel is asked about each folder that a name goes from: another disk may be mounted there |
| `free-unasked`: the kernel is not asked before each name | `src/client.zig` | red | 6: on a disk that is not sound a change that fails deletes nothing; the next sound one frees it; leftovers go, each flushed, and what can be gone back to stays; nothing goes unless the kernel says yes, and nothing more once it no longer does; and 3 more |
| `free-flush`: a deletion is not flushed | `src/client.zig` | red | 1: leftovers go, each flushed, and what can be gone back to stays |
| `free-linked`: the generation that programs are found in may go | `src/client.zig` | red | 1: a generation that cannot be read is a leftover only if it is the newest of all |
| `free-uncommitted`: a whole generation that was never committed stays | `src/client.zig` | red | 2: a generation that cannot be read is a leftover only if it is the newest of all; a generation written and not committed is a leftover, though it is whole |
| `free-full`: leftovers stay when there is no room for the configuration that is due | `src/client.zig` | red | 1: an update given up half way through /etc is undone, with any room on the disk or none |
| `free-db-last`: a generation's database goes before its links | `src/client.zig` | red | 2: attack: leftovers go by themselves after a gc that was cut off; a gc cut off anywhere leaves only whole generations and what goes by itself |
| `free-db-flush`: a generation's links are not flushed before its database goes | `src/client.zig` | red | 1: a gc cut off anywhere leaves only whole generations and what goes by itself |
| `gc-unasked`: gc deletes though the kernel does not call the disk sound | `src/client.zig` | red | 2: on a disk that is not sound a change that fails deletes nothing; the next sound one frees it; gc asks the kernel too, before each name, unless it never says anything or a person insists |
| `gc-silent`: gc refuses where no kernel ever says anything | `src/client.zig` | red | 24: gc keeps the present and the previous generation, and nothing else; a package that is refused leaves nothing on the disk, however often it is offered; gc keeps what a generation that cannot be read may need, and nothing goes if that is the current one; and 21 more |
| `gc-forced`: gc asks the kernel in spite of a person's decision | `src/client.zig` | red | 1: gc asks the kernel too, before each name, unless it never says anything or a person insists |
| `gc-full`: gc on a full disk stops at the configuration that is due | `src/client.zig` | red | 5: gc frees a full disk on which the last operation's configuration is still due; an update given up half way through /etc is undone, with any room on the disk or none; a start that cannot even write its plan leaves the configuration due, and says so; and 2 more |
| `gc-full-finish`: gc leaves the configuration for later though there is room again | `src/client.zig` | red | 5: gc frees a full disk on which the last operation's configuration is still due; an update given up half way through /etc is undone, with any room on the disk or none; a start that cannot even write its plan leaves the configuration due, and says so; and 2 more |
| `gc-unflushed`: gc on a full disk builds on a state that may not be flushed | `src/client.zig` | red | 1: gc deletes nothing when the state cannot be flushed for want of room |
| `due-forward`: a plan is finished though its generation was given up | `src/client.zig` | red | 5: gc undoes a plan whose generation was given up since; an update given up half way through /etc is undone, with any room on the disk or none; what a person changed while configuration was due is kept, elsewhere and for the same eyes; and 2 more |
| `due-config`: without a plan nothing is ever due | `src/client.zig` | red | 4: an update given up half way through /etc is undone, with any room on the disk or none; a start that cannot even write its plan leaves the configuration due, and says so; a full disk does not keep an update from being dropped; until the restart it keeps its configuration; and 1 more |
| `due-start`: a dropped update loses its configuration while it runs | `src/client.zig` | red | 1: a full disk does not keep an update from being dropped; until the restart it keeps its configuration |
| `due-config-of`: an undone plan counts as carried out | `src/client.zig` | red | 1: an undone plan counts as undone: nothing is put beside what has the place of a file |
| `due-link`: trouble with /etc keeps the machine from its programs | `src/client.zig` | red | 3: on a read-only disk a generation is linked, and its configuration waits; a generation is linked at boot even when its configuration cannot be put in place; an update given up half way through /etc is undone, with any room on the disk or none |
| `due-drop`: an update is dropped only when there is room for /etc | `src/client.zig` | red | 1: a full disk does not keep an update from being dropped; until the restart it keeps its configuration |
| `commit-before-plan`: the plan for /etc is not in the committed state | `src/client.zig` | red | 5: whatever the last name on the disk was for, a change that fails leaves nothing behind, five times over; gc frees a full disk on which the last operation's configuration is still due; configuration that was due is finished once, though the network then fails twice; and 2 more |
| `put-new-back`: half a new file stays on a full disk | `src/client.zig` | red | 2: an update given up half way through /etc is undone, with any room on the disk or none; where there is no room for a new file, no beginning of one stays, a power cut's neither |
| `put-end-first`: the end is not flushed before the beginning is written over | `src/client.zig` | red | 1: a file that one power cut left torn is still zpkg's own after another |
| `put-then-cut`: a file is cut shorter before its new beginning is flushed | `src/client.zig` | red | 1: a file that one power cut left torn is still zpkg's own after another |
| `config-sync`: configuration is not flushed before the plan is struck off | `src/client.zig` | red | 2: a person's version is there after a power cut too, once or not yet needed; a file that one power cut left torn is still zpkg's own after another |
| `save-not`: a person's version is written over | `src/client.zig` | red | 7: attack: an edit is a person's where only its middle differs, and where it is too long to be configuration; what a person changed while configuration was due is kept, elsewhere and for the same eyes; a person's version is there after a power cut too, once or not yet needed; and 4 more |
| `save-deleted`: a person's version is deleted | `src/client.zig` | red | 1: what a person changed while configuration was due is kept, elsewhere and for the same eyes |
| `save-again`: what was saved before a power cut is saved once more | `src/client.zig` | red | 1: a person's version is there after a power cut too, once or not yet needed |
| `save-number`: a run may save into the folder of an earlier one | `src/client.zig` | red | 2: what a person changed while configuration was due is kept, elsewhere and for the same eyes; a person's version is there after a power cut too, once or not yet needed |
| `save-open`: versions are saved where everybody may look | `src/client.zig` | red | 1: a person's version that cannot be saved is not replaced |
| `save-link`: versions are saved through a link | `src/client.zig` | red | 1: a person's version that cannot be saved is not replaced |
| `save-dir-mode`: the folder of saved versions is open to all | `src/client.zig` | red | 1: a person's version is there after a power cut too, once or not yet needed |
| `save-sub-mode`: a folder below it is open to all | `src/client.zig` | red | 1: what a person changed while configuration was due is kept, elsewhere and for the same eyes |
| `save-first-mode`: a copy is open to all until it has its mode | `src/client.zig` | red | 6: attack: whichever file of the running generation is damaged, and how, the way is back, then forward; attack: an edit is a person's where only its middle differs, and where it is too long to be configuration; what a person changed while configuration was due is kept, elsewhere and for the same eyes; and 3 more |
| `save-own`: a copy does not get owner and mode | `src/client.zig` | red | 1: what a person changed while configuration was due is kept, elsewhere and for the same eyes |
| `save-flush`: a copy is not flushed before the file is replaced | `src/client.zig` | red | 1: a person's version is there after a power cut too, once or not yet needed |
| `save-name-flush`: a copy's name is not flushed | `src/client.zig` | red | 1: a person's version is there after a power cut too, once or not yet needed |
| `save-dirs-flush`: the folders above a copy are not flushed | `src/client.zig` | red | 1: a person's version is there after a power cut too, once or not yet needed |
| `save-failed`: a file is replaced though its version could not be saved | `src/client.zig` | red | 1: a person's version that cannot be saved is not replaced |
| `made-taken`: a failed operation leaves what it made | `src/client.zig` | red | 5: a package that is refused leaves nothing on the disk, however often it is offered; a disk that is full is said to be, whatever was being written, and gc gets through; whatever the last name on the disk was for, a change that fails leaves nothing behind, five times over; and 2 more |
| `made-unasked`: what a failed operation made goes though the disk is not sound | `src/client.zig` | red | 1: on a disk that is not sound a change that fails deletes nothing; the next sound one frees it |
| `made-committed`: a commit that fails takes back what the state may name | `src/client.zig` | red | 4: after a change whose flush failed, /etc is not touched before the state is safe; gc after a flush that failed deletes nothing that the state before it needs; lives of 400 machines, with power cuts, full disks and failed writes; and 1 more |
| `made-gen`: a failed operation leaves its generation | `src/client.zig` | red | 2: whatever the last name on the disk was for, a change that fails leaves nothing behind, five times over; attack: an operation that a full disk ends before the commit takes back all it wrote |
| `made-plan`: a failed operation leaves its plan | `src/client.zig` | red | 1: a start that cannot even write its plan leaves the configuration due, and says so |
| `a-refused-dl`: a refused download stays | `src/client.zig` | red | 3: a package that is refused leaves nothing on the disk, however often it is offered; a disk that is full is said to be, whatever was being written, and gc gets through; whatever the last name on the disk was for, a change that fails leaves nothing behind, five times over |
| `a-refused-store`: what was unpacked of a package stays when the operation fails | `src/client.zig` | red | 4: a package that is refused leaves nothing on the disk, however often it is offered; a disk that is full is said to be, whatever was being written, and gc gets through; whatever the last name on the disk was for, a change that fails leaves nothing behind, five times over; and 1 more |
| `dl-flush`: the end of a download is not flushed | `src/client.zig` | red | 1: a package that is gone from the downloads does not come back |
| `back-unread`: nobody can go back from a damaged database | `src/client.zig` | red | 7: attack: with the running generation's database damaged, the whole one before it can be gone back to; attack: whichever file of the running generation is damaged, and how, the way is back, then forward; attack: after going back from a damaged database a full disk can still be freed; and 4 more |
| `back-unknown-system`: a running system that cannot be read counts as the same | `src/client.zig` | red | 3: attack: while a system that cannot be read still runs, any change waits for the restart; a generation whose database is damaged can be gone back from, wherever it had come to; going back from a damaged database leaves nothing that gc cannot judge, while the damaged one still runs too |
| `back-config`: without the old database there is no plan | `src/client.zig` | red | 6: attack: with the running generation's database damaged, the whole one before it can be gone back to; attack: whichever file of the running generation is damaged, and how, the way is back, then forward; attack: after going back from a damaged database a full disk can still be freed; and 3 more |
| `back-settle`: a damaged generation's configuration has to be finished first | `src/client.zig` | red | 1: a generation whose database is damaged can be gone back from, wherever it had come to |
| `back-said`: it is not said that the old database could not be read | `src/client.zig` | red | 2: a generation whose database is damaged can be gone back from, wherever it had come to; a machine whose loader never wrote anything can be gone back on from a damaged database |
| `high-given`: a number may be given again | `src/client.zig` | red | 3: attack: leftovers go by themselves although gc has made a number free that was given up; no number is given twice, though gc has deleted the generation that had it; a number that was given up is not given again where the state does not know the highest |
| `high-recount`: the highest number is not counted anew after damage | `src/client.zig` | red | 1: attack: after a damaged state file a rollback forgets no generation that may have been committed |
| `high-kept`: the highest number goes down again | `src/client.zig` | red | 1: lives of 400 machines, with power cuts, full disks and failed writes |
| `high-sure`: the highest number stays uncertain for ever | `src/client.zig` | red | 1: one state file is enough, whichever it is, and the next change makes the other one again |
| `high-alone`: one state file alone is taken for the newest | `src/client.zig` | red | 3: one state file is enough, whichever it is, and the next change makes the other one again; attack: after a damaged state file a rollback forgets no generation that may have been committed; a generation written and not committed is a leftover, though it is whole |
| `high-slots`: that only one state file can be read is not said | `src/slots.zig` | red | 3: one state file is enough, whichever it is, and the next change makes the other one again; attack: after a damaged state file a rollback forgets no generation that may have been committed; a generation written and not committed is a leftover, though it is whole |
| `high-loader`: the loader takes one state file alone for the newest | `src/boot.zig` | red | 1: loader: a state that may not have been the newest says so when it is written again |
| `high-unknown`: an unknown highest number counts as none | `src/state.zig` | red | 3: a generation that cannot be read is a leftover only if it is the newest of all; old and new programs in turn: no committed generation is ever a leftover; a generation written and not committed is a leftover, though it is whole |
| `high-uncertain`: an uncertain highest number counts | `src/state.zig` | red | 1: a generation written and not committed is a leftover, though it is whole |
| `gone-config`: something damaged that is needed later is found after writing | `src/client.zig` | red | 1: attack: an operation that fails each time does not leave a package each time |
| `sound-silent`: a kernel that has the folder and not the word counts as silent | `src/sound.zig` | red | 1: the maps' word is not found through links, nor in what is no file |
| `flush-first`: what a killed zpkg deleted is not flushed before the next one writes | `src/client.zig` | red | 3: where the kernel ends a deletion half way, what went does not come back once this run has written; what a killed zpkg had deleted does not come back once the next one has written anything; a state file is made anew only when what a killed zpkg had deleted is gone for good |
| `flush-refresh`: the metadata is written before that | `src/client.zig` | red | 2: where the kernel ends a deletion half way, what went does not come back once this run has written; what a killed zpkg had deleted does not come back once the next one has written anything |
| `flush-settle`: remove and rollback write before that | `src/client.zig` | red | 1: what a killed zpkg had deleted does not come back once the next one has written anything |
| `flush-configure`: the start of the machine writes before that | `src/client.zig` | red | 1: what a killed zpkg had deleted does not come back once the next one has written anything |
| `flush-state`: a state file is made anew before that | `src/client.zig` | red | 1: a state file is made anew only when what a killed zpkg had deleted is gone for good |
| `flush-own`: what this run deleted counts as flushed | `src/client.zig` | red | 1: where the kernel ends a deletion half way, what went does not come back once this run has written |
| `back-good`: the damaged generation becomes the one to go back to | `src/client.zig` | red | 2: attack: while a system that cannot be read still runs, any change waits for the restart; going back from a damaged database leaves nothing that gc cannot judge, while the damaged one still runs too |
| `back-failed`: the damaged generation is not marked | `src/client.zig` | red | 1: going back from a damaged database leaves nothing that gc cannot judge, while the damaged one still runs too |
| `back-trial`: a trial has nothing else to fall back on | `src/client.zig` | red | 2: attack: while a system that cannot be read still runs, any change waits for the restart; going back from a damaged database leaves nothing that gc cannot judge, while the damaged one still runs too |
| `back-etc`: the configuration of a damaged generation goes while it runs | `src/client.zig` | red | 1: going back from a damaged database leaves nothing that gc cannot judge, while the damaged one still runs too |
| `gc-unread`: gc stops at a generation before that cannot be read | `src/client.zig` | red | 4: gc keeps what a generation that cannot be read may need, and nothing goes if that is the current one; going back from a damaged database leaves nothing that gc cannot judge, while the damaged one still runs too; gc without a readable generation before it frees what no link of that one leads to; and 1 more |
| `gc-unread-said`: nobody hears of a generation that gc could not read | `src/client.zig` | red | 3: gc keeps what a generation that cannot be read may need, and nothing goes if that is the current one; going back from a damaged database leaves nothing that gc cannot judge, while the damaged one still runs too; gc keeps the kernel to fall back on, though nothing else says that it is needed |
| `gc-unread-links`: gc deletes the packages of a generation that it cannot read | `src/client.zig` | red | 1: gc without a readable generation before it frees what no link of that one leads to |
| `gc-unread-kept`: links do not count for what such a generation needs | `src/client.zig` | red | 2: gc keeps what a generation that cannot be read may need, and nothing goes if that is the current one; gc without a readable generation before it frees what no link of that one leads to |
| `gc-unread-kernel`: the kernel that the loader falls back on goes | `src/client.zig` | red | 1: gc keeps the kernel to fall back on, though nothing else says that it is needed |
| `sound-empty`: an empty /proc counts as a kernel that says nothing | `src/sound.zig` | red | 1: attack: where /proc is an empty folder it is not known that the kernel never says anything |
| `back-loaderless`: without a loader nobody can go back from a damaged database | `src/client.zig` | red | 1: a machine whose loader never wrote anything can be gone back on from a damaged database |
| `back-booted`: a running system that cannot be read counts as the current one | `src/client.zig` | red | 2: attack: while a system that cannot be read still runs, any change waits for the restart; going back from a damaged database leaves nothing that gc cannot judge, while the damaged one still runs too |
| `put-back`: a file stays half longer on a full disk | `src/client.zig` | red | 1: what a power cut leaves of zpkg's own writing is not taken for a person's |
| `put-back-length`: what a power cut left longer stays so on a full disk | `src/client.zig` | red | 1: a file that one power cut left torn is still zpkg's own after another |
| `put-back-nothing`: the beginning of a new file stays on a full disk | `src/client.zig` | red | 1: where there is no room for a new file, no beginning of one stays, a power cut's neither |
| `left-zeros`: zeros that were not flushed count as a person's | `src/client.zig` | red | 3: what a power cut leaves of zpkg's own writing is not taken for a person's; a file that one power cut left torn is still zpkg's own after another; where there is no room for a new file, no beginning of one stays, a power cut's neither |
| `left-torn`: a file with a hole at its end counts as whole | `src/client.zig` | red | 3: what a power cut leaves of zpkg's own writing is not taken for a person's; a file that one power cut left torn is still zpkg's own after another; where there is no room for a new file, no beginning of one stays, a power cut's neither |
| `left-begin`: zeros at the beginning count as unflushed too | `src/client.zig` | red | 2: what a power cut leaves of zpkg's own writing is not taken for a person's; a file that one power cut left torn is still zpkg's own after another |
| `left-fresh`: what is left of a new file is never known | `src/client.zig` | red | 3: an update given up half way through /etc is undone, with any room on the disk or none; what a power cut leaves of zpkg's own writing is not taken for a person's; a file that one power cut left torn is still zpkg's own after another |
| `left-sector`: one sector of zpkg's makes all of it zpkg's | `src/client.zig` | red | 2: what a power cut leaves of zpkg's own writing is not taken for a person's; a file that one power cut left torn is still zpkg's own after another |
| `left-big`: a file too large for zpkg counts as zpkg's | `src/client.zig` | red | 1: attack: an edit is a person's where only its middle differs, and where it is too long to be configuration |
| `back-running-said`: it is not said that the running system's database cannot be read | `src/client.zig` | red | 1: going back from a damaged database leaves nothing that gc cannot judge, while the damaged one still runs too |
| `left-same`: half of a version written over one of the same length counts as a person's | `src/client.zig` | red | 3: attack: a version cut off half way over another one of the same length is not a person's; a file that one power cut left torn is still zpkg's own after another; a full disk's gc keeps what tells zpkg's own writing from a person's, also of an update given up since |
| `c-left-equal`: what is there already does not count as known | `src/client.zig` | red | 4: an update given up half way through /etc is undone, with any room on the disk or none; a file that one power cut left torn is still zpkg's own after another; a full disk's gc keeps what tells zpkg's own writing from a person's, also of an update given up since; and 1 more |
| `c-left-big`: a file too long to read counts as known | `src/client.zig` | red | 1: attack: an edit is a person's where only its middle differs, and where it is too long to be configuration |
| `c-switch-highest`: an unsure highest number is trusted | `src/client.zig` | red | 1: attack: after a damaged state file a rollback forgets no generation that may have been committed |
| `c-empty-gen`: an empty generation folder is like any other | `src/client.zig` | red | 2: attack: leftovers go by themselves after a gc that was cut off; a gc cut off anywhere leaves only whole generations and what goes by itself |
| `c-highest-stays`: a commit does not raise the highest number | `src/client.zig` | red | 14: one state file is enough, whichever it is, and the next change makes the other one again; leftovers go, each flushed, and what can be gone back to stays; a generation that cannot be read is a leftover only if it is the newest of all; and 11 more |
| `c-save-half`: half a copy stays when it cannot be finished | `src/client.zig` | red | 1: of a person's version there is a whole copy or none, whatever room there is |
| `c-back-each`: what cannot be taken back does not stop the rest | `src/client.zig` | red | 1: on a disk that is not sound a change that fails deletes nothing; the next sound one frees it |
| `c-left-sector`: parts of two versions are told apart by the byte | `src/client.zig` | red | 1: what a power cut leaves of zpkg's own writing is not taken for a person's |
| `c-left-whole`: what is torn counts as whole | `src/client.zig` | red | 3: what a power cut leaves of zpkg's own writing is not taken for a person's; a file that one power cut left torn is still zpkg's own after another; where there is no room for a new file, no beginning of one stays, a power cut's neither |
| `c-left-begun`: a torn end counts as zpkg's behind any beginning | `src/client.zig` | red | 1: what a power cut leaves of zpkg's own writing is not taken for a person's |
| `c-left-zeros`: zeros behind the old content are a person's | `src/client.zig` | red | 3: what a power cut leaves of zpkg's own writing is not taken for a person's; a file that one power cut left torn is still zpkg's own after another; where there is no room for a new file, no beginning of one stays, a power cut's neither |
| `c-rollback-error`: trouble with /etc never stops a rollback | `src/client.zig` | red | 1: a rollback stops where the configuration cannot be put in order, if its database can be read |
| `c-due-running`: a running generation that cannot be read does not make anything wait | `src/client.zig` | red | 1: going back from a damaged database leaves nothing that gc cannot judge, while the damaged one still runs too |
| `c-switch-running`: a running system that cannot be read counts as the same | `src/client.zig` | red | 3: attack: while a system that cannot be read still runs, any change waits for the restart; a generation whose database is damaged can be gone back from, wherever it had come to; going back from a damaged database leaves nothing that gc cannot judge, while the damaged one still runs too |
| `c-keep-links`: gc does not ask the links of a generation it cannot read | `src/client.zig` | red | 1: gc without a readable generation before it frees what no link of that one leads to |
| `c-keep-up`: a link is only followed one step up | `src/client.zig` | red | 1: gc without a readable generation before it frees what no link of that one leads to |
| `json-keys`: an object may have any number of keys | `src/json.zig` | red | 1: keys that crowd a few places in the map are few enough, or refused before they get there |
| `json-keys-each`: the keys of all objects at one depth are counted together | `src/json.zig` | red | 2: keys that crowd a few places in the map are few enough, or refused before they get there; no repository is signed that names more packages than a client reads |
| `unhashed-limit`: metadata without hashes in its parent may be as long as any | `src/tuf.zig` | red | 1: metadata without hashes in its parent is short, whatever the fetcher says |
| `unhashed-fetcher`: the fetcher is believed about its length | `src/tuf.zig` | red | 1: metadata without hashes in its parent is short, whatever the fetcher says |
| `repo-keys`: a repository is signed that no client can read | `src/repo.zig` | red | 1: no repository is signed that names more packages than a client reads |
