//! Whether to believe a server: its certificate chain against the caller's roots, name and
//! clock, and its CertificateVerify signature. Parsing, path checks and signatures are
//! std.crypto's.

const std = @import("std");
const crypto = std.crypto;
const Certificate = crypto.Certificate;
const EcdsaP256 = crypto.sign.ecdsa.EcdsaP256Sha256;
const EcdsaP384 = crypto.sign.ecdsa.EcdsaP384Sha384;
const Ed25519 = crypto.sign.Ed25519;
const m = @import("messages.zig");
const wire = @import("wire.zig");
const credentials = @import("credentials.zig");

pub const Bundle = Certificate.Bundle;

pub const Error = error{
    BadCertificate,
    CertificateNameMismatch,
    UnsupportedCertificate,
    CertificateExpired,
    UnknownCa,
};

/// Longest chain looked at.
pub const max_chain_len = 10;

/// How a client decides on the server's certificates. There is deliberately no "accept
/// anything": a caller with rules of its own (a pinned key, a private policy) writes them down
/// as `custom`.
pub const Policy = union(enum) {
    /// A chain to one of these roots, for the server's name, valid now.
    roots: *const Bundle,
    custom: Custom,

    pub const Custom = struct {
        ctx: ?*anyopaque = null,
        /// `chain` is DER, leaf first, never empty. The signature that proves the server holds
        /// the leaf's key is checked by the library afterwards, whatever this returns.
        verifyFn: *const fn (ctx: ?*anyopaque, chain: []const []const u8, server_name: []const u8, now: i64) Error!void,
    };
};

pub fn verify(policy: Policy, chain: []const []const u8, server_name: []const u8, now: i64) Error!void {
    switch (policy) {
        .custom => |c| return c.verifyFn(c.ctx, chain, server_name, now),
        .roots => |roots| {
            const leaf = try parse(chain[0]);
            leaf.verifyHostName(server_name) catch return error.CertificateNameMismatch;
            return verifyChain(roots, chain, now);
        },
    }
}

/// The path alone, without the name: for a `custom` policy that adds to the usual one.
pub fn verifyChain(roots: *const Bundle, chain: []const []const u8, now: i64) Error!void {
    var below: ?Certificate.Parsed = null;
    var intermediates: u32 = 0;
    for (chain) |der| {
        const cert = try parse(der);
        // RFC 5280 section 4.2.1.12: a certificate that lists other purposes only, on any step.
        if (!cert.server_auth) return error.UnsupportedCertificate;
        if (below) |b| {
            b.verify(cert, now) catch |e| return pathError(e);
            // RFC 5280 section 6.1.4 (l) and (m).
            if (cert.basic_constraints.path_len) |max| if (intermediates > max) return error.BadCertificate;
            if (!cert.isSelfIssued()) intermediates += 1;
        }
        if (roots.verify(cert, now)) return else |e| switch (e) {
            error.CertificateIssuerNotFound => {},
            else => |other| return pathError(other),
        }
        below = cert;
    }
    return error.UnknownCa;
}

fn parse(der: []const u8) Error!Certificate.Parsed {
    return Certificate.parse(.{ .buffer = der, .index = 0 }) catch return error.BadCertificate;
}

fn pathError(e: Bundle.VerifyError) Error {
    return switch (e) {
        error.CertificateExpired, error.CertificateNotYetValid => error.CertificateExpired,
        error.CertificateIssuerNotFound => error.UnknownCa,
        error.CertificateSignatureAlgorithmUnsupported,
        error.CertificateSignatureNamedCurveUnsupported,
        error.CertificateSignatureUnsupportedBitCount,
        => error.UnsupportedCertificate,
        else => error.BadCertificate,
    };
}

/// Trust anchors from PEM text. System stores are read with `Bundle.rescan`. Anchors that have
/// expired by `now` are left out.
pub fn addRootsFromPem(gpa: std.mem.Allocator, bundle: *Bundle, pem: []const u8, now: i64) credentials.LoadError!void {
    var blocks = try credentials.PemIterator.init(pem);
    while (blocks.next() catch return error.BadCertificatePem) |b| {
        if (!std.mem.eql(u8, b.label, "CERTIFICATE")) continue;
        const der = b.decode(gpa) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadPem => return error.BadCertificatePem,
        };
        defer gpa.free(der);
        const start = std.math.cast(u32, bundle.bytes.items.len) orelse return error.OutOfMemory;
        errdefer bundle.bytes.shrinkRetainingCapacity(start);
        try bundle.bytes.appendSlice(gpa, der);
        bundle.parseCert(gpa, start, now) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.BadCertificate,
        };
    }
}

/// Whether the keyUsage extension, if there is one, has digitalSignature. std.crypto's parser
/// reads that extension for CAs only. The certificate has been parsed, so its frame is sound.
fn maySign(cert: Certificate.Parsed) Certificate.der.Element.ParseError!bool {
    const Element = Certificate.der.Element;
    const bytes = cert.certificate.buffer;
    // The extensions are the last field of the TBSCertificate, under [3].
    const tbs = try Element.parse(bytes, cert.message_slice.start);
    var i = cert.pub_key_slice.end;
    const wrapper = while (i < tbs.slice.end) {
        const e = try Element.parse(bytes, i);
        if (@as(u8, @bitCast(e.identifier)) == 0xa3) break e;
        i = e.slice.end;
    } else return true;
    const list = try Element.parse(bytes, wrapper.slice.start);
    i = list.slice.start;
    while (i < list.slice.end) {
        const extension = try Element.parse(bytes, i);
        i = extension.slice.end;
        const oid = try Element.parse(bytes, extension.slice.start);
        if (!std.mem.eql(u8, bytes[oid.slice.start..oid.slice.end], &.{ 0x55, 0x1d, 0x0f })) continue;
        var value = try Element.parse(bytes, oid.slice.end);
        if (value.identifier.tag == .boolean) value = try Element.parse(bytes, value.slice.end);
        const bits = try Element.parse(bytes, value.slice.start);
        // Unused-bit count, then the bits, digitalSignature first.
        const b = bytes[bits.slice.start..bits.slice.end];
        return b.len >= 2 and b[1] & 0x80 != 0;
    }
    return true;
}

/// A server's public key, from its certificate.
pub const PublicKey = union(enum) {
    p256: EcdsaP256.PublicKey,
    p384: EcdsaP384.PublicKey,
    ed25519: Ed25519.PublicKey,
    rsa: struct { key: Certificate.rsa.PublicKey, modulus_len: usize },

    /// `min_rsa_bits` is 2048 except where a test replays an old recording.
    pub fn fromCertificate(der: []const u8, min_rsa_bits: usize) Error!PublicKey {
        const cert = try parse(der);
        // RFC 8446 section 4.4.2.2: the key signs CertificateVerify, so it must be one that may.
        if (!(maySign(cert) catch return error.BadCertificate)) return error.UnsupportedCertificate;
        const bytes = cert.pubKey();
        switch (cert.pub_key_algo) {
            .X9_62_id_ecPublicKey => |curve| switch (curve) {
                .X9_62_prime256v1 => return .{ .p256 = EcdsaP256.PublicKey.fromSec1(bytes) catch return error.BadCertificate },
                .secp384r1 => return .{ .p384 = EcdsaP384.PublicKey.fromSec1(bytes) catch return error.BadCertificate },
                else => return error.UnsupportedCertificate,
            },
            .curveEd25519 => {
                if (bytes.len != 32) return error.BadCertificate;
                return .{ .ed25519 = Ed25519.PublicKey.fromBytes(bytes[0..32].*) catch return error.BadCertificate };
            },
            .rsaEncryption => {
                const parts = Certificate.rsa.PublicKey.parseDer(bytes) catch return error.BadCertificate;
                if (parts.modulus.len * 8 < min_rsa_bits) return error.UnsupportedCertificate;
                return .{ .rsa = .{
                    .key = Certificate.rsa.PublicKey.fromBytes(parts.exponent, parts.modulus) catch return error.BadCertificate,
                    .modulus_len = parts.modulus.len,
                } };
            },
            .rsassa_pss => return error.UnsupportedCertificate,
        }
    }

    /// A CertificateVerify signature over the concatenation of `parts`. Only schemes TLS 1.3
    /// allows there, so never RSA PKCS#1 v1.5, and only those that fit the key.
    pub fn verifySignature(key: *const PublicKey, scheme: u16, sig: []const u8, parts: []const []const u8) error{ IllegalParameter, DecryptError, UnsupportedCertificate }!void {
        switch (key.*) {
            .p256 => |k| {
                if (scheme != 0x0403) return error.IllegalParameter;
                return verifyEcdsa(EcdsaP256, k, sig, parts);
            },
            .p384 => |k| {
                if (scheme != 0x0503) return error.IllegalParameter;
                return verifyEcdsa(EcdsaP384, k, sig, parts);
            },
            .ed25519 => |k| {
                if (scheme != 0x0807) return error.IllegalParameter;
                if (sig.len != 64) return error.DecryptError;
                var v = Ed25519.Signature.fromBytes(sig[0..64].*).verifier(k) catch return error.DecryptError;
                for (parts) |p| v.update(p);
                v.verify() catch return error.DecryptError;
            },
            .rsa => |k| switch (scheme) {
                0x0804 => return verifyPss(crypto.hash.sha2.Sha256, k.key, k.modulus_len, sig, parts),
                0x0805 => return verifyPss(crypto.hash.sha2.Sha384, k.key, k.modulus_len, sig, parts),
                0x0806 => return verifyPss(crypto.hash.sha2.Sha512, k.key, k.modulus_len, sig, parts),
                else => return error.IllegalParameter,
            },
        }
    }
};

/// What a client accepts, in CertificateVerify or, for the PKCS#1 ones, in chains only.
pub const accepted_schemes = [_]u16{ 0x0403, 0x0503, 0x0807, 0x0804, 0x0805, 0x0806, 0x0401, 0x0501, 0x0601 };

fn verifyEcdsa(comptime Ecdsa: type, key: Ecdsa.PublicKey, sig: []const u8, parts: []const []const u8) error{DecryptError}!void {
    const s = Ecdsa.Signature.fromDer(sig) catch return error.DecryptError;
    var v = s.verifier(key) catch return error.DecryptError;
    for (parts) |p| v.update(p);
    v.verify() catch return error.DecryptError;
}

fn verifyPss(comptime Hash: type, key: Certificate.rsa.PublicKey, modulus_len: usize, sig: []const u8, parts: []const []const u8) error{ DecryptError, UnsupportedCertificate }!void {
    switch (modulus_len) {
        inline 128, 256, 384, 512 => |n| {
            if (sig.len != n) return error.DecryptError;
            Certificate.rsa.PSSSignature.concatVerify(n, sig[0..n], parts, key, Hash) catch return error.DecryptError;
        },
        else => return error.UnsupportedCertificate,
    }
}
