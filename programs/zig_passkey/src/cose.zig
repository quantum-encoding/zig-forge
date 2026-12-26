//! COSE keys (RFC 9052 section 7, RFC 9053 section 7, RFC 8230) and the signature algorithms
//! WebAuthn uses with them. The arithmetic is std.crypto's.

const std = @import("std");
const cbor = @import("cbor.zig");
const crypto = std.crypto;
const ecdsa = crypto.sign.ecdsa;
const Ed25519 = crypto.sign.Ed25519;
const rsa = crypto.Certificate.rsa;
const sha2 = crypto.hash.sha2;

/// IANA COSE algorithm numbers. `supported` says which of them work here.
pub const Algorithm = enum(i32) {
    es256 = -7,
    eddsa = -8,
    /// ES256 on P-256 only, as WebAuthn has it anyway (RFC 9864).
    esp256 = -9,
    ed25519 = -19,
    es384 = -35,
    es512 = -36,
    ps256 = -37,
    ps384 = -38,
    ps512 = -39,
    es256k = -47,
    ml_dsa_44 = -48,
    ml_dsa_65 = -49,
    ml_dsa_87 = -50,
    esp384 = -51,
    rs256 = -257,
    rs384 = -258,
    rs512 = -259,
    /// RSA with SHA-1: old TPM attestations. Never a credential's algorithm here.
    rs1 = -65535,
    _,

    pub fn from(item: cbor.Item) ?Algorithm {
        const v = std.math.cast(i32, item.integer() orelse return null) orelse return null;
        return @enumFromInt(v);
    }

    /// For credentials. ES512 is not: std.crypto has no P-521.
    pub fn supported(a: Algorithm) bool {
        return switch (a) {
            .es512, .rs1, _ => false,
            else => true,
        };
    }
};

pub const Error = error{
    /// Not a COSE_Key, or its parts contradict each other.
    BadKey,
    UnsupportedAlgorithm,
    UnsupportedKey,
};

pub const P256 = ecdsa.EcdsaP256Sha256;
pub const P384 = ecdsa.EcdsaP384Sha384;
pub const K256 = ecdsa.EcdsaSecp256k1Sha256;

/// A public key without an algorithm, as a certificate has it.
pub const PublicKey = union(enum) {
    p256: P256.PublicKey,
    p384: P384.PublicKey,
    secp256k1: K256.PublicKey,
    ed25519: Ed25519.PublicKey,
    rsa: Rsa,
    ml_dsa: MlDsa,

    /// Big-endian, without leading zeros.
    pub const Rsa = struct { n: []const u8, e: []const u8 };

    /// FIPS 204. Kept as bytes: unpacked keys take tens of kilobytes.
    pub const MlDsa = struct { set: Set, bytes: []const u8 };
    pub const Set = enum { @"44", @"65", @"87" };

    pub fn eql(a: PublicKey, b: PublicKey) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .rsa => |k| std.mem.eql(u8, k.n, b.rsa.n) and std.mem.eql(u8, k.e, b.rsa.e),
            .ml_dsa => |k| k.set == b.ml_dsa.set and std.mem.eql(u8, k.bytes, b.ml_dsa.bytes),
            .ed25519 => |k| std.mem.eql(u8, &k.toBytes(), &b.ed25519.toBytes()),
            inline .p256, .p384, .secp256k1 => |k, t| std.mem.eql(u8, &k.toUncompressedSec1(), &@field(b, @tagName(t)).toUncompressedSec1()),
        };
    }

    /// The signature is as WebAuthn sends it (Level 3 section 6.5.5): ECDSA in DER, the others
    /// raw. `parts` are signed one after the other. The algorithm must fit the key.
    pub fn verify(key: PublicKey, algorithm: Algorithm, signature: []const u8, parts: []const []const u8) VerifyError!void {
        switch (algorithm) {
            .es256, .esp256 => return ecdsaVerify(P256, if (key == .p256) key.p256 else return error.UnsupportedAlgorithm, signature, parts),
            .es384, .esp384 => return ecdsaVerify(P384, if (key == .p384) key.p384 else return error.UnsupportedAlgorithm, signature, parts),
            .es256k => return ecdsaVerify(K256, if (key == .secp256k1) key.secp256k1 else return error.UnsupportedAlgorithm, signature, parts),
            .eddsa, .ed25519 => {
                if (key != .ed25519) return error.UnsupportedAlgorithm;
                if (signature.len != 64) return error.BadSignature;
                var v = Ed25519.Signature.fromBytes(signature[0..64].*).verifier(key.ed25519) catch return error.BadSignature;
                for (parts) |p| v.update(p);
                v.verify() catch return error.BadSignature;
            },
            .ml_dsa_44, .ml_dsa_65, .ml_dsa_87 => {
                if (key != .ml_dsa or key.ml_dsa.set != mlDsaSet(algorithm)) return error.UnsupportedAlgorithm;
                return switch (key.ml_dsa.set) {
                    inline else => |set| mlDsaVerify(MlDsaScheme(set), key.ml_dsa.bytes, signature, parts),
                };
            },
            .rs256, .rs384, .rs512, .rs1, .ps256, .ps384, .ps512 => {
                if (key != .rsa) return error.UnsupportedAlgorithm;
                return switch (algorithm) {
                    .rs256 => rsaVerify(.pkcs1, sha2.Sha256, key.rsa, signature, parts),
                    .rs384 => rsaVerify(.pkcs1, sha2.Sha384, key.rsa, signature, parts),
                    .rs512 => rsaVerify(.pkcs1, sha2.Sha512, key.rsa, signature, parts),
                    .rs1 => rsaVerify(.pkcs1, crypto.hash.Sha1, key.rsa, signature, parts),
                    .ps256 => rsaVerify(.pss, sha2.Sha256, key.rsa, signature, parts),
                    .ps384 => rsaVerify(.pss, sha2.Sha384, key.rsa, signature, parts),
                    else => rsaVerify(.pss, sha2.Sha512, key.rsa, signature, parts),
                };
            },
            else => return error.UnsupportedAlgorithm,
        }
    }
};

pub const VerifyError = error{ BadSignature, UnsupportedAlgorithm, UnsupportedKey };

fn ecdsaVerify(comptime Scheme: type, key: Scheme.PublicKey, signature: []const u8, parts: []const []const u8) VerifyError!void {
    const s = Scheme.Signature.fromDer(signature) catch return error.BadSignature;
    var v = s.verifier(key) catch return error.BadSignature;
    for (parts) |p| v.update(p);
    v.verify() catch return error.BadSignature;
}

fn mlDsaSet(a: Algorithm) PublicKey.Set {
    return switch (a) {
        .ml_dsa_44 => .@"44",
        .ml_dsa_65 => .@"65",
        else => .@"87",
    };
}

fn MlDsaScheme(comptime set: PublicKey.Set) type {
    return switch (set) {
        .@"44" => crypto.sign.mldsa.MLDSA44,
        .@"65" => crypto.sign.mldsa.MLDSA65,
        .@"87" => crypto.sign.mldsa.MLDSA87,
    };
}

fn mlDsaVerify(comptime Scheme: type, key: []const u8, signature: []const u8, parts: []const []const u8) VerifyError!void {
    if (key.len != Scheme.PublicKey.encoded_length) return error.UnsupportedKey;
    if (signature.len != Scheme.Signature.encoded_length) return error.BadSignature;
    const k = Scheme.PublicKey.fromBytes(key[0..Scheme.PublicKey.encoded_length].*) catch return error.UnsupportedKey;
    const s = Scheme.Signature.fromBytes(signature[0..Scheme.Signature.encoded_length].*) catch return error.BadSignature;
    var v = s.verifier(k) catch return error.BadSignature;
    for (parts) |p| v.update(p);
    v.verify() catch return error.BadSignature;
}

fn rsaVerify(comptime padding: enum { pkcs1, pss }, comptime Hash: type, key: PublicKey.Rsa, signature: []const u8, parts: []const []const u8) VerifyError!void {
    const k = rsa.PublicKey.fromBytes(key.e, key.n) catch return error.UnsupportedKey;
    const Scheme = switch (padding) {
        .pkcs1 => rsa.PKCS1v1_5Signature,
        .pss => rsa.PSSSignature,
    };
    switch (key.n.len) {
        inline 256, 384, 512 => |n| {
            if (signature.len != n) return error.BadSignature;
            Scheme.concatVerify(n, signature[0..n], parts, k, Hash) catch return error.BadSignature;
        },
        else => return error.UnsupportedKey,
    }
}

/// From the integers of an RSA key, with or without leading zeros. 2048, 3072 or 4096 bits:
/// what std.crypto verifies, less the sizes that are too small.
pub fn rsaKey(n_bytes: []const u8, e_bytes: []const u8) Error!PublicKey {
    const n = std.mem.trimStart(u8, n_bytes, &.{0});
    const e = std.mem.trimStart(u8, e_bytes, &.{0});
    switch (n.len) {
        256, 384, 512 => if (n[0] & 0x80 == 0) return error.UnsupportedKey,
        else => return error.UnsupportedKey,
    }
    _ = rsa.PublicKey.fromBytes(e, n) catch return error.BadKey;
    return .{ .rsa = .{ .n = n, .e = e } };
}

/// An uncompressed point. That it lies on the curve is checked.
pub fn point(comptime tag: std.meta.Tag(PublicKey), x: []const u8, y: []const u8) Error!PublicKey {
    const Scheme = switch (tag) {
        .p256 => P256,
        .p384 => P384,
        .secp256k1 => K256,
        else => comptime unreachable,
    };
    const len = Scheme.Curve.Fe.encoded_length;
    if (x.len != len or y.len != len) return error.BadKey;
    var sec1: [1 + 2 * len]u8 = undefined;
    sec1[0] = 4;
    @memcpy(sec1[1..][0..len], x);
    @memcpy(sec1[1 + len ..][0..len], y);
    return @unionInit(PublicKey, @tagName(tag), Scheme.PublicKey.fromSec1(&sec1) catch return error.BadKey);
}

const label = struct {
    const kty = 1;
    const alg = 3;
    const crv = -1;
    const x = -2;
    const y = -3;
    const n = -1;
    const e = -2;
    const public = -1;
};

/// A credential's public key: a COSE_Key with an algorithm.
pub const Key = struct {
    algorithm: Algorithm,
    public: PublicKey,

    /// Level 3 sections 5.8.5 and 6.5.1: the algorithm is there and fits the key type and
    /// curve, and points are uncompressed. RSA and ML-DSA keys point into the item.
    pub fn parse(item: cbor.Item) Error!Key {
        const m = item.map() orelse return error.BadKey;
        const algorithm = Algorithm.from(m.getInt(label.alg) orelse return error.BadKey) orelse return error.BadKey;
        if (!algorithm.supported()) return error.UnsupportedAlgorithm;
        // d, the private part, of OKP and EC2 keys; for RSA -3 is d.
        const kty = (m.getInt(label.kty) orelse return error.BadKey).integer() orelse return error.BadKey;
        if (kty != 3 and m.getInt(-4) != null) return error.BadKey;
        const public: PublicKey = switch (algorithm) {
            .es256, .esp256 => try ec2(m, kty, .p256, 1),
            .es384, .esp384 => try ec2(m, kty, .p384, 2),
            .es256k => try ec2(m, kty, .secp256k1, 8),
            .eddsa, .ed25519 => key: {
                if (kty != 1 or curve(m) != 6) return error.BadKey;
                const x = try field(m, label.x);
                if (x.len != 32) return error.BadKey;
                const k = Ed25519.PublicKey.fromBytes(x[0..32].*) catch return error.BadKey;
                _ = crypto.ecc.Edwards25519.fromBytes(k.bytes) catch return error.BadKey;
                break :key .{ .ed25519 = k };
            },
            .rs256, .rs384, .rs512, .ps256, .ps384, .ps512 => key: {
                if (kty != 3 or m.getInt(-3) != null) return error.BadKey;
                break :key try rsaKey(try field(m, label.n), try field(m, label.e));
            },
            .ml_dsa_44, .ml_dsa_65, .ml_dsa_87 => key: {
                // AKP; -2 is the seed, the private part.
                if (kty != 7 or m.getInt(-2) != null) return error.BadKey;
                const set = mlDsaSet(algorithm);
                const bytes = try field(m, label.public);
                switch (set) {
                    inline else => |s| if (bytes.len != MlDsaScheme(s).PublicKey.encoded_length) return error.BadKey,
                }
                break :key .{ .ml_dsa = .{ .set = set, .bytes = bytes } };
            },
            else => return error.UnsupportedAlgorithm,
        };
        return .{ .algorithm = algorithm, .public = public };
    }

    /// The key of a new credential, whose bytes are stored as they came. Section 6.5.1: in the
    /// CTAP2 canonical form, and with no parameters but those its type needs.
    pub fn parseNew(item: cbor.Item) Error!Key {
        const key = try parse(item);
        _ = cbor.parse(item.raw, .ctap2) catch return error.BadKey;
        const parameters: usize = switch (key.public) {
            .p256, .p384, .secp256k1 => 5,
            .ed25519, .rsa => 4,
            .ml_dsa => 3,
        };
        return if (item.map().?.count() == parameters) key else error.BadKey;
    }

    pub fn verify(key: Key, signature: []const u8, parts: []const []const u8) VerifyError!void {
        return key.public.verify(key.algorithm, signature, parts);
    }

    /// The COSE_Key, in deterministic form.
    pub fn encode(key: Key, e: *cbor.Encoder) cbor.Encoder.Error!void {
        switch (key.public) {
            .rsa => |k| {
                try start(e, 4, 3, key.algorithm);
                try e.integer(label.n);
                try e.bytes(k.n);
                try e.integer(label.e);
                try e.bytes(k.e);
            },
            .ml_dsa => |k| {
                try start(e, 3, 7, key.algorithm);
                try e.integer(label.public);
                try e.bytes(k.bytes);
            },
            .ed25519 => |k| {
                try start(e, 4, 1, key.algorithm);
                try e.integer(label.crv);
                try e.integer(6);
                try e.integer(label.x);
                try e.bytes(&k.toBytes());
            },
            inline .p256, .p384, .secp256k1 => |k, t| {
                try start(e, 5, 2, key.algorithm);
                const sec1 = k.toUncompressedSec1();
                const len = (sec1.len - 1) / 2;
                try e.integer(label.crv);
                try e.integer(switch (t) {
                    .p256 => 1,
                    .p384 => 2,
                    else => 8,
                });
                try e.integer(label.x);
                try e.bytes(sec1[1..][0..len]);
                try e.integer(label.y);
                try e.bytes(sec1[1 + len ..]);
            },
        }
    }

    fn start(e: *cbor.Encoder, pairs: u64, kty: i64, algorithm: Algorithm) cbor.Encoder.Error!void {
        try e.map(pairs);
        try e.integer(label.kty);
        try e.integer(kty);
        try e.integer(label.alg);
        try e.integer(@intFromEnum(algorithm));
    }
};

fn ec2(m: cbor.Map, kty: i64, comptime tag: std.meta.Tag(PublicKey), crv: i64) Error!PublicKey {
    if (kty != 2 or curve(m) != crv) return error.BadKey;
    return point(tag, try field(m, label.x), try field(m, label.y));
}

fn curve(m: cbor.Map) ?i64 {
    return (m.getInt(label.crv) orelse return null).integer();
}

fn field(m: cbor.Map, name: i64) Error![]const u8 {
    return (m.getInt(name) orelse return error.BadKey).bytes() orelse error.BadKey;
}
