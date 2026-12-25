//! Server identities: a certificate chain, its private key, and which names it answers for.
//! Loads PEM (RFC 7468) chains and PKCS#8 (RFC 5958) or SEC1 (RFC 5915) keys.

const std = @import("std");
const crypto = std.crypto;
const asn1 = crypto.codecs.asn1;
const Certificate = crypto.Certificate;
const Ed25519 = crypto.sign.Ed25519;
const EcdsaP256 = crypto.sign.ecdsa.EcdsaP256Sha256;
const SignatureScheme = @import("messages.zig").SignatureScheme;
const U16List = @import("messages.zig").U16List;

/// Longest signature an external signer may return (RSA-4096).
pub const max_signature_len = 512;

pub const PrivateKey = union(enum) {
    ed25519: Ed25519.KeyPair,
    ecdsa_p256: EcdsaP256.KeyPair,
    /// A key held elsewhere (an HSM, an agent). The caller signs; its scheme is taken on trust.
    external: External,

    pub const External = struct {
        ctx: *anyopaque,
        scheme: SignatureScheme,
        /// Sign `msg` (unhashed) into `out` and return the length used.
        signFn: *const fn (ctx: *anyopaque, msg: []const u8, out: *[max_signature_len]u8) error{SigningFailed}!usize,
    };

    pub fn scheme(k: *const PrivateKey) SignatureScheme {
        return switch (k.*) {
            .ed25519 => .ed25519,
            .ecdsa_p256 => .ecdsa_secp256r1_sha256,
            .external => |e| e.scheme,
        };
    }

    /// `noise` hedges the deterministic nonce against fault attacks.
    pub fn sign(k: *const PrivateKey, msg: []const u8, noise: [32]u8, out: *[max_signature_len]u8) error{SigningFailed}![]const u8 {
        switch (k.*) {
            .ed25519 => |*kp| {
                const sig = kp.sign(msg, noise) catch return error.SigningFailed;
                out[0..64].* = sig.toBytes();
                return out[0..64];
            },
            .ecdsa_p256 => |*kp| {
                const sig = kp.sign(msg, noise) catch return error.SigningFailed;
                return sig.toDer(out[0..EcdsaP256.Signature.der_encoded_length_max]);
            },
            .external => |e| {
                const n = try e.signFn(e.ctx, msg, out);
                if (n == 0 or n > out.len) return error.SigningFailed;
                return out[0..n];
            },
        }
    }

    pub fn wipe(k: *PrivateKey) void {
        switch (k.*) {
            .ed25519 => |*kp| crypto.secureZero(u8, &kp.secret_key.bytes),
            .ecdsa_p256 => |*kp| crypto.secureZero(u8, &kp.secret_key.bytes),
            .external => {},
        }
    }
};

pub const LoadError = error{
    OutOfMemory,
    /// No CERTIFICATE block, or one that does not decode.
    BadCertificatePem,
    BadCertificate,
    /// No private key block, or one that does not decode.
    BadKeyPem,
    BadKey,
    /// Encrypted, RSA, P-384 and other keys this library does not sign with.
    UnsupportedKey,
    /// The key is not the one the leaf certificate certifies.
    KeyMismatch,
    ChainTooLong,
};

pub const max_chain_len = 16;
/// Largest PEM file accepted, before any decoding.
pub const max_pem_len = 1 << 20;
/// The same for a file of trust anchors, which systems ship by the hundred.
pub const max_bundle_len = 8 << 20;

pub const Credential = struct {
    /// DER certificates, leaf first.
    chain: []const []const u8,
    key: PrivateKey,
    /// Names this identity answers for, overriding the certificate's own when not empty. A
    /// leading "*." matches exactly one label.
    names: []const []const u8 = &.{},
    /// For one ALPN protocol only, such as "acme-tls/1" (RFC 8737): used when a client offers
    /// that protocol alone and names a host this identity answers for, and never otherwise.
    /// `Config.alpn` need not list it. Not over QUIC.
    alpn: ?[]const u8 = null,
    /// The parsed leaf; its slices point into `chain[0]`.
    leaf: ?Certificate.Parsed = null,

    /// Load a chain and its key. The result owns copies; free it with `deinit`.
    pub fn fromPem(gpa: std.mem.Allocator, cert_pem: []const u8, key_pem: []const u8) LoadError!Credential {
        if (cert_pem.len > max_pem_len) return error.BadCertificatePem;
        var chain: std.ArrayListUnmanaged([]const u8) = .empty;
        errdefer {
            for (chain.items) |c| gpa.free(c);
            chain.deinit(gpa);
        }
        var blocks: PemIterator = .{ .rest = cert_pem };
        while (blocks.next() catch return error.BadCertificatePem) |b| {
            if (!std.mem.eql(u8, b.label, "CERTIFICATE")) continue; // a combined file may hold the key too
            if (chain.items.len == max_chain_len) return error.ChainTooLong;
            const der = b.decode(gpa) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.BadPem => return error.BadCertificatePem,
            };
            chain.append(gpa, der) catch {
                gpa.free(der);
                return error.OutOfMemory;
            };
        }
        if (chain.items.len == 0) return error.BadCertificatePem;

        var key = try keyFromPem(gpa, key_pem);
        errdefer key.wipe();
        const leaf = Certificate.parse(.{ .buffer = chain.items[0], .index = 0 }) catch return error.BadCertificate;
        const matches = switch (key) {
            .ed25519 => |kp| leaf.pub_key_algo == .curveEd25519 and
                std.mem.eql(u8, leaf.pubKey(), &kp.public_key.bytes),
            .ecdsa_p256 => |kp| leaf.pub_key_algo == .X9_62_id_ecPublicKey and
                (std.mem.eql(u8, leaf.pubKey(), &kp.public_key.toUncompressedSec1()) or
                    std.mem.eql(u8, leaf.pubKey(), &kp.public_key.toCompressedSec1())),
            .external => unreachable, // keyFromPem never returns one
        };
        if (!matches) return error.KeyMismatch;
        return .{ .chain = try chain.toOwnedSlice(gpa), .key = key, .leaf = leaf };
    }

    /// Only for credentials made by `fromPem`.
    pub fn deinit(c: *Credential, gpa: std.mem.Allocator) void {
        c.key.wipe();
        for (c.chain) |d| gpa.free(d);
        gpa.free(c.chain);
        c.* = undefined;
    }

    pub fn answersFor(c: *const Credential, host: []const u8) bool {
        if (c.names.len != 0) {
            for (c.names) |n| if (nameMatches(n, host)) return true;
            return false;
        }
        const leaf = c.leaf orelse return false;
        leaf.verifyHostName(host) catch return false;
        return true;
    }
};

fn nameMatches(pattern: []const u8, host: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(pattern, host)) return true;
    if (!std.mem.startsWith(u8, pattern, "*.")) return false;
    const dot = std.mem.indexOfScalar(u8, host, '.') orelse return false;
    return dot != 0 and std.ascii.eqlIgnoreCase(pattern[1..], host[dot..]);
}

/// The credential reserved for the one protocol the client offered, if there is one.
pub fn forProtocol(list: []const Credential, host: []const u8, protocol: []const u8) ?*const Credential {
    for (list) |*c| {
        const own = c.alpn orelse continue;
        if (std.mem.eql(u8, own, protocol) and c.answersFor(host)) return c;
    }
    return null;
}

pub const SelectError = error{ UnrecognizedName, HandshakeFailure };

/// The first credential that answers for `host` with a scheme the client accepts; without
/// one, the first acceptable credential at all, unless `strict`. Credentials reserved for a
/// protocol do not count.
pub fn select(list: []const Credential, host: ?[]const u8, schemes: U16List, strict: bool) SelectError!*const Credential {
    var name_known = false;
    if (host) |h| {
        for (list) |*c| {
            if (c.alpn != null or !c.answersFor(h)) continue;
            name_known = true;
            if (schemes.contains(@backingInt(c.key.scheme()))) return c;
        }
        if (strict and !name_known) return error.UnrecognizedName;
    }
    // A known name whose key the client cannot verify gets no other host's certificate.
    if (name_known) return error.HandshakeFailure;
    for (list) |*c| {
        if (c.alpn != null) continue;
        if (schemes.contains(@backingInt(c.key.scheme()))) return c;
    }
    return error.HandshakeFailure;
}

pub const PemBlock = struct {
    label: []const u8,
    body: []const u8,

    /// Base64 through std's constant-time codec: the body may be a private key.
    pub fn decode(b: PemBlock, gpa: std.mem.Allocator) error{ OutOfMemory, BadPem }![]u8 {
        const packed_len = b: {
            var n: usize = 0;
            for (b.body) |c| if (!isSpace(c)) {
                n += 1;
            };
            break :b n;
        };
        if (packed_len == 0 or packed_len % 4 != 0) return error.BadPem;
        const joined = try gpa.alloc(u8, packed_len);
        defer {
            crypto.secureZero(u8, joined);
            gpa.free(joined);
        }
        var n: usize = 0;
        for (b.body) |c| if (!isSpace(c)) {
            joined[n] = c;
            n += 1;
        };
        const b64 = crypto.codecs.base64;
        const buf = try gpa.alloc(u8, packed_len / 4 * 3);
        defer {
            crypto.secureZero(u8, buf);
            gpa.free(buf);
        }
        const out = b64.decode(buf, joined, .standard) catch return error.BadPem;
        if (out.len == 0) return error.BadPem;
        return gpa.dupe(u8, out);
    }
};

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\n' or c == '\r' or c == '\t';
}

pub const PemIterator = struct {
    rest: []const u8,

    pub fn init(pem: []const u8) error{BadCertificatePem}!PemIterator {
        if (pem.len > max_bundle_len) return error.BadCertificatePem;
        return .{ .rest = pem };
    }

    /// Text outside blocks is ignored (RFC 7468 section 2); an unterminated block is an error.
    pub fn next(it: *PemIterator) error{BadPem}!?PemBlock {
        const begin = "-----BEGIN ";
        const dashes = "-----";
        const at = std.mem.indexOf(u8, it.rest, begin) orelse return null;
        const after = it.rest[at + begin.len ..];
        const label_end = std.mem.indexOf(u8, after, dashes) orelse return error.BadPem;
        const label = after[0..label_end];
        if (label.len > 64 or std.mem.indexOfScalar(u8, label, '\n') != null) return error.BadPem;
        const body_start = after[label_end + dashes.len ..];
        const end = std.mem.indexOf(u8, body_start, "-----END ") orelse return error.BadPem;
        const tail = body_start[end + "-----END ".len ..];
        if (!std.mem.startsWith(u8, tail, label) or !std.mem.startsWith(u8, tail[label.len..], dashes)) return error.BadPem;
        it.rest = tail[label.len + dashes.len ..];
        return .{ .label = label, .body = body_start[0..end] };
    }
};

/// The first private key in `pem`.
pub fn keyFromPem(gpa: std.mem.Allocator, pem: []const u8) LoadError!PrivateKey {
    if (pem.len > max_pem_len) return error.BadKeyPem;
    var blocks: PemIterator = .{ .rest = pem };
    while (blocks.next() catch return error.BadKeyPem) |b| {
        const pkcs8 = std.mem.eql(u8, b.label, "PRIVATE KEY");
        const sec1 = std.mem.eql(u8, b.label, "EC PRIVATE KEY");
        if (!pkcs8 and !sec1) {
            if (std.mem.endsWith(u8, b.label, "PRIVATE KEY")) return error.UnsupportedKey;
            continue;
        }
        const der = b.decode(gpa) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadPem => return error.BadKeyPem,
        };
        defer {
            crypto.secureZero(u8, der);
            gpa.free(der);
        }
        return if (pkcs8) keyFromPkcs8(der) else keyFromSec1(der, false);
    }
    return error.BadKeyPem;
}

const oid = struct {
    const ed25519 = [_]u8{ 0x2b, 0x65, 0x70 }; // 1.3.101.112
    const ec_public_key = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01 };
    const prime256v1 = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07 };
};

/// One DER element of the expected tag, and its contents. Uses std's bounded DER decoder.
const Der = struct {
    d: asn1.der.Decoder,

    fn init(bytes: []const u8) Der {
        return .{ .d = .{ .bytes = bytes } };
    }

    fn get(x: *Der, number: asn1.Tag.Number, constructed: bool) error{BadKey}![]const u8 {
        const e = x.d.element(.init(number, constructed, .universal)) catch return error.BadKey;
        x.d.index = e.slice.end;
        return x.d.view(e);
    }

    /// The contents of an optional [n] element.
    fn context(x: *Der, n: u5) error{BadKey}!?[]const u8 {
        if (x.done()) return null;
        const e = asn1.Element.decode(x.d.bytes, x.d.index) catch return error.BadKey;
        if (e.tag.class != .context_specific or @backingInt(e.tag.number) != n) return null;
        x.d.index = e.slice.end;
        return x.d.view(e);
    }

    fn done(x: *const Der) bool {
        return x.d.index == x.d.bytes.len;
    }
};

pub fn keyFromPkcs8(der: []const u8) error{ BadKey, UnsupportedKey }!PrivateKey {
    var outer = Der.init(der);
    var body = Der.init(try outer.get(.sequence, true));
    if (!outer.done()) return error.BadKey;
    const version = try body.get(.integer, false);
    if (version.len != 1 or version[0] > 1) return error.BadKey;
    var alg = Der.init(try body.get(.sequence, true));
    const alg_oid = try alg.get(.oid, false);
    if (std.mem.eql(u8, alg_oid, &oid.ed25519)) {
        if (!alg.done()) return error.BadKey; // RFC 8410 section 3: no parameters
        var inner = Der.init(try body.get(.octetstring, false));
        const seed = try inner.get(.octetstring, false);
        if (!inner.done() or seed.len != 32) return error.BadKey;
        const kp = Ed25519.KeyPair.generateDeterministic(seed[0..32].*) catch return error.BadKey;
        return .{ .ed25519 = kp };
    }
    if (std.mem.eql(u8, alg_oid, &oid.ec_public_key)) {
        const curve = try alg.get(.oid, false);
        if (!alg.done()) return error.BadKey;
        if (!std.mem.eql(u8, curve, &oid.prime256v1)) return error.UnsupportedKey;
        return keyFromSec1(try body.get(.octetstring, false), true);
    }
    return error.UnsupportedKey;
}

/// RFC 5915 ECPrivateKey. The curve must be named here unless PKCS#8 already named it.
pub fn keyFromSec1(der: []const u8, curve_known: bool) error{ BadKey, UnsupportedKey }!PrivateKey {
    var outer = Der.init(der);
    var body = Der.init(try outer.get(.sequence, true));
    if (!outer.done()) return error.BadKey;
    const version = try body.get(.integer, false);
    if (version.len != 1 or version[0] != 1) return error.BadKey;
    const scalar = try body.get(.octetstring, false);
    if (try body.context(0)) |params| {
        var p = Der.init(params);
        if (!std.mem.eql(u8, try p.get(.oid, false), &oid.prime256v1)) return error.UnsupportedKey;
    } else if (!curve_known) return error.BadKey;
    if (scalar.len != 32) return error.BadKey;
    EcdsaP256.Curve.scalar.rejectNonCanonical(scalar[0..32].*, .big) catch return error.BadKey;
    const kp = EcdsaP256.KeyPair.fromSecretKey(.{ .bytes = scalar[0..32].* }) catch return error.BadKey;
    if (try body.context(1)) |pub_bits| {
        var p = Der.init(pub_bits);
        const bits = try p.get(.bitstring, false);
        if (bits.len != 66 or bits[0] != 0 or !std.mem.eql(u8, bits[1..], &kp.public_key.toUncompressedSec1()))
            return error.BadKey;
    }
    return .{ .ecdsa_p256 = kp };
}

test "wildcards match exactly one label" {
    try std.testing.expect(nameMatches("*.example.com", "a.EXAMPLE.com"));
    try std.testing.expect(!nameMatches("*.example.com", "example.com"));
    try std.testing.expect(!nameMatches("*.example.com", ".example.com"));
    try std.testing.expect(!nameMatches("*.example.com", "a.b.example.com"));
}
