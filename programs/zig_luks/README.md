# zig_luks

`zig_luks` opens, reads, writes, creates and re-keys LUKS2 volumes that use `aes-xts-plain64`,
in pure Zig: a library with no operating system underneath it, and `zluks`, a command that does
the same on image files.

It reads what cryptsetup writes and cryptsetup reads what it writes; `tools/interop.sh` checks
both directions, data included. `AUDIT.md` says what an audit looked at and what it did not.

## What disk encryption of this kind does not protect

- **There is no integrity protection.** XTS hides content and nothing else. Whoever can write
  the encrypted image can change it, and decryption succeeds: a changed 16-byte block becomes
  16 bytes of noise, and no error is reported.
- **Old data can be put back.** An attacker with an earlier copy of the image can restore any
  16-byte block, sector or the whole of it, undetected.
- **Equality over time shows.** The same plaintext in the same place always encrypts to the same
  ciphertext, so two copies of an image show which 16-byte blocks changed between them.
- **The header is not authenticated.** Its checksum finds accidents, not attackers. Someone who
  can write the image can lower the key derivation cost recorded for a slot (which breaks that
  slot, not the key), destroy slots, or put back an old header with a passphrase that was removed.
- **Old headers stay valid.** Changing or removing a passphrase does not change the volume key.
  A header backup, a snapshot, or an old copy of the image still opens with the old passphrase.
- **SSDs and copy-on-write filesystems keep old blocks.** Destroying a slot overwrites it where
  it is addressed; the medium may still hold the earlier version.
- An unlocked volume's key is in memory. Nothing here protects a machine that is running.

## Supported

| | |
|---|---|
| Header | LUKS2, both copies, metadata sizes 16 KiB to 4 MiB, checksum hashes as below; attached or detached |
| Data | one `crypt` segment, `aes-xts-plain64`, AES-128 or AES-256, sectors of 512, 1024, 2048 or 4096 bytes |
| Key slots | `luks2` type, encrypted with `aes-xts-plain64`; 32 slots; priorities |
| Key derivation | PBKDF2, Argon2i, Argon2id, under limits the caller can change (`kdf.Limits`) |
| Hashes | SHA-1 (reading only), SHA-2, SHA-3, BLAKE2b-512, BLAKE2s-256 |
| Changes | format, add, change and remove key slots, repair, header backup and restore |

Tokens, labels and unknown JSON fields are kept through every change.

## Not supported

- LUKS1, plain dm-crypt, BitLocker, TrueCrypt/VeraCrypt.
- Other ciphers (Serpent, Twofish, CBC-ESSIV, Adiantum) and the null cipher; RIPEMD-160 and
  Whirlpool.
- Integrity (`dm-integrity`, authenticated modes), OPAL drives, more than one data segment.
- Reencryption: a volume in the middle of one is recognised and refused.
- Unlocking through tokens (keyring, TPM2, FIDO2); there is only the passphrase.
- Mounting. There is no device mapper or FUSE part: `zluks read` and `write` copy data.
- Adapting the Argon2 cost to the machine. The default is cryptsetup's ceiling: 1 GiB, 4 passes,
  4 lanes. On a machine without a gigabyte to spare, give `--memory`.
- A limit on the work of unlocking as a whole. `kdf.Limits` holds for one key slot, and without
  `--slot` each of up to 32 slots may be tried.
- Real disks. `zluks` refuses everything but regular files; the library has no such opinion.

## The command

```sh
zluks format disk.img --size 1073741824          # asks for a passphrase twice
zluks write disk.img --input files.tar
zluks read disk.img --length 10240 | tar t
zluks add-key disk.img                           # asks for an old and a new passphrase
zluks remove-key disk.img --slot 0
zluks backup disk.img header.backup
zluks --help
```

Exit status: 0 done, 1 failed, 2 no key slot opens with that passphrase. Passphrases come from
the terminal or `--key-file`, never from the command line, where other users could read them.
A key file counts byte for byte, a final newline included, as with cryptsetup. The image is
locked (`flock`) while in use, with the lock cryptsetup uses on image files.

When the first header copy is unusable and the image starts with something other than zeros or
LUKS, `add-key`, `change-key`, `remove-key` and `repair` refuse, because they would overwrite it;
`repair --force` does it all the same. Only the first 4 KiB are looked at. If another process kills `zluks`
while it asks for a passphrase, the terminal's echo stays off until `stty echo`.

## The library

```zig
var v = try luks.Volume.open(.{ .gpa = gpa, .io = io }, storage);
defer v.deinit();
var key: luks.SecretKey = .{};
defer key.wipe();
_ = try v.unlock(passphrase, null, &key);
var disk = try luks.CryptDevice.init(lower, try v.layout(), key.slice(), scratch);
defer disk.deinit();
try disk.device().read(sector, buffer);
```

A detached header's layout has offset 0; ask `v.isDetached()` before giving `CryptDevice` the
device the header came from.

The caller supplies memory, `Storage` (bytes, for the header) or `BlockDevice` (sectors), and
`Entropy`. `io` only runs Argon2's lanes in parallel; the default runs them in turn. The core
compiles for x86_64 and aarch64 without an operating system, and `zig build test` checks that.
`ZIGIX.md` is the plan for putting it under Zigix's filesystems.

AES, SHA, HMAC, PBKDF2, Argon2 and the constant-time comparison are std.crypto's. XTS, the
anti-forensic splitter and the format are built on them here, because std has none of the three.

### Updates and power cuts

New key material goes to unused space and is synced; then one header copy is written and synced;
then the other. If one copy was already damaged, that one is written first. At any instant one
copy is complete and what it refers to is on disk. This rests on `Storage.sync` meaning what it
says. `format` and `restore` are the exceptions: they replace everything, and one that is cut
short has to be run again.

An update refuses to run (`error.ConcurrentUpdate`) if the header is no longer the one that was
opened, or if an earlier update failed half way: open the volume again. Two writers still need a lock between them; `zluks` takes one.

### Keys in memory

The library wipes volume keys, derived keys, split key material, Argon2 memory and AES key
schedules after use. It does not wipe the stack: std's hash and AES code may leave copies of
intermediate state there. `zluks` also locks the pages holding passphrases and the volume key
against swap, keeps them out of core dumps, turns core dumps off, and on Linux makes itself
unreadable to other processes of the same user. The derived key and split key are briefly in
ordinary memory, and Argon2's working memory (1 GiB by default) is not locked, because the usual
limit on locked memory is 8 MiB. On a machine with unencrypted swap those can reach the disk.
Error messages and `dump` never contain key material.

## Tests

```sh
zig build test                                       # 63 tests: vectors, cryptsetup volumes, hostile headers, power cuts
zig build fuzz --fuzz=300K                           # coverage-guided, on the metadata parser
tools/interop.sh <empty dir> zig-out/bin/zluks       # both directions against the installed cryptsetup
tools/cryptsetup_corpus.sh <empty dir> <zig>         # verdicts on cryptsetup's own malformed headers
python3 tools/cli_test.py <empty dir> zig-out/bin/zluks                  # zluks on a pseudo-terminal
zig build answer && python3 -I tools/differential.py <empty dir> zig-out/bin/luks-answer --seconds 60   # against libcryptsetup
zig build sequence-fuzz && zig-out/bin/luks-sequence-fuzz <seed> <seconds>   # updates on a failing disk
python3 -I tools/mutate.py <zig> <empty dir> --corpus <the corpus dir>    # MUTATIONS.md
```

Results on 25 Dec 2026, x86_64 Linux, the forge's patched Zig 0.17.0, cryptsetup 2.8.1:

| check | result |
|---|---|
| `zig build test` | 63 of 63 in Debug, ReleaseSafe and ReleaseFast |
| XTS vectors in it | 264: 240 NIST CAVP, 24 from OpenSSL's IEEE 1619 list |
| Argon2 vectors in it | 2 from RFC 9106; the reference implementation's: 4 in Debug, 14 in release modes |
| PBKDF2 vectors in it | 4: RFC 7914 (SHA-256) and RFC 6070 (SHA-1); 4 answers of OpenSSL's for long passwords, SHA-3 and BLAKE2b |
| volumes cryptsetup made and encrypted, in it | 2 of 2 decrypt, and re-encrypting gives its ciphertext bit for bit |
| headers mutated at random, in it | 20000, no crash |
| `zig build fuzz --fuzz=300K` | 302932 runs, 1700 distinct, no crash |
| `tools/cryptsetup_corpus.sh` | 83 of 83 verdicts agree with cryptsetup 2.8.1's `luks2-validation-test` |
| `tools/interop.sh` | 9 of 9 scenarios; also with cryptsetup 2.8.9 before the last changes |
| `tools/cli_test.py` | 31 of 31 |
| `tools/differential.py` | 203058 volumes, 54400 opened by both; every difference is one that `AUDIT.md` lists |
| `luks-sequence-fuzz` | 135864 updates on 5661 volumes, 37782 disk failures, 45153 power cuts, no violation |
| `tools/mutate.py` | 102 of 102 mutations caught |

In the interop scenarios cryptsetup opens and decrypts volumes made here, each program edits the
other's key slots, and header backups are byte-identical and interchangeable. Vector sources and
hashes are in `src/testdata/SOURCES.md`.

On macOS arm64 the tests (63 of 63, ReleaseSafe) and `cli_test.py` (31 of 31) pass; there was no
cryptsetup there to compare with. No volume made here has been mapped by a running
kernel's dm-crypt: cryptsetup decrypted the data itself, in user space. If the fuzzer reports that
it cannot delete or write a corpus file, give it a `--cache-dir` where it can.
