# Mutation tests

Each mutation breaks one rule in a private copy of `src/` and runs the suite meant to notice
it: one or more of the test files, or `corpus`, cryptsetup's own malformed headers. A mutant that does
not compile counts as a failure of the list, not as caught. Reproduce with:

```sh
tools/cryptsetup_corpus.sh <empty dir A> <zig>
python3 -I tools/mutate.py <zig> <empty dir B> --corpus <dir A>
```

Recorded 25 Dec 2026 with the forge's patched Zig 0.17.0 on x86_64 Linux: 102 mutations, 102 red.

What the runs found on the way there:

- Five rules had no test of their own and got one: `iv-tweak`, `limit-memory` (the work limit
  hid it), `json-depth` and `json-tokens` (the test's JSON was unterminated, so any parser
  refused it), and `slot-alias`.
- `area-past-end` was first caught by accident, by a test that was itself wrong; after that was
  mended it survived, because the test's oversized area was also misaligned. It now has a case
  that is one sector too long and nothing else.
- `stale-writer` first removed two of the three comparisons that detect another writer, and the
  third still caught it; the mutant now removes the check.
- `no-wipe-change` and `restore-seqid` first did not compile and were rewritten.
- The second half of the list came with the audit (`AUDIT.md`). 31 of its mutants survived the
  tests of that day. Two of them broke rules that nothing could reach, and the rules were
  removed; the others have a test each, most of them in `rules_test.zig`.
- `stale-writer` survived once more when the check grew a second half, and got a test of its own.

The table is one run of the whole list against the final sources.

| mutation | file | suite | result | caught by |
|---|---|---|---|---|
| `xts-poly`: the tweak is reduced with 0x86 | `xts.zig` | vectors | red | XTS: NIST CAVP and IEEE 1619 vectors, both directions |
| `xts-keys-swapped`: data and tweak keys change places | `xts.zig` | vectors | red | XTS: NIST CAVP and IEEE 1619 vectors, both directions |
| `xts-partial-block`: a length that is not whole blocks is accepted | `xts.zig` | vectors | red | XTS: lengths that are not whole blocks, and sectors that are not sectors, are refused |
| `iv-per-sector`: large sectors count as one in the IV, not as 512-byte units | `xts.zig` | open | red | cryptsetup volume: Argon2id slot, 512-bit key, 4096-byte sectors |
| `iv-start`: reads that start later use the wrong IV | `sector.zig` | open | red | cryptsetup volume: Argon2id slot, 512-bit key, 4096-byte sectors |
| `iv-tweak`: the segment's iv_tweak is ignored | `sector.zig` | sector | red | iv_tweak: a segment that starts in the middle of cryptsetup's numbering |
| `argon2-variant`: argon2i headers are derived with argon2id | `kdf.zig` | vectors | red | Argon2: the reference implementation's test values |
| `limit-iterations`: no ceiling on PBKDF2 iterations | `kdf.zig` | vectors | red | KDF costs over the limits are refused before any work |
| `limit-memory`: no ceiling on Argon2 memory | `kdf.zig` | vectors | red | KDF costs over the limits are refused before any work |
| `limit-work`: no ceiling on Argon2 time x memory | `kdf.zig` | vectors | red | KDF costs over the limits are refused before any work |
| `af-counter`: the diffuser's block counter is little-endian | `af.zig` | open | red | cryptsetup volume: Argon2id slot, 512-bit key, 4096-byte sectors |
| `af-stripes`: one stripe fewer is merged | `af.zig` | open | red | cryptsetup volume: Argon2id slot, 512-bit key, 4096-byte sectors; cryptsetup volume: PBKDF2-SHA512 slot, 256-bit key, 512-byte sectors; a damaged header copy: the other one is used and the damage reported |
| `checksum-ignored`: the header checksum is not compared | `header.zig` | open | red | a damaged header copy: the other one is used and the damage reported |
| `seqid-order`: the older of two valid copies wins | `volume.zig` | open | red | two valid copies: the higher sequence number wins, whichever copy has it |
| `no-secondary-search`: a dead primary is not replaced by the secondary | `volume.zig` | open | red | a damaged header copy: the other one is used and the damage reported |
| `header-fits`: a key slot area past the end of the storage is accepted | `volume.zig` | hostile | red | short storage at every interesting length is an error |
| `json-tail`: bytes after the JSON are ignored | `metadata.zig` | corpus | red | corpus: luks2-non-null-bytes-beyond-json0.img |
| `json-duplicates`: a repeated key replaces the first | `metadata.zig` | hostile | red | metadata that contradicts itself is refused |
| `json-depth`: no limit on nesting | `metadata.zig` | hostile | red | nesting and token floods: well-formed JSON is refused past the limits and not before |
| `json-tokens`: no limit on the number of tokens | `metadata.zig` | hostile | red | nesting and token floods: well-formed JSON is refused past the limits and not before |
| `decimal-signs`: numbers with '+' and '_' are accepted | `metadata.zig` | hostile | red | metadata that contradicts itself is refused |
| `slot-alias`: "00" is a second name for slot 0 | `metadata.zig` | hostile | red | metadata that contradicts itself is refused |
| `area-in-header`: a key slot area may lie over the header | `metadata.zig` | hostile | red | metadata that contradicts itself is refused |
| `area-past-end`: a key slot area may lie over the data | `metadata.zig` | hostile | red | metadata that contradicts itself is refused |
| `area-overlap`: two key slots may share an area | `metadata.zig` | corpus | red | corpus: luks2-overlapping-areas-c0-json0.img |
| `area-too-small`: a key slot larger than its area is accepted | `metadata.zig` | hostile | red | metadata that contradicts itself is refused |
| `slot-without-digest`: a key slot no digest covers is accepted | `metadata.zig` | hostile | red | metadata that contradicts itself is refused |
| `short-digest`: a digest of any length is accepted | `metadata.zig` | hostile | red | a digest of length zero does not accept every passphrase |
| `segment-over-header`: the data may start inside the header | `metadata.zig` | hostile | red | metadata that contradicts itself is refused |
| `requirements`: mandatory requirements are ignored when unlocking | `volume.zig` | hostile | red | costs, ciphers and requirements beyond this library are named, not obeyed |
| `cipher-name`: any key slot cipher is taken for AES-XTS | `metadata.zig` | hostile | red | costs, ciphers and requirements beyond this library are named, not obeyed |
| `digest-skipped`: whatever a passphrase decrypts to is the volume key | `volume.zig` | open | red | cryptsetup volume: Argon2id slot, 512-bit key, 4096-byte sectors; cryptsetup volume: PBKDF2-SHA512 slot, 256-bit key, 512-byte sectors |
| `ignore-priority`: slots marked "ignore" are tried | `volume.zig` | open | red | priorities: prefer first, ignore only when asked for |
| `unbound-slot`: the key of an unbound slot is taken for the volume key | `metadata.zig` | open | red | an unbound slot's key is never taken for the volume key; a slot of a second digest for the same data is not taken for the volume key |
| `digest-salt`: a digest salt of another size is used | `metadata.zig` | rules,hostile,open,update,sector | red | hostile: a digest salt of any size but 32 bytes is refused |
| `update-in-place`: the only good header copy is overwritten first | `volume.zig` | crash | red | power cut while adding a key, primary copy already damaged; power cut while adding a key, secondary copy already damaged; power cut while changing a key, secondary copy already damaged |
| `sync-between-copies`: both copies are written before a sync | `volume.zig` | crash | red | a write or sync that fails is reported, at every step of adding a key; power cut while adding a key; power cut while adding a key, primary copy already damaged |
| `sync-material`: the header may reach the disk before the key material | `volume.zig` | crash | red | a write or sync that fails is reported, at every step of adding a key |
| `wipe-before-commit`: changing a key destroys the old slot first | `volume.zig` | crash | red | power cut while changing a key; power cut while changing a key, secondary copy already damaged |
| `no-wipe-change`: the old material stays after a change | `volume.zig` | update | red | a removed slot's material is gone from the image |
| `no-scrub`: repair leaves unreferenced key slot space alone | `volume.zig` | update | red | repair rewrites the damaged copy and scrubs what no slot refers to |
| `stale-writer`: a header changed by someone else is overwritten | `volume.zig` | rules | red | another writer is noticed even with the same sequence number |
| `last-slot`: the last key slot can be removed by accident | `volume.zig` | update | red | add, change and remove key slots on a cryptsetup volume |
| `foreign-key`: a slot can be made for a key that is not the volume's | `volume.zig` | update | red | options that would weaken a slot are refused |
| `weak-kdf`: PBKDF2 with one iteration is accepted for new slots | `volume.zig` | update | red | options that would weaken a slot are refused |
| `format-keeps-old`: format leaves the old content before the data | `volume.zig` | update | red | format: sizes, labels, detached headers, and impossible layouts |
| `restore-seqid`: a restored header can lose against the one it replaces | `volume.zig` | update | red | backup and restore |
| `restore-foreign`: another volume's backup is restored without force | `volume.zig` | update | red | backup and restore |
| `range`: requests past the last sector reach the device | `sector.zig` | open | red | cryptsetup volume: Argon2id slot, 512-bit key, 4096-byte sectors; cryptsetup volume: PBKDF2-SHA512 slot, 256-bit key, 512-byte sectors |
| `segment-size`: a segment larger than the device is accepted | `sector.zig` | sector | red | layouts that do not fit the device below are refused |
| `small-crypt-sector`: crypt sectors smaller than the device's are accepted | `sector.zig` | sector | red | layouts that do not fit the device below are refused |
| `scratch-wiped`: the last plaintext-derived sector stays in the scratch buffer | `sector.zig` | sector | red | a cryptsetup volume through a 512-, 1024- and 4096-byte block device |
| `limit-lanes`: no ceiling on Argon2 lanes | `kdf.zig` | vectors | red | KDF costs over the limits are refused before any work |
| `lanes-u24`: more lanes than Argon2 defines reach the primitive | `kdf.zig` | vectors | red | KDF: more lanes than Argon2 defines is an error even when the caller's limits allow it |
| `lanes-memory`: less than 8 blocks per lane is accepted | `kdf.zig` | vectors | red | KDF costs over the limits are refused before any work |
| `time-zero`: zero Argon2 passes are accepted | `kdf.zig` | vectors | red | KDF costs over the limits are refused before any work |
| `long-password`: a password longer than a block is cut, not hashed | `kdf.zig` | vectors | red | PBKDF2: passwords longer than a hash block, against OpenSSL |
| `version`: a LUKS1 header is parsed as LUKS2 | `header.zig` | rules,hostile,open,update,sector | red | rules: binary headers with correct checksums and wrong version, size or place |
| `header-size`: any header size is accepted | `header.zig` | rules,hostile,open,update,sector,corpus | red | rules: binary headers with correct checksums and wrong version, size or place |
| `header-offset`: a copy may claim to be somewhere else | `header.zig` | rules,hostile,open,update,sector,corpus | red | rules: binary headers with correct checksums and wrong version, size or place |
| `secondary-size`: the second copy's size need not match its place | `header.zig` | rules,hostile,open,update,sector,corpus | red | rules: binary headers with correct checksums and wrong version, size or place |
| `json-size`: json_size may contradict the header | `metadata.zig` | rules,hostile,open,update,sector | red | hostile: metadata that contradicts itself is refused |
| `keyslots-limit`: no ceiling on the key slot area | `metadata.zig` | rules,hostile,open,update,sector,corpus | red | rules: metadata rules, each with a neighbour that is legal |
| `keyslots-align`: the key slot area need not be whole blocks | `metadata.zig` | rules,hostile,open,update,sector,corpus | red | rules: metadata rules, each with a neighbour that is legal |
| `area-align`: a slot area may start inside a sector | `metadata.zig` | rules,hostile,open,update,sector | red | hostile: metadata that contradicts itself is refused |
| `area-size-align`: a slot area may end inside a sector | `metadata.zig` | rules,hostile,open,update,sector | red | rules: metadata rules, each with a neighbour that is legal |
| `segment-gap`: segment names may have gaps | `metadata.zig` | rules,hostile,open,update,sector,corpus | red | corpus: corpus: luks2-segment-wrong-backup-key-0.img |
| `segment-backup`: backup segments may come first | `metadata.zig` | rules,hostile,open,update,sector,corpus | red | rules: metadata rules, each with a neighbour that is legal |
| `segment-digest`: a segment no digest covers is accepted | `metadata.zig` | rules,hostile,open,update,sector | red | hostile: metadata that contradicts itself is refused |
| `segment-overlap`: segments may overlap | `metadata.zig` | rules,hostile,open,update,sector,corpus | red | rules: metadata rules, each with a neighbour that is legal |
| `segment-dynamic`: a segment without a size may be followed by another | `metadata.zig` | rules,hostile,open,update,sector,corpus | red | rules: metadata rules, each with a neighbour that is legal |
| `segment-align`: data may start inside a sector | `metadata.zig` | rules,hostile,open,update,sector | red | hostile: metadata that contradicts itself is refused |
| `segment-sectors`: a segment need not be whole crypt sectors | `metadata.zig` | rules,hostile,open,update,sector,corpus | red | rules: metadata rules, each with a neighbour that is legal |
| `dangling-reference`: references to absent slots are accepted | `metadata.zig` | rules,hostile,open,update,sector | red | hostile: metadata that contradicts itself is refused |
| `priority-range`: priority 3 reaches the enum | `metadata.zig` | rules,hostile,open,update,sector | red | rules: metadata rules, each with a neighbour that is legal |
| `stripes`: a slot with another stripe count is tried as if it had 4000 | `metadata.zig` | rules,hostile,open,update,sector | red | rules: slots with other stripe counts or salt sizes are listed but never tried |
| `salt-size`: a short salt is used with whatever follows it | `metadata.zig` | rules,hostile,open,update,sector | red | rules: slots with other stripe counts or salt sizes are listed but never tried |
| `data-digest`: any digest of the data will do, not the first | `metadata.zig` | rules,hostile,open,update,sector | red | open: a slot of a second digest for the same data is not taken for the volume key |
| `prefer-first`: preferred slots are tried last | `volume.zig` | rules,hostile,open,update,sector | red | rules: preferred slots are tried first, and a passphrase has a largest size |
| `passphrase-limit`: a passphrase of any length is hashed | `volume.zig` | rules,hostile,open,update,sector | red | rules: preferred slots are tried first, and a passphrase has a largest size |
| `unbound-explicit`: an unbound slot opens when named | `volume.zig` | rules,hostile,open,update,sector | red | open: an unbound slot's key is never taken for the volume key; a slot of a second digest for the same data is not taken for the volume key |
| `reason`: a slot that could not be tried is reported as a wrong passphrase | `volume.zig` | rules,hostile,open,update,sector | red | rules: slots with other stripe counts or salt sizes are listed but never tried |
| `add-requirements`: slots are added to a volume with unknown requirements | `volume.zig` | rules,hostile,open,update,sector | red | rules: nothing changes or decrypts a volume with requirements this library does not know |
| `remove-requirements`: slots are removed from a volume with unknown requirements | `volume.zig` | rules,hostile,open,update,sector | red | rules: nothing changes or decrypts a volume with requirements this library does not know |
| `repair-requirements`: a volume with unknown requirements is scrubbed | `volume.zig` | rules,hostile,open,update,sector | red | rules: nothing changes or decrypts a volume with requirements this library does not know |
| `layout-requirements`: data of a volume with unknown requirements is decrypted | `volume.zig` | rules,hostile,open,update,sector | red | rules: nothing changes or decrypts a volume with requirements this library does not know |
| `layout-segments`: the first of several segments is taken for the data | `volume.zig` | rules,hostile,open,update,sector | red | rules: several segments are not data this library reads; offset 0 means detached |
| `remove-no-wipe`: removing a slot only delists it | `volume.zig` | rules,hostile,open,update,sector | red | rules: removing a slot overwrites every sector of its area |
| `writable-first`: an update that cannot be written is found out after the first write | `volume.zig` | rules,hostile,open,update,sector | red | update: a header that cannot be written again is refused before anything is touched; metadata with no room for another slot is refused before anything is written |
| `writable-first-remove`: a slot is wiped before finding out that the header cannot be written | `volume.zig` | rules,hostile,open,update,sector | red | update: a header that cannot be written again is refused before anything is touched |
| `half-updated`: a volume whose update failed half way goes on writing | `volume.zig` | crash | red | after a failed update the same volume refuses to write until it is opened again |
| `backup-damaged`: a damaged header is backed up | `volume.zig` | rules,hostile,open,update,sector | red | rules: backup wants two good copies; restore wants room before it writes |
| `restore-size`: a header is restored to storage too small for it | `volume.zig` | rules,hostile,open,update,sector | red | rules: backup wants two good copies; restore wants room before it writes |
| `weak-random`: a random source that repeats itself makes a key | `volume.zig` | rules,hostile,open,update,sector | red | rules: written headers: two salts, a version 4 UUID; a stuck random source makes no key |
| `same-salts`: both header copies get one salt | `volume.zig` | rules,hostile,open,update,sector | red | rules: written headers: two salts, a version 4 UUID; a stuck random source makes no key |
| `uuid-version`: the UUID is not marked version 4 | `volume.zig` | rules,hostile,open,update,sector | red | rules: written headers: two salts, a version 4 UUID; a stuck random source makes no key |
| `detached`: a detached header is not recognised | `volume.zig` | rules,hostile,open,update,sector | red | rules: several segments are not data this library reads; offset 0 means detached |
| `find-area`: a new slot may land on the next one | `metadata.zig` | rules,hostile,open,update,sector | red | rules: a gap that is too small for a slot is passed over |
| `allocator-wipes`: freed key material is not wiped | `secret.zig` | root | red | wiping allocator: memory is zero when it goes back |
| `cipher-wiped`: the key schedule stays in memory | `sector.zig` | rules,hostile,open,update,sector | red | rules: sector cipher: the key schedule is wiped, numbers wrap at 2^64, a data unit has a largest size |
| `xts-unit`: a data unit over 2^20 blocks is accepted | `xts.zig` | rules | red | sector cipher: the key schedule is wiped, numbers wrap at 2^64, a data unit has a largest size |
| `iv-wrap`: sector numbers stop instead of wrapping at 2^64 | `xts.zig` | rules | red | sector cipher: the key schedule is wiped, numbers wrap at 2^64, a data unit has a largest size |
