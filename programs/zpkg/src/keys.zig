//! Public keys and signatures as TUF metadata writes them. All arithmetic is std.crypto's.

const std = @import("std");
const json = @import("json.zig");
const der = std.crypto.Certificate.der;
const rsa = std.crypto.Certificate.rsa;
const sha2 = std.crypto.hash.sha2;
const Ed25519 = std.crypto.sign.Ed25519;
const P256 = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const P384 = std.crypto.sign.ecdsa.EcdsaP384Sha384;
const mldsa = std.crypto.sign.mldsa;

const oid_ec = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01 };
const oid_rsa = [_]u8{ 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01 };

pub const Scheme = enum {
    ed25519,
    @"ecdsa-sha2-nistp256",
    @"ecdsa-sha2-nistp384",
    @"rsassa-pss-sha256",
    @"rsassa-pss-sha384",
    @"rsassa-pss-sha512",
    @"ml-dsa-44/1",
    @"ml-dsa-65/1",
    @"ml-dsa-87/1",
};

/// What a client accepts.
pub const Policy = struct {
    /// Keys with any other scheme are as if unknown: their signatures count for nothing.
    ed25519_only: bool = true,
    /// Refuse metadata whose key ids are not the SHA-256 of the key (spec 4.3, KEYID).
    computed_keyids: bool = true,

    pub const strict: Policy = .{};
};

pub const Key = struct {
    id: []const u8,
    /// Null for a scheme this client does not know or does not accept.
    scheme: ?Scheme,
    /// The key as written.
    public: []const u8,

    pub fn parse(arena: std.mem.Allocator, id: []const u8, v: json.Value, policy: Policy) json.Error!Key {
        const o = try json.object(v);
        _ = try json.getString(o, "keytype");
        const scheme_text = try json.getString(o, "scheme");
        const public = try json.getString(try json.getObject(o, "keyval"), "public");
        if (policy.computed_keyids) {
            const computed = json.hexDigest(try json.canonical(arena, v));
            if (!std.mem.eql(u8, &computed, id)) return error.InvalidJson;
        }
        var scheme = std.meta.stringToEnum(Scheme, scheme_text);
        if (policy.ed25519_only and scheme != .ed25519) scheme = null;
        return .{ .id = id, .scheme = scheme, .public = public };
    }

    /// The key itself, the same bytes however it is written; null when it is no key.
    pub fn identity(key: Key, scratch: std.mem.Allocator) ?[]const u8 {
        const scheme = key.scheme orelse return null;
        return switch (scheme) {
            .ed25519 => scratch.dupe(u8, &(json.unhex(32, key.public) catch return null)) catch null,
            .@"ecdsa-sha2-nistp256" => point(P256, scratch, key.public),
            .@"ecdsa-sha2-nistp384" => point(P384, scratch, key.public),
            .@"rsassa-pss-sha256", .@"rsassa-pss-sha384", .@"rsassa-pss-sha512" => modulus: {
                const bits = publicKeyBits(scratch, key.public, &oid_rsa) orelse return null;
                const parts = rsa.PublicKey.parseDer(bits) catch return null;
                break :modulus std.mem.trimStart(u8, parts.modulus, "\x00");
            },
            .@"ml-dsa-44/1", .@"ml-dsa-65/1", .@"ml-dsa-87/1" => publicKeyBits(scratch, key.public, null),
        };
    }

    fn point(comptime S: type, scratch: std.mem.Allocator, pem: []const u8) ?[]const u8 {
        const bits = publicKeyBits(scratch, pem, &oid_ec) orelse return null;
        const pk = S.PublicKey.fromSec1(bits) catch return null;
        return scratch.dupe(u8, &pk.toUncompressedSec1()) catch null;
    }

    /// Whether `sig_hex` is this key's signature of `msg`.
    pub fn verify(key: Key, scratch: std.mem.Allocator, msg: []const u8, sig_hex: []const u8) bool {
        const scheme = key.scheme orelse return false;
        if (sig_hex.len == 0 or sig_hex.len % 2 != 0 or sig_hex.len > 2 * 8192) return false;
        const sig = scratch.alloc(u8, sig_hex.len / 2) catch return false;
        _ = std.fmt.hexToBytes(sig, sig_hex) catch return false;
        return switch (scheme) {
            .ed25519 => verifyEd25519(key.public, msg, sig),
            .@"ecdsa-sha2-nistp256" => verifyEcdsa(P256, scratch, key.public, msg, sig),
            .@"ecdsa-sha2-nistp384" => verifyEcdsa(P384, scratch, key.public, msg, sig),
            .@"rsassa-pss-sha256" => verifyRsa(sha2.Sha256, scratch, key.public, msg, sig),
            .@"rsassa-pss-sha384" => verifyRsa(sha2.Sha384, scratch, key.public, msg, sig),
            .@"rsassa-pss-sha512" => verifyRsa(sha2.Sha512, scratch, key.public, msg, sig),
            .@"ml-dsa-44/1" => verifyMldsa(mldsa.MLDSA44, scratch, key.public, msg, sig),
            .@"ml-dsa-65/1" => verifyMldsa(mldsa.MLDSA65, scratch, key.public, msg, sig),
            .@"ml-dsa-87/1" => verifyMldsa(mldsa.MLDSA87, scratch, key.public, msg, sig),
        };
    }
};

pub fn verifyEd25519(public_hex: []const u8, msg: []const u8, sig: []const u8) bool {
    if (sig.len != Ed25519.Signature.encoded_length) return false;
    const raw = json.unhex(32, public_hex) catch return false;
    const pk = Ed25519.PublicKey.fromBytes(raw) catch return false;
    Ed25519.Signature.fromBytes(sig[0..64].*).verify(msg, pk) catch return false;
    return true;
}

fn verifyEcdsa(comptime S: type, scratch: std.mem.Allocator, pem: []const u8, msg: []const u8, sig: []const u8) bool {
    const bits = publicKeyBits(scratch, pem, &oid_ec) orelse return false;
    const pk = S.PublicKey.fromSec1(bits) catch return false;
    const s = S.Signature.fromDer(sig) catch return false;
    s.verify(msg, pk) catch return false;
    return true;
}

fn verifyRsa(comptime Hash: type, scratch: std.mem.Allocator, pem: []const u8, msg: []const u8, sig: []const u8) bool {
    const bits = publicKeyBits(scratch, pem, &oid_rsa) orelse return false;
    const parts = rsa.PublicKey.parseDer(bits) catch return false;
    if (parts.modulus.len != sig.len) return false;
    const pk = rsa.PublicKey.fromBytes(parts.exponent, parts.modulus) catch return false;
    switch (sig.len) {
        // The specification's minimum is 2048 bits.
        inline 256, 384, 512 => |n| rsa.PSSSignature.verify(n, sig[0..n], msg, pk, Hash) catch return false,
        else => return false,
    }
    return true;
}

fn verifyMldsa(comptime S: type, scratch: std.mem.Allocator, pem: []const u8, msg: []const u8, sig: []const u8) bool {
    if (sig.len != S.Signature.encoded_length) return false;
    const bits = publicKeyBits(scratch, pem, null) orelse return false;
    if (bits.len != S.PublicKey.encoded_length) return false;
    const pk = S.PublicKey.fromBytes(bits[0..S.PublicKey.encoded_length].*) catch return false;
    const s = S.Signature.fromBytes(sig[0..S.Signature.encoded_length].*) catch return false;
    // TAP 21, version 1: what is signed is "tuf", the version and the SHA-512 of the metadata.
    var payload: [4 + 64]u8 = undefined;
    @memcpy(payload[0..4], "tuf\x01");
    sha2.Sha512.hash(msg, payload[4..], .{});
    s.verify(&payload, pk) catch return false;
    return true;
}

/// The key bits of a PEM SubjectPublicKeyInfo, whose algorithm must be `oid` if one is given.
fn publicKeyBits(scratch: std.mem.Allocator, pem: []const u8, oid: ?[]const u8) ?[]const u8 {
    const bytes = pemBody(scratch, pem) orelse return null;
    const spki = element(bytes, 0, .sequence) orelse return null;
    if (spki.slice.end != bytes.len) return null;
    const algorithm = element(bytes, spki.slice.start, .sequence) orelse return null;
    const id = element(bytes, algorithm.slice.start, .object_identifier) orelse return null;
    if (oid) |want| if (!std.mem.eql(u8, bytes[id.slice.start..id.slice.end], want)) return null;
    const bits = element(bytes, algorithm.slice.end, .bitstring) orelse return null;
    if (bits.slice.end != bytes.len or bits.slice.end - bits.slice.start < 2) return null;
    if (bytes[bits.slice.start] != 0) return null; // unused bits
    return bytes[bits.slice.start + 1 .. bits.slice.end];
}

fn element(bytes: []const u8, at: u32, tag: der.Tag) ?der.Element {
    const e = der.Element.parse(bytes, at) catch return null;
    if (e.identifier.tag != tag or e.slice.end > bytes.len or e.slice.start > e.slice.end) return null;
    return e;
}

fn pemBody(scratch: std.mem.Allocator, pem: []const u8) ?[]const u8 {
    const begin = "-----BEGIN PUBLIC KEY-----";
    const end = "-----END PUBLIC KEY-----";
    if (pem.len > 16384) return null;
    const from = (std.mem.indexOf(u8, pem, begin) orelse return null) + begin.len;
    const len = std.mem.indexOf(u8, pem[from..], end) orelse return null;
    const decoder = std.base64.standard.decoderWithIgnore(" \t\r\n");
    const out = scratch.alloc(u8, decoder.calcSizeUpperBound(len)) catch return null;
    const n = decoder.decode(out, pem[from..][0..len]) catch return null;
    return out[0..n];
}

/// The TUF key object of an Ed25519 public key, and its id.
pub fn ed25519Object(arena: std.mem.Allocator, public: [32]u8) json.Error!struct { id: []const u8, value: json.Value } {
    var keyval: json.ObjectMap = .empty;
    try keyval.put(arena, "public", .{ .string = try arena.dupe(u8, &std.fmt.bytesToHex(public, .lower)) });
    var o: json.ObjectMap = .empty;
    try o.put(arena, "keytype", .{ .string = "ed25519" });
    try o.put(arena, "scheme", .{ .string = "ed25519" });
    try o.put(arena, "keyval", .{ .object = keyval });
    const v: json.Value = .{ .object = o };
    return .{ .id = try arena.dupe(u8, &json.hexDigest(try json.canonical(arena, v))), .value = v };
}
