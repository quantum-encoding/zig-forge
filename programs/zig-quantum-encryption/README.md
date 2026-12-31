# zig-quantum-encryption

Post-quantum cryptography in Zig: key exchange with ML-KEM-768 (NIST FIPS 203), signatures with ML-DSA-65 (NIST
FIPS 204), and a hybrid that joins ML-KEM-768 with X25519. For Zig, C, Rust and WebAssembly. No dependencies.

```sh
zig build -Doptimize=ReleaseSafe     # static and shared library; C header: include/quantum_vault.h
zig build test
```

Never ship a debug build: it is not constant-time, and `zig build` without `-Doptimize=` makes one.

## Use from Zig

The module is `quantum_crypto`.

```zig
const pqc = @import("quantum_crypto");

// A shared secret of 32 bytes: the recipient makes the keys, the sender needs only ek.
const kp = try pqc.hybrid.keyGen();
const sent = try pqc.hybrid.encapsV2(&kp.ek);          // send sent.ct, use sent.K
const secret = pqc.hybrid.decapsV2(&kp.dk, &sent.ct);  // the same as sent.K

// A signature. The verifier must give the same context.
const keys = try pqc.dsa.keyGen(null);
const sig = try pqc.dsa.signWithContext(&keys.sk, "message", "my-app/v1", true);
const ok = pqc.dsa.verifyWithContext(&keys.pk, "message", "my-app/v1", &sig);
```

ML-KEM-768 alone is `pqc.kem`: `keyGen768`, `encaps768` and `decaps768Checked`.

Decapsulation reports no error for a ciphertext that was changed; as the standard demands, it gives another secret.
Use the secret with authenticated encryption, which then fails.

## Which function

| | For new data | Only for old data |
|---|---|---|
| Signature | `signWithContext`, `verifyWithContext`; C: `qv_mldsa65_sign_v2`, `qv_mldsa65_verify_v2` | `sign`, `verify`; C: `qv_mldsa65_sign`, `qv_mldsa65_verify` |
| Hybrid | `encapsV2`, `decapsV2`; C: `qv_hybrid_encaps_v2`, `qv_hybrid_decaps_v2` | `encaps`, `decaps`; C: `qv_hybrid_encaps`, `qv_hybrid_decaps` |

Other ML-DSA-65 implementations can verify only signatures of the new kind. Neither a signature nor a ciphertext
says which kind it is, so your program has to know. The hybrid is a format of this library, given byte by byte in
[docs/HYBRID-V2.md](docs/HYBRID-V2.md); others do not read it.

## Other languages and systems

- **Rust:** the crate `quantum-vault-sys`; see [docs/README.md](docs/README.md).
- **Other systems:** `zig build cross` makes the libraries for macOS, Linux, Windows, iOS and Android.
- **WebAssembly:** `zig build wasm`, with `worker/quantum-vault.js` for JavaScript.
  `worker/index.js` is an example that hands out secret keys over HTTP: never put it on the net.
- **`secrets`,** a small encrypted store for API keys: `zig build secrets`, see [tools/SECRETS_README.md](tools/SECRETS_README.md).

## Limits

- ML-KEM-768 and ML-DSA-65 only: no ML-KEM-512 or -1024, no ML-DSA-44 or -87, no HashML-DSA.
- The code avoids branches and divisions on secrets, and tests look for them, but the time was not measured.
  [docs/CONSTANT-TIME.md](docs/CONSTANT-TIME.md) says what is checked and what is not.
- An operation needs up to 144 KB of stack in a release build.

The output is compared byte for byte with NIST's own test vectors and with Zig's standard library:
[docs/TESTING.md](docs/TESTING.md).

## License

MIT License
