# Audit of zig_luks

25 Dec 2026, starting from commit `27b3283e`. The auditor did not write the program.

**Verdict: promote, for exactly this scope:** LUKS2 on image files, one `crypt` segment with
`aes-xts-plain64`, `luks2` key slots with PBKDF2 or Argon2: opening, unlocking, reading and
writing data, formatting, changing key slots, repair, header backup and restore. Not in it: a
volume mapped by a running kernel, real disks, and everything under "Not checked".

## Checked

- All of `src/` read against the LUKS2 on-disk format and against cryptsetup 2.8.1's source where
  the document leaves something open.
- Anchors: the NIST XTS archive, OpenSSL's `evpciph_aes_common.txt`, the Argon2 reference tests
  and RFC 9106, 7914 and 6070 fetched again. `tools/make_vectors.py` makes `xts.txt` and
  `argon2.txt` from them byte for byte. The two volumes in `src/testdata` are cryptsetup's. PBKDF2
  with long passwords, SHA-3 and BLAKE2b has OpenSSL's answers.
- `zig build test` with fresh caches on x86_64 Linux: 63 of 63 in Debug, ReleaseSafe and
  ReleaseFast. The same 63 pass on macOS arm64 in ReleaseSafe, cross-compiled.
- `tools/differential.py`: volumes with metadata, binary headers and key slots changed in one or
  several places, some with only one copy changed, given to `libcryptsetup` 2.8.1 and to this
  library, which must agree on load, on the slot that opens and on the volume key. In 203,058
  volumes, 54,400 of them opened by both, every difference is one of those listed below, and
  nothing that `libcryptsetup` refused was accepted here.
- `src/sequence_fuzz.zig`: random key slot updates on a disk that returns errors, loses power with
  any subset of the unsynced sectors written, and has one header copy damaged from time to time. A
  model says which passphrase opens which slot. In 135,864 updates with 45,153 power cuts and
  37,782 disk failures nothing was lost that the model kept. It stopped on each of four faults
  planted in a copy of the library: key material not synced, headers not synced, the good copy
  written first, a slot area used twice.
- `tools/cli_test.py`: 31 checks of `zluks`, on Linux and macOS: echo and the terminal's state on
  a pseudo-terminal, exit statuses, option limits, file types, and what each command overwrites.
- cryptsetup's own malformed headers: 83 of 83 verdicts agree. `tools/interop.sh`: 9 of 9.
- `tools/mutate.py`: 102 mutations, all caught; 51 of them are the audit's. Before the audit's
  tests, 31 of the audit's own mutations went unnoticed; the rules they break have tests in
  `rules_test.zig`, and two rules that nothing could reach are gone.

## Changed

- The digest that verifies a volume key is the first one for the data segment, as in cryptsetup.
- Digest salts are 32 bytes; required strings are not empty; Argon2 lanes stay within the 24 bits
  Argon2 defines, whatever limit the caller sets.
- An update checks that its result fits and can be numbered before it writes anything, and that
  neither header copy is newer than the one that was opened.
- PBKDF2 hashes a long password once, not in every iteration.
- `zluks` keeps the key schedule in locked memory, says so when memory cannot be locked, checks
  the whole area that `format` overwrites, and does not change slots on an image that starts with
  something other than LUKS unless `repair --force` is given.

## Where it differs from cryptsetup

Refused here, loaded there: names of slots, digests and segments other than 0 to 31, or with
leading zeros; slot numbers over 32 bits; a priority other than 0, 1 or 2; base64 that is not
canonical; digest salts that are not 32 bytes; a digest without a cost or of another length than
its hash; a slot in no digest or in two; slot areas that are not whole sectors or too small;
sizes in `config` that are not plain decimal; hash names in the binary header in other spellings;
repeated names and whatever else is not RFC 8259 JSON. When only one header copy breaks such a
rule, the other copy is used; what opens was not compared for those volumes.

Loaded, but not opened here: slots with other ciphers, hash spellings or stripe counts. Such a slot
is passed over and the next one is tried, where cryptsetup may give up.

## Not checked

- A volume in the kernel's dm-crypt. cryptsetup's user-space code read and wrote the data.
- Side channels other than the comparison of digests. AES without hardware support is std's
  table-based code with its default mitigations.
- What the stack and registers keep of keys; the README says that it is not wiped.
- Big-endian machines, and Zigix.
- std.crypto itself, beyond the vectors above.
