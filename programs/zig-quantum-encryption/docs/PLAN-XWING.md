# Plan: replace the hybrid KEM (v1, v2) with standard X-Wing

**Status:** proposed 3 Dec 2026, for a later session; not started. Rich: "keeping v1 serves nothing"
(he is the only user).

## Why

- **The NSA advisory of 2 Dec 2026** asks for an immediate move to post-quantum cryptography. Its
  inventory step flags every elliptic curve except P-384 and P-521. Filippo Valsorda reads that as
  256-bit curves (P-256, X25519, Ed25519) likely being weaker than thought, with no new concern
  about ML-KEM or ML-DSA, and advises moving key exchange to ML-KEM hybrids. Sources:
  [Valsorda](https://words.filippo.io/nsa-advisory/),
  [The Register](https://www.theregister.com/security/2026/12/02/nsa-pushes-post-quantum-cryptography-but-quantum-computers-not-the-cause/5314095).
- **Every consumer calls v1.** The library exports v1 (`qv_hybrid_encaps`/`decaps`) and v2
  (`qv_hybrid_encaps_v2`/`decaps_v2`). [HYBRID-V2.md](HYBRID-V2.md) calls v1 "legacy — decapsulate
  existing data only" and says new code should use v2. The wallet, block-vote and ztransfer all call
  v1, and the wallet's own copy of the bindings (`quantum-crypto-sys`) predates v2 and does not
  declare it.
- **v2 is not interoperable.** It has X-Wing's layout (1216-byte public key, 1120-byte ciphertext)
  and X-Wing's combiner inputs, but derives the key with HKDF-SHA3-256 under its own label, so only
  this library can read it. Standard X-Wing is what `@noble/post-quantum` exports as `XWing`
  (checked: 0.5.4, `hybrid.js`, in `websites/silent_stones/node_modules`). Implementing X-Wing
  exactly lets a browser or Worker using noble talk to the Zig, Rust and Go builds.
- **Nothing to stay compatible with.** No other users, and no stored ciphertexts: the wallet uses the
  hybrid only for guardian keys "for future encrypted messaging" (`src-tauri/src/commands/guardian.rs`,
  `src/lib/stores/guardian.ts`), keeping public keys and no ciphertexts. So v1 and v2 are removed, not
  deprecated, and no data is migrated.

## Decisions

1. **X-Wing exactly as specified** in draft-connolly-cfrg-xwing-kem (pin the revision when starting;
   this library's docs cite -10), key generation from a 32-byte seed included, proven by the draft's
   test vectors. Not "X-Wing-like".
2. **v1 and v2 are removed**: `qv_hybrid_*`, `hybrid.zig`'s two combiners, `tools/hybrid_vectors.zig`.
3. **Named for the standard**: `qv_xwing_*` in the C ABI, `XWing` in Rust and JS.
4. **One source of bindings.** Consumers depend on this library's own crate, header and WASM package
   instead of keeping copies. The copies are how the wallet missed v2.
5. **Unchanged:** ML-KEM-768 and ML-DSA-65 themselves (FIPS 203/204), and TLS, which browsers,
   Cloudflare and Go already run as the ML-KEM hybrid.

## X-Wing, as I understand it (verify every byte against the pinned draft)

- Public key: ML-KEM-768 `ek` (1184) ‖ X25519 `pk` (32) = 1216 bytes, as today.
- Ciphertext: ML-KEM-768 `ct` (1088) ‖ X25519 ephemeral `pk` (32) = 1120 bytes, as today.
- Secret key: a 32-byte seed, expanded with SHAKE-256 into ML-KEM-768's `(d, z)` and the X25519
  secret. Today's 2432-byte expanded secret key goes away, so existing keys are regenerated.
- Shared secret: SHA3-256 over `ss_M`, `ss_X`, `ct_X`, `pk_X` and the draft's 6-byte label.

These are from memory of the draft. The implementation takes its bytes from the pinned revision, and
the draft's vectors decide.

## Work, in order

### 1. The library (this folder)
- `src/xwing.zig`: key generation from a seed, encapsulation, decapsulation, plus deterministic
  variants for the vectors.
- Tests: the draft's vectors (in `testdata/xwing/`), round trips, a wrong key giving a different
  secret, `ct_probe` coverage of decapsulation.
- C ABI: `qv_xwing_keygen`, `qv_xwing_keygen_from_seed`, `qv_xwing_encaps`, `qv_xwing_decaps`, sizes.
  Remove `qv_hybrid_*`; regenerate `include/quantum_vault.h` with `tools/gen_header.zig`.
- WASM build and `worker/quantum-vault.js`: `XWing` in place of the hybrid.
- Docs: `XWING.md` replaces `HYBRID-V2.md`; update `CLAIMS-AUDIT.md`, `TAURI_INTEGRATION.md` and the
  README's architecture box.

### 2. Rust
- `quantum-vault-sys/` (this library's crate): an `xwing` module; drop `hybrid.rs`.
- `~/work/rust_programs/quantum-vault-rs` (the pure-Rust port, "byte-for-byte compatible" with the
  Zig library and its WASM build): add X-Wing against the same vectors; drop its hybrid.

### 3. Consumers
- **Quantum Vault wallet** (`tauri_apps/quantum_vault`): replace the `src-tauri/quantum-crypto-sys`
  copy with a path dependency on this library's `quantum-vault-sys`. Rename the
  `quantum_hybrid_encaps`/`decaps` commands to `quantum_xwing_*` (`commands/quantum.rs`,
  `commands/mod.rs`, `lib.rs`, `src/lib/quantum.ts`). Regenerate guardian keys, since the secret
  key becomes a seed.
- **block-vote** (`tauri_apps/block-vote`): the same, for its `quantum-vault-sys` copy.
- **ztransfer** (`go_programs/ztransfer`, and its copy `tauri_apps/ztransfer-public`): cgo against
  `qv_xwing_*`, rebuild `libs/lib/*`. Both peers must change together, so bump the pairing protocol
  version: an old peer is refused rather than silently deriving a different key.
- **quantum-quote-generator**: refresh its vendored `zig-src/zig-quantum-encryption`, or point it at
  zig-forge.
- **The `quantum-vault` Worker**: redeploy with the new WASM.
- Leave alone: `experiments/audit/walletcore-public` (an audit snapshot) and the `qv-*` wallet
  worktrees.

### 4. Cross-implementation check
A script (e.g. `tools/xwing_cross.mjs`, run with node) in which noble's `XWing` encapsulates and the
Zig, Rust and Go builds decapsulate, and the reverse; all of them agree on the draft's vectors.

## Done means

- `zig build test` passes here, the draft's X-Wing vectors included.
- `cargo test` passes in `quantum-vault-sys` and `quantum-vault-rs`, on the same vectors.
- The cross-check passes in both directions for noble ↔ Zig, Rust and Go.
- No `qv_hybrid_` remains in `~/work` outside the audit snapshot and the worktrees.
- The wallet regenerates guardian keys and round-trips through its Tauri commands.
- Two ztransfer peers pair and transfer; a peer on the old version is refused.

## Not in this plan

- ML-KEM-1024 and ML-DSA-87 (what CNSA 2.0 requires): only for US national-security customers.
- Hybrid signatures (ML-DSA-65 + Ed25519): the README lists them as future.
- An external audit of this implementation: worth doing before offering it as a product.
- `websites/silent_stones` (and its `pq-auth.ts` copies in the forum template and voidnote-website):
  ML-DSA-65 session tokens through noble, unaffected.

## Related, done 3 Dec 2026

The M5's SSH client now prefers `mlkem768x25519-sha256` (`~/.ssh/config`; macOS's
`/etc/ssh/crypto.conf` was forcing `ecdh-sha2-nistp256` first). The M2 needs the same three lines.
