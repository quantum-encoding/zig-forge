//! PIN/UV auth protocols one and two, the platform's side (CTAP 2.1 sections 6.5.4 to 6.5.7).
//! Randomness comes from the caller. `Secret` and `Token` hold keys: call `erase` when done.

const std = @import("std");
const cbor = @import("cbor.zig");
const crypto = std.crypto;
const P256 = crypto.ecc.P256;
const Sha256 = crypto.hash.sha2.Sha256;
const HmacSha256 = crypto.auth.hmac.sha2.HmacSha256;
const Aes256 = crypto.core.aes.Aes256;
const secureZero = crypto.secureZero;

pub const Protocol = enum(u8) {
    one = 1,
    two = 2,

    /// How much longer `encrypt` makes a text.
    pub fn overhead(p: Protocol) usize {
        return if (p == .two) 16 else 0;
    }
};

pub const Error = error{
    /// The authenticator's key is not a P-256 key as section 6.5.6 has it.
    BadPeerKey,
    /// The random bytes are no private key. One in 2^32 is not; take others.
    BadRandom,
    /// What the authenticator sent cannot be decrypted, or is not a token.
    BadCiphertext,
};

/// A MAC: 16 bytes with protocol one, 32 with two.
pub const Mac = struct {
    bytes: [32]u8,
    len: u8,

    pub fn slice(m: *const Mac) []const u8 {
        return m.bytes[0..m.len];
    }
};

fn authenticateWith(p: Protocol, key: []const u8, parts: []const []const u8) Mac {
    var h: HmacSha256 = .init(key);
    defer secureZero(u8, std.mem.asBytes(&h));
    for (parts) |x| h.update(x);
    var m: Mac = .{ .bytes = undefined, .len = if (p == .one) 16 else 32 };
    h.final(&m.bytes);
    return m;
}

/// A secret shared with the authenticator, for one `authenticatorClientPIN` transaction.
pub const Secret = struct {
    protocol: Protocol,
    hmac_key: [32]u8,
    aes_key: [32]u8,
    /// The platform's public key, x and y, to be sent along.
    x: [32]u8,
    y: [32]u8,

    /// "encapsulate": `peer` is the COSE_Key from `getKeyAgreement`, `private` 32 random bytes,
    /// new for each call and erased by the caller.
    pub fn agree(protocol: Protocol, peer: cbor.Item, private: *const [32]u8) Error!Secret {
        const point = try peerPoint(peer);
        const own = P256.basePoint.mul(private.*, .big) catch return error.BadRandom;
        // Below the order of the curve, or it stands for another key.
        P256.scalar.rejectNonCanonical(private.*, .big) catch return error.BadRandom;
        var shared = (point.mul(private.*, .big) catch return error.BadPeerKey).affineCoordinates();
        defer secureZero(u8, std.mem.asBytes(&shared));
        var z = shared.x.toBytes(.big);
        defer secureZero(u8, &z);
        const public = own.affineCoordinates();
        var s: Secret = .{ .protocol = protocol, .hmac_key = undefined, .aes_key = undefined, .x = public.x.toBytes(.big), .y = public.y.toBytes(.big) };
        switch (protocol) {
            .one => {
                Sha256.hash(&z, &s.hmac_key, .{});
                s.aes_key = s.hmac_key;
            },
            .two => {
                const Hkdf = crypto.kdf.hkdf.HkdfSha256;
                const salt: [32]u8 = @splat(0);
                var prk = Hkdf.extract(&salt, &z);
                defer secureZero(u8, &prk);
                Hkdf.expand(&s.hmac_key, "CTAP2 HMAC key", prk);
                Hkdf.expand(&s.aes_key, "CTAP2 AES key", prk);
            },
        }
        return s;
    }

    pub fn erase(s: *Secret) void {
        secureZero(u8, &s.hmac_key);
        secureZero(u8, &s.aes_key);
    }

    /// Writes this platform's key as `getPublicKey` of section 6.5.6 says.
    pub fn writeKey(s: *const Secret, e: *cbor.Encoder) cbor.Encoder.Error!void {
        try e.map(5);
        try e.integer(1);
        try e.integer(2);
        try e.integer(3);
        try e.integer(-25);
        try e.integer(-1);
        try e.integer(1);
        try e.integer(-2);
        try e.bytes(&s.x);
        try e.integer(-3);
        try e.bytes(&s.y);
    }

    /// `plain` is a number of whole blocks of 16 bytes; `out` is `overhead` longer. `iv` must be
    /// random; protocol one does not use it.
    pub fn encrypt(s: *const Secret, out: []u8, plain: []const u8, iv: *const [16]u8) void {
        const over = s.protocol.overhead();
        std.debug.assert(plain.len % 16 == 0 and out.len == plain.len + over);
        var previous: [16]u8 = @splat(0);
        if (s.protocol == .two) {
            previous = iv.*;
            out[0..16].* = iv.*;
        }
        var aes = Aes256.initEnc(s.aes_key);
        defer secureZero(u8, std.mem.asBytes(&aes));
        var at: usize = 0;
        while (at < plain.len) : (at += 16) {
            for (&previous, plain[at..][0..16]) |*p, c| p.* ^= c;
            aes.encrypt(&previous, &previous);
            out[over + at ..][0..16].* = previous;
        }
    }

    /// The text, in `out`, which must be long enough for it.
    pub fn decrypt(s: *const Secret, out: []u8, sent: []const u8) error{BadCiphertext}![]u8 {
        const over = s.protocol.overhead();
        if (sent.len < over or sent.len % 16 != 0 or sent.len - over > out.len) return error.BadCiphertext;
        var previous: [16]u8 = if (s.protocol == .two) sent[0..16].* else @splat(0);
        const text = sent[over..];
        var aes = Aes256.initDec(s.aes_key);
        defer secureZero(u8, std.mem.asBytes(&aes));
        var at: usize = 0;
        while (at < text.len) : (at += 16) {
            const block = text[at..][0..16];
            aes.decrypt(out[at..][0..16], block);
            for (out[at..][0..16], previous) |*o, p| o.* ^= p;
            previous = block.*;
        }
        return out[0..text.len];
    }

    pub fn authenticate(s: *const Secret, parts: []const []const u8) Mac {
        return authenticateWith(s.protocol, &s.hmac_key, parts);
    }

    /// The token in a response to one of the requests for one.
    pub fn openToken(s: *const Secret, sent: []const u8) error{BadCiphertext}!Token {
        var t: Token = .{ .protocol = s.protocol, .bytes = undefined, .len = 0 };
        errdefer t.erase();
        const plain = try s.decrypt(&t.bytes, sent);
        if (plain.len != 32 and !(s.protocol == .one and plain.len == 16)) return error.BadCiphertext;
        t.len = @intCast(plain.len);
        return t;
    }
};

/// Exactly the five members, for a point on the curve.
fn peerPoint(key: cbor.Item) Error!P256 {
    const m = key.map() orelse return error.BadPeerKey;
    if (int(m, 1) != 2 or int(m, -1) != 1) return error.BadPeerKey;
    // -25 is what the specification demands. CTAP 2.0 authenticators may have left it out.
    if (m.getInt(3)) |alg| if (alg.integer() != -25) return error.BadPeerKey;
    const x = coordinate(m, -2) orelse return error.BadPeerKey;
    const y = coordinate(m, -3) orelse return error.BadPeerKey;
    // Checks that the point is on the curve, which has no small subgroups.
    return P256.fromSerializedAffineCoordinates(x, y, .big) catch return error.BadPeerKey;
}

fn int(m: cbor.Map, label: i64) ?i64 {
    return (m.getInt(label) orelse return null).integer();
}

fn coordinate(m: cbor.Map, label: i64) ?[32]u8 {
    const b = (m.getInt(label) orelse return null).bytes() orelse return null;
    return if (b.len == 32) b[0..32].* else null;
}

/// A pinUvAuthToken: whoever has it can act as the user until it runs out.
pub const Token = struct {
    protocol: Protocol,
    bytes: [32]u8,
    len: u8,

    pub fn erase(t: *Token) void {
        secureZero(u8, &t.bytes);
        t.len = 0;
    }

    pub fn authenticate(t: *const Token, parts: []const []const u8) Mac {
        return authenticateWith(t.protocol, t.bytes[0..t.len], parts);
    }
};

/// The first half of the SHA-256 of a PIN.
pub fn hash(pin: []const u8) [16]u8 {
    var full: [32]u8 = undefined;
    defer secureZero(u8, &full);
    Sha256.hash(pin, &full, .{});
    return full[0..16].*;
}

pub const PinError = error{ PinTooShort, PinTooLong, BadPin };

/// Whether an authenticator can have this PIN. To ask it about one that it cannot have would
/// cost the user an attempt.
pub fn check(pin: []const u8, min_length: u64) PinError!void {
    if (pin.len > 63) return error.PinTooLong;
    const n = std.unicode.utf8CountCodepoints(pin) catch return error.BadPin;
    if (std.mem.findScalar(u8, pin, 0) != null) return error.BadPin;
    if (n < @max(min_length, 4)) return error.PinTooShort;
}

/// A new PIN, filled up to 64 bytes. `pin` must be UTF-8 in Normalization Form C, which is the
/// caller's to see to; `min_length` counts code points.
pub fn padded(pin: []const u8, min_length: u64) PinError![64]u8 {
    try check(pin, min_length);
    var out: [64]u8 = @splat(0);
    @memcpy(out[0..pin.len], pin);
    return out;
}
