# Mutation tests

Each mutation breaks one rule in a copy of the source, runs the unit suite, and records which
tests turned red. A mutation that does not compile counts as an error, not as caught.

```sh
python3 -I tools/mutate.py ~/.local/zig-0.17.0-p2/zig <work-dir>
```

Recorded 25 Dec 2026 with the forge's Zig 0.17.0: 30 mutations, 30 red, none survived.

| mutation | file | result | tests red |
|---|---|---|---|
| `name-long`: a protocol name over 32 bytes is truncated, not hashed | `src/root.zig` | red | 2: cacophony vectors: NK, XX, IK, IKpsk2 with BLAKE2s and SHA-256 (8 vectors, 48 messages); snow vectors: NK, XX, IK with BLAKE2s and SHA-256 (6 vectors, 26 messages) |
| `nonce-endian`: the nonce counter is big-endian | `src/root.zig` | red | 2: cacophony vectors: NK, XX, IK, IKpsk2 with BLAKE2s and SHA-256 (8 vectors, 48 messages); snow vectors: NK, XX, IK with BLAKE2s and SHA-256 (6 vectors, 26 messages) |
| `nonce-offset`: the counter sits in the first 8 nonce bytes | `src/root.zig` | red | 2: cacophony vectors: NK, XX, IK, IKpsk2 with BLAKE2s and SHA-256 (8 vectors, 48 messages); snow vectors: NK, XX, IK with BLAKE2s and SHA-256 (6 vectors, 26 messages) |
| `nonce-stuck`: encrypting does not advance the counter | `src/root.zig` | red | 7: a changed byte anywhere is refused, at the latest by the next message, and state is untouched by a refusal; cacophony vectors: NK, XX, IK, IKpsk2 with BLAKE2s and SHA-256 (8 vectors, 48 messages); every truncated length is refused; and 4 more |
| `nonce-forgery`: a failed decryption advances the counter | `src/root.zig` | red | 1: the last nonce is never used, and a forgery does not advance the counter |
| `nonce-reserved-send`: the reserved nonce may be used to encrypt | `src/root.zig` | red | 1: the last nonce is never used, and a forgery does not advance the counter |
| `nonce-reserved-recv`: the reserved nonce may be used to decrypt | `src/root.zig` | red | 1: the last nonce is never used, and a forgery does not advance the counter |
| `dh-small-order`: small-order public keys give an all-zero secret instead of an error | `src/root.zig` | red | 1: small-order public keys are refused, with and without the ignored top bit |
| `prologue`: the prologue is not hashed | `src/root.zig` | red | 3: cacophony vectors: NK, XX, IK, IKpsk2 with BLAKE2s and SHA-256 (8 vectors, 48 messages); snow vectors: NK, XX, IK with BLAKE2s and SHA-256 (6 vectors, 26 messages); wrong PSK, wrong prologue, wrong responder key |
| `premessage`: the responder's known static key is not hashed | `src/root.zig` | red | 2: cacophony vectors: NK, XX, IK, IKpsk2 with BLAKE2s and SHA-256 (8 vectors, 48 messages); snow vectors: NK, XX, IK with BLAKE2s and SHA-256 (6 vectors, 26 messages) |
| `ephemeral-hash`: the ephemeral key is not hashed | `src/root.zig` | red | 3: a changed byte anywhere is refused, at the latest by the next message, and state is untouched by a refusal; cacophony vectors: NK, XX, IK, IKpsk2 with BLAKE2s and SHA-256 (8 vectors, 48 messages); snow vectors: NK, XX, IK with BLAKE2s and SHA-256 (6 vectors, 26 messages) |
| `psk-ephemeral`: a PSK handshake does not mix the ephemeral key into the chaining key | `src/root.zig` | red | 1: cacophony vectors: NK, XX, IK, IKpsk2 with BLAKE2s and SHA-256 (8 vectors, 48 messages) |
| `psk-hash`: the PSK's middle output is not hashed | `src/root.zig` | red | 1: cacophony vectors: NK, XX, IK, IKpsk2 with BLAKE2s and SHA-256 (8 vectors, 48 messages) |
| `psk-missing`: a missing PSK is taken as zeros | `src/root.zig` | red | 1: a responder without its PSK cannot answer, and can once it has it |
| `psk-unexpected`: a PSK given to a pattern without one is ignored | `src/root.zig` | red | 1: keys that the pattern does not use, or that are missing, are refused |
| `transcript-write`: the writer does not hash its ciphertext | `src/root.zig` | red | 9: a changed byte anywhere is refused, at the latest by the next message, and state is untouched by a refusal; a responder without its PSK cannot answer, and can once it has it; cacophony vectors: NK, XX, IK, IKpsk2 with BLAKE2s and SHA-256 (8 vectors, 48 messages); and 6 more |
| `transcript-read`: the reader does not hash the ciphertext | `src/root.zig` | red | 9: a changed byte anywhere is refused, at the latest by the next message, and state is untouched by a refusal; a responder without its PSK cannot answer, and can once it has it; cacophony vectors: NK, XX, IK, IKpsk2 with BLAKE2s and SHA-256 (8 vectors, 48 messages); and 6 more |
| `es-se`: es uses the keys of se | `src/root.zig` | red | 10: a changed byte anywhere is refused, at the latest by the next message, and state is untouched by a refusal; a responder without its PSK cannot answer, and can once it has it; cacophony vectors: NK, XX, IK, IKpsk2 with BLAKE2s and SHA-256 (8 vectors, 48 messages); and 7 more |
| `split-order`: the responder's directions are swapped | `src/root.zig` | red | 2: cacophony vectors: NK, XX, IK, IKpsk2 with BLAKE2s and SHA-256 (8 vectors, 48 messages); snow vectors: NK, XX, IK with BLAKE2s and SHA-256 (6 vectors, 26 messages) |
| `split-early`: split works before the handshake is finished | `src/root.zig` | red | 1: turns, early split, finished handshakes and small buffers |
| `ik-token-order`: IK sends its static key after ss instead of before | `src/root.zig` | red | 7: a changed byte anywhere is refused, at the latest by the next message, and state is untouched by a refusal; cacophony vectors: NK, XX, IK, IKpsk2 with BLAKE2s and SHA-256 (8 vectors, 48 messages); every truncated length is refused; and 4 more |
| `xx-se`: XX leaves out the initiator's authentication | `src/root.zig` | red | 2: cacophony vectors: NK, XX, IK, IKpsk2 with BLAKE2s and SHA-256 (8 vectors, 48 messages); snow vectors: NK, XX, IK with BLAKE2s and SHA-256 (6 vectors, 26 messages) |
| `forgery-commits`: a refused message still changes the state | `src/root.zig` | red | 1: a changed byte anywhere is refused, at the latest by the next message, and state is untouched by a refusal |
| `read-short`: a message shorter than its fixed fields is not refused up front | `src/root.zig` | red | 1: every truncated length is refused |
| `read-long`: a message over 65535 bytes is read | `src/root.zig` | red | 1: message length limit is 65535 on the wire |
| `write-long`: a message over 65535 bytes is written | `src/root.zig` | red | 1: message length limit is 65535 on the wire |
| `turn-write`: writing out of turn is allowed | `src/root.zig` | red | 1: turns, early split, finished handshakes and small buffers |
| `turn-read`: reading out of turn is allowed | `src/root.zig` | red | 1: turns, early split, finished handshakes and small buffers |
| `static-missing`: a missing static key is not noticed at init | `src/root.zig` | red | 1: keys that the pattern does not use, or that are missing, are refused |
| `wipe`: wipe leaves the keys in place | `src/root.zig` | red | 1: wipe leaves no key bytes |
