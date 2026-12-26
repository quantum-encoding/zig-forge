# Audit of zig_base58

26 December 2026, by a session that did not write the code, from commit `49ec5694`. Zig 0.17.0 with the
forge's patches, x86_64 Linux.

## Read

`src/base58.zig`, `src/lib.zig`, `src/main.zig` and `build.zig`, asking what somebody can do who writes the
text or the bytes, or who later reads the memory of the process.

## Found and mended

- The working buffers were freed with what had been in them, a private key if it was a WIF or an xprv. They
  are zeroed.
- The README names Ripple, but there was no Base58Check with its alphabet: `encodeCheckWith` and
  `decodeCheckWith`.
- `MAX_ENCODE_INPUT` was not in `src/lib.zig`. The README did not say that the encoder takes more (4096 bytes)
  than the decoder can read back (about 750).
- Nothing tested `decodeCheck` with less than four bytes.

No fault was found in what is encoded, decoded or refused.

## Run

| What | Result |
|---|---|
| `zig build test`, empty cache, Debug and ReleaseFast | 54 of 54, with Zig 0.16.0 too |
| Random and damaged input, ReleaseSafe, against python base58 2.2.0, both alphabets | before: 84,153,000 cases, no difference. After: 20,469,000, no difference |
| 11 changes to the code, one at a time | a test fails for each |
| `zig-lens --strict` | clean |
| `zig_token_service` | the same 64 tests pass before and after |

## Not looked at

`src/bench.zig`. The caller's copies of a key, and the results, are the caller's to wipe. `IMPLEMENTATION.md` and
`PROJECT_INDEX.md` are out of date (a development version of Zig, paths of another machine) and were left so.
