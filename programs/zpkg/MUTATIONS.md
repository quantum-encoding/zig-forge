# Mutation tests

Each mutation breaks one rule in the source, runs the suites and records which tests turned red. One
that does not compile is a mistake in the list, not a catch. The list is `tools/mutations.txt`. Reproduce with:

```sh
tools/tuf-conformance.sh WORKDIR/conf     # once: fetches the suite
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig WORKDIR/mut WORKDIR/conf [mutation-id ...]
```

The anchor, client and loader tests run first; then, for the TUF files, the conformance suite; then power
cuts and 20,000 fuzz rounds. A mutant stops at the first stage that catches it, so "tests red" is not
every test that would.

Recorded 25 Dec 2026 with Zig 0.17.0-p2: 96 mutations, 96 red. The 17 on the loader and
the state files were run again after the last change to those; the others before it.

That is the state after three rounds. The first had 79 mutations: 65 red, 2 that did not compile, and 12 that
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
| `threshold`: one good signature is enough, whatever the threshold | `src/tuf.zig` | red | 1: one key under two ids does not meet a threshold of two |
| `one-key-two-ids`: a key listed under two ids counts twice | `src/tuf.zig` | red | 1: one key under two ids does not meet a threshold of two |
| `capital-hex`: a key written in capitals counts as another | `src/tuf.zig` | red | 1: one key under two ids does not meet a threshold of two |
| `two-signatures-one-id`: two signatures with one key id are accepted | `src/tuf.zig` | red | 1: conformance: test_duplicate_sig_keyids |
| `wrong-type`: metadata of another role is accepted | `src/tuf.zig` | red | 1: conformance: test_incorrect_metadata_type |
| `root-old-keys`: a new root need not be signed by the old one | `src/tuf.zig` | red | 3: conformance: test_root_rotation[1-of-1-key-rotation-fail-not-signed-with-old-key]; conformance: test_root_rotation[3-of-5-one-key-rotate-fails-not-signed-with-3-old-keys]; conformance: test_root_rotation[2-of-3-threshold-decr-to-1-of-3-fails-old-threshold-not-eached] |
| `root-own-keys`: a new root need not be signed by itself | `src/tuf.zig` | red | 3: conformance: test_root_rotation[1-of-1-key-rotation-fail-not-signed-with-new-key]; conformance: test_root_rotation[3-of-5-one-key-rotate-fails-not-signed-with-3-new-keys]; conformance: test_root_rotation[1-of-3-threshold-bump-to-2-of-3-fails-new-threshold-not-reached] |
| `root-version`: a new root may have any version | `src/tuf.zig` | red | 1: conformance: test_url_and_metadata_version_mismatch[root] |
| `root-expiry`: an expired root is trusted | `src/tuf.zig` | red | 2: conformance: test_faketime; conformance: test_root_expired |
| `fast-forward`: old timestamp and snapshot stay after their keys were replaced | `src/tuf.zig` | red | 1: a stolen snapshot key is replaced: the versions its thief ran up do not lock the machine out |
| `timestamp-rollback`: an older timestamp is accepted | `src/tuf.zig` | red | 1: conformance: test_new_timestamp_version_rollback |
| `timestamp-expiry`: an expired timestamp is accepted | `src/tuf.zig` | red | 1: a mirror that lies: altered package, other package, old metadata, expired metadata, clock set back |
| `snapshot-pinned-rollback`: a timestamp may name an older snapshot | `src/tuf.zig` | red | 2: conformance: test_snapshot_rollback[basic]; conformance: test_snapshot_rollback[with |
| `snapshot-check`: the snapshot need not have the digest the timestamp gives | `src/tuf.zig` | red | 1: conformance: test_snapshot_hash_mismatch |
| `snapshot-version`: the snapshot may have another version than the timestamp says | `src/tuf.zig` | red | 1: signed metadata whose versions disagree, or go back, is refused |
| `targets-rollback`: a snapshot may list an older targets file | `src/tuf.zig` | red | 1: signed metadata whose versions disagree, or go back, is refused |
| `targets-dropped`: a snapshot may drop a targets file it had | `src/tuf.zig` | red | 1: conformance: test_targets_role_removal |
| `snapshot-expiry`: an expired snapshot is accepted | `src/tuf.zig` | red | 1: conformance: test_snapshot_expired |
| `targets-check`: targets need not have the digest the snapshot gives | `src/tuf.zig` | red | 1: conformance: test_targets_hash_mismatch |
| `targets-version`: targets may have another version than the snapshot says | `src/tuf.zig` | red | 1: signed metadata whose versions disagree, or go back, is refused |
| `targets-expiry`: expired targets are accepted | `src/tuf.zig` | red | 1: conformance: test_targets_expired |
| `delegation-paths`: a delegated role may speak for any path | `src/tuf.zig` | red | 10: conformance: test_graph_traversal[two-level-ignores-all-branches-not-matching-paths]; conformance: test_graph_traversal[three-level-ignores-all-branches-not-matching-paths]; conformance: test_graph_traversal[two-roles-delegating-to-a-third-different-paths]; and 7 more |
| `terminating`: a terminating delegation does not end the search | `src/tuf.zig` | red | 2: conformance: test_graph_traversal[two-level-terminating-ignores-all-but-roles-descendants]; conformance: test_graph_traversal[three-level-terminating-ignores-all-but-roles-descendants] |
| `glob-slash`: a star matches slashes | `src/tuf.zig` | red | 1: path patterns agree with CPython's glob, the specification's examples among them |
| `glob-question`: a question mark matches a slash | `src/tuf.zig` | red | 1: path patterns agree with CPython's glob, the specification's examples among them |
| `target-digest`: a download need not have the signed digest | `src/tuf.zig` | red | 1: a mirror that lies: altered package, other package, old metadata, expired metadata, clock set back |
| `target-length`: a download may be longer than signed | `src/tuf.zig` | red | 1: a download longer than signed is refused, by a fetcher with limits and by one without |
| `keyid`: a key id need not be the digest of its key | `src/keys.zig` | red | 1: one key under two ids does not meet a threshold of two |
| `signature`: any well-formed Ed25519 signature is good | `src/keys.zig` | red | 2: OpenSSL's signature over CPython's canonical JSON is accepted, and nothing altered is; RFC 8032 section 7.1: public keys, signatures, verification |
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
| `signed-info`: the archive's manifest may differ from the signed description | `src/client.zig` | red | 1: signed metadata and archive must describe the same package |
| `clock`: the clock may go back | `src/client.zig` | red | 1: a mirror that lies: altered package, other package, old metadata, expired metadata, clock set back |
| `conflict`: two packages may have one file | `src/client.zig` | red | 1: two packages with one file are refused; a shared directory is not |
| `config-edited`: an edited configuration file is overwritten | `src/client.zig` | red | 1: configuration a person changed is kept, with the new version beside it |
| `commit-before-plan`: the plan for /etc is not in the committed state | `src/client.zig` | red | 2: power cut at every change: install; power cut at every change: rollback |
| `generation-sync`: a generation's directory of links is not flushed | `src/client.zig` | red | 2: power cut at every change: install; power cut at every change: upgrade |
| `generation-entry-sync`: a generation's entry is not flushed | `src/client.zig` | red | 5: power cut at every change: init; power cut at every change: install; power cut at every change: remove; and 2 more |
| `store-sync`: a package's entry in the store is not flushed | `src/client.zig` | red | 2: power cut at every change: install; power cut at every change: upgrade |
| `plan-sync`: the plan's entry is not flushed | `src/client.zig` | red | 5: power cut at every change: activation of a trial; power cut at every change: install; power cut at every change: remove; and 2 more |
| `config-sync`: configuration is not flushed before the plan is struck off | `src/client.zig` | red | 4: power cut at every change: activation of a trial; power cut at every change: install; power cut at every change: rollback; and 1 more |
| `unpack-sync`: unpacked files are not flushed | `src/package.zig` | red | 2: power cut at every change: install; power cut at every change: upgrade |
| `trial`: a system update takes effect at once | `src/client.zig` | red | 5: a damaged new kernel is given up at once; rollback drops a waiting or running trial; a system update that is never confirmed is given up after three boots; a system update waits for its boot, and stays once confirmed; and 2 more |
| `confirm-unbooted`: an update can be confirmed before it ran | `src/client.zig` | red | 1: a system update waits for its boot, and stays once confirmed |
| `tries`: tries are not counted | `src/state.zig` | red | 4: a system update that is never confirmed is given up after three boots; loader: a state file whose blocks are another file's is not written; loader: one state file is enough, and the attempts are counted in it; and 1 more |
| `slot-digest`: a slot's digest is not looked at | `src/slots.zig` | red | 1: loader: a damaged kernel, a damaged state, a disk that does not take writes |
| `slot-newest`: the newest slot is overwritten | `src/slots.zig` | red | 1: power cut at every change: init |
| `slot-sync`: a slot is not flushed | `src/slots.zig` | red | 8: power cut at every change: confirm; power cut at every change: init; power cut at every change: install; and 5 more |
| `ext4-links`: a link is walked through as if it were a directory | `src/ext4.zig` | red | 1: ext4 and ext2 made by mke2fs: every file, its content and its blocks as debugfs has them |
| `ext4-bounds`: a block number beyond the disk is used | `src/ext4.zig` | red | 1: a file that goes on behind the end of the filesystem is not read, nor found for writing |
| `ext4-unwritten`: holes behind an extent are read as its next blocks | `src/ext4.zig` | red | 1: ext4 and ext2 made by mke2fs: every file, its content and its blocks as debugfs has them |
| `ext4-whole`: a file in pieces passes for one in one piece | `src/ext4.zig` | red | 1: ext4 and ext2 made by mke2fs: every file, its content and its blocks as debugfs has them |
| `boot-digest`: the kernel's digest is not looked at | `src/boot.zig` | red | 1: loader: a damaged kernel, a damaged state, a disk that does not take writes |
| `boot-uncounted`: a trial starts although the attempt could not be written down | `src/boot.zig` | red | 3: loader: a damaged kernel, a damaged state, a disk that does not take writes; loader: a state file whose blocks are another file's is not written; loader: nothing is written to a filesystem marked as damaged |
| `boot-slot`: the loader overwrites the newest state | `src/boot.zig` | red | 1: loader: three attempts at a trial, each written down first, then back for good |
| `boot-give-up`: a trial without tries is started again | `src/state.zig` | red | 4: a system update that is never confirmed is given up after three boots; loader: a state file whose blocks are another file's is not written; loader: one state file is enough, and the attempts are counted in it; and 1 more |
| `target-limit`: the fetcher is not told the signed length | `src/tuf.zig` | red | 1: a download longer than signed is refused, by a fetcher with limits and by one without |
| `ext4-bounds-pointer`: the same, for the block pointers of ext2 | `src/ext4.zig` | red | 1: a file that goes on behind the end of the filesystem is not read, nor found for writing |
| `loader-unseen`: a system package goes in untried before the loader has read the state | `src/client.zig` | red | 1: nor is one taken away before the loader has read the state |
| `loader-unseen-late`: a system package is downloaded before it is refused | `src/client.zig` | red | 6: a damaged new kernel is given up at once; rollback drops a waiting or running trial; a system update that is never confirmed is given up after three boots; a system update waits for its boot, and stays once confirmed; and 3 more |
| `read-only-link`: on a read-only disk a generation is not linked | `src/client.zig` | red | 1: on a read-only disk a generation is linked, and its configuration waits |
| `boot-one-lost`: one missing state file makes the loader ignore the other | `src/boot.zig` | red | 1: loader: one state file is enough, and the attempts are counted in it |
| `boot-one-left`: with one state file left, attempts are not counted | `src/boot.zig` | red | 6: loader: a damaged kernel, a damaged state, a disk that does not take writes; loader: a kernel that it cannot start counts as damaged, on trial or confirmed; loader: a newer state of an unknown version leaves the older one in force; and 3 more |
| `boot-anywhere`: the loader writes the state where the inode points, whatever is there | `src/boot.zig` | red | 2: loader: a newer state of an unknown version leaves the older one in force; loader: a state file whose blocks are another file's is not written |
| `boot-other-version`: the loader overwrites a state of an unknown version | `src/boot.zig` | red | 1: loader: a newer state of an unknown version leaves the older one in force |
| `boot-errors`: the loader writes to a filesystem marked as damaged | `src/boot.zig` | red | 1: loader: nothing is written to a filesystem marked as damaged |
| `boot-errors-bit`: the wrong bit is taken for the mark of damage | `src/ext4.zig` | red | 1: loader: nothing is written to a filesystem marked as damaged |
| `boot-unusable`: a kernel that cannot be started is started | `src/boot.zig` | red | 1: loader: a kernel that it cannot start counts as damaged, on trial or confirmed |
| `boot-back-unsaved`: going back from a damaged confirmed kernel is not written down | `src/boot.zig` | red | 2: loader: a damaged kernel, a damaged state, a disk that does not take writes; loader: a kernel that it cannot start counts as damaged, on trial or confirmed |
| `boot-unknown-newer`: a newer state of an unknown version hides the older one | `src/boot.zig` | red | 1: loader: a newer state of an unknown version leaves the older one in force |
| `boot-superseded`: the client is left with a newer state that the loader did not go by | `src/boot.zig` | red | 1: loader: a newer state of an unknown version leaves the older one in force |
| `one-state-file`: without the second state file the machine counts as not set up | `src/client.zig` | red | 1: one state file is enough, whichever it is, and the next change makes the other one again |
| `half-set-up`: a setup that was cut off in its first write cannot be repeated | `src/client.zig` | red | 1: power cut at every change: init |
