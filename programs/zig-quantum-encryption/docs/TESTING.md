# Tests

## Unit tests

```bash
zig build test
```

Covers:
- Barrett reduction correctness
- NTT round-trip (f = NTT^-1(NTT(f)))
- Compress/decompress approximation
- Key generation validity
- Encapsulation/decapsulation round-trip

On a host whose glibc startup objects carry `.sframe` relocations (current Arch Linux), Zig's own
linker cannot link the native test executables; use `zig build test
-Dtarget=x86_64-linux-musl`. The library itself is unaffected.

## Differential Tests

`src/differential_std.zig` drives this library and Zig's independent `std.crypto` ML-KEM-768 and
ML-DSA-65 with the same seeds and demands byte-for-byte agreement: keys, ciphertexts, shared
secrets, cross-decapsulation, implicit-rejection secrets, deterministic v2 signatures across
contexts, cross-verification both ways, and identical accept/reject verdicts on 2000 mutated
signatures. It also pins the fact that v1 signatures are *not* accepted by a standard verifier.
`std` is a test-only dependency.

## Constant-Time Guard

```bash
zig build ct-check      # needs python3; ~1 minute
```

See [CONSTANT-TIME.md](CONSTANT-TIME.md).

## Known Answer Tests (KAT)

NIST provides official test vectors at:
https://csrc.nist.gov/projects/cryptographic-algorithm-validation-program

NIST ACVP KATs (from the `usnistgov/ACVP-Server` gen-val JSON) are integrated
and run under `zig build test`:
- `src/ml_kem_tier1_anchors.zig` — FIPS 203 ML-KEM-768 keyGen (`d, z → ek, dk`),
  encaps (`ek, m → c, K`) and decaps (`dk, c → K`), byte-exact, plus a decaps
  implicit-rejection negative vector.
- `src/ml_dsa_tier1_anchors.zig` — FIPS 204 ML-DSA-65 keyGen (`ξ → pk, sk`,
  `ML-DSA-keyGen-FIPS204` tcId 26) and sigGen from
  `ML-DSA-sigGen-FIPS204/internalProjection.json` **tgId 10 = deterministic,
  internal interface, externalMu = false** (tcId 136), byte-exact, plus the
  matching verify and three verify-reject vectors (tampered sig / message / key).
- `src/nist_vectors.zig` — a second independent ACVP decaps vector and FIPS 203
  size assertions.

- `src/acvp_kats.zig` — all ACVP cases for ML-KEM-768 and ML-DSA-65 that this library has a function for,
  with the external interface and its contexts, hedged and deterministic (`testdata/acvp/SOURCES.md`).
- `src/sums.zig` — CCTV's cases for a matrix that needs more hash output than usual and for a comparison
  that ends at a zero, and the sums over many tests of CCTV (ML-DSA) and Go (ML-KEM).

HashML-DSA and ACVP's `externalMu = true` mode are not implemented, and nothing here covers them.

Larger ones are not kept here. `zig build vectors` builds a tool that reads Wycheproof's JSON files and
computes the sums over 10,000 or a million tests; `zig build oqs` builds one that compares keys, ciphertexts,
secrets and signatures with liboqs, damaged ones too.

The hybrid KEM has its own checked-in vectors — combiner-only ones verified
against an independent Python implementation, and a full-path fixed-seed
vector — in [`HYBRID-V2.md`](HYBRID-V2.md); `zig build
hybrid-vectors` regenerates them.
