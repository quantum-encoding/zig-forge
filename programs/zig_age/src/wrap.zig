//! What the recipient types have in common.

const std = @import("std");
const Aead = std.crypto.aead.chacha_poly.ChaCha20Poly1305;
const types = @import("types.zig");
const FileKey = types.FileKey;

const X25519 = std.crypto.dh.X25519;

/// Clamping leaves no scalar that gives the identity element, which Zig 0.16 still has an
/// error for.
pub fn publicKey(scalar: *const [32]u8) [32]u8 {
    const public = X25519.recoverPublicKey(scalar.*);
    // zig-lens-ignore: CATCH-UNREACHABLE clamped scalars are never a multiple of the order
    return if (@typeInfo(@TypeOf(public)) == .error_union) public catch unreachable else public;
}

pub const Hkdf = std.crypto.kdf.hkdf.HkdfSha256;
/// Every wrapping key is used once.
pub const zero_nonce: [Aead.nonce_length]u8 = @splat(0);

pub fn seal(file_key: *const FileKey, key: *const [32]u8, nonce: [12]u8) [types.wrapped_length]u8 {
    var out: [types.wrapped_length]u8 = undefined;
    Aead.encrypt(out[0..16], out[16..32], file_key, "", nonce, key.*);
    return out;
}

/// The length is checked first: a longer body could be made to open under many keys.
pub fn open(out: *FileKey, body: []const u8, key: *const [32]u8, nonce: [12]u8) error{InvalidStanza}!bool {
    if (body.len != types.wrapped_length) return error.InvalidStanza;
    Aead.decrypt(out, body[0..16], body[16..32].*, "", nonce, key.*) catch return false;
    return true;
}

/// Unpadded and canonical, and exactly `n` bytes.
pub fn decodeArgument(comptime n: usize, text: []const u8) error{InvalidStanza}![n]u8 {
    var out: [n]u8 = undefined;
    if (text.len != std.base64.standard_no_pad.Encoder.calcSize(n)) return error.InvalidStanza;
    std.base64.standard_no_pad.Decoder.decode(&out, text) catch return error.InvalidStanza;
    return out;
}

pub fn encodeArgument(comptime n: usize, bytes: *const [n]u8) [std.base64.standard_no_pad.Encoder.calcSize(n)]u8 {
    var out: [std.base64.standard_no_pad.Encoder.calcSize(n)]u8 = undefined;
    _ = std.base64.standard_no_pad.Encoder.encode(&out, bytes);
    return out;
}
