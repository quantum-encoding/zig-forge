# Audit of zig_noise

25 Dec 2026, by an agent that did not write the code. Audited: commit 27b3283e. The fixes and
tests below are in the commit that adds this file; every result is for the code with them, unless
it says otherwise. Zig 0.17.0 with the forge's patch.

**Verdict: promote**, for exactly this: both sides of Noise revision 34 handshakes NK, XX, IK and
IKpsk2 with 25519, ChaChaPoly and BLAKE2s or SHA-256, and the transport messages after them. No
other pattern, curve or cipher, no rekey, no fallback.

## Checked

| what | how | result |
|---|---|---|
| README's first sentence | against `Pattern`, `HashFunction` and `Protocol` | agrees |
| Published vectors | cacophony and snow files fetched again, sha256 and every message compared by a separate script | the README's hashes; 8 and 6 vectors, 74 messages, equal |
| Source against the specification | all of `src/root.zig`, sections 5, 7, 9, 12 and 14: token order, `MixKey`/`MixHash`/`MixKeyAndHash`, nonce rules, message limits, small-order keys, state after a failed read | what was found is under Fixed |
| Another implementation | `tools/against_flynn/`: 4000 handshakes, random keys, prologues and payloads up to 65,000 bytes | all bytes equal to flynn/noise v1.1.0 |
| Tests | `zig build test` from an empty cache; unit tests in ReleaseSafe, ReleaseFast, and as aarch64 code under QEMU | 20 of 20 each |
| Mutations | `tools/mutate.py` | 41 of 41 caught |
| Zig's fuzzer | `--fuzz=15K` | 15,041 runs, no failure, 41 paths |
| `zig-lens --strict` | | clean |

## Fixed

- A handshake that was wiped refuses `split`, `handshakeHash` and messages with an error.
- Tests were added for what `wipe` erases, for `setPsk` with a pattern that has no PSK, and for the
  longest message in both directions.

## Not checked

- Constant time. It rests on `std.crypto`; no timing was measured.
- Copies of keys that the compiler may leave in registers or on the stack.
- The vectors' own origin: that cacophony and snow are right is taken from their agreement with
  each other, and with flynn/noise on random input.
