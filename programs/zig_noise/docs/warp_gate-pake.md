# Could zig_noise plus a PAKE close warp_gate's gap?

Yes for the key exchange, with a PAKE that does not exist in this tree yet, and only together
with the warp_gate changes listed below. zig_noise alone cannot. Nothing here is implemented and
`warp_gate` stays disabled (`ready = false`).

## The gap

Two devices share only a short code such as `warp-729-alpha`: 1000 numbers × 32 words = 32,000
codes, under 15 bits. `warp_gate` derives its key by hashing the code, so anyone who records one
encrypted chunk can try all 32,000 codes offline, at once.

## Why Noise alone does not fix it

- NK, IK and IKpsk2 need the responder's public key in advance. The two devices do not have it.
- XX needs nothing in advance but then authenticates nobody: a man in the middle completes it with
  each side.
- Using the code as a Noise PSK stops a passive listener but not an active one. An attacker who
  plays the peer once gets a message authenticated under a key derived from the code, and tests
  every code against it offline. Noise's PSKs are specified as 32-byte secrets for this reason.

## What a PAKE adds

A balanced PAKE turns the shared code into a strong key and gives an active attacker one guess
per protocol run, with nothing to test offline. Candidates, checked 25 Dec 2026:

- **CPace**, `draft-irtf-cfrg-cpace-21`: still an Internet-Draft. With ristretto255 it needs a map
  from uniform bytes to the group, which `std.crypto` has (`Ristretto255.fromUniform`).
- **SPAKE2**, RFC 9382 (Informational).

Either would be composed from `std.crypto` groups, and must be anchored on its document's own
test vectors before anything uses it. The document's status, and which of the two to use, is a
decision for whoever takes this on.

## How the two fit

1. Run `Noise_XX_25519_ChaChaPoly_BLAKE2s`. Both sides use throwaway static keys. The channel is
   now encrypted to *someone*.
2. Inside it, run the PAKE on the code, with `handshakeHash()` in the PAKE's channel identifier or
   associated data. A man in the middle has two different handshake hashes, so relaying the PAKE
   fails.
3. Exchange explicit key confirmation in both directions. Send no file name, size or data before
   the peer's confirmation verifies.
4. On a failed confirmation, end the session and burn the code. One failure is one guess: at
   32,000 codes, each allowed attempt gives an attacker 1 in 32,000.

This needs no change to zig_noise. Feeding the PAKE output into a Noise PSK pattern (XXpsk3 or
NNpsk0) would also work, but zig_noise implements neither.

## What warp_gate itself must change

A PAKE does not help while these stand. The first two were found by reading and running the code
on 25 Dec 2026.

- **Discovery gives the code away.** `WarpCode.hash()` is a plain hash of the code, broadcast on
  the local network and used for matching. Anyone who hears it can try all 32,000 codes. Split the
  code into a public part that finds the peer (the number) and a secret part that goes only into
  the PAKE, as magic-wormhole does; the secret part then needs more than one word from a list of 32.
- **A typed code does not give the sender's key.** `generate()` keeps 48 random bits but the text
  shows under 15, and `parse()` and `toString()` disagree about where the word index sits. Of 200
  generated codes, 194 changed when parsed and printed again, and none gave the receiver the
  sender's key.
- The wire format needs a session that is torn down on the first failure, with limits on attempts
  and time.
