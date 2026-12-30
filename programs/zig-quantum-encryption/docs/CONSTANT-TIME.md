# What the library does about side channels and bad input

What is done:
- **No division on secret data, on any target.** Every reduction in ML-KEM goes through
  `ml_kem.modQ`, and every one in ML-DSA through `ml_dsa.modReduce`, `decompose`, `power2Round`
  and `centerReduce`: multiplies, arithmetic shifts and masks only. A `/`, `%` or `@mod` by a
  constant is only constant-time if the compiler lowers it to a multiply, and LLVM does not do
  that on wasm32 in any mode, nor at `-Oz` elsewhere — the precondition for the KyberSlash
  attacks. Each replacement is proven equal to its mathematical definition by exhaustive test.
- **`zig build ct-check` enforces it.** It compiles every secret-handling entry point for nine
  target/mode pairs, reads the emitted assembly, and fails on any divide instruction or
  software-divide call in cryptographic code. (The only divides it permits are `std.crypto`'s
  Keccak sponge dividing a public byte count by its rate.)
- ML-KEM decapsulation compares all of the re-encrypted ciphertext and picks the real or the
  implicit-rejection secret with a mask. That mask, and those that make a polynomial of the message
  bits, go through a volatile read: compilers turn masks that they see through into branches
- **`zig build ct-taint` runs the code under valgrind** (Linux) with the secrets marked as undefined, in
  ReleaseFast and ReleaseSmall, and fails if a branch or an address depends on one, but for the
  places that `tools/ct_taint.py` names, where the standards decide by what is sampled or the value
  is public. For ML-KEM encapsulation and decapsulation there are none
- ML-DSA's norm check and signature packing centre coefficients and take absolute values with
  masks: no branch on the sign of a secret coefficient
- ML-DSA signing scrubs unpacked secret polynomials, the masking seed and the per-signature
  randomness on every exit path; ML-KEM and the hybrid KEM scrub their intermediate secrets the
  same way (`std.crypto.secureZero`)
- The stack that an operation used is overwritten after it (`src/wipe.zig`): the compiler makes copies
  that no `secureZero` of a variable reaches. `src/wipe_tests.zig` looks for what is left, in all four
  modes. Results, and registers, are not covered

What is not claimed:
- ML-DSA signing contains the rejection-sampling loops FIPS 204 mandates; their iteration count
  depends on secret data by design, as in every ML-DSA implementation
- `ct-check` looks for divides, on nine targets; `ct-taint` sees only the machine that it runs on, and
  what its compiler made of the code. ReleaseSafe adds a branch to every sum that could overflow. Nothing was
  measured, so a blanket "constant time" statement is still not one this repository can back
- **Debug builds are not constant-time and must not be shipped**; `zig build` without
  `-Doptimize=` is Debug. `zig build cross` and `zig build wasm` pick release modes themselves

## Input Validation

- `encaps768` and `encapsInternal768` run the FIPS 203 §7.2 modulus check and reject a
  non-canonical encapsulation key.
- `validateDecapsulationKey768` / `decaps768Checked` run the FIPS 203 §7.3 check: the stored
  `H(ek)` must match the embedded key, and that key must itself be canonical. A corrupt
  decapsulation key otherwise yields a well-formed but wrong secret for every ciphertext with no
  error, because implicit rejection looks like success by design. The C ABI checks on every
  call (`QV_MLKEM_INVALID_DK`, `QV_HYBRID_INVALID_SK`); Zig callers that validated a key once at
  import may keep using `decaps768`, as FIPS 203 permits.
- ML-DSA signing refuses a secret key with coefficients that no key generation makes
  (`error.InvalidSecretKey`, `QV_MLDSA_INVALID_SK`).

## Decapsulation Failure Rate

| Parameter Set | Failure Probability |
|--------------|-------------------|
| ML-KEM-512 | 2^-138.8 |
| ML-KEM-768 | 2^-164.8 |
| ML-KEM-1024 | 2^-174.8 |

## Implicit Rejection

If decapsulation detects tampering, it returns a pseudorandom value derived from the secret `z` rather than failing. This prevents oracle attacks.
