# zig_age

Encrypts and decrypts files in the [age](https://age-encryption.org/v1) format, version 1, with
native X25519 keys, post-quantum keys (ML-KEM-768 with X25519), passphrases and Ed25519 keys of
SSH, as a Zig library and as two command line tools, `zage` and `zage-keygen`.

Pure Zig without packages or C. The cryptography is std.crypto's and the forge's ML-KEM-768
(`zig-quantum-encryption/src/ml_kem_api.zig`); OpenSSH key files are read by
`zig_ssh/src/key_file.zig`. It has not been reviewed by anybody outside.

## Supported

| Recipient | Keys | |
|---|---|---|
| `mlkem768x25519` | `age1pq1…`, `AGE-SECRET-KEY-PQ-1…` | what `zage-keygen` makes |
| `X25519` | `age1…`, `AGE-SECRET-KEY-1…` | `zage-keygen -pq=false` |
| `scrypt` | a passphrase | one to a file |
| `ssh-ed25519` | `ssh-ed25519 AAAA…`, OpenSSH private keys | the header names the key; aes256-ctr and aes256-gcm under a passphrase |

Binary and armored files, read and written in chunks of 64 KiB.

**Not supported:** RSA keys of SSH (`ssh-rsa`), SSH keys in PEM or PKCS #8 files, plugins (`-j`),
keys in hardware (`age1tag1…`, `age1tagpq1…`), reading from the middle of a file, Windows.

`ssh-rsa` is left out because std.crypto has neither RSA decryption nor OAEP, and this library does
not bring cryptography of its own.

## Tools

```sh
zig build -Doptimize=safe        # zig-out/bin/zage, zig-out/bin/zage-keygen

zage-keygen -o key.txt
zage -r age1pq1… -o data.age data
zage -d -i key.txt -o data data.age
zage -p -o data.age data         # with a passphrase, asked for on the terminal
```

Options, exit codes, file modes and the environment variables `AGE_PQC_REQUIRED` and
`AGE_PQC_WARNINGS` are those of age 1.4.0. `tools/compare_age.py` runs both side by side. What
is different on purpose:

- Messages have their own words, and the list of recipients that `AGE_PQC_WARNINGS=VERBOSE`
  prints is shorter.
- If the input cannot be read, no output file is left behind when nothing was read yet.
- `ssh-rsa` lines in a recipients file are an error. Other types that age leaves out with a
  warning are left out here too.
- `zage-keygen` writes the time of creation in UTC.
- `zage-keygen -y` refuses an encrypted identity file with a message that says so.

Decryption writes each chunk after it has been authenticated. If a later chunk is damaged, the
output keeps what came before it, and the exit code is 1: **check it before you use the output.**
If the damage is in the first chunk, no output file is made and an existing one stays as it was.

## Library

```zig
const age = @import("zig_age");

const entropy: age.Entropy = .fromIo(&io);
var id: age.hybrid.Identity = try .generate(entropy);
defer id.wipe();
const to = id.toRecipient();

var e: age.Encryptor = try .init(gpa, writer, &.{to.recipient()}, entropy, .{ .armor = false });
defer e.deinit();
try e.write("some text");
try e.finish();                  // a file without this is refused as cut off

var d: age.Decryptor = try .init(gpa, reader, &.{id.identity()}, .{});
defer d.deinit();
while (try d.next()) |piece| {}  // authenticated; only null says that the file is complete
```

`encryptAlloc` and `decryptAlloc` do it in memory. The allocator, the reader and writer and the
randomness come from the caller, and the core compiles without an operating system
(`zig build freestanding`: x86_64, aarch64, riscv64). `Recipient` and `Identity` are small
interfaces, for types of keys that are not here.

## Limits

- Header: 2 MiB, 1024 recipients, 128 arguments each, as in age. The encoder keeps to them too.
- Passphrases: a scrypt work factor of up to 22, as in age. That is 4 GiB of memory, which a
  file from a stranger can ask for before anything about it is known to be right. Set
  `max_work_factor` lower in a service. Encryption uses 18, which takes 256 MiB.
- Decryption uses 128 KiB for buffers, whatever the size of the file.

## Keys in memory

File keys, shared secrets, passphrases and the contents of identity files are overwritten after
use, and so is the stack below the functions that used them. This is best effort: a compiler may
keep copies in registers and frames that nobody knows about. Memory is not locked, so it can
reach swap. Core dumps are switched off in the tools. Bech32 decoding of secret keys uses table
lookups and is not constant time.

A file says nothing about who made it: anybody who has a public key can encrypt to it.

## Tests

`zig build test` runs, with safety checks on:

- C2SP's CCTV vectors for age (`testdata/README.md`): 147 files, each with its result and
  the hash of what may be handed out, once from ordinary memory and again with every buffer next
  to a page that cannot be read, on both sides, a few bytes at a time.
- Encryption against the same vectors: with the testkit's randomness the encoder has to write 15
  of them byte for byte.
- The HPKE vector for MLKEM768-X25519, the example keys of the age specification, and the
  strings of BIP 173.
- Files that age 1.4.0 wrote for OpenSSH's published test keys (`testdata/age-1.4.0`).
- Limits, damage at every bit of a small file, failing readers and writers, every allocation
  failing, and a search of the stack for keys.
- Output of the built tools that goes to files the shell opened, also to append
  (`tools/streams.sh`).
- The freestanding build.

`tools/compare_age.py AGE_DIR ZAGE_DIR WORKDIR` compares the tools with age and exchanges files
in both directions; `tools/exchange_rage.py RAGE_DIR ZAGE_DIR WORKDIR` exchanges files with
[rage](https://github.com/str4d/rage) (0.13.0: X25519, post-quantum, SSH and passphrases, 140
checks). `zig build fuzz` installs a fuzzer (`fuzz-age SECONDS [SEED]`).
`tools/mutate.py` breaks the code in one place at a time; results in `MUTATIONS.md`.

## Sources

- https://github.com/C2SP/C2SP/blob/main/age.md, the specification (sha256 of the text used:
  b0a767b91a184c536e8a04002f7bba7521388fee3989f5891e23cc1aaa00232f)
- https://github.com/FiloSottile/age, commit 27282b6f4feedd127d810e21e119d1ca61fcbadb (1.4.0),
  for the behaviour of the tools; no code was taken
- https://github.com/bitcoin/bips, `bip-0039/english.txt` (MIT), the words of made-up passphrases
