//! Signed requests (RFC 7515 as RFC 8555 section 6.2 narrows it): ES256 with an account key,
//! flattened JSON. Also the key's RFC 7638 thumbprint and external account binding.

const std = @import("std");
const crypto = std.crypto;
const Allocator = std.mem.Allocator;
const Sha256 = crypto.hash.sha2.Sha256;
const HmacSha256 = crypto.auth.hmac.sha2.HmacSha256;
pub const Ecdsa = crypto.sign.ecdsa.EcdsaP256Sha256;
pub const KeyPair = Ecdsa.KeyPair;
const url64 = std.base64.url_safe_no_pad;

pub fn base64url(a: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    const out = try a.alloc(u8, url64.Encoder.calcSize(bytes.len));
    return url64.Encoder.encode(out, bytes);
}

pub fn isBase64url(s: []const u8) bool {
    for (s) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_' => {},
        else => return false,
    };
    return s.len != 0;
}

/// Members in the order RFC 7638 section 3.2 hashes them.
pub const Jwk = struct {
    crv: []const u8 = "P-256",
    kty: []const u8 = "EC",
    x: []const u8,
    y: []const u8,

    pub fn of(a: Allocator, key: Ecdsa.PublicKey) Allocator.Error!Jwk {
        const point = key.toUncompressedSec1();
        return .{ .x = try base64url(a, point[1..33]), .y = try base64url(a, point[33..65]) };
    }
};

/// RFC 7638, SHA-256, base64url.
pub fn thumbprint(key: Ecdsa.PublicKey) [43]u8 {
    const point = key.toUncompressedSec1();
    var x: [43]u8 = undefined;
    var y: [43]u8 = undefined;
    _ = url64.Encoder.encode(&x, point[1..33]);
    _ = url64.Encoder.encode(&y, point[33..65]);
    var h = Sha256.init(.{});
    for ([_][]const u8{ "{\"crv\":\"P-256\",\"kty\":\"EC\",\"x\":\"", &x, "\",\"y\":\"", &y, "\"}" }) |part| h.update(part);
    var digest: [32]u8 = undefined;
    h.final(&digest);
    var out: [43]u8 = undefined;
    _ = url64.Encoder.encode(&out, &digest);
    return out;
}

/// RFC 8555 section 8.1.
pub fn keyAuthorization(a: Allocator, token: []const u8, key: Ecdsa.PublicKey) Allocator.Error![]const u8 {
    return std.mem.concat(a, u8, &.{ token, ".", &thumbprint(key) });
}

/// Who signs: a key the server does not know yet, or an account by its URL.
pub const Identity = union(enum) { jwk, kid: []const u8 };

pub fn json(a: Allocator, value: anytype) Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(a, value, .{ .emit_null_optional_fields = false }) catch error.OutOfMemory;
}

const Flattened = struct { protected: []const u8, payload: []const u8, signature: []const u8 };

/// The body of a POST to `url`. An empty `payload` makes a POST-as-GET. `noise` hedges the
/// deterministic signature nonce against faults.
pub fn sign(
    a: Allocator,
    key: *const KeyPair,
    identity: Identity,
    nonce: []const u8,
    url: []const u8,
    payload: []const u8,
    noise: [32]u8,
) (Allocator.Error || error{SigningFailed})![]u8 {
    const protected = try base64url(a, switch (identity) {
        .jwk => try json(a, .{ .alg = "ES256", .jwk = try Jwk.of(a, key.public_key), .nonce = nonce, .url = url }),
        .kid => |kid| try json(a, .{ .alg = "ES256", .kid = kid, .nonce = nonce, .url = url }),
    });
    const body = try base64url(a, payload);
    const signature = key.sign(try std.mem.concat(a, u8, &.{ protected, ".", body }), noise) catch return error.SigningFailed;
    return json(a, Flattened{ .protected = protected, .payload = body, .signature = try base64url(a, &signature.toBytes()) });
}

/// A key the certificate authority gave out of band (RFC 8555 section 7.3.4).
pub const ExternalAccount = struct {
    kid: []const u8,
    /// Decoded.
    hmac_key: []const u8,
};

/// The `externalAccountBinding` member of newAccount: HS256 over the account's public key.
pub fn bind(a: Allocator, ext: ExternalAccount, key: Ecdsa.PublicKey, new_account_url: []const u8) Allocator.Error!std.json.Value {
    const protected = try base64url(a, try json(a, .{ .alg = "HS256", .kid = ext.kid, .url = new_account_url }));
    const payload = try base64url(a, try json(a, try Jwk.of(a, key)));
    var mac: [32]u8 = undefined;
    HmacSha256.create(&mac, try std.mem.concat(a, u8, &.{ protected, ".", payload }), ext.hmac_key);
    var o: std.json.ObjectMap = .empty;
    try o.put(a, "protected", .{ .string = protected });
    try o.put(a, "payload", .{ .string = payload });
    try o.put(a, "signature", .{ .string = try base64url(a, &mac) });
    return .{ .object = o };
}
