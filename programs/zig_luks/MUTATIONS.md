# Mutation tests

Each mutation breaks one rule in a private copy of `src/` and runs the suite meant to notice
it: one of the test files, or `corpus`, cryptsetup's own malformed headers. A mutant that does
not compile counts as a failure of the list, not as caught. Reproduce with:

```sh
tools/cryptsetup_corpus.sh <empty dir A> <zig>
python3 -I tools/mutate.py <zig> <empty dir B> --corpus <dir A>
```

Recorded 25 Dec 2026 with the forge's patched Zig 0.17.0 on x86_64 Linux: 51 mutations, 51 red.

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

These last four were run again after the rest, against the final tests.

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
| `unbound-slot`: the key of an unbound slot is taken for the volume key | `metadata.zig` | open | red | an unbound slot's key is never taken for the volume key |
| `update-in-place`: the only good header copy is overwritten first | `volume.zig` | crash | red | power cut while adding a key, primary copy already damaged; power cut while adding a key, secondary copy already damaged; power cut while changing a key, secondary copy already damaged |
| `sync-between-copies`: both copies are written before a sync | `volume.zig` | crash | red | a write or sync that fails is reported, at every step of adding a key; power cut while adding a key; power cut while adding a key, primary copy already damaged |
| `sync-material`: the header may reach the disk before the key material | `volume.zig` | crash | red | a write or sync that fails is reported, at every step of adding a key |
| `wipe-before-commit`: changing a key destroys the old slot first | `volume.zig` | crash | red | power cut while changing a key; power cut while changing a key, secondary copy already damaged |
| `no-wipe-change`: the old material stays after a change | `volume.zig` | update | red | a removed slot's material is gone from the image |
| `no-scrub`: repair leaves unreferenced key slot space alone | `volume.zig` | update | red | repair rewrites the damaged copy and scrubs what no slot refers to |
| `stale-writer`: a header changed by someone else is overwritten | `volume.zig` | update | red | a volume changed behind our back is not overwritten |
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
