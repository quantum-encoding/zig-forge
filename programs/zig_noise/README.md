# zig_noise

`zig_noise` implements both sides of the Noise Protocol Framework (revision 34) handshakes
**NK, XX, IK and IKpsk2** with 25519, ChaChaPoly and BLAKE2s or SHA-256, and the transport
messages that follow them.

It is a freestanding-safe Zig module: no OS calls, no libc, no allocator, no dependencies.
Messages go into and come out of caller buffers, and the caller supplies the random bytes.
Every primitive is `std.crypto`'s. Audited on 25 Dec 2026: `AUDIT.md`.

```sh
zig build test            # published vectors, hostile input, fuzz corpus, freestanding check
zig build freestanding    # compile for x86_64-freestanding and aarch64-freestanding
python3 -I tools/mutate.py <zig> <work-dir>    # mutation tests (MUTATIONS.md)
tools/against_flynn/run.sh <zig> <work-dir>    # against another implementation (needs Go and a network)
```

Built and tested with the forge's patched Zig 0.17.0 only.

## Use

```zig
const noise = @import("zig_noise");
const P = noise.Protocol(.IK, .blake2s);

var hs = try P.Handshake.init(.{
    .role = .initiator,
    .prologue = "my-app v1",
    .ephemeral_secret = fresh_random_32_bytes, // never reuse
    .static = .fromSecret(my_secret),
    .remote_static = their_public,
});
defer hs.wipe();
const n = try hs.writeMessage("", &out);      // send out[0..n]
_ = try hs.readMessage(reply, &payload);      // from the peer
var t = try hs.split();
defer t.wipe();
const m = try t.send.encrypt("", "hello", &out);
```

What the caller must do:

- Give `ephemeral_secret` 32 fresh bytes from a cryptographic source for every handshake.
- With **XX**, decide whether `remoteStatic()` is an acceptable key. The handshake proves the
  peer holds that key, not that it is the right one.
- Know which payloads are protected. XX's first payload is in clear, and the first payload of
  NK, IK and IKpsk2 can be replayed (spec section 7.7).
- Deliver transport messages in order: `CipherState` counts nonces itself. Nothing here
  tolerates loss or reordering; `zig_wireguard` has its own transport for that.

A refused message changes nothing: `readMessage` and `writeMessage` either succeed or leave the
handshake as it was. A wiped handshake refuses every call that would use a key. Small-order public keys are refused. A key the pattern would not use (a PSK
given to IK, say) is an error rather than ignored.

## Anchors

| file | source | sha256 of the source | run by `zig build test` |
|---|---|---|---|
| `vectors/cacophony.json` | [cacophony `vectors/cacophony.txt` @ 8ee9d41e](https://github.com/haskell-cryptography/cacophony/blob/8ee9d41e34a1a596cfa3ab12aa4069ff87dc1247/vectors/cacophony.txt) (public domain) | `3bde7c09a6f349ee11c825c50fcc02649f8f02a47c857a459206b357f9386cae` | 8 of 8 vectors: every pattern with both hashes, 48 messages, handshake hashes |
| `vectors/snow.json` | [snow `tests/vectors/snow.txt` @ b202ffcf](https://github.com/mcginty/snow/blob/b202ffcf26c9b8c64fd67f75a8897f4b29af365a/tests/vectors/snow.txt) (MIT or Apache-2.0) | `69da433305fd045f6c9f01b656662a389d022688986fd39fbe7af009cd402fd3` | 6 of 6 vectors: NK, XX, IK with both hashes, 26 messages |

`tools/extract_vectors.py` cuts these subsets out of the published files and refuses a source
with another hash. Each message is compared byte for byte when written, and the *published*
bytes are what the reader is given. snow's file has no IKpsk2 vector for these ciphers.

`tools/against_flynn/` ran 4000 handshakes with random keys, prologues and payloads up to 65,000
bytes against [flynn/noise v1.1.0](https://github.com/flynn/noise), 500 for each pattern and hash:
every message, both transport directions and the handshake hash were the same bytes. For IKpsk2 this
is the second outside source.

20 tests in all; 41 mutations, all caught (`MUTATIONS.md`). Zig's fuzzer ran the handshake readers 15,041 times
(`zig build unit -Dllvm --fuzz=15K`) without a failure; it only reached 41 distinct paths, since random bytes
seldom pass the first authentication tag.

## Not supported

- Any other pattern (NN, KK, IX, one-way and deferred patterns, other PSK positions, `fallback`
  and so Noise Pipes), 448, AESGCM, SHA-512, BLAKE2b.
- `Rekey()` (section 11.3): no published vector was at hand to anchor it.
- Length framing, padding, negotiation, and out-of-order transport messages.

`docs/warp_gate-pake.md` answers whether this library plus a PAKE could close
`programs/warp_gate`'s gap.
