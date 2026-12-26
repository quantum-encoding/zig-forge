//! Quantum Vault FFI - Unified Post-Quantum Cryptography API
//!
//! Combines ML-KEM-768 (FIPS 203), ML-DSA-65 (FIPS 204), and Hybrid ML-KEM+X25519
//! for Rust/Tauri integration in cryptocurrency wallet applications.
//!
//! All types use `extern struct` for C ABI compatibility.
//! Memory management: caller allocates, library fills.
//! Thread safety: no global state.
//!
//! Version: 1.2.1 (see `VERSION_STRING`; quantum-vault-sys/build.rs refuses a
//! static library whose embedded string does not match it)

const std = @import("std");
const ml_kem = @import("ml_kem_api.zig");
const ml_dsa = @import("ml_dsa.zig");
const hybrid = @import("hybrid.zig");
const wipe = @import("wipe.zig");

// ============================================================================
// Algorithm Size Constants
// ============================================================================

// ML-KEM-768 (FIPS 203)
pub const MLKEM768_EK_SIZE: usize = 1184; // Encapsulation key (public)
pub const MLKEM768_DK_SIZE: usize = 2400; // Decapsulation key (private)
pub const MLKEM768_CT_SIZE: usize = 1088; // Ciphertext
pub const MLKEM768_SS_SIZE: usize = 32; // Shared secret

// ML-DSA-65 (FIPS 204)
pub const MLDSA65_PK_SIZE: usize = 1952; // Public key
pub const MLDSA65_SK_SIZE: usize = 4032; // Secret key
pub const MLDSA65_SIG_SIZE: usize = 3309; // Signature
pub const MLDSA65_SEED_SIZE: usize = 32; // Seed for deterministic keygen

// Hybrid ML-KEM-768 + X25519
pub const HYBRID_EK_SIZE: usize = 1216; // 1184 + 32
pub const HYBRID_DK_SIZE: usize = 2432; // 2400 + 32
pub const HYBRID_CT_SIZE: usize = 1120; // 1088 + 32
pub const HYBRID_SS_SIZE: usize = 32; // Combined shared secret

// ============================================================================
// Unified Error Codes
// ============================================================================

pub const QvError = enum(c_int) {
    success = 0,

    // General errors (-1 to -9)
    invalid_parameter = -1,
    rng_failure = -2,
    memory_error = -3,

    // ML-KEM errors (-10 to -19)
    mlkem_invalid_ek = -10,
    mlkem_invalid_dk = -11,
    mlkem_invalid_ct = -12,
    mlkem_encaps_failed = -13,
    mlkem_decaps_failed = -14,
    mlkem_keygen_failed = -15,

    // ML-DSA errors (-20 to -29)
    mldsa_invalid_pk = -20,
    mldsa_invalid_sk = -21,
    mldsa_invalid_sig = -22,
    mldsa_signing_failed = -23,
    mldsa_verification_failed = -24,
    mldsa_keygen_failed = -25,

    // Hybrid errors (-30 to -39)
    hybrid_keygen_failed = -30,
    hybrid_encaps_failed = -31,
    hybrid_decaps_failed = -32,
    hybrid_invalid_pk = -33,
    hybrid_invalid_sk = -34,
};

// ============================================================================
// ML-KEM-768 Types (extern struct for C ABI)
// ============================================================================

pub const QvMlKemEncapsKey = extern struct {
    data: [MLKEM768_EK_SIZE]u8,
};

pub const QvMlKemDecapsKey = extern struct {
    data: [MLKEM768_DK_SIZE]u8,
};

pub const QvMlKemCiphertext = extern struct {
    data: [MLKEM768_CT_SIZE]u8,
};

pub const QvMlKemKeyPair = extern struct {
    ek: QvMlKemEncapsKey,
    dk: QvMlKemDecapsKey,
};

pub const QvMlKemEncapsResult = extern struct {
    shared_secret: [MLKEM768_SS_SIZE]u8,
    ciphertext: QvMlKemCiphertext,
};

// ============================================================================
// ML-DSA-65 Types
// ============================================================================

pub const QvMlDsaPublicKey = extern struct {
    data: [MLDSA65_PK_SIZE]u8,
};

pub const QvMlDsaSecretKey = extern struct {
    data: [MLDSA65_SK_SIZE]u8,
};

pub const QvMlDsaSignature = extern struct {
    data: [MLDSA65_SIG_SIZE]u8,
};

pub const QvMlDsaKeyPair = extern struct {
    pk: QvMlDsaPublicKey,
    sk: QvMlDsaSecretKey,
};

// ML-DSA FFI @ptrCast soundness guards.
//
// qv_mldsa65_sign / qv_mldsa65_verify @ptrCast between these extern wire structs
// and the internal (non-extern) ml_dsa key/sig structs. That reinterpret is only
// sound while both sides are a single `[N]u8` of identical length. Turn any
// future field-addition or size drift into a COMPILE error here, rather than a
// silent out-of-bounds reinterpret at the C boundary.
comptime {
    if (@sizeOf(QvMlDsaSecretKey) != @sizeOf(ml_dsa.SecretKey))
        @compileError("QvMlDsaSecretKey vs ml_dsa.SecretKey size mismatch — @ptrCast in qv_mldsa65_sign is unsound");
    if (@sizeOf(QvMlDsaPublicKey) != @sizeOf(ml_dsa.PublicKey))
        @compileError("QvMlDsaPublicKey vs ml_dsa.PublicKey size mismatch — @ptrCast in qv_mldsa65_verify is unsound");
    if (@sizeOf(QvMlDsaSignature) != @sizeOf(ml_dsa.Signature))
        @compileError("QvMlDsaSignature vs ml_dsa.Signature size mismatch — @ptrCast in qv_mldsa65_verify is unsound");
}

// ============================================================================
// Hybrid ML-KEM+X25519 Types
// ============================================================================

pub const QvHybridEncapsKey = extern struct {
    data: [HYBRID_EK_SIZE]u8,
};

pub const QvHybridDecapsKey = extern struct {
    data: [HYBRID_DK_SIZE]u8,
};

pub const QvHybridCiphertext = extern struct {
    data: [HYBRID_CT_SIZE]u8,
};

pub const QvHybridKeyPair = extern struct {
    ek: QvHybridEncapsKey,
    dk: QvHybridDecapsKey,
};

pub const QvHybridEncapsResult = extern struct {
    shared_secret: [HYBRID_SS_SIZE]u8,
    ciphertext: QvHybridCiphertext,
};

// ============================================================================
// ML-KEM-768 API
// ============================================================================

/// What the functions here use of the stack for keys and secrets before they are copied out;
/// what is called from here wipes its own.
const stack_depth = 32 * 1024;

/// Generate ML-KEM-768 key pair for key encapsulation
export fn qv_mlkem768_keygen(keypair: *QvMlKemKeyPair) QvError {
    return wipe.call(stack_depth, mlkem768Keygen, .{keypair});
}

fn mlkem768Keygen(keypair: *QvMlKemKeyPair) QvError {
    const result = ml_kem.keyGen768() catch |err| return switch (err) {
        error.RandomnessFailure => .rng_failure,
        else => .mlkem_keygen_failed,
    };
    @memcpy(&keypair.ek.data, &result.ek.data);
    @memcpy(&keypair.dk.data, &result.dk.data);
    return .success;
}

/// Encapsulate: generate shared secret and ciphertext using public key
export fn qv_mlkem768_encaps(
    ek: *const QvMlKemEncapsKey,
    result: *QvMlKemEncapsResult,
) QvError {
    return wipe.call(stack_depth, mlkem768Encaps, .{ ek, result });
}

fn mlkem768Encaps(
    ek: *const QvMlKemEncapsKey,
    result: *QvMlKemEncapsResult,
) QvError {
    var mlkem_ek: ml_kem.EncapsulationKey768 = undefined;
    @memcpy(&mlkem_ek.data, &ek.data);

    const encaps_result = ml_kem.encaps768(&mlkem_ek) catch |err| return switch (err) {
        error.RandomnessFailure => .rng_failure,
        error.InvalidEncapsulationKey => .mlkem_invalid_ek,
        else => .mlkem_encaps_failed,
    };
    @memcpy(&result.shared_secret, &encaps_result.K);
    @memcpy(&result.ciphertext.data, &encaps_result.c.data);
    return .success;
}

/// Decapsulate: recover shared secret from ciphertext using private key
export fn qv_mlkem768_decaps(
    dk: *const QvMlKemDecapsKey,
    ct: *const QvMlKemCiphertext,
    shared_secret: *[MLKEM768_SS_SIZE]u8,
) QvError {
    return wipe.call(stack_depth, mlkem768Decaps, .{ dk, ct, shared_secret });
}

fn mlkem768Decaps(
    dk: *const QvMlKemDecapsKey,
    ct: *const QvMlKemCiphertext,
    shared_secret: *[MLKEM768_SS_SIZE]u8,
) QvError {
    var mlkem_dk: ml_kem.DecapsulationKey768 = undefined;
    @memcpy(&mlkem_dk.data, &dk.data);

    var mlkem_ct: ml_kem.Ciphertext768 = undefined;
    @memcpy(&mlkem_ct.data, &ct.data);

    // The key crosses a language boundary here, so it gets the FIPS 203 §7.3 check every time:
    // a corrupt key would otherwise yield a well-formed wrong secret with `QV_SUCCESS`.
    const ss = ml_kem.decaps768Checked(&mlkem_dk, &mlkem_ct) catch |err| return switch (err) {
        error.InvalidDecapsulationKey => .mlkem_invalid_dk,
        else => .mlkem_decaps_failed,
    };
    @memcpy(shared_secret, &ss);
    return .success;
}

// ============================================================================
// ML-DSA-65 API
// ============================================================================

/// Generate ML-DSA-65 key pair with optional deterministic seed
export fn qv_mldsa65_keygen(
    keypair: *QvMlDsaKeyPair,
    seed: ?*const [MLDSA65_SEED_SIZE]u8,
) QvError {
    return wipe.call(stack_depth, mldsa65Keygen, .{ keypair, seed });
}

fn mldsa65Keygen(
    keypair: *QvMlDsaKeyPair,
    seed: ?*const [MLDSA65_SEED_SIZE]u8,
) QvError {
    const result = ml_dsa.keyGen(seed) catch |err| return switch (err) {
        error.RandomnessFailure => .rng_failure,
        error.SigningFailed => .mldsa_keygen_failed,
        error.ContextTooLong, error.InvalidSecretKey => unreachable, // key generation takes no context
    };
    @memcpy(&keypair.pk.data, &result.pk.data);
    @memcpy(&keypair.sk.data, &result.sk.data);
    return .success;
}

/// Generate ML-DSA-65 key pair with random seed
export fn qv_mldsa65_keygen_random(keypair: *QvMlDsaKeyPair) QvError {
    return qv_mldsa65_keygen(keypair, null);
}

/// Sign message with ML-DSA-65 (with randomization option)
export fn qv_mldsa65_sign(
    sk: *const QvMlDsaSecretKey,
    message: ?[*]const u8,
    message_len: usize,
    signature: *QvMlDsaSignature,
    randomized: bool,
) QvError {
    const msg: []const u8 = if (message_len == 0) "" else (message orelse return .invalid_parameter)[0..message_len];
    const secret_key: *const ml_dsa.SecretKey = @ptrCast(sk);
    const sig = ml_dsa.sign(secret_key, msg, randomized) catch |err| return switch (err) {
        error.RandomnessFailure => .rng_failure,
        error.SigningFailed => .mldsa_signing_failed,
        error.InvalidSecretKey => .mldsa_invalid_sk,
        error.ContextTooLong => unreachable, // the internal interface has no context
    };
    @memcpy(&signature.data, &sig.data);
    return .success;
}

/// Sign message with randomized ML-DSA-65
export fn qv_mldsa65_sign_randomized(
    sk: *const QvMlDsaSecretKey,
    message: ?[*]const u8,
    message_len: usize,
    signature: *QvMlDsaSignature,
) QvError {
    return qv_mldsa65_sign(sk, message, message_len, signature, true);
}

/// Sign message with deterministic ML-DSA-65
export fn qv_mldsa65_sign_deterministic(
    sk: *const QvMlDsaSecretKey,
    message: ?[*]const u8,
    message_len: usize,
    signature: *QvMlDsaSignature,
) QvError {
    return qv_mldsa65_sign(sk, message, message_len, signature, false);
}

/// Verify ML-DSA-65 signature
export fn qv_mldsa65_verify(
    pk: *const QvMlDsaPublicKey,
    message: ?[*]const u8,
    message_len: usize,
    signature: *const QvMlDsaSignature,
) QvError {
    const msg: []const u8 = if (message_len == 0) "" else (message orelse return .invalid_parameter)[0..message_len];
    const public_key: *const ml_dsa.PublicKey = @ptrCast(pk);
    const sig: *const ml_dsa.Signature = @ptrCast(signature);

    if (ml_dsa.verify(public_key, msg, sig)) {
        return .success;
    }
    return .mldsa_verification_failed;
}

/// Sign with the standard ML-DSA.Sign interface (FIPS 204 Algorithm 2):
/// mu = H(tr ‖ 0x00 ‖ context_len ‖ context ‖ message).
///
/// Interoperable with every conforming ML-DSA-65 implementation. `qv_mldsa65_sign` uses the
/// internal framing mu = H(tr ‖ message) and is NOT: its signatures verify only with
/// `qv_mldsa65_verify`. Layouts and sizes are identical; only the framing differs, and a
/// signature does not record which was used - the verifier must call the matching function.
///
/// `message` and `context` may be NULL when their length is 0. `context_len` above 255 returns
/// QV_ERROR_INVALID_PARAMETER.
export fn qv_mldsa65_sign_v2(
    sk: *const QvMlDsaSecretKey,
    message: ?[*]const u8,
    message_len: usize,
    context: ?[*]const u8,
    context_len: usize,
    signature: *QvMlDsaSignature,
    randomized: bool,
) QvError {
    const msg: []const u8 = if (message_len == 0) "" else (message orelse return .invalid_parameter)[0..message_len];
    const ctx: []const u8 = if (context_len == 0) "" else (context orelse return .invalid_parameter)[0..context_len];
    const secret_key: *const ml_dsa.SecretKey = @ptrCast(sk);
    const sig = ml_dsa.signWithContext(secret_key, msg, ctx, randomized) catch |err| return switch (err) {
        error.RandomnessFailure => .rng_failure,
        error.SigningFailed => .mldsa_signing_failed,
        error.InvalidSecretKey => .mldsa_invalid_sk,
        error.ContextTooLong => .invalid_parameter,
    };
    @memcpy(&signature.data, &sig.data);
    return .success;
}

/// Verify a signature made by `qv_mldsa65_sign_v2` or by any conforming ML-DSA-65 signer.
export fn qv_mldsa65_verify_v2(
    pk: *const QvMlDsaPublicKey,
    message: ?[*]const u8,
    message_len: usize,
    context: ?[*]const u8,
    context_len: usize,
    signature: *const QvMlDsaSignature,
) QvError {
    const msg: []const u8 = if (message_len == 0) "" else (message orelse return .invalid_parameter)[0..message_len];
    const ctx: []const u8 = if (context_len == 0) "" else (context orelse return .invalid_parameter)[0..context_len];
    const public_key: *const ml_dsa.PublicKey = @ptrCast(pk);
    const sig: *const ml_dsa.Signature = @ptrCast(signature);
    if (ml_dsa.verifyWithContext(public_key, msg, ctx, sig)) return .success;
    return .mldsa_verification_failed;
}

// ============================================================================
// Hybrid ML-KEM+X25519 API
// ============================================================================

/// Generate hybrid key pair (ML-KEM-768 + X25519)
export fn qv_hybrid_keygen(keypair: *QvHybridKeyPair) QvError {
    return wipe.call(stack_depth, hybridKeygen, .{keypair});
}

fn hybridKeygen(keypair: *QvHybridKeyPair) QvError {
    const result = hybrid.keyGen() catch return .hybrid_keygen_failed;
    @memcpy(&keypair.ek.data, &result.ek);
    @memcpy(&keypair.dk.data, &result.dk);
    return .success;
}

/// Hybrid encapsulation, v1 combiner: SHA3-256("HYBRID-ML-KEM-768-X25519-v1" ‖ ss_M ‖ ss_X).
/// Kept for data that must decapsulate under `qv_hybrid_decaps`; new data
/// should use `qv_hybrid_encaps_v2`.
export fn qv_hybrid_encaps(
    ek: *const QvHybridEncapsKey,
    result: *QvHybridEncapsResult,
) QvError {
    return wipe.call(stack_depth, hybridEncaps, .{ ek, result, hybrid.Version.v1 });
}

/// Hybrid decapsulation, v1 combiner.
export fn qv_hybrid_decaps(
    dk: *const QvHybridDecapsKey,
    ct: *const QvHybridCiphertext,
    shared_secret: *[HYBRID_SS_SIZE]u8,
) QvError {
    return wipe.call(stack_depth, hybridDecaps, .{ dk, ct, shared_secret });
}

fn hybridDecaps(
    dk: *const QvHybridDecapsKey,
    ct: *const QvHybridCiphertext,
    shared_secret: *[HYBRID_SS_SIZE]u8,
) QvError {
    if (!hybrid.validateDecapsulationKey(&dk.data)) return .hybrid_invalid_sk;
    const ss = hybrid.decaps(&dk.data, &ct.data);
    @memcpy(shared_secret, &ss);
    return .success;
}

/// Hybrid encapsulation, v2 combiner:
/// HKDF-SHA3-256(salt = "", IKM = ss_M ‖ ss_X ‖ ct_X ‖ pk_X, info = "HYBRID-ML-KEM-768-X25519-v2", L = 32).
/// Key and ciphertext layouts are identical to v1; only the derived secret
/// differs. The ciphertext does not record which version produced it — the
/// decapsulator must call the matching `qv_hybrid_decaps_v2`.
export fn qv_hybrid_encaps_v2(
    ek: *const QvHybridEncapsKey,
    result: *QvHybridEncapsResult,
) QvError {
    return wipe.call(stack_depth, hybridEncaps, .{ ek, result, hybrid.Version.v2 });
}

/// Hybrid decapsulation, v2 combiner.
export fn qv_hybrid_decaps_v2(
    dk: *const QvHybridDecapsKey,
    ct: *const QvHybridCiphertext,
    shared_secret: *[HYBRID_SS_SIZE]u8,
) QvError {
    return wipe.call(stack_depth, hybridDecapsV2, .{ dk, ct, shared_secret });
}

fn hybridDecapsV2(
    dk: *const QvHybridDecapsKey,
    ct: *const QvHybridCiphertext,
    shared_secret: *[HYBRID_SS_SIZE]u8,
) QvError {
    if (!hybrid.validateDecapsulationKey(&dk.data)) return .hybrid_invalid_sk;
    const ss = hybrid.decapsV2(&dk.data, &ct.data);
    @memcpy(shared_secret, &ss);
    return .success;
}

/// The bare v2 combiner, for cross-implementation known-answer tests:
/// out = HKDF-SHA3-256(salt = "", IKM = ss_m ‖ ss_x ‖ ct_x ‖ pk_x, info = "HYBRID-ML-KEM-768-X25519-v2", L = 32).
export fn qv_hybrid_combine_v2(
    ss_m: *const [32]u8,
    ss_x: *const [32]u8,
    ct_x: *const [32]u8,
    pk_x: *const [32]u8,
    out: *[HYBRID_SS_SIZE]u8,
) void {
    out.* = hybrid.combineSecretsV2(ss_m, ss_x, ct_x, pk_x);
}

fn hybridEncaps(ek: *const QvHybridEncapsKey, result: *QvHybridEncapsResult, version: hybrid.Version) QvError {
    const encaps_result = hybrid.encapsVersioned(&ek.data, version) catch |err| return switch (err) {
        error.InvalidPublicKey => .hybrid_invalid_pk,
        else => .hybrid_encaps_failed,
    };
    @memcpy(&result.shared_secret, &encaps_result.K);
    @memcpy(&result.ciphertext.data, &encaps_result.ct);
    return .success;
}

// ============================================================================
// Utility Functions
// ============================================================================

/// Securely zero memory, robustly defeating compiler Dead-Store Elimination.
///
/// The previous implementation did `@memset` followed by a single volatile read
/// of byte 0. That does NOT prevent DSE: the writes have no observed effect
/// (only one byte is read back), so an optimizer is free to drop the whole
/// `@memset`. `std.crypto.secureZero` writes through a `volatile` slice, so every
/// store is an observable side effect the compiler must emit.
export fn qv_secure_zero(ptr: [*]u8, len: usize) void {
    std.crypto.secureZero(u8, ptr[0..len]);
}

/// Constant-time comparison (prevents timing attacks)
export fn qv_constant_time_eq(a: [*]const u8, b: [*]const u8, len: usize) bool {
    var diff: u8 = 0;
    for (0..len) |i| {
        diff |= a[i] ^ b[i];
    }
    return diff == 0;
}

/// Library version string. Bump on every change to the C ABI or to any
/// wire-format-affecting algorithm: quantum-vault-sys/build.rs reads this
/// literal from the source and refuses to link a prebuilt archive that does
/// not embed the same string, so a stale library fails the build instead of
/// silently shipping old code.
pub const VERSION_STRING = "quantum-vault-pqc-1.2.1";

/// Get library version string
export fn qv_version() [*:0]const u8 {
    return VERSION_STRING;
}

// ============================================================================
// Size Query Functions (for dynamic languages)
// ============================================================================

// ML-KEM-768 sizes
export fn qv_mlkem768_ek_size() usize {
    return MLKEM768_EK_SIZE;
}
export fn qv_mlkem768_dk_size() usize {
    return MLKEM768_DK_SIZE;
}
export fn qv_mlkem768_ct_size() usize {
    return MLKEM768_CT_SIZE;
}
export fn qv_mlkem768_ss_size() usize {
    return MLKEM768_SS_SIZE;
}

// ML-DSA-65 sizes
export fn qv_mldsa65_pk_size() usize {
    return MLDSA65_PK_SIZE;
}
export fn qv_mldsa65_sk_size() usize {
    return MLDSA65_SK_SIZE;
}
export fn qv_mldsa65_sig_size() usize {
    return MLDSA65_SIG_SIZE;
}

// Hybrid sizes
export fn qv_hybrid_ek_size() usize {
    return HYBRID_EK_SIZE;
}
export fn qv_hybrid_dk_size() usize {
    return HYBRID_DK_SIZE;
}
export fn qv_hybrid_ct_size() usize {
    return HYBRID_CT_SIZE;
}
export fn qv_hybrid_ss_size() usize {
    return HYBRID_SS_SIZE;
}

// ============================================================================
// C Header (for Rust bindgen and C consumers)
// ============================================================================

pub const C_HEADER =
    \\/**
    \\ * Quantum Vault Post-Quantum Cryptography Library
    \\ *
    \\ * FIPS 203 (ML-KEM-768) + FIPS 204 (ML-DSA-65) + Hybrid ML-KEM+X25519
    \\ *
    \\ * Auto-generated from quantum_vault_ffi.zig
    \\ * Do not edit manually.
    \\ *
    \\ * Version: 1.2.1 (qv_version() returns "quantum-vault-pqc-1.2.1")
    \\ */
    \\
    \\#ifndef QUANTUM_VAULT_H
    \\#define QUANTUM_VAULT_H
    \\
    \\#include <stddef.h>
    \\#include <stdint.h>
    \\#include <stdbool.h>
    \\
    \\#ifdef __cplusplus
    \\extern "C" {
    \\#endif
    \\
    \\/* ========================================================================== */
    \\/* Size Constants                                                              */
    \\/* ========================================================================== */
    \\
    \\/* ML-KEM-768 (FIPS 203) */
    \\#define QV_MLKEM768_EK_SIZE   1184   /* Encapsulation key (public) */
    \\#define QV_MLKEM768_DK_SIZE   2400   /* Decapsulation key (private) */
    \\#define QV_MLKEM768_CT_SIZE   1088   /* Ciphertext */
    \\#define QV_MLKEM768_SS_SIZE   32     /* Shared secret */
    \\
    \\/* ML-DSA-65 (FIPS 204) */
    \\#define QV_MLDSA65_PK_SIZE    1952   /* Public key */
    \\#define QV_MLDSA65_SK_SIZE    4032   /* Secret key */
    \\#define QV_MLDSA65_SIG_SIZE   3309   /* Signature */
    \\#define QV_MLDSA65_SEED_SIZE  32     /* Seed */
    \\
    \\/* Hybrid ML-KEM-768 + X25519 */
    \\#define QV_HYBRID_EK_SIZE     1216   /* Encapsulation key */
    \\#define QV_HYBRID_DK_SIZE     2432   /* Decapsulation key */
    \\#define QV_HYBRID_CT_SIZE     1120   /* Ciphertext */
    \\#define QV_HYBRID_SS_SIZE     32     /* Shared secret */
    \\
    \\/* ========================================================================== */
    \\/* Error Codes                                                                 */
    \\/* ========================================================================== */
    \\
    \\typedef enum {
    \\    QV_SUCCESS = 0,
    \\
    \\    /* General errors (-1 to -9) */
    \\    QV_INVALID_PARAMETER = -1,
    \\    QV_RNG_FAILURE = -2,
    \\    QV_MEMORY_ERROR = -3,
    \\
    \\    /* ML-KEM errors (-10 to -19) */
    \\    QV_MLKEM_INVALID_EK = -10,
    \\    QV_MLKEM_INVALID_DK = -11,
    \\    QV_MLKEM_INVALID_CT = -12,
    \\    QV_MLKEM_ENCAPS_FAILED = -13,
    \\    QV_MLKEM_DECAPS_FAILED = -14,
    \\    QV_MLKEM_KEYGEN_FAILED = -15,
    \\
    \\    /* ML-DSA errors (-20 to -29) */
    \\    QV_MLDSA_INVALID_PK = -20,
    \\    QV_MLDSA_INVALID_SK = -21,
    \\    QV_MLDSA_INVALID_SIG = -22,
    \\    QV_MLDSA_SIGNING_FAILED = -23,
    \\    QV_MLDSA_VERIFICATION_FAILED = -24,
    \\    QV_MLDSA_KEYGEN_FAILED = -25,
    \\
    \\    /* Hybrid errors (-30 to -39) */
    \\    QV_HYBRID_KEYGEN_FAILED = -30,
    \\    QV_HYBRID_ENCAPS_FAILED = -31,
    \\    QV_HYBRID_DECAPS_FAILED = -32,
    \\    QV_HYBRID_INVALID_PK = -33,
    \\    QV_HYBRID_INVALID_SK = -34
    \\} QvError;
    \\
    \\/* ========================================================================== */
    \\/* ML-KEM-768 Types                                                            */
    \\/* ========================================================================== */
    \\
    \\typedef struct { uint8_t data[QV_MLKEM768_EK_SIZE]; } QvMlKemEncapsKey;
    \\typedef struct { uint8_t data[QV_MLKEM768_DK_SIZE]; } QvMlKemDecapsKey;
    \\typedef struct { uint8_t data[QV_MLKEM768_CT_SIZE]; } QvMlKemCiphertext;
    \\
    \\typedef struct {
    \\    QvMlKemEncapsKey ek;
    \\    QvMlKemDecapsKey dk;
    \\} QvMlKemKeyPair;
    \\
    \\typedef struct {
    \\    uint8_t shared_secret[QV_MLKEM768_SS_SIZE];
    \\    QvMlKemCiphertext ciphertext;
    \\} QvMlKemEncapsResult;
    \\
    \\/* ========================================================================== */
    \\/* ML-DSA-65 Types                                                             */
    \\/* ========================================================================== */
    \\
    \\typedef struct { uint8_t data[QV_MLDSA65_PK_SIZE]; } QvMlDsaPublicKey;
    \\typedef struct { uint8_t data[QV_MLDSA65_SK_SIZE]; } QvMlDsaSecretKey;
    \\typedef struct { uint8_t data[QV_MLDSA65_SIG_SIZE]; } QvMlDsaSignature;
    \\
    \\typedef struct {
    \\    QvMlDsaPublicKey pk;
    \\    QvMlDsaSecretKey sk;
    \\} QvMlDsaKeyPair;
    \\
    \\/* ========================================================================== */
    \\/* Hybrid Types                                                                */
    \\/* ========================================================================== */
    \\
    \\typedef struct { uint8_t data[QV_HYBRID_EK_SIZE]; } QvHybridEncapsKey;
    \\typedef struct { uint8_t data[QV_HYBRID_DK_SIZE]; } QvHybridDecapsKey;
    \\typedef struct { uint8_t data[QV_HYBRID_CT_SIZE]; } QvHybridCiphertext;
    \\
    \\typedef struct {
    \\    QvHybridEncapsKey ek;
    \\    QvHybridDecapsKey dk;
    \\} QvHybridKeyPair;
    \\
    \\typedef struct {
    \\    uint8_t shared_secret[QV_HYBRID_SS_SIZE];
    \\    QvHybridCiphertext ciphertext;
    \\} QvHybridEncapsResult;
    \\
    \\/* ========================================================================== */
    \\/* ML-KEM-768 API                                                              */
    \\/* ========================================================================== */
    \\
    \\/**
    \\ * Generate ML-KEM-768 key pair for key encapsulation.
    \\ *
    \\ * @param keypair Output: generated key pair
    \\ * @return QV_SUCCESS on success, error code on failure
    \\ */
    \\QvError qv_mlkem768_keygen(QvMlKemKeyPair* keypair);
    \\
    \\/**
    \\ * Encapsulate: generate shared secret and ciphertext.
    \\ *
    \\ * @param ek Input: encapsulation key (public)
    \\ * @param result Output: shared secret and ciphertext
    \\ * @return QV_SUCCESS on success, error code on failure
    \\ */
    \\QvError qv_mlkem768_encaps(const QvMlKemEncapsKey* ek, QvMlKemEncapsResult* result);
    \\
    \\/**
    \\ * Decapsulate: recover shared secret from ciphertext.
    \\ *
    \\ * @param dk Input: decapsulation key (private)
    \\ * @param ct Input: ciphertext
    \\ * @param shared_secret Output: 32-byte shared secret
    \\ * @return QV_SUCCESS on success, error code on failure
    \\ */
    \\QvError qv_mlkem768_decaps(const QvMlKemDecapsKey* dk, const QvMlKemCiphertext* ct,
    \\                           uint8_t shared_secret[QV_MLKEM768_SS_SIZE]);
    \\
    \\/* ========================================================================== */
    \\/* ML-DSA-65 API                                                               */
    \\/* ========================================================================== */
    \\
    \\/**
    \\ * Generate ML-DSA-65 key pair with optional deterministic seed.
    \\ *
    \\ * @param keypair Output: generated key pair
    \\ * @param seed Input: optional 32-byte seed (NULL for random)
    \\ * @return QV_SUCCESS on success, error code on failure
    \\ */
    \\QvError qv_mldsa65_keygen(QvMlDsaKeyPair* keypair, const uint8_t seed[QV_MLDSA65_SEED_SIZE]);
    \\
    \\/**
    \\ * Generate ML-DSA-65 key pair with random seed.
    \\ */
    \\QvError qv_mldsa65_keygen_random(QvMlDsaKeyPair* keypair);
    \\
    \\/**
    \\ * Sign message with ML-DSA-65.
    \\ *
    \\ * @param sk Input: secret key
    \\ * @param message Input: message to sign
    \\ * @param message_len Input: message length
    \\ * @param signature Output: signature
    \\ * @param randomized Input: true for randomized signing
    \\ * @return QV_SUCCESS on success, error code on failure
    \\ */
    \\QvError qv_mldsa65_sign(const QvMlDsaSecretKey* sk, const uint8_t* message,
    \\                        size_t message_len, QvMlDsaSignature* signature, bool randomized);
    \\
    \\/**
    \\ * Sign message with randomized ML-DSA-65.
    \\ */
    \\QvError qv_mldsa65_sign_randomized(const QvMlDsaSecretKey* sk, const uint8_t* message,
    \\                                   size_t message_len, QvMlDsaSignature* signature);
    \\
    \\/**
    \\ * Sign message with deterministic ML-DSA-65.
    \\ */
    \\QvError qv_mldsa65_sign_deterministic(const QvMlDsaSecretKey* sk, const uint8_t* message,
    \\                                      size_t message_len, QvMlDsaSignature* signature);
    \\
    \\/**
    \\ * Verify ML-DSA-65 signature.
    \\ *
    \\ * @param pk Input: public key
    \\ * @param message Input: signed message
    \\ * @param message_len Input: message length
    \\ * @param signature Input: signature to verify
    \\ * @return QV_SUCCESS if valid, QV_MLDSA_VERIFICATION_FAILED if invalid
    \\ */
    \\QvError qv_mldsa65_verify(const QvMlDsaPublicKey* pk, const uint8_t* message,
    \\                          size_t message_len, const QvMlDsaSignature* signature);
    \\
    \\/**
    \\ * Sign with the STANDARD ML-DSA.Sign interface (FIPS 204 Algorithm 2):
    \\ *   mu = H(tr || 0x00 || context_len || context || message)
    \\ *
    \\ * Interoperable with every conforming ML-DSA-65 implementation. qv_mldsa65_sign
    \\ * uses the internal framing mu = H(tr || message) and is NOT: its signatures
    \\ * verify only with qv_mldsa65_verify. Sizes and layouts are identical; a
    \\ * signature does not record its framing, so the verifier must call the
    \\ * matching function. Use the _v2 pair for all new signatures.
    \\ *
    \\ * @param context Input: domain-separation string, may be NULL if context_len is 0
    \\ * @param context_len Input: 0..255; larger returns QV_INVALID_PARAMETER
    \\ * @param randomized Input: true = hedged (recommended), false = deterministic
    \\ */
    \\QvError qv_mldsa65_sign_v2(const QvMlDsaSecretKey* sk, const uint8_t* message,
    \\                           size_t message_len, const uint8_t* context,
    \\                           size_t context_len, QvMlDsaSignature* signature,
    \\                           bool randomized);
    \\
    \\/**
    \\ * Verify a signature made by qv_mldsa65_sign_v2 or by any conforming
    \\ * ML-DSA-65 signer using the same context.
    \\ *
    \\ * @return QV_SUCCESS if valid, QV_MLDSA_VERIFICATION_FAILED if invalid
    \\ */
    \\QvError qv_mldsa65_verify_v2(const QvMlDsaPublicKey* pk, const uint8_t* message,
    \\                             size_t message_len, const uint8_t* context,
    \\                             size_t context_len, const QvMlDsaSignature* signature);
    \\
    \\/* ========================================================================== */
    \\/* Hybrid API                                                                  */
    \\/* ========================================================================== */
    \\
    \\/**
    \\ * Generate hybrid key pair (ML-KEM-768 + X25519).
    \\ *
    \\ * @param keypair Output: generated key pair
    \\ * @return QV_SUCCESS on success, error code on failure
    \\ */
    \\QvError qv_hybrid_keygen(QvHybridKeyPair* keypair);
    \\
    \\/*
    \\ * Two shared-secret combiners share one key/ciphertext layout. The
    \\ * ciphertext carries no version marker: encapsulate and decapsulate with
    \\ * the SAME version. Use v2 for new data; v1 exists for data already
    \\ * produced with it. Full definition: docs/HYBRID-V2.md.
    \\ *
    \\ *   v1: K = SHA3-256("HYBRID-ML-KEM-768-X25519-v1" || ss_M || ss_X)
    \\ *   v2: K = HKDF-SHA3-256(salt = "", IKM = ss_M || ss_X || ct_X || pk_X,
    \\ *                         info = "HYBRID-ML-KEM-768-X25519-v2", L = 32)
    \\ *       (RFC 5869 with HMAC-SHA3-256; IKM order per X-Wing,
    \\ *        draft-connolly-cfrg-xwing-kem-10 section 5.3)
    \\ */
    \\
    \\/**
    \\ * Hybrid encapsulation, v1 combiner.
    \\ *
    \\ * @param ek Input: encapsulation key
    \\ * @param result Output: shared secret and ciphertext
    \\ * @return QV_SUCCESS on success, QV_HYBRID_INVALID_PK for a malformed key,
    \\ *         other error code on failure
    \\ */
    \\QvError qv_hybrid_encaps(const QvHybridEncapsKey* ek, QvHybridEncapsResult* result);
    \\
    \\/**
    \\ * Hybrid decapsulation, v1 combiner.
    \\ *
    \\ * @param dk Input: decapsulation key
    \\ * @param ct Input: ciphertext
    \\ * @param shared_secret Output: 32-byte shared secret
    \\ * @return QV_SUCCESS on success, error code on failure
    \\ */
    \\QvError qv_hybrid_decaps(const QvHybridDecapsKey* dk, const QvHybridCiphertext* ct,
    \\                         uint8_t shared_secret[QV_HYBRID_SS_SIZE]);
    \\
    \\/**
    \\ * Hybrid encapsulation, v2 combiner (recommended for new data).
    \\ * Same parameters and layout as qv_hybrid_encaps; only the derived
    \\ * shared secret differs.
    \\ */
    \\QvError qv_hybrid_encaps_v2(const QvHybridEncapsKey* ek, QvHybridEncapsResult* result);
    \\
    \\/**
    \\ * Hybrid decapsulation, v2 combiner. Must be paired with
    \\ * qv_hybrid_encaps_v2; decapsulating a v2 ciphertext with the v1
    \\ * function (or vice versa) yields a different, useless secret.
    \\ */
    \\QvError qv_hybrid_decaps_v2(const QvHybridDecapsKey* dk, const QvHybridCiphertext* ct,
    \\                            uint8_t shared_secret[QV_HYBRID_SS_SIZE]);
    \\
    \\/**
    \\ * The bare v2 combiner, exposed for cross-implementation known-answer
    \\ * tests. Not needed for normal use.
    \\ *
    \\ * out = HKDF-SHA3-256(salt = "", IKM = ss_m || ss_x || ct_x || pk_x,
    \\ *                     info = "HYBRID-ML-KEM-768-X25519-v2", L = 32)
    \\ */
    \\void qv_hybrid_combine_v2(const uint8_t ss_m[32], const uint8_t ss_x[32],
    \\                          const uint8_t ct_x[32], const uint8_t pk_x[32],
    \\                          uint8_t out[QV_HYBRID_SS_SIZE]);
    \\
    \\/* ========================================================================== */
    \\/* Utility Functions                                                           */
    \\/* ========================================================================== */
    \\
    \\/**
    \\ * Securely zero memory (prevents compiler optimization).
    \\ */
    \\void qv_secure_zero(uint8_t* ptr, size_t len);
    \\
    \\/**
    \\ * Constant-time comparison (prevents timing attacks).
    \\ */
    \\bool qv_constant_time_eq(const uint8_t* a, const uint8_t* b, size_t len);
    \\
    \\/**
    \\ * Get library version string.
    \\ */
    \\const char* qv_version(void);
    \\
    \\/* ========================================================================== */
    \\/* Size Query Functions                                                        */
    \\/* ========================================================================== */
    \\
    \\size_t qv_mlkem768_ek_size(void);
    \\size_t qv_mlkem768_dk_size(void);
    \\size_t qv_mlkem768_ct_size(void);
    \\size_t qv_mlkem768_ss_size(void);
    \\size_t qv_mldsa65_pk_size(void);
    \\size_t qv_mldsa65_sk_size(void);
    \\size_t qv_mldsa65_sig_size(void);
    \\size_t qv_hybrid_ek_size(void);
    \\size_t qv_hybrid_dk_size(void);
    \\size_t qv_hybrid_ct_size(void);
    \\size_t qv_hybrid_ss_size(void);
    \\
    \\#ifdef __cplusplus
    \\}
    \\#endif
    \\
    \\#endif /* QUANTUM_VAULT_H */
;

// ============================================================================
// Tests
// ============================================================================

test "ML-KEM-768 FFI round-trip" {
    var keypair: QvMlKemKeyPair = undefined;
    try std.testing.expectEqual(QvError.success, qv_mlkem768_keygen(&keypair));

    var encaps_result: QvMlKemEncapsResult = undefined;
    try std.testing.expectEqual(QvError.success, qv_mlkem768_encaps(&keypair.ek, &encaps_result));

    var decaps_secret: [MLKEM768_SS_SIZE]u8 = undefined;
    try std.testing.expectEqual(QvError.success, qv_mlkem768_decaps(&keypair.dk, &encaps_result.ciphertext, &decaps_secret));

    try std.testing.expect(std.mem.eql(u8, &encaps_result.shared_secret, &decaps_secret));
}

test "ML-DSA-65 FFI sign/verify" {
    var keypair: QvMlDsaKeyPair = undefined;
    try std.testing.expectEqual(QvError.success, qv_mldsa65_keygen_random(&keypair));

    const message = "Test message for ML-DSA-65";
    var signature: QvMlDsaSignature = undefined;
    try std.testing.expectEqual(QvError.success, qv_mldsa65_sign_deterministic(&keypair.sk, message.ptr, message.len, &signature));

    try std.testing.expectEqual(QvError.success, qv_mldsa65_verify(&keypair.pk, message.ptr, message.len, &signature));

    // Wrong message should fail
    const wrong_message = "Wrong message";
    try std.testing.expectEqual(QvError.mldsa_verification_failed, qv_mldsa65_verify(&keypair.pk, wrong_message.ptr, wrong_message.len, &signature));
}

test "Hybrid FFI round-trip" {
    var keypair: QvHybridKeyPair = undefined;
    try std.testing.expectEqual(QvError.success, qv_hybrid_keygen(&keypair));

    var encaps_result: QvHybridEncapsResult = undefined;
    try std.testing.expectEqual(QvError.success, qv_hybrid_encaps(&keypair.ek, &encaps_result));

    var decaps_secret: [HYBRID_SS_SIZE]u8 = undefined;
    try std.testing.expectEqual(QvError.success, qv_hybrid_decaps(&keypair.dk, &encaps_result.ciphertext, &decaps_secret));

    try std.testing.expect(std.mem.eql(u8, &encaps_result.shared_secret, &decaps_secret));
}

test "Hybrid FFI v2 round-trip" {
    var keypair: QvHybridKeyPair = undefined;
    try std.testing.expectEqual(QvError.success, qv_hybrid_keygen(&keypair));

    var encaps_result: QvHybridEncapsResult = undefined;
    try std.testing.expectEqual(QvError.success, qv_hybrid_encaps_v2(&keypair.ek, &encaps_result));

    var decaps_secret: [HYBRID_SS_SIZE]u8 = undefined;
    try std.testing.expectEqual(QvError.success, qv_hybrid_decaps_v2(&keypair.dk, &encaps_result.ciphertext, &decaps_secret));
    try std.testing.expect(std.mem.eql(u8, &encaps_result.shared_secret, &decaps_secret));

    // Mixing versions over the same ciphertext must not agree.
    var v1_secret: [HYBRID_SS_SIZE]u8 = undefined;
    try std.testing.expectEqual(QvError.success, qv_hybrid_decaps(&keypair.dk, &encaps_result.ciphertext, &v1_secret));
    try std.testing.expect(!std.mem.eql(u8, &encaps_result.shared_secret, &v1_secret));
}

test "Hybrid FFI v2 combiner KAT" {
    var out: [HYBRID_SS_SIZE]u8 = undefined;
    qv_hybrid_combine_v2(&hybrid.kat_ss_m, &hybrid.kat_ss_x, &hybrid.kat_ct_x, &hybrid.kat_pk_x, &out);
    const expected = hybrid.hexToArray(32, "22de6874d487bc9a0e2e68679f914ef2b3df2a4e4bb09a8ffed1095ce4dfd3e0");
    try std.testing.expectEqualSlices(u8, &expected, &out);
}

test "Version string" {
    try std.testing.expectEqualStrings("quantum-vault-pqc-1.2.1", std.mem.span(qv_version()));
    try std.testing.expectEqualStrings(VERSION_STRING, std.mem.span(qv_version()));
}

test "Size query functions" {
    try std.testing.expectEqual(@as(usize, 1184), qv_mlkem768_ek_size());
    try std.testing.expectEqual(@as(usize, 2400), qv_mlkem768_dk_size());
    try std.testing.expectEqual(@as(usize, 1088), qv_mlkem768_ct_size());
    try std.testing.expectEqual(@as(usize, 32), qv_mlkem768_ss_size());

    try std.testing.expectEqual(@as(usize, 1952), qv_mldsa65_pk_size());
    try std.testing.expectEqual(@as(usize, 4032), qv_mldsa65_sk_size());
    try std.testing.expectEqual(@as(usize, 3309), qv_mldsa65_sig_size());

    try std.testing.expectEqual(@as(usize, 1216), qv_hybrid_ek_size());
    try std.testing.expectEqual(@as(usize, 2432), qv_hybrid_dk_size());
    try std.testing.expectEqual(@as(usize, 1120), qv_hybrid_ct_size());
    try std.testing.expectEqual(@as(usize, 32), qv_hybrid_ss_size());
}

test "Utility functions" {
    var data = [_]u8{ 1, 2, 3, 4, 5 };
    qv_secure_zero(&data, data.len);
    try std.testing.expect(std.mem.eql(u8, &data, &[_]u8{ 0, 0, 0, 0, 0 }));

    const a = [_]u8{ 1, 2, 3 };
    const b = [_]u8{ 1, 2, 3 };
    const c = [_]u8{ 1, 2, 4 };
    try std.testing.expect(qv_constant_time_eq(&a, &b, 3));
    try std.testing.expect(!qv_constant_time_eq(&a, &c, 3));
}

/// FFI panic seal. Any panic that reaches here — a safety-check trip in a
/// ReleaseSafe build, an `@compileError`-guarded invariant, etc. — is converted
/// into an immediate `abort()` so it can never unwind across the C ABI into the
/// Rust host (which would be undefined behaviour).
fn ffiPanic(msg: []const u8, ret_addr: ?usize) noreturn {
    @branchHint(.cold);
    _ = ret_addr;
    std.debug.print("FATAL ZIG FFI PANIC: {s}\n", .{msg});
    std.process.abort();
}

/// Zig 0.16 panic interface: the root module must expose `pub const panic` as a
/// namespace. `std.debug.FullPanic` wraps `ffiPanic` and supplies all the safety
/// entry points (outOfBounds, unwrapNull, integerOverflow, …), each of which
/// funnels into `ffiPanic`. The previous `pub fn panic(msg, *StackTrace, usize)`
/// form only worked via a deprecated 0.16 compat shim and would silently revert
/// to the default handler in a future toolchain.
pub const panic = std.debug.FullPanic(ffiPanic);

test "FFI: ML-DSA-65 v2 (standard interface) round trip, context binding and limits" {
    var kp: QvMlDsaKeyPair = undefined;
    try std.testing.expectEqual(QvError.success, qv_mldsa65_keygen(&kp, null));
    const msg = "ffi v2";
    const ctx = "quantum-vault/v2";
    var sig: QvMlDsaSignature = undefined;

    try std.testing.expectEqual(QvError.success, qv_mldsa65_sign_v2(&kp.sk, msg.ptr, msg.len, ctx.ptr, ctx.len, &sig, true));
    try std.testing.expectEqual(QvError.success, qv_mldsa65_verify_v2(&kp.pk, msg.ptr, msg.len, ctx.ptr, ctx.len, &sig));
    // the context is bound; and the legacy verifier must not accept a standard signature
    try std.testing.expectEqual(QvError.mldsa_verification_failed, qv_mldsa65_verify_v2(&kp.pk, msg.ptr, msg.len, "other".ptr, 5, &sig));
    try std.testing.expectEqual(QvError.mldsa_verification_failed, qv_mldsa65_verify(&kp.pk, msg.ptr, msg.len, &sig));

    // NULL context is valid exactly when its length is zero
    try std.testing.expectEqual(QvError.success, qv_mldsa65_sign_v2(&kp.sk, msg.ptr, msg.len, null, 0, &sig, false));
    try std.testing.expectEqual(QvError.success, qv_mldsa65_verify_v2(&kp.pk, msg.ptr, msg.len, null, 0, &sig));
    try std.testing.expectEqual(QvError.invalid_parameter, qv_mldsa65_sign_v2(&kp.sk, msg.ptr, msg.len, null, 4, &sig, false));

    const long = &@as([256]u8, @splat('c'));
    try std.testing.expectEqual(QvError.success, qv_mldsa65_sign_v2(&kp.sk, msg.ptr, msg.len, long.ptr, 255, &sig, false));
    try std.testing.expectEqual(QvError.invalid_parameter, qv_mldsa65_sign_v2(&kp.sk, msg.ptr, msg.len, long.ptr, 256, &sig, false));
    try std.testing.expectEqual(QvError.mldsa_verification_failed, qv_mldsa65_verify_v2(&kp.pk, msg.ptr, msg.len, long.ptr, 256, &sig));
}

test "FFI: a corrupt decapsulation key is an error, not a silently wrong secret" {
    var kp: QvMlKemKeyPair = undefined;
    try std.testing.expectEqual(QvError.success, qv_mlkem768_keygen(&kp));
    var enc: QvMlKemEncapsResult = undefined;
    try std.testing.expectEqual(QvError.success, qv_mlkem768_encaps(&kp.ek, &enc));
    var ss: [MLKEM768_SS_SIZE]u8 = undefined;
    try std.testing.expectEqual(QvError.success, qv_mlkem768_decaps(&kp.dk, &enc.ciphertext, &ss));
    try std.testing.expectEqualSlices(u8, &enc.shared_secret, &ss);

    var bad = kp.dk;
    bad.data[1152 + 17] ^= 0x04; // inside the embedded encapsulation key
    try std.testing.expectEqual(QvError.mlkem_invalid_dk, qv_mlkem768_decaps(&bad, &enc.ciphertext, &ss));

    var hkp: QvHybridKeyPair = undefined;
    try std.testing.expectEqual(QvError.success, qv_hybrid_keygen(&hkp));
    var henc: QvHybridEncapsResult = undefined;
    try std.testing.expectEqual(QvError.success, qv_hybrid_encaps_v2(&hkp.ek, &henc));
    var hss: [HYBRID_SS_SIZE]u8 = undefined;
    try std.testing.expectEqual(QvError.success, qv_hybrid_decaps_v2(&hkp.dk, &henc.ciphertext, &hss));
    var hbad = hkp.dk;
    hbad.data[2336 + 3] ^= 0x80; // the stored H(ek) of the ML-KEM half
    try std.testing.expectEqual(QvError.hybrid_invalid_sk, qv_hybrid_decaps_v2(&hbad, &henc.ciphertext, &hss));
    try std.testing.expectEqual(QvError.hybrid_invalid_sk, qv_hybrid_decaps(&hbad, &henc.ciphertext, &hss));
}

test "FFI: an empty message may be NULL, and a damaged ML-DSA secret key is an error" {
    var kp: QvMlDsaKeyPair = undefined;
    try std.testing.expectEqual(QvError.success, qv_mldsa65_keygen(&kp, &@as([32]u8, @splat(1))));
    var sig: QvMlDsaSignature = undefined;
    const m = "x";
    try std.testing.expectEqual(QvError.success, qv_mldsa65_sign(&kp.sk, null, 0, &sig, false));
    try std.testing.expectEqual(QvError.success, qv_mldsa65_verify(&kp.pk, m, 0, &sig));
    try std.testing.expectEqual(QvError.invalid_parameter, qv_mldsa65_verify(&kp.pk, null, 1, &sig));
    try std.testing.expectEqual(QvError.success, qv_mldsa65_sign_v2(&kp.sk, null, 0, null, 0, &sig, false));
    try std.testing.expectEqual(QvError.success, qv_mldsa65_verify_v2(&kp.pk, m, 0, null, 0, &sig));
    try std.testing.expectEqual(QvError.invalid_parameter, qv_mldsa65_verify_v2(&kp.pk, null, 1, null, 0, &sig));
    try std.testing.expectEqual(QvError.invalid_parameter, qv_mldsa65_sign_v2(&kp.sk, null, 1, null, 0, &sig, false));
    try std.testing.expectEqual(QvError.invalid_parameter, qv_mldsa65_sign(&kp.sk, null, 1, &sig, false));

    // The first and the last byte of s1 and s2, each half of them.
    for ([_]usize{ 128, 128 + 11 * 128 - 1 }) |at| for ([_]u8{ 0x90, 0x09 }) |bad| {
        var sk = kp.sk;
        std.mem.asBytes(&sk)[at] = bad;
        try std.testing.expectEqual(QvError.mldsa_invalid_sk, qv_mldsa65_sign(&sk, m, 1, &sig, false));
        try std.testing.expectEqual(QvError.mldsa_invalid_sk, qv_mldsa65_sign_v2(&sk, m, 1, null, 0, &sig, true));
        std.mem.asBytes(&sk)[at] = 0x88;
        try std.testing.expectEqual(QvError.success, qv_mldsa65_sign(&sk, m, 1, &sig, false));
    };
}
