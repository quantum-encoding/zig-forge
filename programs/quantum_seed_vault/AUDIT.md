# Audit of quantum_seed_vault

26 December 2026, by a session that did not write the code, from commit `49ec5694`. Zig 0.17.0 with the
forge's patches, x86_64 Linux.

## Read

`src/crypto/shamir.zig`, `src/crypto.zig`, `src/main.zig` and `build.zig`, asking what a share can do that is damaged,
made up or of another set, on the Pi's 32 bits too, and what is left of a secret in time or in memory.

## Found and mended

- **`combine` trusted the shares.** Lengths that differ were read over the end, the same share twice divided
  by zero, a threshold of 0 gave a secret of zeros, and shares of different sets gave a wrong secret.
  Each is an error now, and shares beyond the threshold have to fit the others.
- **`Share.deserialize`** overflowed on 32 bits for a length near 2^32, and took thresholds and numbers out of
  range, and bytes after the end.
- **The word list** had 296 words for 256 values, so 40 words stood for a value that has another word, and a
  wrong word was not noticed. The first 256 are left; words written by the old code are read as before.
- The multiplication used tables, at addresses that depend on the secret. It has none.
- Shares and coefficients are zeroed in a way that the compiler may not leave out.
- Comments called the format SLIP-39. It is not.
- With exactly as many shares as the threshold, a wrong one gave a wrong secret and no error. Format 2 shares a tag
  with the secret and names the set. Format 1 is read as before, and its result says that it is unchecked.

## Run

| What | Result |
|---|---|
| `zig build test-crypto`, empty cache, Debug and ReleaseFast | 32 of 32, with Zig 0.16.0 too; the 16 of ReleaseSafe on ARMv6 (QEMU) |
| Sharing and combining against python-shamir-mnemonic 0.3.0, thresholds to 16, up to 255 shares, a wrong share among more than enough | before format 2: 2,123,476 cases, and 447,902 as a 32-bit ARM program: no difference |
| Both formats against a second implementation in Python: shares split there or here, changed, cut, mixed | 3,118,664 cases, and 2,229,769 as a 32-bit ARM program: no difference |
| 28 changes to the code, one at a time | a test fails for each |
| `zig-lens --strict` | clean |

Of the new tests, those of shares that do not belong together, of the serialized form and of the words fail with
the old code. Those of the reference shares and of freed memory pass with it.

## Not looked at, and left

- The display, the menus and the input. The screens do not use the crypto yet.
- Real hardware, and timing by measurement.
