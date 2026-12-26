const std = @import("std");
const crypto = std.crypto;
const bitcoin_tx = @import("bitcoin/transaction.zig");
const spv = @import("bitcoin/spv.zig");

// =============================================================================
// Side-channel mitigations guard
// =============================================================================
//
// The FFI surface exports ECDSA signing (quantum_ecdsa_sign), public-key
// derivation (quantum_derive_pubkey), full transaction signing
// (quantum_tx_sign), and BIP32 HD wallet derivation (quantum_bip32_*). Every
// one of these performs scalar multiplication over secp256k1 whose timing
// behavior depends on std.options.side_channels_mitigations.
//
// With mitigations disabled, scalar multiplication branches on secret scalar
// bits — a downstream caller (the Rust wallet) would leak its Bitcoin
// private keys to any local timing-channel attacker. Mitigations are the
// default; this guard catches the case where a build flag accidentally
// disables them. Note: bitcoin/tx_builder.zig has the same guard for
// defense in depth in case anyone imports it standalone for tests.
comptime {
    if (std.options.side_channels_mitigations == .none) {
        @compileError("simd_crypto_ffi (Bitcoin signing FFI) requires side-channel mitigations enabled. " ++
            "Do not build with side_channels_mitigations = .none — " ++
            "scalar multiplication over secp256k1 would leak the private key via timing.");
    }
}

// =============================================================================
// Error Codes
// =============================================================================
pub const QuantumCryptoError = enum(c_int) {
    success = 0,
    invalid_input = -1,
    invalid_output = -2,
    invalid_key_size = -3,
    invalid_nonce_size = -4,
    buffer_too_small = -5,
    out_of_memory = -6,
    parse_error = -7,
};
// =============================================================================
// Thread-Local Error Storage
// =============================================================================
threadlocal var last_error_msg: [256]u8 = undefined;
threadlocal var last_error_len: usize = 0;
fn setLastError(msg: []const u8) void {
    const copy_len = @min(msg.len, last_error_msg.len - 1);
    @memcpy(last_error_msg[0..copy_len], msg[0..copy_len]);
    last_error_msg[copy_len] = 0;
    last_error_len = copy_len;
}
/// Get the last error message for this thread
///
/// Returns the length of the error message copied to the buffer.
/// If the buffer is too small, the message is truncated.
export fn quantum_get_error(buf: [*c]u8, buf_size: usize) usize {
    if (buf_size == 0) return last_error_len;
    const copy_len = @min(last_error_len, buf_size - 1);
    @memcpy(buf[0..copy_len], last_error_msg[0..copy_len]);
    buf[copy_len] = 0;
    return copy_len;
}
// =============================================================================
// SHA-256: Bitcoin Address Generation, ECDSA Signing
// =============================================================================
/// Compute SHA-256 hash
///
/// Parameters:
/// - input: Input data to hash (borrowed, caller owns)
/// - input_len: Length of input data in bytes
/// - output: Output buffer for 32-byte hash (must be pre-allocated by caller)
///
/// Returns:
/// - 0 on success
/// - negative error code on failure
///
/// Example:
/// ```c
/// uint8_t hash[32];
/// const char* data = "hello world";
/// int result = quantum_sha256((uint8_t*)data, strlen(data), hash);
/// ```
export fn quantum_sha256(
    input: [*c]const u8,
    input_len: usize,
    output: [*c]u8,
) c_int {
    if (input_len > 0 and @intFromPtr(input) == 0) {
        setLastError("SHA-256: input pointer is null");
        return @intFromEnum(QuantumCryptoError.invalid_input);
    }
    if (@intFromPtr(output) == 0) {
        setLastError("SHA-256: output pointer is null");
        return @intFromEnum(QuantumCryptoError.invalid_output);
    }
    const input_slice = if (input_len > 0) input[0..input_len] else &[_]u8{};
    var out: [32]u8 = undefined;
    crypto.hash.sha2.Sha256.hash(input_slice, &out, .{});
    @memcpy(output[0..32], &out);
    return @intFromEnum(QuantumCryptoError.success);
}
/// Compute double SHA-256 (SHA256(SHA256(x)))
///
/// Used in Bitcoin for block hashing and transaction IDs.
///
/// Parameters:
/// - input: Input data to hash
/// - input_len: Length of input data in bytes
/// - output: Output buffer for 32-byte hash
///
/// Returns:
/// - 0 on success
/// - negative error code on failure
export fn quantum_sha256d(
    input: [*c]const u8,
    input_len: usize,
    output: [*c]u8,
) c_int {
    if (input_len > 0 and @intFromPtr(input) == 0) {
        setLastError("SHA-256d: input pointer is null");
        return @intFromEnum(QuantumCryptoError.invalid_input);
    }
    if (@intFromPtr(output) == 0) {
        setLastError("SHA-256d: output pointer is null");
        return @intFromEnum(QuantumCryptoError.invalid_output);
    }
    const input_slice = if (input_len > 0) input[0..input_len] else &[_]u8{};
    var first_hash: [32]u8 = undefined;
    var second_hash: [32]u8 = undefined;
    // First hash
    crypto.hash.sha2.Sha256.hash(input_slice, &first_hash, .{});
    // Second hash
    crypto.hash.sha2.Sha256.hash(&first_hash, &second_hash, .{});
    @memcpy(output[0..32], &second_hash);
    return @intFromEnum(QuantumCryptoError.success);
}
// =============================================================================
// SHA-512: BIP39 Seed Derivation (PBKDF2-HMAC-SHA512)
// =============================================================================
/// Compute SHA-512 hash
///
/// Used for BIP39 mnemonic-to-seed derivation with PBKDF2-HMAC-SHA512.
///
/// Parameters:
/// - input: Input data to hash
/// - input_len: Length of input data in bytes
/// - output: Output buffer for 64-byte hash (must be pre-allocated by caller)
///
/// Returns:
/// - 0 on success
/// - negative error code on failure
export fn quantum_sha512(
    input: [*c]const u8,
    input_len: usize,
    output: [*c]u8,
) c_int {
    if (input_len > 0 and @intFromPtr(input) == 0) {
        setLastError("SHA-512: input pointer is null");
        return @intFromEnum(QuantumCryptoError.invalid_input);
    }
    if (@intFromPtr(output) == 0) {
        setLastError("SHA-512: output pointer is null");
        return @intFromEnum(QuantumCryptoError.invalid_output);
    }
    const input_slice = if (input_len > 0) input[0..input_len] else &[_]u8{};
    var out: [64]u8 = undefined;
    crypto.hash.sha2.Sha512.hash(input_slice, &out, .{});
    @memcpy(output[0..64], &out);
    return @intFromEnum(QuantumCryptoError.success);
}
/// Compute HMAC-SHA512
///
/// Used for BIP39 PBKDF2 key derivation.
///
/// Parameters:
/// - key: Secret key
/// - key_len: Length of key in bytes
/// - message: Message to authenticate
/// - message_len: Length of message in bytes
/// - output: Output buffer for 64-byte MAC (must be pre-allocated by caller)
///
/// Returns:
/// - 0 on success
/// - negative error code on failure
export fn quantum_hmac_sha512(
    key: [*c]const u8,
    key_len: usize,
    message: [*c]const u8,
    message_len: usize,
    output: [*c]u8,
) c_int {
    if (key_len > 0 and @intFromPtr(key) == 0) {
        setLastError("HMAC-SHA512: key pointer is null");
        return @intFromEnum(QuantumCryptoError.invalid_key_size);
    }
    if (message_len > 0 and @intFromPtr(message) == 0) {
        setLastError("HMAC-SHA512: message pointer is null");
        return @intFromEnum(QuantumCryptoError.invalid_input);
    }
    if (@intFromPtr(output) == 0) {
        setLastError("HMAC-SHA512: output pointer is null");
        return @intFromEnum(QuantumCryptoError.invalid_output);
    }
    const key_slice = if (key_len > 0) key[0..key_len] else &[_]u8{};
    const message_slice = if (message_len > 0) message[0..message_len] else &[_]u8{};
    var out: [64]u8 = undefined;
    crypto.auth.hmac.sha2.HmacSha512.create(&out, message_slice, key_slice);
    @memcpy(output[0..64], &out);
    return @intFromEnum(QuantumCryptoError.success);
}
// =============================================================================
// BLAKE3: Modern, Fastest Hash Function
// =============================================================================
/// Compute BLAKE3 hash (32-byte output)
///
/// BLAKE3 is significantly faster than SHA-256 and provides better security margins.
/// Use for:
/// - Seed phrase hashing (PBKDF2 alternative)
/// - File integrity (wallet backups)
/// - General-purpose hashing
///
/// Parameters:
/// - input: Input data to hash
/// - input_len: Length of input data in bytes
/// - output: Output buffer for 32-byte hash
///
/// Returns:
/// - 0 on success
/// - negative error code on failure
export fn quantum_blake3(
    input: [*c]const u8,
    input_len: usize,
    output: [*c]u8,
) c_int {
    if (input_len > 0 and @intFromPtr(input) == 0) {
        setLastError("BLAKE3: input pointer is null");
        return @intFromEnum(QuantumCryptoError.invalid_input);
    }
    if (@intFromPtr(output) == 0) {
        setLastError("BLAKE3: output pointer is null");
        return @intFromEnum(QuantumCryptoError.invalid_output);
    }
    const input_slice = if (input_len > 0) input[0..input_len] else &[_]u8{};
    var out: [32]u8 = undefined;
    crypto.hash.Blake3.hash(input_slice, &out, .{});
    @memcpy(output[0..32], &out);
    return @intFromEnum(QuantumCryptoError.success);
}
/// Compute BLAKE3 hash with variable-length output
///
/// Parameters:
/// - input: Input data to hash
/// - input_len: Length of input data in bytes
/// - output: Output buffer (caller-allocated)
/// - output_len: Desired output length in bytes (must be > 0)
///
/// Returns:
/// - 0 on success
/// - negative error code on failure
export fn quantum_blake3_variable(
    input: [*c]const u8,
    input_len: usize,
    output: [*c]u8,
    output_len: usize,
) c_int {
    if (input_len > 0 and @intFromPtr(input) == 0) {
        setLastError("BLAKE3: input pointer is null");
        return @intFromEnum(QuantumCryptoError.invalid_input);
    }
    if (@intFromPtr(output) == 0 or output_len == 0) {
        setLastError("BLAKE3: invalid output parameters");
        return @intFromEnum(QuantumCryptoError.invalid_output);
    }
    const input_slice = if (input_len > 0) input[0..input_len] else &[_]u8{};
    const output_slice = output[0..output_len];
    var hasher = crypto.hash.Blake3.init(.{});
    hasher.update(input_slice);
    hasher.final(output_slice);
    return @intFromEnum(QuantumCryptoError.success);
}
// =============================================================================
// ChaCha20: Encrypted Wallet Storage
// =============================================================================
/// Encrypt data with ChaCha20 stream cipher
///
/// ChaCha20 is a modern, fast stream cipher used for:
/// - Encrypted wallet.dat files
/// - Secure communication channels
/// - Hardware wallet communication
///
/// WARNING: ChaCha20 requires a unique nonce for each message with the same key.
/// Nonce reuse completely breaks security. Use a counter or random nonce.
///
/// Parameters:
/// - key: 32-byte encryption key
/// - nonce: 12-byte nonce (must be unique for each message)
/// - counter: Initial counter value (usually 0)
/// - plaintext: Input plaintext data
/// - plaintext_len: Length of plaintext in bytes
/// - ciphertext: Output buffer for ciphertext (must be >= plaintext_len)
///
/// Returns:
/// - 0 on success
/// - negative error code on failure (invalid_input when counter + ceil(len / 64) > 2^32)
export fn quantum_chacha20_encrypt(
    key: [*c]const u8,
    nonce: [*c]const u8,
    counter: u32,
    plaintext: [*c]const u8,
    plaintext_len: usize,
    ciphertext: [*c]u8,
) c_int {
    if (@intFromPtr(key) == 0) {
        setLastError("ChaCha20: key pointer is null");
        return @intFromEnum(QuantumCryptoError.invalid_key_size);
    }
    if (@intFromPtr(nonce) == 0) {
        setLastError("ChaCha20: nonce pointer is null");
        return @intFromEnum(QuantumCryptoError.invalid_nonce_size);
    }
    if (plaintext_len > 0 and @intFromPtr(plaintext) == 0) {
        setLastError("ChaCha20: plaintext pointer is null");
        return @intFromEnum(QuantumCryptoError.invalid_input);
    }
    if (@intFromPtr(ciphertext) == 0) {
        setLastError("ChaCha20: ciphertext pointer is null");
        return @intFromEnum(QuantumCryptoError.invalid_output);
    }
    // RFC 8439 2.4: the 32-bit block counter must not wrap, so one (key, nonce) covers at most
    // 2^32 - counter blocks. Past that, std's vectorised ChaCha20 carries into the first nonce
    // word (emitting the keystream of nonce + 1, a reuse) and its scalar path wraps to block 0 of
    // the same nonce (also a reuse), and the two disagree. Refuse instead.
    if (plaintext_len > 0 and (plaintext_len - 1) / 64 > std.math.maxInt(u32) - counter) {
        setLastError("ChaCha20: counter + blocks exceeds 2^32 (RFC 8439 2.4)");
        return @intFromEnum(QuantumCryptoError.invalid_input);
    }
    var key_arr: [32]u8 = key[0..32].*;
    // Scrub the on-stack copy of the symmetric key before returning so it does
    // not linger in a frame that may be reused. `secureZero` is a volatile
    // store loop the optimizer may not elide.
    defer crypto.secureZero(u8, &key_arr);
    const nonce_arr: [12]u8 = nonce[0..12].*;
    const plaintext_slice = if (plaintext_len > 0) plaintext[0..plaintext_len] else &[_]u8{};
    const ciphertext_slice = ciphertext[0..plaintext_len];
    crypto.stream.chacha.ChaCha20IETF.xor(ciphertext_slice, plaintext_slice, counter, key_arr, nonce_arr);
    return @intFromEnum(QuantumCryptoError.success);
}
/// Decrypt data with ChaCha20 stream cipher
///
/// ChaCha20 is symmetric, so decryption is identical to encryption.
/// This is provided as a separate function for API clarity.
///
/// Parameters:
/// - key: 32-byte encryption key
/// - nonce: 12-byte nonce (must match encryption nonce)
/// - counter: Initial counter value (must match encryption counter)
/// - ciphertext: Input ciphertext data
/// - ciphertext_len: Length of ciphertext in bytes
/// - plaintext: Output buffer for plaintext (must be >= ciphertext_len)
///
/// Returns:
/// - 0 on success
/// - negative error code on failure
export fn quantum_chacha20_decrypt(
    key: [*c]const u8,
    nonce: [*c]const u8,
    counter: u32,
    ciphertext: [*c]const u8,
    ciphertext_len: usize,
    plaintext: [*c]u8,
) c_int {
    // ChaCha20 is symmetric - encryption and decryption are identical
    return quantum_chacha20_encrypt(key, nonce, counter, ciphertext, ciphertext_len, plaintext);
}
// =============================================================================
// HMAC-SHA256: Message Authentication Codes
// =============================================================================
/// Compute HMAC-SHA256
///
/// Used for:
/// - BIP32 HD wallet key derivation
/// - PBKDF2 (password-based key derivation)
/// - API request signing
///
/// Parameters:
/// - key: Secret key
/// - key_len: Length of key in bytes
/// - message: Message to authenticate
/// - message_len: Length of message in bytes
/// - output: Output buffer for 32-byte MAC
///
/// Returns:
/// - 0 on success
/// - negative error code on failure
export fn quantum_hmac_sha256(
    key: [*c]const u8,
    key_len: usize,
    message: [*c]const u8,
    message_len: usize,
    output: [*c]u8,
) c_int {
    if (key_len > 0 and @intFromPtr(key) == 0) {
        setLastError("HMAC-SHA256: key pointer is null");
        return @intFromEnum(QuantumCryptoError.invalid_key_size);
    }
    if (message_len > 0 and @intFromPtr(message) == 0) {
        setLastError("HMAC-SHA256: message pointer is null");
        return @intFromEnum(QuantumCryptoError.invalid_input);
    }
    if (@intFromPtr(output) == 0) {
        setLastError("HMAC-SHA256: output pointer is null");
        return @intFromEnum(QuantumCryptoError.invalid_output);
    }
    const key_slice = if (key_len > 0) key[0..key_len] else &[_]u8{};
    const message_slice = if (message_len > 0) message[0..message_len] else &[_]u8{};
    var out: [32]u8 = undefined;
    crypto.auth.hmac.sha2.HmacSha256.create(&out, message_slice, key_slice);
    @memcpy(output[0..32], &out);
    return @intFromEnum(QuantumCryptoError.success);
}
// =============================================================================
// PBKDF2-SHA256: Password-Based Key Derivation
// =============================================================================
/// Derive key from password using PBKDF2-SHA256
///
/// Used for:
/// - Converting seed phrases to master keys (BIP39)
/// - Encrypting wallet files with password
/// - Secure password storage
///
/// Parameters:
/// - password: User password
/// - password_len: Length of password in bytes
/// - salt: Salt value (typically user's email or random bytes)
/// - salt_len: Length of salt in bytes
/// - iterations: Number of iterations (recommend 100,000+ for security)
/// - output: Output buffer for derived key
/// - output_len: Desired key length in bytes
///
/// Returns:
/// - 0 on success
/// - negative error code on failure
///
/// WARNING: This is CPU-intensive by design (to resist brute-force attacks).
/// With 100,000 iterations, expect ~100ms on modern hardware.
export fn quantum_pbkdf2_sha256(
    password: [*c]const u8,
    password_len: usize,
    salt: [*c]const u8,
    salt_len: usize,
    iterations: u32,
    output: [*c]u8,
    output_len: usize,
) c_int {
    if (password_len > 0 and @intFromPtr(password) == 0) {
        setLastError("PBKDF2: password pointer is null");
        return @intFromEnum(QuantumCryptoError.invalid_input);
    }
    if (salt_len > 0 and @intFromPtr(salt) == 0) {
        setLastError("PBKDF2: salt pointer is null");
        return @intFromEnum(QuantumCryptoError.invalid_input);
    }
    if (@intFromPtr(output) == 0 or output_len == 0) {
        setLastError("PBKDF2: invalid output parameters");
        return @intFromEnum(QuantumCryptoError.invalid_output);
    }
    if (iterations == 0) {
        setLastError("PBKDF2: iterations must be > 0");
        return @intFromEnum(QuantumCryptoError.invalid_input);
    }
    const password_slice = if (password_len > 0) password[0..password_len] else &[_]u8{};
    const salt_slice = if (salt_len > 0) salt[0..salt_len] else &[_]u8{};
    const output_slice = output[0..output_len];
    crypto.pwhash.pbkdf2(output_slice, password_slice, salt_slice, iterations, crypto.auth.hmac.sha2.HmacSha256) catch {
        setLastError("PBKDF2: derivation failed");
        return @intFromEnum(QuantumCryptoError.invalid_input);
    };
    return @intFromEnum(QuantumCryptoError.success);
}
/// Derive key from password using PBKDF2-HMAC-SHA512 (BIP39 standard)
///
/// BIP39 specification requires PBKDF2-HMAC-SHA512 with exactly 2048 iterations.
/// The salt is "mnemonic" + passphrase.
///
/// Used for:
/// - Converting BIP39 seed phrases to master keys
/// - Bitcoin/Ethereum wallet seed derivation
/// - Any application requiring BIP39 compliance
///
/// Parameters:
/// - password: User password (typically the mnemonic phrase)
/// - password_len: Length of password in bytes
/// - salt: Salt value (typically "mnemonic" + optional passphrase)
/// - salt_len: Length of salt in bytes
/// - iterations: Number of iterations (BIP39 standard: 2048)
/// - output: Output buffer for derived key
/// - output_len: Desired key length in bytes (BIP39 standard: 64 bytes)
///
/// Returns:
/// - 0 on success
/// - negative error code on failure
///
/// Performance:
/// - With 2048 iterations (BIP39 standard), expect ~10-20ms on modern hardware
/// - SHA512 is ~2x slower than SHA256 but provides better security margins
export fn quantum_pbkdf2_sha512(
    password: [*c]const u8,
    password_len: usize,
    salt: [*c]const u8,
    salt_len: usize,
    iterations: u32,
    output: [*c]u8,
    output_len: usize,
) c_int {
    if (password_len > 0 and @intFromPtr(password) == 0) {
        setLastError("PBKDF2-SHA512: password pointer is null");
        return @intFromEnum(QuantumCryptoError.invalid_input);
    }
    if (salt_len > 0 and @intFromPtr(salt) == 0) {
        setLastError("PBKDF2-SHA512: salt pointer is null");
        return @intFromEnum(QuantumCryptoError.invalid_input);
    }
    if (@intFromPtr(output) == 0 or output_len == 0) {
        setLastError("PBKDF2-SHA512: invalid output parameters");
        return @intFromEnum(QuantumCryptoError.invalid_output);
    }
    if (iterations == 0) {
        setLastError("PBKDF2-SHA512: iterations must be > 0");
        return @intFromEnum(QuantumCryptoError.invalid_input);
    }
    const password_slice = if (password_len > 0) password[0..password_len] else &[_]u8{};
    const salt_slice = if (salt_len > 0) salt[0..salt_len] else &[_]u8{};
    const output_slice = output[0..output_len];
    crypto.pwhash.pbkdf2(output_slice, password_slice, salt_slice, iterations, crypto.auth.hmac.sha2.HmacSha512) catch {
        setLastError("PBKDF2-SHA512: derivation failed");
        return @intFromEnum(QuantumCryptoError.invalid_input);
    };
    return @intFromEnum(QuantumCryptoError.success);
}
// =============================================================================
// Secure Memory Operations
// =============================================================================
/// Securely zero memory (prevents compiler optimization)
///
/// Use to erase sensitive data (private keys, passwords) from memory.
/// Unlike memset, this is guaranteed not to be optimized away by the compiler.
///
/// Parameters:
/// - ptr: Pointer to memory to zero
/// - len: Number of bytes to zero
export fn quantum_secure_zero(ptr: [*c]u8, len: usize) void {
    if (len == 0 or @intFromPtr(ptr) == 0) return;
    // Use volatile to prevent compiler optimization
    const slice = ptr[0..len];
    for (slice) |*byte| {
        @as(*volatile u8, byte).* = 0;
    }
}
/// Constant-time memory comparison
///
/// Use to compare secrets (passwords, MACs) without leaking timing information.
/// Returns 0 if equal, non-zero if different.
///
/// Parameters:
/// - a: First buffer
/// - b: Second buffer
/// - len: Number of bytes to compare
///
/// Returns:
/// - 0 if buffers are equal
/// - 1 if buffers differ
export fn quantum_secure_compare(a: [*c]const u8, b: [*c]const u8, len: usize) c_int {
    if (len == 0) return 0;
    if (@intFromPtr(a) == 0 or @intFromPtr(b) == 0) return 1;

    // Manual constant-time comparison (timing_safe.eql requires fixed-size arrays)
    // This mirrors the stdlib implementation: XOR all bytes and check if result is zero
    var acc: u8 = 0;
    var i: usize = 0;
    while (i < len) : (i += 1) {
        acc |= a[i] ^ b[i];
    }

    // Convert to constant-time boolean check
    // If acc == 0, all bytes were equal
    const bits = @typeInfo(u8).int.bits;
    // One bit wider than the accumulator, so `acc -% 1` borrows into bit 8 exactly when
    // acc == 0. Spelled out because Zig 0.17 removed std.meta.Int (its replacement, the
    // @Int builtin, does not exist on 0.16).
    const Cext = u9;
    comptime std.debug.assert(@typeInfo(Cext).int.bits == bits + 1);
    const equal = @as(bool, @bitCast(@as(u1, @truncate((@as(Cext, acc) -% 1) >> bits))));

    return if (equal) 0 else 1;
}
// =============================================================================
// Version Information
// =============================================================================
/// Get library version string
///
/// Returns a null-terminated string like "quantum-crypto-1.0.0"
export fn quantum_version() [*:0]const u8 {
    return "quantum-crypto-1.1.0";
}
/// Get Zig stdlib version used for crypto implementations
export fn quantum_zig_version() [*:0]const u8 {
    return "zig-" ++ @import("builtin").zig_version_string;
}
// =============================================================================
// Tests
// =============================================================================
test "SHA-256 correctness" {
    const input = "hello world";
    var output: [32]u8 = undefined;
    const result = quantum_sha256(input.ptr, input.len, &output);
    try std.testing.expectEqual(@as(c_int, 0), result);
    // Known SHA-256 hash of "hello world"
    const expected_hex = "b94d27b9934d3e08a52e52d7da7dabfac484efe37a5380ee9088f7ace2efcde9";
    var expected: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, expected_hex);
    try std.testing.expectEqualSlices(u8, &expected, &output);
}
test "BLAKE3 correctness" {
    const input = "hello world";
    var output: [32]u8 = undefined;
    const result = quantum_blake3(input.ptr, input.len, &output);
    try std.testing.expectEqual(@as(c_int, 0), result);
    // Verify it's not all zeros
    var is_zero = true;
    for (output) |byte| {
        if (byte != 0) {
            is_zero = false;
            break;
        }
    }
    try std.testing.expect(!is_zero);
}
test "ChaCha20 encrypt/decrypt" {
    const key: [32]u8 = @splat(1);
    const nonce: [12]u8 = @splat(2);
    const plaintext = "Attack at dawn!";
    var ciphertext: [100]u8 = undefined;
    var decrypted: [100]u8 = undefined;
    // Encrypt
    const enc_result = quantum_chacha20_encrypt(
        &key,
        &nonce,
        0,
        plaintext.ptr,
        plaintext.len,
        &ciphertext,
    );
    try std.testing.expectEqual(@as(c_int, 0), enc_result);
    // Decrypt
    const dec_result = quantum_chacha20_decrypt(
        &key,
        &nonce,
        0,
        &ciphertext,
        plaintext.len,
        &decrypted,
    );
    try std.testing.expectEqual(@as(c_int, 0), dec_result);
    // Verify round-trip
    try std.testing.expectEqualSlices(u8, plaintext, decrypted[0..plaintext.len]);
}
test "secure memory operations" {
    var secret = [_]u8{ 1, 2, 3, 4, 5 };
    // Zero memory
    quantum_secure_zero(&secret, secret.len);
    try std.testing.expectEqualSlices(u8, &@as([5]u8, @splat(0)), &secret);
    // Constant-time compare
    const a = [_]u8{ 1, 2, 3 };
    const b = [_]u8{ 1, 2, 3 };
    const c = [_]u8{ 1, 2, 4 };
    try std.testing.expectEqual(@as(c_int, 0), quantum_secure_compare(&a, &b, 3));
    try std.testing.expectEqual(@as(c_int, 1), quantum_secure_compare(&a, &c, 3));
}
test "SHA-512 correctness" {
    const input = "hello world";
    var output: [64]u8 = undefined;
    const result = quantum_sha512(input.ptr, input.len, &output);
    try std.testing.expectEqual(@as(c_int, 0), result);
    // Known SHA-512 hash of "hello world"
    const expected_hex = "309ecc489c12d6eb4cc40f50c902f2b4d0ed77ee511a7c7a9bcd3ca86d4cd86f989dd35bc5ff499670da34255b45b0cfd830e81f605dcf7dc5542e93ae9cd76f";
    var expected: [64]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, expected_hex);
    try std.testing.expectEqualSlices(u8, &expected, &output);
}
test "HMAC-SHA512 correctness" {
    const key = "secret";
    const message = "hello world";
    var output: [64]u8 = undefined;
    const result = quantum_hmac_sha512(key.ptr, key.len, message.ptr, message.len, &output);
    try std.testing.expectEqual(@as(c_int, 0), result);
    // Verify it's not all zeros
    var is_zero = true;
    for (output) |byte| {
        if (byte != 0) {
            is_zero = false;
            break;
        }
    }
    try std.testing.expect(!is_zero);
}
test "BIP39 PBKDF2-SHA512 Test Vector 1" {
    // BIP39 test vector (verified against Python hashlib)
    // Mnemonic: "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
    // Passphrase: "" (empty)
    // Expected seed from PBKDF2-HMAC-SHA512(mnemonic, "mnemonic" + passphrase, 2048)

    const mnemonic = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about";
    const salt = "mnemonic"; // BIP39 salt is "mnemonic" + optional passphrase
    const iterations = 2048; // BIP39 standard
    var output: [64]u8 = undefined;

    const result = quantum_pbkdf2_sha512(
        mnemonic.ptr,
        mnemonic.len,
        salt.ptr,
        salt.len,
        iterations,
        &output,
        64,
    );
    try std.testing.expectEqual(@as(c_int, 0), result);

    // Expected seed (verified with Python hashlib.pbkdf2_hmac)
    const expected_hex = "5eb00bbddcf069084889a8ab9155568165f5c453ccb85e70811aaed6f6da5fc19a5ac40b389cd370d086206dec8aa6c43daea6690f20ad3d8d48b2d2ce9e38e4";
    var expected: [64]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, expected_hex);

    try std.testing.expectEqualSlices(u8, &expected, &output);
}
test "BIP39 PBKDF2-SHA512 Test Vector 2" {
    // BIP39 test vector with passphrase
    // Mnemonic: "legal winner thank year wave sausage worth useful legal winner thank yellow"
    // Passphrase: "TREZOR"
    // Expected: 0x2e8905819b8723fe2c1d161860e5ee1830318dbf49a83bd451cfb8440c28bd6fa457fe1296106559a3c80937a1c1069be3a3a5bd381ee6260e8d9739fce1f607

    const mnemonic = "legal winner thank year wave sausage worth useful legal winner thank yellow";
    const salt = "mnemonicTREZOR"; // "mnemonic" + "TREZOR"
    const iterations = 2048;
    var output: [64]u8 = undefined;

    const result = quantum_pbkdf2_sha512(
        mnemonic.ptr,
        mnemonic.len,
        salt.ptr,
        salt.len,
        iterations,
        &output,
        64,
    );
    try std.testing.expectEqual(@as(c_int, 0), result);

    const expected_hex = "2e8905819b8723fe2c1d161860e5ee1830318dbf49a83bd451cfb8440c28bd6fa457fe1296106559a3c80937a1c1069be3a3a5bd381ee6260e8d9739fce1f607";
    var expected: [64]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, expected_hex);

    try std.testing.expectEqualSlices(u8, &expected, &output);
}

// =============================================================================
// Official known-answer tests (NIST / RFC 4231 / BLAKE3 team)
// =============================================================================

test "SHA-256 NIST KATs: empty, abc, two-block message" {
    // NIST FIPS 180-4 test vectors, as published at
    // https://www.di-mgt.com.au/sha_testvectors.html
    const Case = struct { input: []const u8, expected_hex: *const [64]u8 };
    const cases = [_]Case{
        .{ .input = "", .expected_hex = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855" },
        .{ .input = "abc", .expected_hex = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" },
        .{ .input = "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq", .expected_hex = "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1" },
    };
    for (cases) |case| {
        var output: [32]u8 = undefined;
        const rc = quantum_sha256(case.input.ptr, case.input.len, &output);
        try std.testing.expectEqual(@as(c_int, 0), rc);
        var expected: [32]u8 = undefined;
        _ = try std.fmt.hexToBytes(&expected, case.expected_hex);
        try std.testing.expectEqualSlices(u8, &expected, &output);
    }
}

test "SHA-512 NIST KATs: empty, abc" {
    // NIST FIPS 180-4 test vectors, as published at
    // https://www.di-mgt.com.au/sha_testvectors.html
    const Case = struct { input: []const u8, expected_hex: *const [128]u8 };
    const cases = [_]Case{
        .{ .input = "", .expected_hex = "cf83e1357eefb8bdf1542850d66d8007d620e4050b5715dc83f4a921d36ce9ce47d0d13c5d85f2b0ff8318d2877eec2f63b931bd47417a81a538327af927da3e" },
        .{ .input = "abc", .expected_hex = "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f" },
    };
    for (cases) |case| {
        var output: [64]u8 = undefined;
        const rc = quantum_sha512(case.input.ptr, case.input.len, &output);
        try std.testing.expectEqual(@as(c_int, 0), rc);
        var expected: [64]u8 = undefined;
        _ = try std.fmt.hexToBytes(&expected, case.expected_hex);
        try std.testing.expectEqualSlices(u8, &expected, &output);
    }
}

test "SHA-256d known answer: abc" {
    // SHA-256d("abc") = SHA-256(SHA-256("abc")). The inner digest is the
    // NIST FIPS 180-4 KAT ba7816bf...; applying SHA-256 once more yields:
    const input = "abc";
    var output: [32]u8 = undefined;
    const rc = quantum_sha256d(input.ptr, input.len, &output);
    try std.testing.expectEqual(@as(c_int, 0), rc);
    var expected: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, "4f8b42c22dd3729b519ba6f68d2da7cc5b2d606d05daed5ad5128cc03e6c6358");
    try std.testing.expectEqualSlices(u8, &expected, &output);

    // Cross-check: SHA-256d must equal quantum_sha256 applied twice.
    var first: [32]u8 = undefined;
    var second: [32]u8 = undefined;
    try std.testing.expectEqual(@as(c_int, 0), quantum_sha256(input.ptr, input.len, &first));
    try std.testing.expectEqual(@as(c_int, 0), quantum_sha256(&first, first.len, &second));
    try std.testing.expectEqualSlices(u8, &second, &output);
}

test "HMAC-SHA256 RFC 4231 test cases 1-4" {
    // https://www.rfc-editor.org/rfc/rfc4231.txt sections 4.2 - 4.5
    const key1: [20]u8 = @splat(0x0b);
    const key3: [20]u8 = @splat(0xaa);
    const key4 = [_]u8{
        0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a,
        0x0b, 0x0c, 0x0d, 0x0e, 0x0f, 0x10, 0x11, 0x12, 0x13, 0x14,
        0x15, 0x16, 0x17, 0x18, 0x19,
    };
    const data3: [50]u8 = @splat(0xdd);
    const data4: [50]u8 = @splat(0xcd);

    const Case = struct { key: []const u8, data: []const u8, expected_hex: *const [64]u8 };
    const cases = [_]Case{
        .{ .key = &key1, .data = "Hi There", .expected_hex = "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7" },
        .{ .key = "Jefe", .data = "what do ya want for nothing?", .expected_hex = "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843" },
        .{ .key = &key3, .data = &data3, .expected_hex = "773ea91e36800e46854db8ebd09181a72959098b3ef8c122d9635514ced565fe" },
        .{ .key = &key4, .data = &data4, .expected_hex = "82558a389a443c0ea4cc819899f2083a85f0faa3e578f8077a2e3ff46729665b" },
    };
    for (cases) |case| {
        var output: [32]u8 = undefined;
        const rc = quantum_hmac_sha256(case.key.ptr, case.key.len, case.data.ptr, case.data.len, &output);
        try std.testing.expectEqual(@as(c_int, 0), rc);
        var expected: [32]u8 = undefined;
        _ = try std.fmt.hexToBytes(&expected, case.expected_hex);
        try std.testing.expectEqualSlices(u8, &expected, &output);
    }
}

test "HMAC-SHA512 RFC 4231 test cases 1-4" {
    // https://www.rfc-editor.org/rfc/rfc4231.txt sections 4.2 - 4.5
    const key1: [20]u8 = @splat(0x0b);
    const key3: [20]u8 = @splat(0xaa);
    const key4 = [_]u8{
        0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a,
        0x0b, 0x0c, 0x0d, 0x0e, 0x0f, 0x10, 0x11, 0x12, 0x13, 0x14,
        0x15, 0x16, 0x17, 0x18, 0x19,
    };
    const data3: [50]u8 = @splat(0xdd);
    const data4: [50]u8 = @splat(0xcd);

    const Case = struct { key: []const u8, data: []const u8, expected_hex: *const [128]u8 };
    const cases = [_]Case{
        .{ .key = &key1, .data = "Hi There", .expected_hex = "87aa7cdea5ef619d4ff0b4241a1d6cb02379f4e2ce4ec2787ad0b30545e17cdedaa833b7d6b8a702038b274eaea3f4e4be9d914eeb61f1702e696c203a126854" },
        .{ .key = "Jefe", .data = "what do ya want for nothing?", .expected_hex = "164b7a7bfcf819e2e395fbe73b56e0a387bd64222e831fd610270cd7ea2505549758bf75c05a994a6d034f65f8f0e6fdcaeab1a34d4a6b4b636e070a38bce737" },
        .{ .key = &key3, .data = &data3, .expected_hex = "fa73b0089d56a284efb0f0756c890be9b1b5dbdd8ee81a3655f83e33b2279d39bf3e848279a722c806b485a47e67c807b946a337bee8942674278859e13292fb" },
        .{ .key = &key4, .data = &data4, .expected_hex = "b0ba465637458c6990e5a8c5f61d4af7e576d97ff94b872de76f8050361ee3dba91ca5c11aa25eb4d679275cc5788063a5f19741120c4f2de2adebeb10a298dd" },
    };
    for (cases) |case| {
        var output: [64]u8 = undefined;
        const rc = quantum_hmac_sha512(case.key.ptr, case.key.len, case.data.ptr, case.data.len, &output);
        try std.testing.expectEqual(@as(c_int, 0), rc);
        var expected: [64]u8 = undefined;
        _ = try std.fmt.hexToBytes(&expected, case.expected_hex);
        try std.testing.expectEqualSlices(u8, &expected, &output);
    }
}

test "BLAKE3 official test vectors: lengths 0, 1, 1024" {
    // From the BLAKE3 team's published vectors:
    // https://raw.githubusercontent.com/BLAKE3-team/BLAKE3/master/test_vectors/test_vectors.json
    // Input byte at position i is (i % 251); expected value is the first
    // 32 bytes of the extended hash output.
    const Case = struct { len: usize, expected_hex: *const [64]u8 };
    const cases = [_]Case{
        .{ .len = 0, .expected_hex = "af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262" },
        .{ .len = 1, .expected_hex = "2d3adedff11b61f14c886e35afa036736dcd87a74d27b5c1510225d0f592e213" },
        .{ .len = 1024, .expected_hex = "42214739f095a406f3fc83deb889744ac00df831c10daa55189b5d121c855af7" },
    };
    var input: [1024]u8 = undefined;
    for (&input, 0..) |*b, i| b.* = @intCast(i % 251);
    for (cases) |case| {
        var output: [32]u8 = undefined;
        const rc = quantum_blake3(&input, case.len, &output);
        try std.testing.expectEqual(@as(c_int, 0), rc);
        var expected: [32]u8 = undefined;
        _ = try std.fmt.hexToBytes(&expected, case.expected_hex);
        try std.testing.expectEqualSlices(u8, &expected, &output);
    }
}

// =============================================================================
// Batch SHA-256d: High-Performance Bitcoin Mining Hashing
// =============================================================================
// These functions provide batch processing for SHA-256d (double SHA-256),
// which is used extensively in Bitcoin mining for:
// - Block header hashing (finding valid nonces)
// - Transaction ID computation
// - Merkle tree construction
//
// The stdlib's SHA-256 implementation is already SIMD-optimized internally.
// This batch API provides a convenient interface for processing multiple
// hashes and reduces FFI overhead.
// =============================================================================

// Maximum batch size - chosen to balance memory usage and throughput
const MaxBatchSize: usize = 16;

/// Compute batch SHA-256d (double SHA-256)
///
/// Processes multiple inputs efficiently. Each input is hashed with SHA-256
/// twice (SHA256(SHA256(x))), which is the standard Bitcoin hashing scheme.
///
/// Parameters:
/// - inputs: Array of pointers to input data
/// - input_len: Length of each input in bytes (must be same for all)
/// - outputs: Array of pointers to 32-byte output buffers
/// - count: Number of inputs/outputs to process (max 16)
///
/// Returns:
/// - 0 on success
/// - negative error code on failure
///
/// Use case: Bitcoin mining, transaction ID computation, merkle tree building
export fn quantum_sha256d_batch(
    inputs: [*c]const [*c]const u8,
    input_len: usize,
    outputs: [*c][*c]u8,
    count: usize,
) c_int {
    if (count == 0) {
        return @intFromEnum(QuantumCryptoError.success);
    }
    if (count > MaxBatchSize) {
        setLastError("SHA-256d batch: count exceeds maximum (16)");
        return @intFromEnum(QuantumCryptoError.invalid_input);
    }
    if (@intFromPtr(inputs) == 0 or @intFromPtr(outputs) == 0) {
        setLastError("SHA-256d batch: null pointer");
        return @intFromEnum(QuantumCryptoError.invalid_input);
    }

    // Process each input
    for (0..count) |i| {
        if (@intFromPtr(inputs[i]) == 0 or @intFromPtr(outputs[i]) == 0) {
            setLastError("SHA-256d batch: null pointer in array");
            return @intFromEnum(QuantumCryptoError.invalid_input);
        }

        const input_slice = inputs[i][0..input_len];
        const output_ptr = outputs[i];

        // First SHA-256
        var first_hash: [32]u8 = undefined;
        crypto.hash.sha2.Sha256.hash(input_slice, &first_hash, .{});

        // Second SHA-256
        var second_hash: [32]u8 = undefined;
        crypto.hash.sha2.Sha256.hash(&first_hash, &second_hash, .{});

        // Copy to output
        @memcpy(output_ptr[0..32], &second_hash);
    }

    return @intFromEnum(QuantumCryptoError.success);
}

/// Get the maximum batch size for batch operations
///
/// Returns the maximum number of hashes that can be processed in a single call.
export fn quantum_sha256d_batch_size() usize {
    return MaxBatchSize;
}

// =============================================================================
// Merkle Tree Construction: Bitcoin Block Merkle Root
// =============================================================================
// The Merkle root is a hash that summarizes all transactions in a Bitcoin block.
// It's computed by:
// 1. Hashing all transactions with SHA-256d
// 2. Pairing hashes and concatenating them
// 3. Hashing each pair with SHA-256d
// 4. Repeating until only one hash remains (the root)
//
// For mining, we compute the root from:
// - coinbase_hash: The SHA-256d of the coinbase transaction
// - merkle_branches: Pre-computed sibling hashes from the mining pool
// =============================================================================

/// Compute Bitcoin Merkle root from coinbase hash and branches
///
/// Used in Bitcoin mining to compute the Merkle root for block header construction.
/// The coinbase hash is combined with each branch hash in sequence using SHA-256d.
///
/// Parameters:
/// - coinbase_hash: 32-byte hash of the coinbase transaction
/// - branches: Array of 32-byte branch hashes (from mining pool)
/// - branch_count: Number of branches
/// - output: 32-byte output buffer for the Merkle root
///
/// Returns:
/// - 0 on success
/// - negative error code on failure
///
/// Algorithm:
/// ```
/// current = coinbase_hash
/// for each branch in branches:
///     current = SHA-256d(current || branch)
/// return current
/// ```
export fn quantum_merkle_root(
    coinbase_hash: [*c]const u8,
    branches: [*c]const [*c]const u8,
    branch_count: usize,
    output: [*c]u8,
) c_int {
    if (@intFromPtr(coinbase_hash) == 0) {
        setLastError("Merkle root: coinbase_hash is null");
        return @intFromEnum(QuantumCryptoError.invalid_input);
    }
    if (@intFromPtr(output) == 0) {
        setLastError("Merkle root: output is null");
        return @intFromEnum(QuantumCryptoError.invalid_output);
    }
    if (branch_count > 0 and @intFromPtr(branches) == 0) {
        setLastError("Merkle root: branches is null");
        return @intFromEnum(QuantumCryptoError.invalid_input);
    }

    // Start with coinbase hash
    var current: [32]u8 = undefined;
    @memcpy(&current, coinbase_hash[0..32]);

    // Process each branch
    for (0..branch_count) |i| {
        if (@intFromPtr(branches[i]) == 0) {
            setLastError("Merkle root: branch pointer is null");
            return @intFromEnum(QuantumCryptoError.invalid_input);
        }

        // Concatenate current and branch
        var concat: [64]u8 = undefined;
        @memcpy(concat[0..32], &current);
        @memcpy(concat[32..64], branches[i][0..32]);

        // Double SHA-256
        var first_hash: [32]u8 = undefined;
        crypto.hash.sha2.Sha256.hash(&concat, &first_hash, .{});
        crypto.hash.sha2.Sha256.hash(&first_hash, &current, .{});
    }

    @memcpy(output[0..32], &current);
    return @intFromEnum(QuantumCryptoError.success);
}

/// Build a complete Merkle tree from transaction hashes
///
/// Constructs a full Merkle tree from a list of transaction hashes.
/// If the number of leaves is odd, the last hash is duplicated.
///
/// Parameters:
/// - tx_hashes: Array of 32-byte transaction hashes
/// - tx_count: Number of transactions
/// - output: 32-byte output buffer for the Merkle root
///
/// Returns:
/// - 0 on success
/// - negative error code on failure
export fn quantum_merkle_root_from_txs(
    tx_hashes: [*c]const [*c]const u8,
    tx_count: usize,
    output: [*c]u8,
) c_int {
    if (tx_count == 0) {
        setLastError("Merkle root: no transactions");
        return @intFromEnum(QuantumCryptoError.invalid_input);
    }
    if (@intFromPtr(tx_hashes) == 0 or @intFromPtr(output) == 0) {
        setLastError("Merkle root: null pointer");
        return @intFromEnum(QuantumCryptoError.invalid_input);
    }

    // Single transaction case
    if (tx_count == 1) {
        if (@intFromPtr(tx_hashes[0]) == 0) {
            setLastError("Merkle root: null transaction hash");
            return @intFromEnum(QuantumCryptoError.invalid_input);
        }
        @memcpy(output[0..32], tx_hashes[0][0..32]);
        return @intFromEnum(QuantumCryptoError.success);
    }

    // Use stack buffer for small trees, heap for larger
    const max_stack_txs = 64;
    var stack_buffer: [max_stack_txs * 32]u8 = undefined;

    var current_level: []u8 = undefined;
    var next_level: []u8 = undefined;
    var heap_buffer: ?[]u8 = null;
    var heap_buffer2: ?[]u8 = null;

    // Determine buffer allocation strategy
    if (tx_count <= max_stack_txs) {
        current_level = stack_buffer[0 .. tx_count * 32];
    } else {
        heap_buffer = std.heap.page_allocator.alloc(u8, tx_count * 32) catch {
            setLastError("Merkle root: out of memory");
            return @intFromEnum(QuantumCryptoError.out_of_memory);
        };
        current_level = heap_buffer.?;
    }

    // Copy initial transaction hashes
    for (0..tx_count) |i| {
        if (@intFromPtr(tx_hashes[i]) == 0) {
            if (heap_buffer) |buf| std.heap.page_allocator.free(buf);
            setLastError("Merkle root: null transaction hash");
            return @intFromEnum(QuantumCryptoError.invalid_input);
        }
        @memcpy(current_level[i * 32 .. (i + 1) * 32], tx_hashes[i][0..32]);
    }

    var level_count = tx_count;

    // Build tree level by level
    while (level_count > 1) {
        // Calculate next level size (round up for odd counts)
        const next_count = (level_count + 1) / 2;
        const next_size = next_count * 32;

        // Allocate next level buffer
        if (next_count <= max_stack_txs and heap_buffer == null) {
            next_level = stack_buffer[0..next_size];
        } else {
            heap_buffer2 = std.heap.page_allocator.alloc(u8, next_size) catch {
                if (heap_buffer) |buf| std.heap.page_allocator.free(buf);
                setLastError("Merkle root: out of memory");
                return @intFromEnum(QuantumCryptoError.out_of_memory);
            };
            next_level = heap_buffer2.?;
        }

        // Process pairs
        var pair_idx: usize = 0;
        var out_idx: usize = 0;
        while (pair_idx < level_count) : ({
            pair_idx += 2;
            out_idx += 1;
        }) {
            var concat: [64]u8 = undefined;
            @memcpy(concat[0..32], current_level[pair_idx * 32 .. (pair_idx + 1) * 32]);

            // If odd, duplicate last hash
            if (pair_idx + 1 < level_count) {
                @memcpy(concat[32..64], current_level[(pair_idx + 1) * 32 .. (pair_idx + 2) * 32]);
            } else {
                @memcpy(concat[32..64], current_level[pair_idx * 32 .. (pair_idx + 1) * 32]);
            }

            // Double SHA-256
            var first_hash: [32]u8 = undefined;
            crypto.hash.sha2.Sha256.hash(&concat, &first_hash, .{});
            crypto.hash.sha2.Sha256.hash(&first_hash, next_level[out_idx * 32 ..][0..32], .{});
        }

        // Free old buffer if heap allocated
        if (heap_buffer) |buf| {
            std.heap.page_allocator.free(buf);
        }
        heap_buffer = heap_buffer2;
        heap_buffer2 = null;
        current_level = next_level;
        level_count = next_count;
    }

    // Copy result
    @memcpy(output[0..32], current_level[0..32]);

    // Cleanup
    if (heap_buffer) |buf| {
        std.heap.page_allocator.free(buf);
    }

    return @intFromEnum(QuantumCryptoError.success);
}

// =============================================================================
// Bitcoin Transaction Parsing FFI
// =============================================================================
// C-compatible structures and functions for parsing Bitcoin transactions.
// These allow Rust/C code to parse raw transaction bytes and extract
// structured information about inputs, outputs, script types, and values.
// =============================================================================

/// Maximum number of inputs/outputs in parsed transaction
pub const MAX_TX_INPUTS: usize = 256;
pub const MAX_TX_OUTPUTS: usize = 256;

/// C-compatible script type enum
pub const CScriptType = enum(u8) {
    p2pkh = 0,
    p2sh = 1,
    p2wpkh = 2,
    p2wsh = 3,
    p2tr = 4,
    p2pk = 5,
    op_return = 6,
    multisig = 7,
    unknown = 255,
};

/// C-compatible transaction output structure
pub const CTxOutput = extern struct {
    /// Value in satoshis
    value: u64,
    /// Script type
    script_type: CScriptType,
    /// Address hash (20 or 32 bytes, zero-padded)
    address_hash: [32]u8,
    /// Length of address hash (0, 20, or 32)
    address_hash_len: u8,
    /// Script offset in raw transaction
    script_offset: u32,
    /// Script length
    script_len: u32,
};

/// C-compatible transaction input structure
pub const CTxInput = extern struct {
    /// Previous transaction ID (32 bytes, as in raw tx - little-endian)
    prev_txid: [32]u8,
    /// Previous output index
    prev_vout: u32,
    /// Sequence number
    sequence: u32,
    /// ScriptSig offset in raw transaction
    script_sig_offset: u32,
    /// ScriptSig length
    script_sig_len: u32,
    /// Has witness data
    has_witness: bool,
};

/// C-compatible parsed transaction structure
pub const CParsedTx = extern struct {
    /// Transaction version
    version: i32,
    /// Number of inputs
    input_count: u32,
    /// Number of outputs
    output_count: u32,
    /// Lock time
    locktime: u32,
    /// Is SegWit transaction
    is_segwit: bool,
    /// Raw transaction size
    raw_size: u32,
    /// Virtual size (for fee calculation)
    vsize: u32,
    /// Weight units
    weight: u32,
    /// Total output value in satoshis
    total_output_value: u64,
    /// Inputs array (caller provides buffer)
    inputs: [MAX_TX_INPUTS]CTxInput,
    /// Outputs array (caller provides buffer)
    outputs: [MAX_TX_OUTPUTS]CTxOutput,
};

/// Not page_allocator: every input has a witness array of its own, a page each.
const tx_parse_allocator = std.heap.c_allocator;

/// Parse a raw Bitcoin transaction
///
/// Parameters:
/// - raw_tx: Pointer to raw transaction bytes
/// - raw_tx_len: Length of raw transaction
/// - parsed: Pointer to CParsedTx struct to fill (caller-allocated)
///
/// Returns:
/// - 0 on success
/// - negative error code on failure
///
/// Note: The parsed struct contains offsets into the original raw_tx buffer
/// for scripts. The caller must keep raw_tx valid while using these offsets.
export fn quantum_bitcoin_parse_tx(
    raw_tx: [*c]const u8,
    raw_tx_len: usize,
    maybe_parsed: ?*CParsedTx,
) c_int {
    if (@intFromPtr(raw_tx) == 0 or raw_tx_len == 0) {
        setLastError("Bitcoin parse: null or empty input");
        return @intFromEnum(QuantumCryptoError.invalid_input);
    }
    const parsed = maybe_parsed orelse {
        setLastError("Bitcoin parse: null output struct");
        return @intFromEnum(QuantumCryptoError.invalid_output);
    };

    const data = raw_tx[0..raw_tx_len];

    // Parse the transaction
    const tx = bitcoin_tx.parseTransaction(tx_parse_allocator, data) catch |err| {
        switch (err) {
            bitcoin_tx.ParseError.UnexpectedEof => setLastError("Bitcoin parse: unexpected end of data"),
            bitcoin_tx.ParseError.InvalidVarint => setLastError("Bitcoin parse: invalid varint"),
            bitcoin_tx.ParseError.OutOfMemory => setLastError("Bitcoin parse: out of memory"),
            else => setLastError("Bitcoin parse: unknown error"),
        }
        return @intFromEnum(QuantumCryptoError.parse_error);
    };
    defer bitcoin_tx.freeTransaction(tx_parse_allocator, &tx);

    // Check limits
    if (tx.inputs.len > MAX_TX_INPUTS or tx.outputs.len > MAX_TX_OUTPUTS) {
        setLastError("Bitcoin parse: too many inputs/outputs for FFI struct");
        return @intFromEnum(QuantumCryptoError.buffer_too_small);
    }

    // Fill the C struct
    parsed.version = tx.version;
    parsed.input_count = @intCast(tx.inputs.len);
    parsed.output_count = @intCast(tx.outputs.len);
    parsed.locktime = tx.locktime;
    parsed.is_segwit = tx.is_segwit;
    parsed.raw_size = @intCast(tx.raw_size);
    parsed.vsize = @intCast(tx.vsize);
    parsed.weight = @intCast(tx.weight);

    // Calculate total output value
    var total_value: u64 = 0;

    // Copy inputs
    for (tx.inputs, 0..) |input, i| {
        parsed.inputs[i] = CTxInput{
            .prev_txid = input.prevout.txid,
            .prev_vout = input.prevout.vout,
            .sequence = input.sequence,
            .script_sig_offset = @intCast(@intFromPtr(input.script_sig.ptr) - @intFromPtr(raw_tx)),
            .script_sig_len = @intCast(input.script_sig.len),
            .has_witness = input.witness.len > 0,
        };
    }

    // Copy outputs
    for (tx.outputs, 0..) |output, i| {
        var c_output = CTxOutput{
            .value = output.value,
            .script_type = @enumFromInt(@intFromEnum(output.script_type)),
            .address_hash = @splat(0),
            .address_hash_len = 0,
            .script_offset = @intCast(@intFromPtr(output.script_pubkey.ptr) - @intFromPtr(raw_tx)),
            .script_len = @intCast(output.script_pubkey.len),
        };

        // Copy address hash if present
        if (output.address_hash) |hash| {
            const hash_len = @min(hash.len, 32);
            @memcpy(c_output.address_hash[0..hash_len], hash[0..hash_len]);
            c_output.address_hash_len = @intCast(hash_len);
        }

        parsed.outputs[i] = c_output;

        // Output values are attacker-controlled; a malformed transaction can
        // declare values that sum past u64. A valid Bitcoin transaction never
        // approaches this (total money supply is ~2.1e15 sats), so treat an
        // overflow as a malformed transaction rather than wrapping silently.
        const sum = @addWithOverflow(total_value, output.value);
        if (sum[1] != 0) {
            setLastError("Bitcoin parse: total output value overflows u64");
            return @intFromEnum(QuantumCryptoError.parse_error);
        }
        total_value = sum[0];
    }

    parsed.total_output_value = total_value;

    return @intFromEnum(QuantumCryptoError.success);
}

/// Detect script type from a scriptPubKey
///
/// Parameters:
/// - script: Pointer to script bytes
/// - script_len: Length of script
/// - address_hash: Buffer to receive address hash (32 bytes, caller-allocated), or NULL
/// - address_hash_len: Receives the number of hash bytes copied into address_hash: 20 or
///   32, or 0 when the script has no hash or address_hash is NULL. May be NULL.
///
/// Returns:
/// - Script type as u8 (see CScriptType enum)
export fn quantum_bitcoin_detect_script_type(
    script: [*c]const u8,
    script_len: usize,
    address_hash: [*c]u8,
    address_hash_len: ?*u8,
) u8 {
    var copied: u8 = 0;
    defer if (address_hash_len) |len| {
        len.* = copied;
    };
    if (@intFromPtr(script) == 0 or script_len == 0) {
        return @intFromEnum(CScriptType.unknown);
    }

    const script_slice = script[0..script_len];
    const result = bitcoin_tx.analyzeScript(script_slice);

    // Copy address hash if present
    if (result.address_hash) |hash| {
        if (@intFromPtr(address_hash) != 0) {
            const hash_len = @min(hash.len, 32);
            @memcpy(address_hash[0..hash_len], hash[0..hash_len]);
            copied = @intCast(hash_len);
        }
    }

    return @intFromEnum(result.script_type);
}

/// Calculate transaction ID (txid) from raw transaction
///
/// For legacy transactions: SHA256d(raw_tx)
/// For SegWit transactions: SHA256d(raw_tx without witness data)
///
/// Parameters:
/// - raw_tx: Pointer to raw transaction bytes
/// - raw_tx_len: Length of raw transaction
/// - txid: Output buffer for 32-byte txid (caller-allocated)
///
/// Returns:
/// - 0 on success
/// - negative error code on failure
///
/// Note: The returned txid is in internal byte order (little-endian).
/// To display as hex, reverse the bytes.
export fn quantum_bitcoin_txid(
    raw_tx: [*c]const u8,
    raw_tx_len: usize,
    txid: [*c]u8,
) c_int {
    if (@intFromPtr(raw_tx) == 0 or raw_tx_len == 0) {
        setLastError("Bitcoin txid: null or empty input");
        return @intFromEnum(QuantumCryptoError.invalid_input);
    }
    if (@intFromPtr(txid) == 0) {
        setLastError("Bitcoin txid: null output");
        return @intFromEnum(QuantumCryptoError.invalid_output);
    }

    const data = raw_tx[0..raw_tx_len];

    // Compute the txid over the legacy (witness-stripped) serialization. This is
    // correct for both legacy and SegWit transactions: for SegWit, the marker,
    // flag, and witness stacks are excluded (they are committed to by the wtxid,
    // not the txid — BIP141). The result is in internal (little-endian) order.
    const txid_bytes = bitcoin_tx.computeTxid(data) catch {
        setLastError("Bitcoin txid: malformed transaction");
        return @intFromEnum(QuantumCryptoError.invalid_input);
    };

    @memcpy(txid[0..32], &txid_bytes);
    return @intFromEnum(QuantumCryptoError.success);
}

/// Get size of CParsedTx struct (for FFI buffer allocation)
export fn quantum_bitcoin_parsed_tx_size() usize {
    return @sizeOf(CParsedTx);
}

// =============================================================================
// Batch and Merkle Tests
// =============================================================================

test "SHA-256d batch single item" {
    const input = "hello world padded to be longer!"; // 32 bytes
    var inputs: [1][*c]const u8 = .{input.ptr};
    var output: [32]u8 = undefined;
    var outputs: [1][*c]u8 = .{&output};

    const result = quantum_sha256d_batch(&inputs, input.len, &outputs, 1);
    try std.testing.expectEqual(@as(c_int, 0), result);

    // Verify against standard double SHA-256
    var expected1: [32]u8 = undefined;
    var expected2: [32]u8 = undefined;
    crypto.hash.sha2.Sha256.hash(input, &expected1, .{});
    crypto.hash.sha2.Sha256.hash(&expected1, &expected2, .{});

    try std.testing.expectEqualSlices(u8, &expected2, &output);
}

test "SHA-256d batch multiple items" {
    const inputs_data = [_][]const u8{
        "input number one, padded nicely!",
        "input number two, padded nicely!",
        "input number three padded nicely",
        "input number four, padded nicely",
    };

    var input_ptrs: [4][*c]const u8 = undefined;
    for (0..4) |i| {
        input_ptrs[i] = inputs_data[i].ptr;
    }

    var outputs: [4][32]u8 = undefined;
    var output_ptrs: [4][*c]u8 = undefined;
    for (0..4) |i| {
        output_ptrs[i] = &outputs[i];
    }

    const result = quantum_sha256d_batch(&input_ptrs, 32, &output_ptrs, 4);
    try std.testing.expectEqual(@as(c_int, 0), result);

    // Verify each output matches sequential computation
    for (0..4) |i| {
        var expected1: [32]u8 = undefined;
        var expected2: [32]u8 = undefined;
        crypto.hash.sha2.Sha256.hash(inputs_data[i], &expected1, .{});
        crypto.hash.sha2.Sha256.hash(&expected1, &expected2, .{});
        try std.testing.expectEqualSlices(u8, &expected2, &outputs[i]);
    }
}

test "Merkle root with single branch" {
    var coinbase: [32]u8 = undefined;
    var branch: [32]u8 = undefined;
    var output: [32]u8 = undefined;

    // Fill with test data
    for (0..32) |i| {
        coinbase[i] = @intCast(i);
        branch[i] = @intCast(32 + i);
    }

    var branches: [1][*]const u8 = .{&branch};

    const result = quantum_merkle_root(&coinbase, &branches, 1, &output);
    try std.testing.expectEqual(@as(c_int, 0), result);

    // Verify manually
    var concat: [64]u8 = undefined;
    @memcpy(concat[0..32], &coinbase);
    @memcpy(concat[32..64], &branch);

    var expected1: [32]u8 = undefined;
    var expected2: [32]u8 = undefined;
    crypto.hash.sha2.Sha256.hash(&concat, &expected1, .{});
    crypto.hash.sha2.Sha256.hash(&expected1, &expected2, .{});

    try std.testing.expectEqualSlices(u8, &expected2, &output);
}

test "Merkle root from transactions" {
    // Create 4 transaction hashes
    var tx1: [32]u8 = @splat(1);
    var tx2: [32]u8 = @splat(2);
    var tx3: [32]u8 = @splat(3);
    var tx4: [32]u8 = @splat(4);

    var tx_ptrs: [4][*]const u8 = .{ &tx1, &tx2, &tx3, &tx4 };
    var output: [32]u8 = undefined;

    const result = quantum_merkle_root_from_txs(&tx_ptrs, 4, &output);
    try std.testing.expectEqual(@as(c_int, 0), result);

    // Output should not be all zeros
    var is_zero = true;
    for (output) |byte| {
        if (byte != 0) {
            is_zero = false;
            break;
        }
    }
    try std.testing.expect(!is_zero);
}

test "Merkle root single transaction" {
    var tx: [32]u8 = @splat(0xAB);
    var tx_ptrs: [1][*]const u8 = .{&tx};
    var output: [32]u8 = undefined;

    const result = quantum_merkle_root_from_txs(&tx_ptrs, 1, &output);
    try std.testing.expectEqual(@as(c_int, 0), result);

    // Single transaction should return itself as root
    try std.testing.expectEqualSlices(u8, &tx, &output);
}

test "batch size returns correct value" {
    const size = quantum_sha256d_batch_size();
    try std.testing.expect(size == 8 or size == 16);
}

// =============================================================================
// SPV (Simplified Payment Verification) FFI
// =============================================================================
//
// These functions provide C-compatible interfaces for SPV light client
// operations: Merkle proof verification, block header validation,
// and proof of work verification.
// =============================================================================

/// Maximum depth of Merkle proof path
pub const MAX_MERKLE_PROOF_DEPTH: usize = 32;

/// C-compatible Block Header structure (80 bytes)
pub const CBlockHeader = extern struct {
    version: i32,
    prev_block_hash: [32]u8,
    merkle_root: [32]u8,
    timestamp: u32,
    bits: u32,
    nonce: u32,
};

/// C-compatible Merkle Proof structure
pub const CMerkleProof = extern struct {
    /// Proof path hashes (up to 32 levels)
    hashes: [MAX_MERKLE_PROOF_DEPTH][32]u8,
    /// Number of hashes in the proof path
    hash_count: u32,
    /// Transaction index in the block
    index: u32,
    /// Total number of transactions in the block (caller-supplied). This pins the
    /// required Merkle depth so a valid-root proof cannot be replayed at the wrong
    /// depth, with an inner node as the transaction (CVE-2017-12842). MUST be non-zero, and
    /// from a source the proof's sender does not control: a sender who chooses it chooses the
    /// depth. Electrum's blockchain.transaction.get_merkle does not report it.
    tx_count: u32,
};

/// SPV Verification Result codes
pub const SpvResult = enum(c_int) {
    success = 0,
    invalid_input = -1,
    broken_chain = -2,
    invalid_merkle_proof = -3,
    insufficient_work = -4,
    proof_too_deep = -5,
};

/// Verify a Merkle proof that a transaction is included in a block
///
/// Parameters:
/// - tx_hash: 32-byte transaction hash (double SHA-256)
/// - merkle_root: 32-byte Merkle root from block header
/// - proof: Pointer to CMerkleProof structure
///
/// Returns:
/// - 0 on success (proof is valid)
/// - negative error code on failure
export fn quantum_spv_verify_merkle_proof(
    tx_hash: [*c]const u8,
    merkle_root: [*c]const u8,
    maybe_proof: ?*const CMerkleProof,
) c_int {
    if (@intFromPtr(tx_hash) == 0 or @intFromPtr(merkle_root) == 0) {
        setLastError("SPV: null input pointer");
        return @intFromEnum(SpvResult.invalid_input);
    }
    const proof = maybe_proof orelse {
        setLastError("SPV: null proof pointer");
        return @intFromEnum(SpvResult.invalid_input);
    };
    if (proof.hash_count > MAX_MERKLE_PROOF_DEPTH) {
        setLastError("SPV: proof depth exceeds maximum");
        return @intFromEnum(SpvResult.proof_too_deep);
    }
    if (proof.tx_count == 0) {
        setLastError("SPV: tx_count must be non-zero");
        return @intFromEnum(SpvResult.invalid_input);
    }

    // Convert to internal types
    const tx: spv.Hash = tx_hash[0..32].*;
    const root: spv.Hash = merkle_root[0..32].*;

    // Build proof slice
    var proof_hashes: [MAX_MERKLE_PROOF_DEPTH]spv.Hash = undefined;
    for (0..proof.hash_count) |i| {
        proof_hashes[i] = proof.hashes[i];
    }

    const merkle_proof = spv.MerkleProof{
        .hashes = proof_hashes[0..proof.hash_count],
        .index = proof.index,
        .tx_count = proof.tx_count,
    };

    if (spv.verifyMerkleProof(tx, root, merkle_proof)) {
        return @intFromEnum(SpvResult.success);
    } else {
        setLastError("SPV: Merkle proof verification failed");
        return @intFromEnum(SpvResult.invalid_merkle_proof);
    }
}

/// Parse raw block header bytes (80 bytes) into CBlockHeader
///
/// Parameters:
/// - raw_header: Pointer to 80 bytes of raw block header
/// - parsed: Pointer to CBlockHeader to fill
///
/// Returns:
/// - 0 on success
/// - negative error code on failure
export fn quantum_spv_parse_header(
    raw_header: [*c]const u8,
    maybe_parsed: ?*CBlockHeader,
) c_int {
    const parsed = maybe_parsed orelse {
        setLastError("SPV: null pointer");
        return @intFromEnum(SpvResult.invalid_input);
    };
    if (@intFromPtr(raw_header) == 0) {
        setLastError("SPV: null pointer");
        return @intFromEnum(SpvResult.invalid_input);
    }

    // C-ABI length contract: `raw_header` is a bare `[*c]const u8` with no
    // length carried across the boundary. By the documented contract it MUST
    // point to >= 80 readable bytes (the fixed Bitcoin block-header wire size);
    // `deserialize` consumes exactly `*const [80]u8`. This is a length
    // reinterpret of caller-owned bytes, not an internal/extern struct-layout
    // cast — there is no second struct whose @sizeOf could be guarded here.
    const data: *const [80]u8 = @ptrCast(raw_header);
    const header = spv.BlockHeader.deserialize(data);

    parsed.version = header.version;
    parsed.prev_block_hash = header.prev_block_hash;
    parsed.merkle_root = header.merkle_root;
    parsed.timestamp = header.timestamp;
    parsed.bits = header.bits;
    parsed.nonce = header.nonce;

    return @intFromEnum(SpvResult.success);
}

/// Calculate block hash from header
///
/// Parameters:
/// - header: Pointer to CBlockHeader
/// - hash_out: Pointer to 32-byte output buffer (internal byte order)
/// - display_order: If true, output is in big-endian (display format)
///
/// Returns:
/// - 0 on success
/// - negative error code on failure
export fn quantum_spv_block_hash(
    maybe_header: ?*const CBlockHeader,
    hash_out: [*c]u8,
    display_order: bool,
) c_int {
    const header = maybe_header orelse {
        setLastError("SPV: null pointer");
        return @intFromEnum(SpvResult.invalid_input);
    };
    if (@intFromPtr(hash_out) == 0) {
        setLastError("SPV: null pointer");
        return @intFromEnum(SpvResult.invalid_input);
    }

    const internal_header = spv.BlockHeader{
        .version = header.version,
        .prev_block_hash = header.prev_block_hash,
        .merkle_root = header.merkle_root,
        .timestamp = header.timestamp,
        .bits = header.bits,
        .nonce = header.nonce,
    };

    var hash = internal_header.getHash();
    if (display_order) {
        spv.reverseHash(&hash);
    }

    @memcpy(hash_out[0..32], &hash);
    return @intFromEnum(SpvResult.success);
}

/// Verify block header linkage to previous block
///
/// Parameters:
/// - header: Pointer to CBlockHeader to verify
/// - prev_hash: 32-byte hash of expected previous block
///
/// Returns:
/// - 0 if header correctly links to prev_hash
/// - negative error code on failure
export fn quantum_spv_verify_linkage(
    maybe_header: ?*const CBlockHeader,
    prev_hash: [*c]const u8,
) c_int {
    const header = maybe_header orelse {
        setLastError("SPV: null pointer");
        return @intFromEnum(SpvResult.invalid_input);
    };
    if (@intFromPtr(prev_hash) == 0) {
        setLastError("SPV: null pointer");
        return @intFromEnum(SpvResult.invalid_input);
    }

    const internal_header = spv.BlockHeader{
        .version = header.version,
        .prev_block_hash = header.prev_block_hash,
        .merkle_root = header.merkle_root,
        .timestamp = header.timestamp,
        .bits = header.bits,
        .nonce = header.nonce,
    };

    const expected_prev: spv.Hash = prev_hash[0..32].*;

    spv.verifyHeaderLinkage(internal_header, expected_prev) catch |err| {
        switch (err) {
            spv.SpvError.BrokenChain => {
                setLastError("SPV: broken chain - prev_block_hash mismatch");
                return @intFromEnum(SpvResult.broken_chain);
            },
            else => {
                setLastError("SPV: header verification failed");
                return @intFromEnum(SpvResult.invalid_input);
            },
        }
    };

    return @intFromEnum(SpvResult.success);
}

/// Verify proof of work for a block header
///
/// Parameters:
/// - header: Pointer to CBlockHeader to verify
///
/// Returns:
/// - 0 if PoW is valid (hash <= target)
/// - negative error code on failure
export fn quantum_spv_verify_pow(
    maybe_header: ?*const CBlockHeader,
) c_int {
    const header = maybe_header orelse {
        setLastError("SPV: null pointer");
        return @intFromEnum(SpvResult.invalid_input);
    };

    const internal_header = spv.BlockHeader{
        .version = header.version,
        .prev_block_hash = header.prev_block_hash,
        .merkle_root = header.merkle_root,
        .timestamp = header.timestamp,
        .bits = header.bits,
        .nonce = header.nonce,
    };

    if (spv.verifyProofOfWork(internal_header)) {
        return @intFromEnum(SpvResult.success);
    } else {
        setLastError("SPV: insufficient proof of work");
        return @intFromEnum(SpvResult.insufficient_work);
    }
}

/// Calculate difficulty from compact bits
///
/// Parameters:
/// - bits: Compact difficulty target (nBits from block header)
///
/// Returns:
/// - Approximate difficulty as u64
export fn quantum_spv_difficulty(bits: u32) u64 {
    return spv.calculateDifficulty(bits);
}

/// Full SPV payment verification
///
/// Verifies that a transaction is included in a valid block by:
/// 1. Verifying header links to expected previous block
/// 2. Optionally verifying proof of work
/// 3. Verifying Merkle proof that tx is in block
///
/// Parameters:
/// - tx_hash: 32-byte transaction hash
/// - proof: Pointer to CMerkleProof
/// - header: Pointer to CBlockHeader containing the transaction
/// - prev_hash: 32-byte hash of expected previous block
/// - check_pow: If true, verify proof of work
///
/// Returns:
/// - 0 on success (payment verified)
/// - negative error code on failure
export fn quantum_spv_verify_payment(
    tx_hash: [*c]const u8,
    maybe_proof: ?*const CMerkleProof,
    maybe_header: ?*const CBlockHeader,
    prev_hash: [*c]const u8,
    check_pow: bool,
) c_int {
    if (@intFromPtr(tx_hash) == 0 or @intFromPtr(prev_hash) == 0) {
        setLastError("SPV: null pointer");
        return @intFromEnum(SpvResult.invalid_input);
    }
    const proof = maybe_proof orelse {
        setLastError("SPV: null pointer");
        return @intFromEnum(SpvResult.invalid_input);
    };
    const header = maybe_header orelse {
        setLastError("SPV: null pointer");
        return @intFromEnum(SpvResult.invalid_input);
    };
    if (proof.hash_count > MAX_MERKLE_PROOF_DEPTH) {
        setLastError("SPV: proof depth exceeds maximum");
        return @intFromEnum(SpvResult.proof_too_deep);
    }
    if (proof.tx_count == 0) {
        setLastError("SPV: tx_count must be non-zero");
        return @intFromEnum(SpvResult.invalid_input);
    }

    // Convert to internal types
    const tx: spv.Hash = tx_hash[0..32].*;
    const prev: spv.Hash = prev_hash[0..32].*;

    const internal_header = spv.BlockHeader{
        .version = header.version,
        .prev_block_hash = header.prev_block_hash,
        .merkle_root = header.merkle_root,
        .timestamp = header.timestamp,
        .bits = header.bits,
        .nonce = header.nonce,
    };

    // Build proof
    var proof_hashes: [MAX_MERKLE_PROOF_DEPTH]spv.Hash = undefined;
    for (0..proof.hash_count) |i| {
        proof_hashes[i] = proof.hashes[i];
    }

    const merkle_proof = spv.MerkleProof{
        .hashes = proof_hashes[0..proof.hash_count],
        .index = proof.index,
        .tx_count = proof.tx_count,
    };

    spv.verifyPayment(tx, merkle_proof, internal_header, prev, check_pow) catch |err| {
        switch (err) {
            spv.SpvError.BrokenChain => {
                setLastError("SPV: broken chain");
                return @intFromEnum(SpvResult.broken_chain);
            },
            spv.SpvError.InvalidMerkleProof => {
                setLastError("SPV: invalid Merkle proof");
                return @intFromEnum(SpvResult.invalid_merkle_proof);
            },
            spv.SpvError.InsufficientWork => {
                setLastError("SPV: insufficient proof of work");
                return @intFromEnum(SpvResult.insufficient_work);
            },
            else => {
                setLastError("SPV: verification failed");
                return @intFromEnum(SpvResult.invalid_input);
            },
        }
    };

    return @intFromEnum(SpvResult.success);
}

/// Get size of CBlockHeader struct (for FFI buffer allocation)
export fn quantum_spv_header_size() usize {
    return @sizeOf(CBlockHeader);
}

/// Get size of CMerkleProof struct (for FFI buffer allocation)
export fn quantum_spv_proof_size() usize {
    return @sizeOf(CMerkleProof);
}

// =============================================================================
// BIP32 HD KEY DERIVATION
// =============================================================================

const bip32 = @import("bitcoin/bip32.zig");

/// C-compatible Extended Key structure
pub const CExtendedKey = extern struct {
    private_key: [32]u8,
    public_key: [33]u8,
    chain_code: [32]u8,
    depth: u8,
    parent_fingerprint: [4]u8,
    child_index: u32,
    is_private: u8, // 1 = private, 0 = public only
};

/// BIP32 result codes
pub const Bip32Result = enum(c_int) {
    success = 0,
    invalid_seed = -1,
    invalid_key = -2,
    invalid_path = -3,
    hardened_public = -4,
    invalid_checksum = -5,
    invalid_version = -6,
    point_at_infinity = -7,
    null_pointer = -8,
    buffer_too_small = -9,
};

/// Create master key from seed
///
/// Parameters:
/// - seed: BIP39 seed bytes (16-64 bytes)
/// - seed_len: Length of seed
/// - out_key: Output extended key structure
///
/// Returns: 0 on success, negative error code on failure
export fn quantum_bip32_from_seed(
    seed: [*c]const u8,
    seed_len: usize,
    maybe_out_key: ?*CExtendedKey,
) c_int {
    if (@intFromPtr(seed) == 0 or seed_len == 0) {
        return @intFromEnum(Bip32Result.null_pointer);
    }
    const out_key = maybe_out_key orelse return @intFromEnum(Bip32Result.null_pointer);

    var master = bip32.ExtendedKey.fromSeed(seed[0..seed_len]) catch |err| {
        return switch (err) {
            error.InvalidSeed => @intFromEnum(Bip32Result.invalid_seed),
            error.InvalidKey => @intFromEnum(Bip32Result.invalid_key),
            else => @intFromEnum(Bip32Result.invalid_key),
        };
    };
    defer master.secureZero();

    copyExtendedKey(&master, out_key);
    return @intFromEnum(Bip32Result.success);
}

/// Derive child key at index
///
/// Parameters:
/// - parent: Parent extended key
/// - index: Child index (add 0x80000000 for hardened)
/// - out_child: Output child key structure
///
/// Returns: 0 on success, negative error code on failure
export fn quantum_bip32_derive_child(
    maybe_parent: ?*const CExtendedKey,
    index: u32,
    maybe_out_child: ?*CExtendedKey,
) c_int {
    const parent = maybe_parent orelse return @intFromEnum(Bip32Result.null_pointer);
    const out_child = maybe_out_child orelse return @intFromEnum(Bip32Result.null_pointer);

    var parent_key = convertFromCKey(parent);
    defer parent_key.secureZero();
    var child = parent_key.deriveChild(index) catch |err| {
        return switch (err) {
            error.HardenedPublicDerivation => @intFromEnum(Bip32Result.hardened_public),
            error.InvalidKey => @intFromEnum(Bip32Result.invalid_key),
            error.PointAtInfinity => @intFromEnum(Bip32Result.point_at_infinity),
            // A depth-255 parent has no representable child.
            error.MaxDepthExceeded => @intFromEnum(Bip32Result.invalid_path),
            else => @intFromEnum(Bip32Result.invalid_key),
        };
    };
    defer child.secureZero();

    copyExtendedKey(&child, out_child);
    return @intFromEnum(Bip32Result.success);
}

/// Derive key from path string (e.g., "m/44'/0'/0'/0/0")
///
/// Parameters:
/// - master: Master extended key
/// - path: Null-terminated path string
/// - path_len: Length of path string
/// - out_key: Output derived key structure
///
/// Returns: 0 on success, negative error code on failure
export fn quantum_bip32_derive_path(
    maybe_master: ?*const CExtendedKey,
    path: [*c]const u8,
    path_len: usize,
    maybe_out_key: ?*CExtendedKey,
) c_int {
    const master = maybe_master orelse return @intFromEnum(Bip32Result.null_pointer);
    const out_key = maybe_out_key orelse return @intFromEnum(Bip32Result.null_pointer);
    if (@intFromPtr(path) == 0) {
        return @intFromEnum(Bip32Result.null_pointer);
    }
    if (path_len == 0) {
        return @intFromEnum(Bip32Result.invalid_path);
    }

    var master_key = convertFromCKey(master);
    defer master_key.secureZero();
    var derived = master_key.derivePath(path[0..path_len]) catch |err| {
        return switch (err) {
            error.InvalidPath, error.MaxDepthExceeded => @intFromEnum(Bip32Result.invalid_path),
            error.HardenedPublicDerivation => @intFromEnum(Bip32Result.hardened_public),
            error.InvalidKey => @intFromEnum(Bip32Result.invalid_key),
            error.PointAtInfinity => @intFromEnum(Bip32Result.point_at_infinity),
            else => @intFromEnum(Bip32Result.invalid_key),
        };
    };
    defer derived.secureZero();

    copyExtendedKey(&derived, out_key);
    return @intFromEnum(Bip32Result.success);
}

/// Get the public-key-only version of an extended key
///
/// Parameters:
/// - key: Extended key (private or public)
/// - out_public: Output public-only key
///
/// Returns: 0 on success
export fn quantum_bip32_neuter(
    maybe_key: ?*const CExtendedKey,
    maybe_out_public: ?*CExtendedKey,
) c_int {
    const key = maybe_key orelse return @intFromEnum(Bip32Result.null_pointer);
    const out_public = maybe_out_public orelse return @intFromEnum(Bip32Result.null_pointer);

    var internal_key = convertFromCKey(key);
    defer internal_key.secureZero();
    const neutered = internal_key.neuter();
    copyExtendedKey(&neutered, out_public);
    return @intFromEnum(Bip32Result.success);
}

/// Serialize extended key to bytes (for Base58Check encoding)
///
/// Parameters:
/// - key: Extended key to serialize
/// - mainnet: 1 for mainnet, 0 for testnet
/// - out_bytes: Output buffer (must be at least 82 bytes)
///
/// Returns: 82 (serialized length) on success, negative error code on failure
export fn quantum_bip32_serialize(
    maybe_key: ?*const CExtendedKey,
    mainnet: c_int,
    out_bytes: [*c]u8,
) c_int {
    const key = maybe_key orelse return @intFromEnum(Bip32Result.null_pointer);
    if (@intFromPtr(out_bytes) == 0) {
        return @intFromEnum(Bip32Result.null_pointer);
    }

    var internal_key = convertFromCKey(key);
    defer internal_key.secureZero();
    // An xprv's serialization carries the private key.
    var serialized = internal_key.serialize(mainnet != 0);
    defer crypto.secureZero(u8, &serialized);
    @memcpy(out_bytes[0..82], &serialized);
    return 82;
}

/// A caller's 33 bytes as a compressed public key, or null unless they encode a point on
/// secp256k1 (02/03 prefix, canonical x, x^3 + 7 a square). Hashing anything else gives a
/// well-formed address no private key can spend from.
fn compressedPublicKey(public_key: [*c]const u8) ?[33]u8 {
    const key = public_key[0..33].*;
    _ = crypto.ecc.Secp256k1.fromSec1(&key) catch return null;
    return key;
}

/// Generate P2WPKH (native SegWit) address from public key
///
/// Parameters:
/// - public_key: 33-byte compressed public key; anything that is not a secp256k1 point is
///   refused with invalid_key (-2)
/// - mainnet: 1 for mainnet (bc1q...), 0 for testnet (tb1q...)
/// - out_address: Output buffer for address string (at least 90 bytes)
///
/// Returns: Length of address string on success, negative error code on failure
export fn quantum_bip32_p2wpkh_address(
    public_key: [*c]const u8,
    mainnet: c_int,
    out_address: [*c]u8,
) c_int {
    if (@intFromPtr(public_key) == 0 or @intFromPtr(out_address) == 0) {
        return @intFromEnum(Bip32Result.null_pointer);
    }

    const pubkey_arr = compressedPublicKey(public_key) orelse return @intFromEnum(Bip32Result.invalid_key);

    var output: [90]u8 = undefined;
    const len = bip32.generateP2wpkhAddress(&pubkey_arr, mainnet != 0, &output) catch
        return @intFromEnum(Bip32Result.buffer_too_small);

    @memcpy(out_address[0..len], output[0..len]);
    return @intCast(len);
}

/// Get Hash160 of a public key (for P2PKH/P2WPKH addresses)
///
/// Parameters:
/// - public_key: 33-byte compressed public key; anything that is not a secp256k1 point is
///   refused with invalid_key (-2)
/// - out_hash: Output buffer for 20-byte hash
///
/// Returns: 0 on success
export fn quantum_bip32_hash160(
    public_key: [*c]const u8,
    out_hash: [*c]u8,
) c_int {
    if (@intFromPtr(public_key) == 0 or @intFromPtr(out_hash) == 0) {
        return @intFromEnum(Bip32Result.null_pointer);
    }

    const pubkey_arr = compressedPublicKey(public_key) orelse return @intFromEnum(Bip32Result.invalid_key);

    const hash = bip32.hash160(&pubkey_arr);
    @memcpy(out_hash[0..20], &hash);
    return @intFromEnum(Bip32Result.success);
}

/// Compute RIPEMD160 hash
///
/// Parameters:
/// - input: Input data
/// - input_len: Length of input
/// - out_hash: Output buffer for 20-byte hash
///
/// Returns: 0 on success
export fn quantum_ripemd160(
    input: [*c]const u8,
    input_len: usize,
    out_hash: [*c]u8,
) c_int {
    if (input_len > 0 and @intFromPtr(input) == 0) {
        return @intFromEnum(Bip32Result.null_pointer);
    }
    if (@intFromPtr(out_hash) == 0) {
        return @intFromEnum(Bip32Result.null_pointer);
    }

    const input_slice = if (input_len > 0) input[0..input_len] else &[_]u8{};
    var hash: [20]u8 = undefined;
    bip32.Ripemd160.hash(input_slice, &hash, .{});
    @memcpy(out_hash[0..20], &hash);
    return @intFromEnum(Bip32Result.success);
}

/// Get size of CExtendedKey struct
export fn quantum_bip32_key_size() usize {
    return @sizeOf(CExtendedKey);
}

/// Get hardened offset constant (0x80000000)
export fn quantum_bip32_hardened_offset() u32 {
    return bip32.HARDENED_OFFSET;
}

// Helper functions
fn copyExtendedKey(src: *const bip32.ExtendedKey, dst: *CExtendedKey) void {
    @memcpy(&dst.private_key, &src.private_key);
    @memcpy(&dst.public_key, &src.public_key);
    @memcpy(&dst.chain_code, &src.chain_code);
    dst.depth = src.depth;
    @memcpy(&dst.parent_fingerprint, &src.parent_fingerprint);
    dst.child_index = src.child_index;
    dst.is_private = if (src.is_private) 1 else 0;
}

fn convertFromCKey(c_key: *const CExtendedKey) bip32.ExtendedKey {
    return bip32.ExtendedKey{
        .private_key = c_key.private_key,
        .public_key = c_key.public_key,
        .chain_code = c_key.chain_code,
        .depth = c_key.depth,
        .parent_fingerprint = c_key.parent_fingerprint,
        .child_index = c_key.child_index,
        .is_private = c_key.is_private != 0,
    };
}

test "quantum_bip32_p2wpkh_address and quantum_bip32_hash160 refuse a public key that is not a curve point" {
    var addr: [90]u8 = undefined;
    var h160: [20]u8 = undefined;
    const invalid_key = @intFromEnum(Bip32Result.invalid_key);
    // The all-zero "key" hashes to bc1q988uvdmz2kncg50wkjcjnmvw4nl69lh0ynpvgh, an address
    // nobody holds a key for. Also: x = 0 (not on secp256k1), the uncompressed prefix on
    // 33 bytes, and x = p (non-canonical).
    var bad: [4][33]u8 = .{ @splat(0), @splat(0), @splat(0), @splat(0xff) };
    bad[1][0] = 0x02;
    bad[2] = [_]u8{0x04} ++ @as([32]u8, @splat(0x11));
    bad[3][0] = 0x02;
    for (&bad) |*pk| {
        try std.testing.expectEqual(invalid_key, quantum_bip32_p2wpkh_address(pk, 1, &addr));
        try std.testing.expectEqual(invalid_key, quantum_bip32_hash160(pk, &h160));
    }
    // The generator's compressed key gives BIP-173's example address.
    var g: [33]u8 = undefined;
    _ = try std.fmt.hexToBytes(&g, "0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798");
    const len = quantum_bip32_p2wpkh_address(&g, 1, &addr);
    try std.testing.expectEqualStrings("bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4", addr[0..@intCast(len)]);
    try std.testing.expectEqual(@as(c_int, 0), quantum_bip32_hash160(&g, &h160));
}

test "quantum_bip32_derive_path refuses m/2147483648 and quantum_bip32_derive_child refuses depth 255" {
    const seed = [_]u8{ 0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0e, 0x0f };
    var master: CExtendedKey = undefined;
    try std.testing.expectEqual(@as(c_int, 0), quantum_bip32_from_seed(&seed, seed.len, &master));
    var out: CExtendedKey = undefined;
    const invalid_path = @intFromEnum(Bip32Result.invalid_path);

    // An unhardened 2^31 would name m/0'; empty segments would name a shorter path.
    for ([_][]const u8{ "m/2147483648", "m//0", "m/0/" }) |p| {
        try std.testing.expectEqual(invalid_path, quantum_bip32_derive_path(&master, p.ptr, p.len, &out));
    }

    // A child of a depth-255 key cannot record its depth in one byte.
    var deep = master;
    deep.depth = 255;
    try std.testing.expectEqual(invalid_path, quantum_bip32_derive_child(&deep, 0, &out));
    deep.depth = 254;
    try std.testing.expectEqual(@as(c_int, 0), quantum_bip32_derive_child(&deep, 0, &out));
    try std.testing.expectEqual(@as(u8, 255), out.depth);
}

// =============================================================================
// TRANSACTION SIGNING FFI
// =============================================================================
// C-compatible interface for Bitcoin transaction construction and signing.
// Provides the "Action Layer" - enabling the wallet to send transactions.
// =============================================================================

const tx_builder = @import("bitcoin/tx_builder.zig");

/// Maximum inputs/outputs for transaction builder
pub const MAX_TX_BUILDER_INPUTS: usize = tx_builder.TxBuilder.MAX_INPUTS;
pub const MAX_TX_BUILDER_OUTPUTS: usize = tx_builder.TxBuilder.MAX_OUTPUTS;

/// C-compatible UTXO structure for spending
pub const CSpendableUtxo = extern struct {
    /// Previous transaction ID (32 bytes, internal byte order)
    txid: [32]u8,
    /// Output index in previous transaction
    vout: u32,
    /// Value in satoshis
    value: u64,
    /// Public key hash (20 bytes, for P2WPKH address verification)
    pubkey_hash: [20]u8,
    /// Derivation index for key lookup
    derivation_index: u32,
};

/// Transaction result codes
pub const TxResult = enum(c_int) {
    success = 0,
    null_pointer = -1,
    no_inputs = -2,
    no_outputs = -3,
    insufficient_funds = -4,
    invalid_private_key = -5,
    signing_failed = -6,
    buffer_too_small = -7,
    output_below_dust = -8,
    too_many_inputs = -9,
    too_many_outputs = -10,
    invalid_address = -11,
};

/// Opaque transaction builder handle
/// The actual TxBuilder is stored in a thread-local variable
const TxBuilderHandle = *tx_builder.TxBuilder;

/// Thread-local storage for the transaction builder
/// This allows stateful transaction building across FFI calls
threadlocal var tx_builder_storage: tx_builder.TxBuilder = tx_builder.TxBuilder.init();
threadlocal var tx_builder_initialized: bool = false;

/// Initialize a new transaction builder
///
/// Must be called before adding inputs/outputs.
/// Resets any previous transaction state.
///
/// Returns: 0 on success
export fn quantum_tx_builder_init() c_int {
    tx_builder_storage = tx_builder.TxBuilder.init();
    tx_builder_initialized = true;
    return @intFromEnum(TxResult.success);
}

/// Add a P2WPKH input (UTXO to spend) to the transaction
///
/// Parameters:
/// - utxo: Pointer to CSpendableUtxo structure
///
/// Returns: 0 on success, negative error code on failure
export fn quantum_tx_builder_add_input(
    maybe_utxo: ?*const CSpendableUtxo,
) c_int {
    const utxo = maybe_utxo orelse {
        setLastError("TX builder: null UTXO pointer");
        return @intFromEnum(TxResult.null_pointer);
    };
    if (!tx_builder_initialized) {
        setLastError("TX builder: not initialized");
        return @intFromEnum(TxResult.null_pointer);
    }

    const internal_utxo = tx_builder.SpendableUtxo{
        .txid = utxo.txid,
        .vout = utxo.vout,
        .value = utxo.value,
        .pubkey_hash = utxo.pubkey_hash,
        .derivation_index = utxo.derivation_index,
    };

    tx_builder_storage.addInput(internal_utxo) catch |err| {
        return switch (err) {
            error.TooManyInputs => @intFromEnum(TxResult.too_many_inputs),
            else => @intFromEnum(TxResult.null_pointer),
        };
    };

    return @intFromEnum(TxResult.success);
}

/// Add a P2WPKH output (native SegWit payment) to the transaction
///
/// Parameters:
/// - value: Amount in satoshis
/// - pubkey_hash: 20-byte public key hash (recipient address hash)
///
/// Returns: 0 on success, negative error code on failure
export fn quantum_tx_builder_add_p2wpkh_output(
    value: u64,
    pubkey_hash: [*c]const u8,
) c_int {
    if (@intFromPtr(pubkey_hash) == 0) {
        setLastError("TX builder: null pubkey_hash pointer");
        return @intFromEnum(TxResult.null_pointer);
    }
    if (!tx_builder_initialized) {
        setLastError("TX builder: not initialized");
        return @intFromEnum(TxResult.null_pointer);
    }

    var hash_arr: [20]u8 = undefined;
    @memcpy(&hash_arr, pubkey_hash[0..20]);

    tx_builder_storage.addP2wpkhOutput(value, &hash_arr) catch |err| {
        return switch (err) {
            error.TooManyOutputs => @intFromEnum(TxResult.too_many_outputs),
            error.OutputBelowDust => @intFromEnum(TxResult.output_below_dust),
            else => @intFromEnum(TxResult.null_pointer),
        };
    };

    return @intFromEnum(TxResult.success);
}

/// Add a P2PKH output (legacy payment) to the transaction
///
/// Parameters:
/// - value: Amount in satoshis
/// - pubkey_hash: 20-byte public key hash
///
/// Returns: 0 on success, negative error code on failure
export fn quantum_tx_builder_add_p2pkh_output(
    value: u64,
    pubkey_hash: [*c]const u8,
) c_int {
    if (@intFromPtr(pubkey_hash) == 0) {
        setLastError("TX builder: null pubkey_hash pointer");
        return @intFromEnum(TxResult.null_pointer);
    }
    if (!tx_builder_initialized) {
        setLastError("TX builder: not initialized");
        return @intFromEnum(TxResult.null_pointer);
    }

    var hash_arr: [20]u8 = undefined;
    @memcpy(&hash_arr, pubkey_hash[0..20]);

    tx_builder_storage.addP2pkhOutput(value, &hash_arr) catch |err| {
        return switch (err) {
            error.TooManyOutputs => @intFromEnum(TxResult.too_many_outputs),
            error.OutputBelowDust => @intFromEnum(TxResult.output_below_dust),
            else => @intFromEnum(TxResult.null_pointer),
        };
    };

    return @intFromEnum(TxResult.success);
}

/// Add a P2TR output (Taproot payment) to the transaction
///
/// Used for Taproot addresses (bc1p...) which are commonly returned by
/// Lightning Network submarine swap services like Breez SDK.
///
/// Parameters:
/// - value: Amount in satoshis
/// - x_only_pubkey: 32-byte x-only public key (Taproot witness program)
///
/// Returns: 0 on success, negative error code on failure
export fn quantum_tx_builder_add_p2tr_output(
    value: u64,
    x_only_pubkey: [*c]const u8,
) c_int {
    if (@intFromPtr(x_only_pubkey) == 0) {
        setLastError("TX builder: null x_only_pubkey pointer");
        return @intFromEnum(TxResult.null_pointer);
    }
    if (!tx_builder_initialized) {
        setLastError("TX builder: not initialized");
        return @intFromEnum(TxResult.null_pointer);
    }

    var pubkey_arr: [32]u8 = undefined;
    @memcpy(&pubkey_arr, x_only_pubkey[0..32]);

    tx_builder_storage.addP2trOutput(value, &pubkey_arr) catch |err| {
        return switch (err) {
            error.TooManyOutputs => @intFromEnum(TxResult.too_many_outputs),
            error.OutputBelowDust => @intFromEnum(TxResult.output_below_dust),
            else => @intFromEnum(TxResult.null_pointer),
        };
    };

    return @intFromEnum(TxResult.success);
}

/// Add an OP_RETURN data output to the transaction
///
/// Parameters:
/// - data: Arbitrary data to embed (max 80 bytes)
/// - data_len: Length of data
///
/// Returns: 0 on success, negative error code on failure
export fn quantum_tx_builder_add_op_return(
    data: [*c]const u8,
    data_len: usize,
) c_int {
    if (data_len > 0 and @intFromPtr(data) == 0) {
        setLastError("TX builder: null data pointer");
        return @intFromEnum(TxResult.null_pointer);
    }
    if (!tx_builder_initialized) {
        setLastError("TX builder: not initialized");
        return @intFromEnum(TxResult.null_pointer);
    }

    const data_slice = if (data_len > 0) data[0..data_len] else &[_]u8{};

    tx_builder_storage.addOpReturnOutput(data_slice) catch |err| {
        return switch (err) {
            error.TooManyOutputs => @intFromEnum(TxResult.too_many_outputs),
            error.BufferTooSmall => @intFromEnum(TxResult.buffer_too_small),
            else => @intFromEnum(TxResult.null_pointer),
        };
    };

    return @intFromEnum(TxResult.success);
}

/// Get total input value in satoshis
///
/// Returns: Total value of all inputs
export fn quantum_tx_builder_total_input() u64 {
    if (!tx_builder_initialized) return 0;
    return tx_builder_storage.getTotalInputValue();
}

/// Get total output value in satoshis
///
/// Returns: Total value of all outputs
export fn quantum_tx_builder_total_output() u64 {
    if (!tx_builder_initialized) return 0;
    return tx_builder_storage.getTotalOutputValue();
}

/// Get transaction fee (inputs - outputs)
///
/// Returns: Fee in satoshis
export fn quantum_tx_builder_fee() u64 {
    if (!tx_builder_initialized) return 0;
    return tx_builder_storage.getFee();
}

/// Estimate transaction virtual size (for fee calculation)
///
/// Returns: Estimated vsize in virtual bytes
export fn quantum_tx_builder_estimate_vsize() usize {
    if (!tx_builder_initialized) return 0;
    return tx_builder_storage.estimateVsize();
}

/// Get current input count
export fn quantum_tx_builder_input_count() usize {
    if (!tx_builder_initialized) return 0;
    return tx_builder_storage.input_count;
}

/// Get current output count
export fn quantum_tx_builder_output_count() usize {
    if (!tx_builder_initialized) return 0;
    return tx_builder_storage.output_count;
}

/// Sign the transaction and serialize to bytes
///
/// This is the main signing function that:
/// 1. Computes BIP143 sighash for each input
/// 2. Signs with the appropriate private key
/// 3. Constructs witness data
/// 4. Serializes the complete signed transaction
///
/// Parameters:
/// - private_keys: Array of 32-byte private keys, indexed by derivation_index
/// - key_count: Number of private keys provided
/// - out_tx: Output buffer for serialized transaction
/// - out_tx_size: Size of output buffer (must be >= estimated size)
/// - actual_size: Receives actual serialized size
///
/// Returns: 0 on success, negative error code on failure
export fn quantum_tx_sign(
    private_keys: [*c]const [32]u8,
    key_count: usize,
    out_tx: [*c]u8,
    out_tx_size: usize,
    maybe_actual_size: ?*usize,
) c_int {
    if (@intFromPtr(private_keys) == 0) {
        setLastError("TX sign: null private_keys pointer");
        return @intFromEnum(TxResult.null_pointer);
    }
    const actual_size = maybe_actual_size orelse {
        setLastError("TX sign: null output pointer");
        return @intFromEnum(TxResult.null_pointer);
    };
    if (@intFromPtr(out_tx) == 0) {
        setLastError("TX sign: null output pointer");
        return @intFromEnum(TxResult.null_pointer);
    }
    if (!tx_builder_initialized) {
        setLastError("TX sign: builder not initialized");
        return @intFromEnum(TxResult.null_pointer);
    }
    if (tx_builder_storage.input_count == 0) {
        setLastError("TX sign: no inputs");
        return @intFromEnum(TxResult.no_inputs);
    }
    if (tx_builder_storage.output_count == 0) {
        setLastError("TX sign: no outputs");
        return @intFromEnum(TxResult.no_outputs);
    }

    const keys_slice = private_keys[0..key_count];
    const out_slice = out_tx[0..out_tx_size];

    const tx_len = tx_builder.signTransaction(&tx_builder_storage, keys_slice, out_slice) catch |err| {
        return switch (err) {
            error.NoInputs => @intFromEnum(TxResult.no_inputs),
            error.NoOutputs => @intFromEnum(TxResult.no_outputs),
            error.InsufficientFunds => @intFromEnum(TxResult.insufficient_funds),
            error.InvalidPrivateKey => @intFromEnum(TxResult.invalid_private_key),
            error.KeyDoesNotMatchInput => {
                setLastError("TX sign: a key's hash160 is not its input's pubkey_hash");
                return @intFromEnum(TxResult.invalid_private_key);
            },
            error.SigningFailed => @intFromEnum(TxResult.signing_failed),
            error.BufferTooSmall => @intFromEnum(TxResult.buffer_too_small),
            else => @intFromEnum(TxResult.signing_failed),
        };
    };

    actual_size.* = tx_len;
    return @intFromEnum(TxResult.success);
}

/// Compute the BIP143 SIGHASH_ALL digest for one input, to be signed separately with ECDSA
/// over secp256k1.
///
/// Parameters:
/// - input_index: Index of the input to compute sighash for
/// - private_key: The key that owns the input. The digest does not depend on it (the
///   scriptCode comes from the input's pubkey_hash), but a key whose hash160(pubkey) is
///   not that pubkey_hash is refused with invalid_private_key: its signature could never
///   spend the input.
/// - sighash_out: Output buffer for 32-byte sighash
///
/// Returns: 0 on success, negative error code on failure
export fn quantum_tx_compute_sighash(
    input_index: usize,
    private_key: [*c]const u8,
    sighash_out: [*c]u8,
) c_int {
    if (@intFromPtr(private_key) == 0 or @intFromPtr(sighash_out) == 0) {
        setLastError("TX sighash: null pointer");
        return @intFromEnum(TxResult.null_pointer);
    }
    if (!tx_builder_initialized) {
        setLastError("TX sighash: builder not initialized");
        return @intFromEnum(TxResult.null_pointer);
    }

    var key_arr: [32]u8 = undefined;
    @memcpy(&key_arr, private_key[0..32]);
    defer crypto.secureZero(u8, &key_arr);

    const sighash = tx_builder.computeSighashBip143(
        &tx_builder_storage,
        input_index,
        &key_arr,
        tx_builder.SIGHASH_ALL,
    ) catch |err| {
        return switch (err) {
            error.NoInputs => @intFromEnum(TxResult.no_inputs),
            error.InvalidPrivateKey => @intFromEnum(TxResult.invalid_private_key),
            error.KeyDoesNotMatchInput => {
                setLastError("TX sighash: hash160 of the key's public key is not the input's pubkey_hash");
                return @intFromEnum(TxResult.invalid_private_key);
            },
            else => @intFromEnum(TxResult.signing_failed),
        };
    };

    @memcpy(sighash_out[0..32], &sighash);
    return @intFromEnum(TxResult.success);
}

// =============================================================================
// TX BUILDER — HANDLE-BASED API (2.2)
//
// Caller-owned opaque handle instead of the hidden threadlocal singleton above.
// Each handle is one independent builder; the `_ctx` fns take it as their first
// parameter. NOT thread-safe per handle — use one handle per thread (the handle
// is a raw heap pointer; the Rust wrapper stays !Send + !Sync by design).
//
// The legacy threadlocal fns above are kept as a transitional shim and will be
// removed once every consumer is confirmed on this API (walletcore is the sole
// code consumer; verified via rg across the tree).
// =============================================================================

/// Cast an opaque builder handle to `*TxBuilder`, or null if the handle is null.
inline fn builderFromHandle(handle: ?*anyopaque) ?*tx_builder.TxBuilder {
    const h = handle orelse return null;
    return @ptrCast(@alignCast(h));
}

/// Allocate a new, independent transaction builder. Returns an opaque handle,
/// or null on OOM. Free it with `quantum_tx_builder_free`.
export fn quantum_tx_builder_new() ?*anyopaque {
    const b = std.heap.c_allocator.create(tx_builder.TxBuilder) catch {
        setLastError("TX builder: allocation failed");
        return null;
    };
    b.* = tx_builder.TxBuilder.init();
    return @ptrCast(b);
}

/// Free a builder handle. Null-safe.
export fn quantum_tx_builder_free(handle: ?*anyopaque) void {
    const b = builderFromHandle(handle) orelse return;
    std.heap.c_allocator.destroy(b);
}

export fn quantum_tx_builder_add_input_ctx(handle: ?*anyopaque, maybe_utxo: ?*const CSpendableUtxo) c_int {
    const b = builderFromHandle(handle) orelse {
        setLastError("TX builder: null handle");
        return @intFromEnum(TxResult.null_pointer);
    };
    const utxo = maybe_utxo orelse {
        setLastError("TX builder: null UTXO pointer");
        return @intFromEnum(TxResult.null_pointer);
    };
    const internal_utxo = tx_builder.SpendableUtxo{
        .txid = utxo.txid,
        .vout = utxo.vout,
        .value = utxo.value,
        .pubkey_hash = utxo.pubkey_hash,
        .derivation_index = utxo.derivation_index,
    };
    b.addInput(internal_utxo) catch |err| {
        return switch (err) {
            error.TooManyInputs => @intFromEnum(TxResult.too_many_inputs),
            else => @intFromEnum(TxResult.null_pointer),
        };
    };
    return @intFromEnum(TxResult.success);
}

export fn quantum_tx_builder_add_p2wpkh_output_ctx(handle: ?*anyopaque, value: u64, pubkey_hash: [*c]const u8) c_int {
    const b = builderFromHandle(handle) orelse {
        setLastError("TX builder: null handle");
        return @intFromEnum(TxResult.null_pointer);
    };
    if (@intFromPtr(pubkey_hash) == 0) {
        setLastError("TX builder: null pubkey_hash pointer");
        return @intFromEnum(TxResult.null_pointer);
    }
    var hash_arr: [20]u8 = undefined;
    @memcpy(&hash_arr, pubkey_hash[0..20]);
    b.addP2wpkhOutput(value, &hash_arr) catch |err| {
        return switch (err) {
            error.TooManyOutputs => @intFromEnum(TxResult.too_many_outputs),
            error.OutputBelowDust => @intFromEnum(TxResult.output_below_dust),
            else => @intFromEnum(TxResult.null_pointer),
        };
    };
    return @intFromEnum(TxResult.success);
}

export fn quantum_tx_builder_add_p2pkh_output_ctx(handle: ?*anyopaque, value: u64, pubkey_hash: [*c]const u8) c_int {
    const b = builderFromHandle(handle) orelse {
        setLastError("TX builder: null handle");
        return @intFromEnum(TxResult.null_pointer);
    };
    if (@intFromPtr(pubkey_hash) == 0) {
        setLastError("TX builder: null pubkey_hash pointer");
        return @intFromEnum(TxResult.null_pointer);
    }
    var hash_arr: [20]u8 = undefined;
    @memcpy(&hash_arr, pubkey_hash[0..20]);
    b.addP2pkhOutput(value, &hash_arr) catch |err| {
        return switch (err) {
            error.TooManyOutputs => @intFromEnum(TxResult.too_many_outputs),
            error.OutputBelowDust => @intFromEnum(TxResult.output_below_dust),
            else => @intFromEnum(TxResult.null_pointer),
        };
    };
    return @intFromEnum(TxResult.success);
}

export fn quantum_tx_builder_add_p2tr_output_ctx(handle: ?*anyopaque, value: u64, x_only_pubkey: [*c]const u8) c_int {
    const b = builderFromHandle(handle) orelse {
        setLastError("TX builder: null handle");
        return @intFromEnum(TxResult.null_pointer);
    };
    if (@intFromPtr(x_only_pubkey) == 0) {
        setLastError("TX builder: null x_only_pubkey pointer");
        return @intFromEnum(TxResult.null_pointer);
    }
    var pubkey_arr: [32]u8 = undefined;
    @memcpy(&pubkey_arr, x_only_pubkey[0..32]);
    b.addP2trOutput(value, &pubkey_arr) catch |err| {
        return switch (err) {
            error.TooManyOutputs => @intFromEnum(TxResult.too_many_outputs),
            error.OutputBelowDust => @intFromEnum(TxResult.output_below_dust),
            else => @intFromEnum(TxResult.null_pointer),
        };
    };
    return @intFromEnum(TxResult.success);
}

export fn quantum_tx_builder_add_op_return_ctx(handle: ?*anyopaque, data: [*c]const u8, data_len: usize) c_int {
    const b = builderFromHandle(handle) orelse {
        setLastError("TX builder: null handle");
        return @intFromEnum(TxResult.null_pointer);
    };
    if (data_len > 0 and @intFromPtr(data) == 0) {
        setLastError("TX builder: null data pointer");
        return @intFromEnum(TxResult.null_pointer);
    }
    const data_slice = if (data_len > 0) data[0..data_len] else &[_]u8{};
    b.addOpReturnOutput(data_slice) catch |err| {
        return switch (err) {
            error.TooManyOutputs => @intFromEnum(TxResult.too_many_outputs),
            error.BufferTooSmall => @intFromEnum(TxResult.buffer_too_small),
            else => @intFromEnum(TxResult.null_pointer),
        };
    };
    return @intFromEnum(TxResult.success);
}

export fn quantum_tx_builder_total_input_ctx(handle: ?*anyopaque) u64 {
    const b = builderFromHandle(handle) orelse return 0;
    return b.getTotalInputValue();
}

export fn quantum_tx_builder_total_output_ctx(handle: ?*anyopaque) u64 {
    const b = builderFromHandle(handle) orelse return 0;
    return b.getTotalOutputValue();
}

export fn quantum_tx_builder_fee_ctx(handle: ?*anyopaque) u64 {
    const b = builderFromHandle(handle) orelse return 0;
    return b.getFee();
}

export fn quantum_tx_builder_estimate_vsize_ctx(handle: ?*anyopaque) usize {
    const b = builderFromHandle(handle) orelse return 0;
    return b.estimateVsize();
}

export fn quantum_tx_builder_input_count_ctx(handle: ?*anyopaque) usize {
    const b = builderFromHandle(handle) orelse return 0;
    return b.input_count;
}

export fn quantum_tx_builder_output_count_ctx(handle: ?*anyopaque) usize {
    const b = builderFromHandle(handle) orelse return 0;
    return b.output_count;
}

export fn quantum_tx_sign_ctx(
    handle: ?*anyopaque,
    private_keys: [*c]const [32]u8,
    key_count: usize,
    out_tx: [*c]u8,
    out_tx_size: usize,
    maybe_actual_size: ?*usize,
) c_int {
    const b = builderFromHandle(handle) orelse {
        setLastError("TX sign: null handle");
        return @intFromEnum(TxResult.null_pointer);
    };
    if (@intFromPtr(private_keys) == 0) {
        setLastError("TX sign: null private_keys pointer");
        return @intFromEnum(TxResult.null_pointer);
    }
    const actual_size = maybe_actual_size orelse {
        setLastError("TX sign: null output pointer");
        return @intFromEnum(TxResult.null_pointer);
    };
    if (@intFromPtr(out_tx) == 0) {
        setLastError("TX sign: null output pointer");
        return @intFromEnum(TxResult.null_pointer);
    }
    if (b.input_count == 0) {
        setLastError("TX sign: no inputs");
        return @intFromEnum(TxResult.no_inputs);
    }
    if (b.output_count == 0) {
        setLastError("TX sign: no outputs");
        return @intFromEnum(TxResult.no_outputs);
    }
    const keys_slice = private_keys[0..key_count];
    const out_slice = out_tx[0..out_tx_size];
    const tx_len = tx_builder.signTransaction(b, keys_slice, out_slice) catch |err| {
        return switch (err) {
            error.NoInputs => @intFromEnum(TxResult.no_inputs),
            error.NoOutputs => @intFromEnum(TxResult.no_outputs),
            error.InsufficientFunds => @intFromEnum(TxResult.insufficient_funds),
            error.InvalidPrivateKey => @intFromEnum(TxResult.invalid_private_key),
            error.KeyDoesNotMatchInput => {
                setLastError("TX sign: a key's hash160 is not its input's pubkey_hash");
                return @intFromEnum(TxResult.invalid_private_key);
            },
            error.SigningFailed => @intFromEnum(TxResult.signing_failed),
            error.BufferTooSmall => @intFromEnum(TxResult.buffer_too_small),
            else => @intFromEnum(TxResult.signing_failed),
        };
    };
    actual_size.* = tx_len;
    return @intFromEnum(TxResult.success);
}

export fn quantum_tx_compute_sighash_ctx(
    handle: ?*anyopaque,
    input_index: usize,
    private_key: [*c]const u8,
    sighash_out: [*c]u8,
) c_int {
    const b = builderFromHandle(handle) orelse {
        setLastError("TX sighash: null handle");
        return @intFromEnum(TxResult.null_pointer);
    };
    if (@intFromPtr(private_key) == 0 or @intFromPtr(sighash_out) == 0) {
        setLastError("TX sighash: null pointer");
        return @intFromEnum(TxResult.null_pointer);
    }
    var key_arr: [32]u8 = undefined;
    @memcpy(&key_arr, private_key[0..32]);
    defer crypto.secureZero(u8, &key_arr);
    const sighash = tx_builder.computeSighashBip143(
        b,
        input_index,
        &key_arr,
        tx_builder.SIGHASH_ALL,
    ) catch |err| {
        return switch (err) {
            error.NoInputs => @intFromEnum(TxResult.no_inputs),
            error.InvalidPrivateKey => @intFromEnum(TxResult.invalid_private_key),
            error.KeyDoesNotMatchInput => {
                setLastError("TX sighash: hash160 of the key's public key is not the input's pubkey_hash");
                return @intFromEnum(TxResult.invalid_private_key);
            },
            else => @intFromEnum(TxResult.signing_failed),
        };
    };
    @memcpy(sighash_out[0..32], &sighash);
    return @intFromEnum(TxResult.success);
}

/// Sign a 32-byte hash with a private key (ECDSA secp256k1)
///
/// Uses RFC6979 deterministic nonce generation.
///
/// Parameters:
/// - hash: 32-byte message hash to sign
/// - private_key: 32-byte private key
/// - signature_out: Output buffer for signature (at least 72 bytes for DER)
/// - sig_len_out: Receives actual signature length
///
/// Returns: 0 on success, negative error code on failure
export fn quantum_ecdsa_sign(
    hash: [*c]const u8,
    private_key: [*c]const u8,
    signature_out: [*c]u8,
    maybe_sig_len_out: ?*usize,
) c_int {
    if (@intFromPtr(hash) == 0 or @intFromPtr(private_key) == 0) {
        setLastError("ECDSA sign: null input pointer");
        return @intFromEnum(TxResult.null_pointer);
    }
    const sig_len_out = maybe_sig_len_out orelse {
        setLastError("ECDSA sign: null output pointer");
        return @intFromEnum(TxResult.null_pointer);
    };
    if (@intFromPtr(signature_out) == 0) {
        setLastError("ECDSA sign: null output pointer");
        return @intFromEnum(TxResult.null_pointer);
    }

    var hash_arr: [32]u8 = undefined;
    var key_arr: [32]u8 = undefined;
    @memcpy(&hash_arr, hash[0..32]);
    @memcpy(&key_arr, private_key[0..32]);
    defer crypto.secureZero(u8, &key_arr);

    // Sign to get compact signature
    const sig_compact = tx_builder.signHash(&hash_arr, &key_arr) catch |err| {
        return switch (err) {
            error.InvalidPrivateKey => @intFromEnum(TxResult.invalid_private_key),
            error.SigningFailed => @intFromEnum(TxResult.signing_failed),
            else => @intFromEnum(TxResult.signing_failed),
        };
    };

    // Convert to DER format
    var der_buf: [72]u8 = undefined;
    const der_len = tx_builder.signatureToDer(&sig_compact, &der_buf) catch |err| {
        return switch (err) {
            error.BufferTooSmall => @intFromEnum(TxResult.buffer_too_small),
            else => @intFromEnum(TxResult.signing_failed),
        };
    };

    @memcpy(signature_out[0..der_len], der_buf[0..der_len]);
    sig_len_out.* = der_len;

    return @intFromEnum(TxResult.success);
}

/// Derive compressed public key from private key
///
/// Parameters:
/// - private_key: 32-byte private key
/// - pubkey_out: Output buffer for 33-byte compressed public key
///
/// Returns: 0 on success, negative error code on failure
export fn quantum_derive_pubkey(
    private_key: [*c]const u8,
    pubkey_out: [*c]u8,
) c_int {
    if (@intFromPtr(private_key) == 0 or @intFromPtr(pubkey_out) == 0) {
        setLastError("Derive pubkey: null pointer");
        return @intFromEnum(TxResult.null_pointer);
    }

    var key_arr: [32]u8 = undefined;
    @memcpy(&key_arr, private_key[0..32]);
    defer crypto.secureZero(u8, &key_arr);

    const pubkey = tx_builder.derivePublicKey(&key_arr) catch |err| {
        return switch (err) {
            error.InvalidPrivateKey => @intFromEnum(TxResult.invalid_private_key),
            else => @intFromEnum(TxResult.invalid_private_key),
        };
    };

    @memcpy(pubkey_out[0..33], &pubkey);
    return @intFromEnum(TxResult.success);
}

/// Get dust limit in satoshis
export fn quantum_tx_dust_limit() u64 {
    return tx_builder.DUST_LIMIT;
}

/// Get SIGHASH_ALL constant
export fn quantum_tx_sighash_all() u32 {
    return tx_builder.SIGHASH_ALL;
}

/// Get size of CSpendableUtxo struct
export fn quantum_tx_utxo_size() usize {
    return @sizeOf(CSpendableUtxo);
}

// =============================================================================
// Transaction FFI Tests
// =============================================================================

test "tx builder init" {
    const result = quantum_tx_builder_init();
    try std.testing.expectEqual(@as(c_int, 0), result);
    try std.testing.expect(tx_builder_initialized);
}

test "tx builder add input" {
    _ = quantum_tx_builder_init();

    const utxo = CSpendableUtxo{
        .txid = @splat(0x01),
        .vout = 0,
        .value = 100000,
        .pubkey_hash = @splat(0x02),
        .derivation_index = 0,
    };

    const result = quantum_tx_builder_add_input(&utxo);
    try std.testing.expectEqual(@as(c_int, 0), result);
    try std.testing.expectEqual(@as(usize, 1), quantum_tx_builder_input_count());
    try std.testing.expectEqual(@as(u64, 100000), quantum_tx_builder_total_input());
}

test "tx builder add output" {
    _ = quantum_tx_builder_init();

    const dest_hash: [20]u8 = @splat(0x03);
    const result = quantum_tx_builder_add_p2wpkh_output(90000, &dest_hash);
    try std.testing.expectEqual(@as(c_int, 0), result);
    try std.testing.expectEqual(@as(usize, 1), quantum_tx_builder_output_count());
    try std.testing.expectEqual(@as(u64, 90000), quantum_tx_builder_total_output());
}

test "tx builder fee calculation" {
    _ = quantum_tx_builder_init();

    // Add input: 100000 sats
    const utxo = CSpendableUtxo{
        .txid = @splat(0x01),
        .vout = 0,
        .value = 100000,
        .pubkey_hash = @splat(0x02),
        .derivation_index = 0,
    };
    _ = quantum_tx_builder_add_input(&utxo);

    // Add output: 90000 sats
    const dest_hash: [20]u8 = @splat(0x03);
    _ = quantum_tx_builder_add_p2wpkh_output(90000, &dest_hash);

    // Fee should be 10000 sats
    try std.testing.expectEqual(@as(u64, 10000), quantum_tx_builder_fee());
}

test "tx builder handle API (2.2): independent handles, counts, fee, null-safety" {
    const h1 = quantum_tx_builder_new() orelse return error.OutOfMemory;
    defer quantum_tx_builder_free(h1);
    const h2 = quantum_tx_builder_new() orelse return error.OutOfMemory;
    defer quantum_tx_builder_free(h2);

    const utxo = CSpendableUtxo{
        .txid = @splat(0x01),
        .vout = 0,
        .value = 100000,
        .pubkey_hash = @splat(0x02),
        .derivation_index = 0,
    };
    try std.testing.expectEqual(@as(c_int, 0), quantum_tx_builder_add_input_ctx(h1, &utxo));
    const dest_hash: [20]u8 = @splat(0x03);
    try std.testing.expectEqual(@as(c_int, 0), quantum_tx_builder_add_p2wpkh_output_ctx(h1, 90000, &dest_hash));

    // h1 carries state; h2 is independent and empty (proves the threadlocal is gone).
    try std.testing.expectEqual(@as(usize, 1), quantum_tx_builder_input_count_ctx(h1));
    try std.testing.expectEqual(@as(u64, 100000), quantum_tx_builder_total_input_ctx(h1));
    try std.testing.expectEqual(@as(u64, 90000), quantum_tx_builder_total_output_ctx(h1));
    try std.testing.expectEqual(@as(u64, 10000), quantum_tx_builder_fee_ctx(h1));
    try std.testing.expectEqual(@as(usize, 0), quantum_tx_builder_input_count_ctx(h2));
    try std.testing.expectEqual(@as(u64, 0), quantum_tx_builder_total_input_ctx(h2));

    // Null-handle safety: mutators reject, accessors return 0, free is a no-op.
    try std.testing.expectEqual(
        @as(c_int, @intFromEnum(TxResult.null_pointer)),
        quantum_tx_builder_add_input_ctx(null, &utxo),
    );
    try std.testing.expectEqual(@as(usize, 0), quantum_tx_builder_input_count_ctx(null));
    quantum_tx_builder_free(null);
}

/// A handle holding one P2WPKH input spendable by the BIP-143 "Native P2WPKH" key
/// (619c3350..., whose hash160 is 1d0f172a...) and one P2WPKH output.
fn bip143KeyedBuilder(key: *[32]u8) !?*anyopaque {
    _ = try std.fmt.hexToBytes(key, "619c335025c7f4012e556c2a58b2506e30b8511b53ade95ea316fd8c3286feb9");
    const h = quantum_tx_builder_new() orelse return error.OutOfMemory;
    errdefer quantum_tx_builder_free(h);
    var utxo = CSpendableUtxo{ .txid = @splat(0x01), .vout = 0, .value = 100_000, .pubkey_hash = undefined, .derivation_index = 0 };
    _ = try std.fmt.hexToBytes(&utxo.pubkey_hash, "1d0f172a0ecb48aee1be1f2687d2963ae33f71a1");
    try std.testing.expectEqual(@as(c_int, 0), quantum_tx_builder_add_input_ctx(h, &utxo));
    const dest: [20]u8 = @splat(0x03);
    try std.testing.expectEqual(@as(c_int, 0), quantum_tx_builder_add_p2wpkh_output_ctx(h, 90_000, &dest));
    return h;
}

test "quantum_tx_sign_ctx refuses an output buffer smaller than the signed transaction and writes nothing past it" {
    var key: [32]u8 = undefined;
    const h = try bip143KeyedBuilder(&key);
    defer quantum_tx_builder_free(h);
    const keys = [_][32]u8{key};
    const too_small = @intFromEnum(TxResult.buffer_too_small);

    // 100 bytes for a 1-in/1-out P2WPKH transaction of about 192: refused, and the canary
    // after that capacity is untouched.
    var buf: [512]u8 = @splat(0xAA);
    var written: usize = 0;
    try std.testing.expectEqual(too_small, quantum_tx_sign_ctx(h, &keys, 1, &buf, 100, &written));
    for (buf[100..]) |b| try std.testing.expectEqual(@as(u8, 0xAA), b);

    // The exact size fits; one byte less is refused without touching the byte after it.
    try std.testing.expectEqual(@as(c_int, 0), quantum_tx_sign_ctx(h, &keys, 1, &buf, buf.len, &written));
    const need = written;
    @memset(&buf, 0xAA);
    try std.testing.expectEqual(too_small, quantum_tx_sign_ctx(h, &keys, 1, &buf, need - 1, &written));
    for (buf[need - 1 ..]) |b| try std.testing.expectEqual(@as(u8, 0xAA), b);
    try std.testing.expectEqual(@as(c_int, 0), quantum_tx_sign_ctx(h, &keys, 1, &buf, need, &written));
    try std.testing.expectEqual(need, written);
}

test "quantum_tx_compute_sighash_ctx and quantum_tx_sign_ctx refuse a key that does not own the input" {
    var key: [32]u8 = undefined;
    const h = try bip143KeyedBuilder(&key);
    defer quantum_tx_builder_free(h);
    const stranger: [32]u8 = @as([31]u8, @splat(0)) ++ [_]u8{1};
    var sighash: [32]u8 = undefined;
    var buf: [512]u8 = undefined;
    var written: usize = 0;
    const invalid_key = @intFromEnum(TxResult.invalid_private_key);
    try std.testing.expectEqual(invalid_key, quantum_tx_compute_sighash_ctx(h, 0, &stranger, &sighash));
    try std.testing.expectEqual(invalid_key, quantum_tx_sign_ctx(h, &[_][32]u8{stranger}, 1, &buf, buf.len, &written));
    try std.testing.expectEqual(@as(c_int, 0), quantum_tx_compute_sighash_ctx(h, 0, &key, &sighash));
}

test "null: the SPV exports refuse a null struct pointer" {
    const verify_pow: *const fn (?*const CBlockHeader) callconv(.c) c_int = @ptrCast(&quantum_spv_verify_pow);
    const block_hash: *const fn (?*const CBlockHeader, [*c]u8, bool) callconv(.c) c_int = @ptrCast(&quantum_spv_block_hash);
    const linkage: *const fn (?*const CBlockHeader, [*c]const u8) callconv(.c) c_int = @ptrCast(&quantum_spv_verify_linkage);
    const parse_header: *const fn ([*c]const u8, ?*CBlockHeader) callconv(.c) c_int = @ptrCast(&quantum_spv_parse_header);
    const merkle: *const fn ([*c]const u8, [*c]const u8, ?*const CMerkleProof) callconv(.c) c_int = @ptrCast(&quantum_spv_verify_merkle_proof);
    const payment: *const fn ([*c]const u8, ?*const CMerkleProof, ?*const CBlockHeader, [*c]const u8, bool) callconv(.c) c_int = @ptrCast(&quantum_spv_verify_payment);
    const invalid = @intFromEnum(SpvResult.invalid_input);
    const hash: [32]u8 = @splat(0);
    const raw: [80]u8 = @splat(0);
    var out: [32]u8 = undefined;
    const header = std.mem.zeroes(CBlockHeader);
    try std.testing.expectEqual(invalid, verify_pow(null));
    try std.testing.expectEqual(invalid, block_hash(null, &out, false));
    try std.testing.expectEqual(invalid, linkage(null, &hash));
    try std.testing.expectEqual(invalid, parse_header(&raw, null));
    try std.testing.expectEqual(invalid, merkle(&hash, &hash, null));
    try std.testing.expectEqual(invalid, payment(&hash, null, &header, &hash, false));
}

test "null: the BIP-32 exports refuse a null key pointer" {
    const from_seed: *const fn ([*c]const u8, usize, ?*CExtendedKey) callconv(.c) c_int = @ptrCast(&quantum_bip32_from_seed);
    const derive_child: *const fn (?*const CExtendedKey, u32, ?*CExtendedKey) callconv(.c) c_int = @ptrCast(&quantum_bip32_derive_child);
    const derive_path: *const fn (?*const CExtendedKey, [*c]const u8, usize, ?*CExtendedKey) callconv(.c) c_int = @ptrCast(&quantum_bip32_derive_path);
    const neuter: *const fn (?*const CExtendedKey, ?*CExtendedKey) callconv(.c) c_int = @ptrCast(&quantum_bip32_neuter);
    const serialize: *const fn (?*const CExtendedKey, c_int, [*c]u8) callconv(.c) c_int = @ptrCast(&quantum_bip32_serialize);
    const null_ptr = @intFromEnum(Bip32Result.null_pointer);
    const seed: [16]u8 = @splat(7);
    var key: CExtendedKey = undefined;
    try std.testing.expectEqual(@as(c_int, 0), quantum_bip32_from_seed(&seed, seed.len, &key));
    var ser: [82]u8 = undefined;
    try std.testing.expectEqual(null_ptr, from_seed(&seed, seed.len, null));
    try std.testing.expectEqual(null_ptr, derive_child(null, 0, &key));
    try std.testing.expectEqual(null_ptr, derive_child(&key, 0, null));
    try std.testing.expectEqual(null_ptr, derive_path(null, "m/0", 3, &key));
    try std.testing.expectEqual(null_ptr, derive_path(&key, "m/0", 3, null));
    try std.testing.expectEqual(null_ptr, neuter(null, &key));
    try std.testing.expectEqual(null_ptr, neuter(&key, null));
    try std.testing.expectEqual(null_ptr, serialize(null, 1, &ser));
}

test "null: the transaction and signing exports refuse a null pointer" {
    var key: [32]u8 = undefined;
    const h = try bip143KeyedBuilder(&key);
    defer quantum_tx_builder_free(h);
    const add_input_ctx: *const fn (?*anyopaque, ?*const CSpendableUtxo) callconv(.c) c_int = @ptrCast(&quantum_tx_builder_add_input_ctx);
    const add_input: *const fn (?*const CSpendableUtxo) callconv(.c) c_int = @ptrCast(&quantum_tx_builder_add_input);
    const sign_ctx: *const fn (?*anyopaque, [*c]const [32]u8, usize, [*c]u8, usize, ?*usize) callconv(.c) c_int = @ptrCast(&quantum_tx_sign_ctx);
    const sign: *const fn ([*c]const [32]u8, usize, [*c]u8, usize, ?*usize) callconv(.c) c_int = @ptrCast(&quantum_tx_sign);
    const ecdsa_sign: *const fn ([*c]const u8, [*c]const u8, [*c]u8, ?*usize) callconv(.c) c_int = @ptrCast(&quantum_ecdsa_sign);
    const null_ptr = @intFromEnum(TxResult.null_pointer);
    var buf: [512]u8 = undefined;
    const digest: [32]u8 = @splat(1);
    _ = quantum_tx_builder_init();
    try std.testing.expectEqual(null_ptr, add_input_ctx(h, null));
    try std.testing.expectEqual(null_ptr, add_input(null));
    try std.testing.expectEqual(null_ptr, sign_ctx(h, &[_][32]u8{key}, 1, &buf, buf.len, null));
    try std.testing.expectEqual(null_ptr, sign(&[_][32]u8{key}, 1, &buf, buf.len, null));
    try std.testing.expectEqual(null_ptr, ecdsa_sign(&digest, &key, &buf, null));
}

test "null: the coin-select exports refuse null params or result" {
    const Select = *const fn ([*c]const CCoinUtxo, usize, ?*const CSelectionParams, ?*CSelectionResult) callconv(.c) c_int;
    const utxos = [_]CCoinUtxo{.{ .value = 100_000, .original_index = 0, ._reserved = 0 }};
    const params = CSelectionParams{ .target_amount = 10_000, .fee_rate = 1, .output_count = 1, .min_change = 546, .prefer_no_change = 1, ._reserved = @splat(0) };
    var result: CSelectionResult = undefined;
    const null_ptr = @intFromEnum(CoinSelectResult.null_pointer);
    for ([_]Select{ @ptrCast(&quantum_coin_select), @ptrCast(&quantum_coin_select_largest_first), @ptrCast(&quantum_coin_select_smallest_first) }) |select| {
        try std.testing.expectEqual(null_ptr, select(&utxos, 1, null, &result));
        try std.testing.expectEqual(null_ptr, select(&utxos, 1, &params, null));
    }
}

test "null: quantum_merkle_root, quantum_bitcoin_parse_tx and quantum_bitcoin_detect_script_type" {
    const hash: [32]u8 = @splat(0x11);
    var out: [32]u8 = undefined;
    // branches == NULL with a non-zero count is refused before branches[0] is read.
    try std.testing.expectEqual(@intFromEnum(QuantumCryptoError.invalid_input), quantum_merkle_root(&hash, null, 1, &out));
    try std.testing.expectEqual(@intFromEnum(QuantumCryptoError.success), quantum_merkle_root(&hash, null, 0, &out));

    const parse: *const fn ([*c]const u8, usize, ?*CParsedTx) callconv(.c) c_int = @ptrCast(&quantum_bitcoin_parse_tx);
    try std.testing.expectEqual(@intFromEnum(QuantumCryptoError.invalid_output), parse(&hash, hash.len, null));

    // A P2WPKH script: the type comes back whether or not either out-pointer is given, and the
    // length written is what was copied (0 with no buffer), never left unwritten.
    const detect: *const fn ([*c]const u8, usize, [*c]u8, ?*u8) callconv(.c) u8 = @ptrCast(&quantum_bitcoin_detect_script_type);
    const script = [_]u8{ 0x00, 0x14 } ++ @as([20]u8, @splat(0x42));
    const p2wpkh = @intFromEnum(bitcoin_tx.analyzeScript(&script).script_type);
    var len: u8 = 0xEE;
    try std.testing.expectEqual(p2wpkh, detect(&script, script.len, null, null));
    try std.testing.expectEqual(p2wpkh, detect(&script, script.len, null, &len));
    try std.testing.expectEqual(@as(u8, 0), len);
    var hash_out: [32]u8 = undefined;
    try std.testing.expectEqual(p2wpkh, detect(&script, script.len, &hash_out, &len));
    try std.testing.expectEqual(@as(u8, 20), len);
    try std.testing.expectEqualSlices(u8, script[2..], hash_out[0..20]);
}

test "derive pubkey" {
    const private_key = [_]u8{
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01,
    };

    var pubkey: [33]u8 = undefined;
    const result = quantum_derive_pubkey(&private_key, &pubkey);
    try std.testing.expectEqual(@as(c_int, 0), result);
    try std.testing.expect(pubkey[0] == 0x02 or pubkey[0] == 0x03);
}

test "dust limit constant" {
    try std.testing.expectEqual(@as(u64, 546), quantum_tx_dust_limit());
}

test "sighash all constant" {
    try std.testing.expectEqual(@as(u32, 1), quantum_tx_sighash_all());
}

// =============================================================================
// COIN SELECTION FFI
// =============================================================================
// C-compatible interface for Bitcoin coin selection algorithms.
// =============================================================================

const coin_select = @import("bitcoin/coin_select.zig");

/// C-compatible UTXO structure for coin selection
pub const CCoinUtxo = extern struct {
    /// Value in satoshis
    value: u64,
    /// Original index in the UTXO pool (for mapping back)
    original_index: u32,
    /// Reserved for alignment
    _reserved: u32,
};

/// C-compatible selection parameters
pub const CSelectionParams = extern struct {
    /// Target amount to send (in satoshis)
    target_amount: u64,
    /// Fee rate in satoshis per virtual byte
    fee_rate: u64,
    /// Number of outputs (affects fee calculation)
    output_count: u32,
    /// Minimum change amount (below this, or below 546, add to fee instead)
    min_change: u64,
    /// Whether to prefer avoiding change (1 = true, 0 = false)
    prefer_no_change: u8,
    /// Reserved for alignment
    _reserved: [3]u8,
    /// Virtual bytes of the outputs beyond 31 each: 12 for a P2TR or P2WSH output, 3 for
    /// P2PKH, 1 for P2SH. The last four of what older callers declare as seven
    /// reserved bytes, and set to 0.
    extra_output_vsize: u32 = 0,
};

/// C-compatible selection result
pub const CSelectionResult = extern struct {
    /// Indices of selected UTXOs from the input array
    selected_indices: [256]u32,
    /// Number of selected UTXOs
    selected_count: u32,
    /// Total value of selected UTXOs
    total_value: u64,
    /// Expected change amount (0 if exact match)
    change_amount: u64,
    /// Whether this was an exact match (no change needed)
    is_exact_match: u8,
    /// Algorithm used: 0=BnB, 1=largest_first, 2=smallest_first
    algorithm_used: u8,
    /// Reserved for alignment
    _reserved: [6]u8,
};

/// Coin selection result codes
pub const CoinSelectResult = enum(c_int) {
    success = 0,
    insufficient_funds = -1,
    no_utxos_available = -2,
    target_below_dust = -3,
    too_many_utxos = -4,
    selection_failed = -5,
    null_pointer = -6,
    /// The UTXO values sum past 2^64 - 1 (a corrupt or hostile UTXO list).
    amount_out_of_range = -7,
};

/// Select UTXOs to fund a transaction
///
/// The lowest fee with few inputs: never a higher fee, nor more inputs, than Largest-First.
/// UTXOs that cost more to spend than they hold are left out.
///
/// Parameters:
/// - utxos: Array of CCoinUtxo structures
/// - utxo_count: Number of UTXOs in array
/// - params: Selection parameters
/// - result: Output selection result
///
/// Returns: 0 on success, negative error code on failure
export fn quantum_coin_select(
    utxos: [*c]const CCoinUtxo,
    utxo_count: usize,
    maybe_params: ?*const CSelectionParams,
    maybe_result: ?*CSelectionResult,
) c_int {
    if (@intFromPtr(utxos) == 0 and utxo_count > 0) {
        setLastError("Coin select: null UTXOs pointer");
        return @intFromEnum(CoinSelectResult.null_pointer);
    }
    const params = maybe_params orelse {
        setLastError("Coin select: null params or result pointer");
        return @intFromEnum(CoinSelectResult.null_pointer);
    };
    const result = maybe_result orelse {
        setLastError("Coin select: null params or result pointer");
        return @intFromEnum(CoinSelectResult.null_pointer);
    };

    if (utxo_count == 0) {
        setLastError("Coin select: no UTXOs available");
        return @intFromEnum(CoinSelectResult.no_utxos_available);
    }

    if (utxo_count > coin_select.SelectionResult.MAX_SELECTION) {
        setLastError("Coin select: too many UTXOs");
        return @intFromEnum(CoinSelectResult.too_many_utxos);
    }

    // Convert C UTXOs to internal format
    var internal_utxos: [coin_select.SelectionResult.MAX_SELECTION]coin_select.CoinUtxo = undefined;
    for (0..utxo_count) |i| {
        internal_utxos[i] = coin_select.CoinUtxo.p2wpkh(
            utxos[i].value,
            utxos[i].original_index,
        );
    }

    // Convert C params to internal format
    const internal_params = coin_select.SelectionParams{
        .target_amount = params.target_amount,
        .fee_rate = params.fee_rate,
        .output_count = params.output_count,
        .min_change = params.min_change,
        .prefer_no_change = params.prefer_no_change != 0,
        .extra_output_vsize = params.extra_output_vsize,
    };

    // Perform selection
    var internal_result: coin_select.SelectionResult = undefined;
    coin_select.selectCoins(internal_utxos[0..utxo_count], internal_params, &internal_result) catch |err| {
        return switch (err) {
            error.InsufficientFunds => @intFromEnum(CoinSelectResult.insufficient_funds),
            error.NoUtxosAvailable => @intFromEnum(CoinSelectResult.no_utxos_available),
            error.TargetBelowDust => @intFromEnum(CoinSelectResult.target_below_dust),
            error.TooManyUtxos => @intFromEnum(CoinSelectResult.too_many_utxos),
            error.SelectionFailed => @intFromEnum(CoinSelectResult.selection_failed),
            error.AmountOutOfRange => @intFromEnum(CoinSelectResult.amount_out_of_range),
        };
    };

    // Convert result to C format
    result.selected_count = @intCast(internal_result.selected_count);
    for (0..internal_result.selected_count) |i| {
        result.selected_indices[i] = @intCast(internal_result.selected_indices[i]);
    }
    result.total_value = internal_result.total_value;
    result.change_amount = internal_result.change_amount;
    result.is_exact_match = if (internal_result.is_exact_match) 1 else 0;
    result.algorithm_used = @intFromEnum(internal_result.algorithm_used);

    return @intFromEnum(CoinSelectResult.success);
}

/// Select UTXOs using Largest-First algorithm only
///
/// Simple greedy algorithm that always succeeds if funds are sufficient.
export fn quantum_coin_select_largest_first(
    utxos: [*c]const CCoinUtxo,
    utxo_count: usize,
    maybe_params: ?*const CSelectionParams,
    maybe_result: ?*CSelectionResult,
) c_int {
    if (@intFromPtr(utxos) == 0 and utxo_count > 0) {
        return @intFromEnum(CoinSelectResult.null_pointer);
    }
    const params = maybe_params orelse return @intFromEnum(CoinSelectResult.null_pointer);
    const result = maybe_result orelse return @intFromEnum(CoinSelectResult.null_pointer);
    if (utxo_count == 0) {
        return @intFromEnum(CoinSelectResult.no_utxos_available);
    }
    // internal_utxos holds MAX_SELECTION entries; more would be copied past it.
    if (utxo_count > coin_select.SelectionResult.MAX_SELECTION) {
        setLastError("Coin select: too many UTXOs");
        return @intFromEnum(CoinSelectResult.too_many_utxos);
    }

    var internal_utxos: [coin_select.SelectionResult.MAX_SELECTION]coin_select.CoinUtxo = undefined;
    for (0..utxo_count) |i| {
        internal_utxos[i] = coin_select.CoinUtxo.p2wpkh(utxos[i].value, utxos[i].original_index);
    }

    const internal_params = coin_select.SelectionParams{
        .target_amount = params.target_amount,
        .fee_rate = params.fee_rate,
        .output_count = params.output_count,
        .min_change = params.min_change,
        .prefer_no_change = params.prefer_no_change != 0,
        .extra_output_vsize = params.extra_output_vsize,
    };

    var internal_result: coin_select.SelectionResult = undefined;
    coin_select.largestFirst(internal_utxos[0..utxo_count], internal_params, &internal_result) catch |err| {
        return switch (err) {
            error.InsufficientFunds => @intFromEnum(CoinSelectResult.insufficient_funds),
            error.NoUtxosAvailable => @intFromEnum(CoinSelectResult.no_utxos_available),
            error.TargetBelowDust => @intFromEnum(CoinSelectResult.target_below_dust),
            error.TooManyUtxos => @intFromEnum(CoinSelectResult.too_many_utxos),
            error.SelectionFailed => @intFromEnum(CoinSelectResult.selection_failed),
            error.AmountOutOfRange => @intFromEnum(CoinSelectResult.amount_out_of_range),
        };
    };

    result.selected_count = @intCast(internal_result.selected_count);
    for (0..internal_result.selected_count) |i| {
        result.selected_indices[i] = @intCast(internal_result.selected_indices[i]);
    }
    result.total_value = internal_result.total_value;
    result.change_amount = internal_result.change_amount;
    result.is_exact_match = if (internal_result.is_exact_match) 1 else 0;
    result.algorithm_used = @intFromEnum(internal_result.algorithm_used);

    return @intFromEnum(CoinSelectResult.success);
}

/// Select UTXOs using Smallest-First algorithm
///
/// Good for consolidating dust UTXOs, but creates larger transactions.
export fn quantum_coin_select_smallest_first(
    utxos: [*c]const CCoinUtxo,
    utxo_count: usize,
    maybe_params: ?*const CSelectionParams,
    maybe_result: ?*CSelectionResult,
) c_int {
    if (@intFromPtr(utxos) == 0 and utxo_count > 0) {
        return @intFromEnum(CoinSelectResult.null_pointer);
    }
    const params = maybe_params orelse return @intFromEnum(CoinSelectResult.null_pointer);
    const result = maybe_result orelse return @intFromEnum(CoinSelectResult.null_pointer);
    if (utxo_count == 0) {
        return @intFromEnum(CoinSelectResult.no_utxos_available);
    }
    // internal_utxos holds MAX_SELECTION entries; more would be copied past it.
    if (utxo_count > coin_select.SelectionResult.MAX_SELECTION) {
        setLastError("Coin select: too many UTXOs");
        return @intFromEnum(CoinSelectResult.too_many_utxos);
    }

    var internal_utxos: [coin_select.SelectionResult.MAX_SELECTION]coin_select.CoinUtxo = undefined;
    for (0..utxo_count) |i| {
        internal_utxos[i] = coin_select.CoinUtxo.p2wpkh(utxos[i].value, utxos[i].original_index);
    }

    const internal_params = coin_select.SelectionParams{
        .target_amount = params.target_amount,
        .fee_rate = params.fee_rate,
        .output_count = params.output_count,
        .min_change = params.min_change,
        .prefer_no_change = params.prefer_no_change != 0,
        .extra_output_vsize = params.extra_output_vsize,
    };

    var internal_result: coin_select.SelectionResult = undefined;
    coin_select.smallestFirst(internal_utxos[0..utxo_count], internal_params, &internal_result) catch |err| {
        return switch (err) {
            error.InsufficientFunds => @intFromEnum(CoinSelectResult.insufficient_funds),
            error.NoUtxosAvailable => @intFromEnum(CoinSelectResult.no_utxos_available),
            error.TargetBelowDust => @intFromEnum(CoinSelectResult.target_below_dust),
            error.TooManyUtxos => @intFromEnum(CoinSelectResult.too_many_utxos),
            error.SelectionFailed => @intFromEnum(CoinSelectResult.selection_failed),
            error.AmountOutOfRange => @intFromEnum(CoinSelectResult.amount_out_of_range),
        };
    };

    result.selected_count = @intCast(internal_result.selected_count);
    for (0..internal_result.selected_count) |i| {
        result.selected_indices[i] = @intCast(internal_result.selected_indices[i]);
    }
    result.total_value = internal_result.total_value;
    result.change_amount = internal_result.change_amount;
    result.is_exact_match = if (internal_result.is_exact_match) 1 else 0;
    result.algorithm_used = @intFromEnum(internal_result.algorithm_used);

    return @intFromEnum(CoinSelectResult.success);
}

/// Calculate transaction fee in satoshis. Saturates at UINT64_MAX when the fee does not
/// fit in 64 bits, which no balance can pay.
export fn quantum_calculate_fee(
    input_count: usize,
    output_count: usize,
    fee_rate: u64,
) u64 {
    return coin_select.calculateFee(input_count, output_count, fee_rate) catch std.math.maxInt(u64);
}

/// Estimate transaction virtual size in vbytes. Saturates at UINT64_MAX.
export fn quantum_estimate_tx_vsize(
    input_count: usize,
    output_count: usize,
) u64 {
    return coin_select.estimateVsize(input_count, output_count) catch std.math.maxInt(u64);
}

/// Calculate effective value of a UTXO at given fee rate
/// Returns value minus cost to spend it (can be negative), clamped to INT64_MIN..INT64_MAX
export fn quantum_effective_value(
    utxo_value: u64,
    fee_rate: u64,
) i64 {
    const utxo = coin_select.CoinUtxo.p2wpkh(utxo_value, 0);
    return coin_select.effectiveValue(utxo, fee_rate);
}

/// Get P2WPKH input virtual size constant
export fn quantum_input_vsize_p2wpkh() usize {
    return coin_select.INPUT_VSIZE_P2WPKH;
}

/// Get P2WPKH output size constant
export fn quantum_output_vsize_p2wpkh() usize {
    return coin_select.OUTPUT_VSIZE_P2WPKH;
}

/// Get size of CCoinUtxo struct (for FFI verification)
export fn quantum_coin_utxo_size() usize {
    return @sizeOf(CCoinUtxo);
}

/// Get size of CSelectionParams struct (for FFI verification)
export fn quantum_selection_params_size() usize {
    return @sizeOf(CSelectionParams);
}

/// Get size of CSelectionResult struct (for FFI verification)
export fn quantum_selection_result_size() usize {
    return @sizeOf(CSelectionResult);
}

// =============================================================================
// Coin Selection FFI Tests
// =============================================================================

test "coin select FFI basic" {
    const utxos = [_]CCoinUtxo{
        CCoinUtxo{ .value = 100000, .original_index = 0, ._reserved = 0 },
        CCoinUtxo{ .value = 50000, .original_index = 1, ._reserved = 0 },
        CCoinUtxo{ .value = 75000, .original_index = 2, ._reserved = 0 },
    };

    const params = CSelectionParams{
        .target_amount = 80000,
        .fee_rate = 5,
        .output_count = 1,
        .min_change = 546,
        .prefer_no_change = 1,
        ._reserved = @splat(0),
    };

    var result: CSelectionResult = undefined;
    const ret = quantum_coin_select(&utxos, 3, &params, &result);

    try std.testing.expectEqual(@as(c_int, 0), ret);
    try std.testing.expect(result.selected_count > 0);
    try std.testing.expect(result.total_value >= 80000);
}

test "coin select insufficient funds" {
    const utxos = [_]CCoinUtxo{
        CCoinUtxo{ .value = 10000, .original_index = 0, ._reserved = 0 },
    };

    const params = CSelectionParams{
        .target_amount = 100000,
        .fee_rate = 5,
        .output_count = 1,
        .min_change = 546,
        .prefer_no_change = 1,
        ._reserved = @splat(0),
    };

    var result: CSelectionResult = undefined;
    const ret = quantum_coin_select(&utxos, 1, &params, &result);

    try std.testing.expectEqual(@intFromEnum(CoinSelectResult.insufficient_funds), ret);
}

test "every coin-select export refuses more than 256 UTXOs before copying any of them" {
    // 300 UTXOs, as an address under a dust attack returns from an explorer. Each export
    // copies into a 256-entry stack array; past 256 that write lands on the stack frame.
    var utxos: [300]CCoinUtxo = undefined;
    for (&utxos, 0..) |*u, i| u.* = .{ .value = 10_000, .original_index = @intCast(i), ._reserved = 0 };
    const params = CSelectionParams{
        .target_amount = 50_000,
        .fee_rate = 1,
        .output_count = 1,
        .min_change = 546,
        .prefer_no_change = 1,
        ._reserved = @splat(0),
    };
    const too_many = @intFromEnum(CoinSelectResult.too_many_utxos);
    var result: CSelectionResult = undefined;
    try std.testing.expectEqual(too_many, quantum_coin_select(&utxos, utxos.len, &params, &result));
    try std.testing.expectEqual(too_many, quantum_coin_select_largest_first(&utxos, utxos.len, &params, &result));
    try std.testing.expectEqual(too_many, quantum_coin_select_smallest_first(&utxos, utxos.len, &params, &result));
    try std.testing.expectEqual(too_many, quantum_coin_select_largest_first(&utxos, 257, &params, &result));
    try std.testing.expectEqual(too_many, quantum_coin_select_smallest_first(&utxos, 257, &params, &result));
    // Exactly 256 is the limit and still selects.
    try std.testing.expectEqual(@as(c_int, 0), quantum_coin_select_largest_first(&utxos, 256, &params, &result));
    try std.testing.expectEqual(@as(c_int, 0), quantum_coin_select_smallest_first(&utxos, 256, &params, &result));
}

test "coin-select exports refuse a target or fee past 64 bits instead of wrapping" {
    const max = std.math.maxInt(u64);
    const utxos = [_]CCoinUtxo{.{ .value = 10_000, .original_index = 0, ._reserved = 0 }};
    const params = CSelectionParams{
        .target_amount = max - 100,
        .fee_rate = 10,
        .output_count = 1,
        .min_change = 546,
        .prefer_no_change = 1,
        ._reserved = @splat(0),
    };
    var result: CSelectionResult = undefined;
    const insufficient = @intFromEnum(CoinSelectResult.insufficient_funds);
    try std.testing.expectEqual(insufficient, quantum_coin_select(&utxos, 1, &params, &result));
    try std.testing.expectEqual(insufficient, quantum_coin_select_largest_first(&utxos, 1, &params, &result));
    try std.testing.expectEqual(insufficient, quantum_coin_select_smallest_first(&utxos, 1, &params, &result));

    // The fee, size and effective-value helpers saturate rather than wrap.
    try std.testing.expectEqual(max, quantum_calculate_fee(1, 1, max));
    try std.testing.expectEqual(max, quantum_estimate_tx_vsize(std.math.maxInt(usize), 1));
    try std.testing.expectEqual(@as(i64, std.math.maxInt(i64)), quantum_effective_value(max, 0));
    try std.testing.expectEqual(@as(i64, std.math.minInt(i64)), quantum_effective_value(0, max));
}

test "coin-select exports report amount_out_of_range for UTXO values summing past 64 bits" {
    const utxos = [_]CCoinUtxo{
        .{ .value = 1 << 63, .original_index = 0, ._reserved = 0 },
        .{ .value = 1 << 63, .original_index = 1, ._reserved = 0 },
    };
    const params = CSelectionParams{
        .target_amount = 1_000,
        .fee_rate = 1,
        .output_count = 1,
        .min_change = 546,
        .prefer_no_change = 1,
        ._reserved = @splat(0),
    };
    var result: CSelectionResult = undefined;
    const out_of_range = @intFromEnum(CoinSelectResult.amount_out_of_range);
    try std.testing.expectEqual(out_of_range, quantum_coin_select(&utxos, 2, &params, &result));
    try std.testing.expectEqual(out_of_range, quantum_coin_select_largest_first(&utxos, 2, &params, &result));
    try std.testing.expectEqual(out_of_range, quantum_coin_select_smallest_first(&utxos, 2, &params, &result));
}

test "quantum_coin_select pays the change output's own fee or makes no change" {
    // 100 000 sats, target 98 300 at 10 sat/vB: 1100 with one output, 1410 with two. The
    // 600 over the one-output fee cannot fund a change output of at least min_change.
    const utxos = [_]CCoinUtxo{.{ .value = 100_000, .original_index = 0, ._reserved = 0 }};
    const params = CSelectionParams{
        .target_amount = 98_300,
        .fee_rate = 10,
        .output_count = 1,
        .min_change = 546,
        .prefer_no_change = 1,
        ._reserved = @splat(0),
    };
    var result: CSelectionResult = undefined;
    try std.testing.expectEqual(@as(c_int, 0), quantum_coin_select(&utxos, 1, &params, &result));
    try std.testing.expectEqual(@as(u64, 0), result.change_amount);
    const fee_paid = result.total_value - params.target_amount - result.change_amount;
    try std.testing.expect(fee_paid >= quantum_calculate_fee(result.selected_count, 1, params.fee_rate));
}

test "calculate fee FFI" {
    // 1 input, 2 outputs at 10 sat/vb
    // vsize = 11 + 68 + 62 = 141
    const fee = quantum_calculate_fee(1, 2, 10);
    try std.testing.expectEqual(@as(u64, 1410), fee);
}

test "effective value FFI" {
    // 10000 sat UTXO at 10 sat/vb
    // Cost to spend: 68 * 10 = 680
    // Effective: 10000 - 680 = 9320
    const eff = quantum_effective_value(10000, 10);
    try std.testing.expectEqual(@as(i64, 9320), eff);
}

// Regression: a transaction whose output values SUM past u64 must be rejected,
// not wrapped. The bug (fixed 3c9d392) did `total_value += output.value`, which
// wraps silently in ReleaseFast and produced a bogus small total_output_value
// (an attacker-chosen wrong number a fee/balance calc would then trust). The
// fix uses @addWithOverflow and returns parse_error. Values are 0xffff…ff and
// 1, which sum to exactly u64 overflow.
test "quantum_bitcoin_parse_tx rejects output-value sum overflow" {
    // Legacy (non-SegWit) tx: version | 1 input | 2 outputs | locktime.
    const raw = [_]u8{
        0x02, 0x00, 0x00, 0x00, // version 2
        0x01, // input count = 1
    } ++ @as([32]u8, @splat(0x11)) // prev txid
    ++ [_]u8{
        0x00, 0x00, 0x00, 0x00, // vout 0
        0x00, // scriptSig len 0
        0xff, 0xff, 0xff, 0xff, // sequence
        0x02, // output count = 2
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, // value0 = u64::MAX (LE)
        0x00, // scriptPubKey0 len 0
        0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // value1 = 1 (LE)
        0x00, // scriptPubKey1 len 0
        0x00, 0x00, 0x00, 0x00, // locktime
    };

    const parsed = try std.testing.allocator.create(CParsedTx);
    defer std.testing.allocator.destroy(parsed);

    const rc = quantum_bitcoin_parse_tx(&raw, raw.len, parsed);
    try std.testing.expectEqual(
        @intFromEnum(QuantumCryptoError.parse_error),
        rc,
    );
}

// External anchor at the C-ABI boundary (finding 5). The internal computeTxid
// carries the Blockstream vector; this exercises the exported `quantum_bitcoin_txid`
// symbol that quantum_vault/walletcore actually bind, confirming the SegWit
// witness-stripping fix reaches the FFI surface (before Wave 1 this returned
// invalid_input for any SegWit tx).
//
// Vector: coinbase tx of Bitcoin mainnet block 500,000, raw hex from Blockstream
//   https://blockstream.info/api/tx/2157b554dcfda405233906e461ee593875ae4b1b97615872db6a25130ecc1dd6/hex
// Display-order txid asserted by the explorer (a third party this repo did not
// author): 2157b554dcfda405233906e461ee593875ae4b1b97615872db6a25130ecc1dd6.
test "quantum_bitcoin_txid — SegWit coinbase through the C ABI (block 500000, Blockstream-anchored)" {
    const raw_hex = "010000000001010000000000000000000000000000000000000000000000000000000000000000ffffffff4b0320a107046f0a385a632f4254432e434f4d2ffabe6d6dbdd0ee86f9a1badfd0aa1b3c9dac8d90840cf973f7b2590d6c9adde1a6e0974a010000000000000001283da9a172020000000000ffffffff02c994bb5e0000000017a914228f554bbf766d6f9cc828de1126e3d35d15e5fe870000000000000000266a24aa21a9ed10109f4b82aa3ed7ec9d02a2a90246478b3308c8b85daf62fe501d58d05727a40120000000000000000000000000000000000000000000000000000000000000000000000000";
    var raw: [raw_hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&raw, raw_hex);

    var txid_internal: [32]u8 = undefined;
    const rc = quantum_bitcoin_txid(&raw, raw.len, &txid_internal);
    try std.testing.expectEqual(@intFromEnum(QuantumCryptoError.success), rc);

    // The C export returns internal (little-endian) order; reverse for display.
    var display: [32]u8 = undefined;
    for (0..32) |k| display[k] = txid_internal[31 - k];

    var expected: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, "2157b554dcfda405233906e461ee593875ae4b1b97615872db6a25130ecc1dd6");
    try std.testing.expectEqualSlices(u8, &expected, &display);
}

// Golden decode of the same Blockstream-anchored block-500000 coinbase through
// the exported `quantum_bitcoin_parse_tx` (finding 5). The raw hex and its txid
// come from Blockstream; the field expectations below (SegWit flag, 1 input / 2
// outputs, the P2SH + OP_RETURN witness-commitment output pair, and the total
// output value 1,589,351,625 sat = 15.89 BTC block-500000 coinbase reward) are
// what a spec-conformant decoder must recover from those bytes.
test "quantum_bitcoin_parse_tx — SegWit coinbase golden decode (block 500000)" {
    const raw_hex = "010000000001010000000000000000000000000000000000000000000000000000000000000000ffffffff4b0320a107046f0a385a632f4254432e434f4d2ffabe6d6dbdd0ee86f9a1badfd0aa1b3c9dac8d90840cf973f7b2590d6c9adde1a6e0974a010000000000000001283da9a172020000000000ffffffff02c994bb5e0000000017a914228f554bbf766d6f9cc828de1126e3d35d15e5fe870000000000000000266a24aa21a9ed10109f4b82aa3ed7ec9d02a2a90246478b3308c8b85daf62fe501d58d05727a40120000000000000000000000000000000000000000000000000000000000000000000000000";
    var raw: [raw_hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&raw, raw_hex);

    const parsed = try std.testing.allocator.create(CParsedTx);
    defer std.testing.allocator.destroy(parsed);

    const rc = quantum_bitcoin_parse_tx(&raw, raw.len, parsed);
    try std.testing.expectEqual(@intFromEnum(QuantumCryptoError.success), rc);

    try std.testing.expectEqual(@as(i32, 1), parsed.version);
    try std.testing.expectEqual(@as(u32, 1), parsed.input_count);
    try std.testing.expectEqual(@as(u32, 2), parsed.output_count);
    try std.testing.expect(parsed.is_segwit);
    try std.testing.expectEqual(@as(u64, 1_589_351_625), parsed.total_output_value);
    try std.testing.expectEqual(@as(u64, 1_589_351_625), parsed.outputs[0].value);
    try std.testing.expectEqual(CScriptType.p2sh, parsed.outputs[0].script_type);
    try std.testing.expectEqual(@as(u64, 0), parsed.outputs[1].value);
    try std.testing.expectEqual(CScriptType.op_return, parsed.outputs[1].script_type);
    // Coinbase input: prevout is all-zeroes with vout 0xffffffff.
    try std.testing.expectEqual(@as(u32, 0xffffffff), parsed.inputs[0].prev_vout);
    try std.testing.expect(parsed.inputs[0].has_witness);
}

test "quantum_spv_verify_pow refuses a target above powLimit at the FFI boundary (finding #12 / A-1)" {
    // walletcore's zig_parse_regressions.rs replays exactly this header through the archive:
    // all zero but nBits 0x2100ffff. Before 2026-10-11 it verified.
    var header = CBlockHeader{
        .version = 0,
        .prev_block_hash = @splat(0),
        .merkle_root = @splat(0),
        .timestamp = 0,
        .bits = 0x2100ffff,
        .nonce = 0,
    };
    try std.testing.expectEqual(@intFromEnum(SpvResult.insufficient_work), quantum_spv_verify_pow(&header));
    // nBits 0 (zero target) with the all-zero hash: refused too.
    header.bits = 0;
    try std.testing.expectEqual(@intFromEnum(SpvResult.insufficient_work), quantum_spv_verify_pow(&header));
    // The genesis header, through the same entry point, still verifies.
    var genesis = CBlockHeader{
        .version = 1,
        .prev_block_hash = @splat(0),
        .merkle_root = undefined,
        .timestamp = 1231006505,
        .bits = 0x1d00ffff,
        .nonce = 2083236893,
    };
    var merkle_be: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&merkle_be, "4a5e1e4baab89f3a32518a88c31bc87f618f76673e2cc77ab2127b7afdeda33b");
    for (0..32) |i| genesis.merkle_root[i] = merkle_be[31 - i];
    try std.testing.expectEqual(@intFromEnum(SpvResult.success), quantum_spv_verify_pow(&genesis));
}

test "quantum_spv_verify_merkle_proof refuses an odd leaf with a distinct sibling, quantum_spv_difficulty is 0 for nBits 0" {
    // A 3-tx block whose third leaf is paired with tx3 != tx2 rather than with itself.
    const tx0 = spv.hashDoubleSha256("tx0");
    const tx1 = spv.hashDoubleSha256("tx1");
    const tx2 = spv.hashDoubleSha256("tx2");
    const tx3 = spv.hashDoubleSha256("tx3");
    const left = spv.hashPair(tx0, tx1);
    var cproof = CMerkleProof{ .hashes = undefined, .hash_count = 2, .index = 2, .tx_count = 3 };
    cproof.hashes[0] = tx3;
    cproof.hashes[1] = left;
    const forged_root = spv.hashPair(left, spv.hashPair(tx2, tx3));
    try std.testing.expectEqual(@intFromEnum(SpvResult.invalid_merkle_proof), quantum_spv_verify_merkle_proof(&tx2, &forged_root, &cproof));
    // With tx2 paired with itself, as Bitcoin builds the tree, it verifies.
    cproof.hashes[0] = tx2;
    const root = spv.hashPair(left, spv.hashPair(tx2, tx2));
    try std.testing.expectEqual(@intFromEnum(SpvResult.success), quantum_spv_verify_merkle_proof(&tx2, &root, &cproof));

    // Invalid nBits have no difficulty.
    try std.testing.expectEqual(@as(u64, 0), quantum_spv_difficulty(0));
    try std.testing.expectEqual(@as(u64, 0), quantum_spv_difficulty(0x1d80ffff));
}

test "quantum_spv_verify_merkle_proof honors caller tx_count (the depth pin at the FFI boundary)" {
    // 4-tx tree, our tx at index 0 (see spv.zig "Merkle Proof Verification - Valid").
    const tx_hash = spv.hashDoubleSha256("Transaction Data");
    const sibling_a = spv.hashDoubleSha256("Sibling A");
    const sibling_b = spv.hashDoubleSha256("Sibling B");
    const root = spv.hashPair(spv.hashPair(tx_hash, sibling_a), sibling_b);

    var cproof = CMerkleProof{
        .hashes = undefined,
        .hash_count = 2,
        .index = 0,
        .tx_count = 4, // correct: depth-2 proof belongs to a 4-tx block
    };
    cproof.hashes[0] = sibling_a;
    cproof.hashes[1] = sibling_b;

    // Correct tx_count → success.
    try std.testing.expectEqual(
        @intFromEnum(SpvResult.success),
        quantum_spv_verify_merkle_proof(&tx_hash, &root, &cproof),
    );

    // Attacker claims a 2-tx block (depth 1) for a depth-2 proof → rejected by the
    // depth pin. Before this fix the FFI synthesized tx_count = 1<<hash_count and
    // ignored the caller's field, so this mismatched-shape proof was accepted.
    cproof.tx_count = 2;
    try std.testing.expect(
        quantum_spv_verify_merkle_proof(&tx_hash, &root, &cproof) != @intFromEnum(SpvResult.success),
    );

    // tx_count == 0 is rejected by the new guard.
    cproof.tx_count = 0;
    try std.testing.expectEqual(
        @intFromEnum(SpvResult.invalid_input),
        quantum_spv_verify_merkle_proof(&tx_hash, &root, &cproof),
    );
}

/// FFI panic seal: convert any panic into an immediate abort() so it can never
/// unwind across the C ABI into the Rust host (which would be undefined behaviour).
fn ffiPanic(msg: []const u8, ret_addr: ?usize) noreturn {
    @branchHint(.cold);
    _ = ret_addr;
    std.debug.print("FATAL ZIG FFI PANIC: {s}\n", .{msg});
    std.process.abort();
}

/// Zig 0.16 panic interface: the root module must expose `pub const panic` as a
/// namespace. `std.debug.FullPanic` wraps `ffiPanic` and routes every safety
/// check (outOfBounds, unwrapNull, integerOverflow, …) into it. The previous
/// 3-arg `pub fn panic` form only worked via a deprecated 0.16 compat shim.
pub const panic = std.debug.FullPanic(ffiPanic);
