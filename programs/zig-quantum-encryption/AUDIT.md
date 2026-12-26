# Audit of zig-quantum-encryption

26 December 2026, by a session that did not write the code, from commit `d7467cf0`. Zig 0.17.0 with the
forge's patches, x86_64 Linux.

## Read

All of `src/`, `worker/` and `tools/secrets.zig`, asking what somebody can do who writes the keys,
ciphertexts, signatures and messages, who can measure how long an operation takes, or who later reads
the memory of the process.

## Found and mended

- **Masks in ML-KEM** are written so that a compiler does not make branches of them, whatever the target and
  mode. `zig build ct-taint` runs all operations with the secrets marked as undefined and looks for branches
  and addresses that depend on them.
- **Secrets on the stack.** After every operation, in every mode, copies of seeds, shared secrets, secret
  vectors or hash states were left on the stack, although the variables themselves were zeroed. The
  stack that was used is overwritten now, for less than 1% more time. `src/wipe_tests.zig` looks for them.
- **`worker/quantum-vault.js`** did not look at the lengths of what it was given, and its buffers were in the
  middle of the module's memory: a key that was too short was filled up with what the call before had left
  there, and a message of 100 KB overwrote tables. Lengths are exact, the buffers have pages of their own
  and are wiped, a message has at most 1 MiB, and `worker/index.js` answers with 400 and 413.
- **A damaged ML-DSA secret key** was used as it is. Coefficients that no key generation makes are
  `error.InvalidSecretKey` (two of Wycheproof's cases).
- **`tools/secrets.zig`.**
  - `… | secrets import` without `SECRETS_PASSPHRASE` took the first line for the passphrase.
  - A vault that was there but could not be opened counted as empty, and the next change replaced it.
  - A change emptied the file before it wrote it. Of two changes at a time one was lost.
  - `import` stopped at the first empty line. Longer lines and values than allowed were cut, without a word.
  - A vault filled to the last 49 bytes could be written and not be read again.
  - More than 64 arguments, or a long `SECRETS_DIR`, went over the end of a buffer.
  - Output that did not fit on the disk, control characters in JSON, `eval $(…)` without quotes in the README.
- `rng.zig` asked Linux for `GRND_RANDOM`, which could wait for long before Linux 5.6, and for systems that it
  does not know it would have made Linux's system call by number. Those do not compile now; visionOS does.
- The C ABI takes `NULL` for an empty message.
- The README said that the external interface of ML-DSA was not implemented, and that a few KB of stack are
  enough.

No fault was found in the arithmetic, in what is refused, or in what comes out.

## Run

| What | Result |
|---|---|
| `zig build test`, empty cache | 341 of 341, with Zig 0.16.0 too |
| `tools/oqs.zig`, ReleaseSafe, against liboqs 3868cd05: twelve times 40 minutes before the changes, five times 15 minutes after them | no difference. Before: 1.35 million keys, and with them 8.1 million damaged ciphertexts, 10.8 million damaged ML-KEM keys, 24 million damaged signatures. After: 154,237 keys and as much for each, and 308,474 cases of the hybrid |
| Wycheproof cb2308fa, ML-KEM-768 and ML-DSA-65 | 941 of 941; 27 more give mu instead of a message, for which there is no function |
| CCTV b88c4b20: keys with a coefficient that is too large | 780 of 780 refused |
| Sums over 10,000 tests of ML-KEM (Go 1.25.5) and of ML-DSA (CCTV), a million of ML-KEM, and all elements of ML-DSA's field | the same |
| NIST's ACVP files of 21 December 2026, newer than those in `testdata` | all pass |
| `zig build ct-taint`, `zig build ct-check` | no branch, address or divide that depends on a secret, but for those that `tools/ct_taint.py` names |
| `tools/mutate.py` | 39 changes, all noticed. `tools/mutations.txt` names two places that no test can notice |
| `tools/secrets_cli.sh`, `worker/test.mjs` | passed; the old code fails 14 of the 22 checks of the first, and the second at the first short key |
| `zig-lens --strict` | clean |

What only this library refuses: a decapsulation key whose public part has a coefficient that is too large but
whose hash is right. FIPS 203 asks for the hash alone.

## Programs that use it

Built and tested with the code before and after, on x86_64 Linux:

| Program | Before | After |
|---|---|---|
| zig_age | 44 of 44 | 44 of 44 |
| zig_ssh | 80 of 80 | 80 of 80 |
| zig_pdf_generator | 346 of 346 | 346 of 346 |
| chronos-ledger, ledger-daemon | builds, test step passes | the same |
| ledger-verify | builds, has no test step | the same |
| quantum-vault-sys (Rust) | not run | 38 of 38 |

## Known, and left

- ML-DSA's rejections depend on secrets, as FIPS 204 has it: which coefficient was too large, and how many times.
- v1 of the hybrid binds neither ciphertext nor public key into the secret (`docs/HYBRID-V2.md`); it is there
  for old data.
- `hybrid.decaps*` do not tell that an X25519 key has a small order. The zeros go into the hash with ML-KEM's
  secret.
- Results that a Zig function returns are the caller's to wipe, and registers are not wiped.
- `worker/index.js` is an example, not to be put on the net as it is.
- There is no LICENSE file, though the README names one.

## Not looked at

Measured times on any machine; the assembly of arm64 beyond the two places above; 32-bit and big-endian
targets; Windows; the code of the Rust crate `quantum-vault-sys`, but for its list of functions.
