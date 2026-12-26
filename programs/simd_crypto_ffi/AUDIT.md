# Audit of simd_crypto_ffi

26 December 2026, by a session that did not write the code, from commit `92eb792d`. Zig 0.17.0 with the
forge's patches and Zig 0.16.0, x86_64 Linux.

## Read

All of `src/` and `build.zig`, asking what a server, a sender of dust or the author of a transaction can do to a
wallet that uses the C functions, and what a caller can get wrong without an error.

## Found and mended

- **Coin selection** joined every coin of a wallet when a few would do, chose coins that cost more to spend than
  they hold, and could offer change too small to relay. It starts from largest-first's result now, which it
  only leaves for a lower fee, or the same fee with no change or fewer inputs.
- **Outputs larger than P2WPKH** (Taproot, P2WSH, P2PKH) were not paid for. `extra_output_vsize` in the parameters
  is for them. It takes the last four reserved bytes, so callers that set those to 0 get what they had.
- **A copied builder** pointed to the output scripts of the original. Outputs hold their script themselves.
- **The size estimate** of the builder was too low, by 1 vbyte for one input and more for many, so the fee rate was below
  the one asked for. It is exact for signatures of the greatest length.
- **Public keys** were given for private keys above the order of the curve, which signing refuses.
- **Sums** of inputs or outputs that do not fit in 64 bits saturated, and two saturated sums passed for equal
  when signing.
- **Parsing** refused witness items above 10,000 bytes or 500 in number, which are valid (BIP-342), and took lengths
  written longer than they need to be, which Bitcoin Core does not. Counts are bounded by the bytes that are left.
- The notes on Merkle proofs named the wrong CVE, and `quantum_zig_version` a fixed version.
- The conformance suite's scalar build had SIMD code on x86_64.

## Run

| What | Result |
|---|---|
| `zig build test`, empty cache | 594 of 594, with Zig 0.17.0 and 0.16.0 |
| The module's tests as a 32-bit ARM program (QEMU) | 100 of 100 |
| Coin selection against a second implementation in Python and the old code; every subset of the wallets of up to 11 coins | 17,952,748 wallets, 11,834,409 of them with every subset of no more inputs than largest-first takes, none of which was better: never a higher fee than largest-first, nor more inputs |
| Signing, HD keys, addresses, whole transactions, parsing and Merkle proofs against coincurve 20, python-bitcoinlib 0.12.2, bip32 and bech32 | before: 12,883,366 cases, with the differences listed above; after: 5,643,925, and two differences: python-bitcoinlib takes lengths written too long (225), and only the library reads transactions without inputs (1,017) |
| 34 changes to the code, one at a time | a test fails for each |
| `zig-lens --strict` | clean |

Of 256 coins, the search may stop at its limit of 100,000 steps before the best selection. In 112 of
those wallets the old search had one that was cheaper, by at most 10.5% of the fee.

## For callers

- `quantum_bitcoin_txid` and `quantum_bitcoin_parse_tx` read the transaction at the start of the buffer and ignore what
  follows. `raw_size` says where it ends.
- `tx_count` of a Merkle proof has to come from a source that the proof's sender does not control. Whoever
  chooses it chooses the depth.

## Not looked at, and left

- The archives as they are linked by other programs, and iOS and Android devices.
- Timing by measurement. The curve, the hashes and the ciphers are those of `std.crypto`.
- Taproot signing, PSBT and multisig: the library has none.
