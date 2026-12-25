//! Whether to believe a server: its certificate chain against the caller's roots, name and
//! clock, and its CertificateVerify signature. The fields and signatures of certificates are
//! std.crypto's work; names, name constraints and which algorithms will do are decided here.

const std = @import("std");
const crypto = std.crypto;
const Certificate = crypto.Certificate;
const Element = Certificate.der.Element;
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
            if (chain.len == 0) return error.UnknownCa;
            try verifyName(chain[0], server_name);
            return verifyChain(roots, chain, now);
        },
    }
}

/// Smallest RSA key that may sign a certificate.
const min_ca_rsa_bits = 2048;

/// Signature checks one chain may cost.
const max_signature_checks = 32;

/// The path alone, without the name: for a `custom` policy that adds to the usual one. `chain`
/// has the leaf first; the others may be in any order, and any that lead nowhere are passed over
/// (RFC 8446 section 4.4.2).
pub fn verifyChain(roots: *const Bundle, chain: []const []const u8, now: i64) Error!void {
    if (chain.len == 0) return error.UnknownCa;
    if (chain.len > max_chain_len) return error.BadCertificate;
    var s: Search = .{ .roots = roots, .now = now, .len = chain.len };
    s.path[0] = try Cert.parse(chain[0]);
    // RFC 5280 section 4.2.1.12: a certificate that lists other purposes only, here or above.
    if (!s.path[0].parsed.server_auth) return error.UnsupportedCertificate;
    for (chain[1..], s.others[0 .. chain.len - 1]) |der, *c| c.* = Cert.parse(der) catch null;
    if (!s.extend(1, 0)) return s.failure orelse error.UnknownCa;
}

/// Depth first, from the leaf to a root.
const Search = struct {
    roots: *const Bundle,
    now: i64,
    len: usize,
    others: [max_chain_len - 1]?Cert = undefined,
    used: [max_chain_len - 1]bool = @splat(false),
    path: [max_chain_len + 1]Cert = undefined,
    checks: usize = 0,
    /// Why the first path that was tried failed.
    failure: ?Error = null,

    /// Whether path[0..n] can be taken on to a root. `intermediates` of it are neither the leaf
    /// nor self-issued.
    fn extend(s: *Search, n: usize, intermediates: u32) bool {
        const issuer = s.path[n - 1].parsed.issuer();
        if (s.roots.find(issuer)) |at| {
            if (s.finish(n, at, intermediates)) |_| return true else |e| s.failed(e);
        }
        for (s.others[0 .. s.len - 1], s.used[0 .. s.len - 1]) |*other, *used| {
            const cert = if (other.*) |*c| c else continue;
            if (used.* or !std.mem.eql(u8, cert.parsed.subject(), issuer)) continue;
            s.link(cert, n, intermediates) catch |e| {
                s.failed(e);
                continue;
            };
            s.path[n] = cert.*;
            used.* = true;
            defer used.* = false;
            if (s.extend(n + 1, intermediates + @intFromBool(!cert.parsed.isSelfIssued()))) return true;
        }
        return false;
    }

    fn finish(s: *Search, n: usize, at: u32, intermediates: u32) Error!void {
        s.path[n] = try Cert.parseAt(s.roots.bytes.items, at);
        // Nothing above checks its dates, and the bundle was read some time ago.
        const valid = s.path[n].parsed.validity;
        if (s.now < valid.not_before or s.now > valid.not_after) return error.CertificateExpired;
        try s.link(&s.path[n], n, intermediates);
        try checkNameConstraints(s.path[0 .. n + 1]);
    }

    fn link(s: *Search, issuer: *const Cert, n: usize, intermediates: u32) Error!void {
        if (s.checks == max_signature_checks) return error.BadCertificate;
        s.checks += 1;
        if (!issuer.parsed.server_auth) return error.UnsupportedCertificate;
        try issuer.issued(&s.path[n - 1], intermediates, s.now);
    }

    fn failed(s: *Search, e: Error) void {
        if (s.failure == null) s.failure = e;
    }
};

/// Whether the certificate is for `server_name`, a DNS name or an IP address literal, by its
/// subjectAltName alone (RFC 9525 section 6): the common name is not looked at, an address
/// matches only an iPAddress entry and a name only a dNSName.
pub fn verifyName(der: []const u8, server_name: []const u8) Error!void {
    const cert = try Cert.parse(der);
    const address = Address.parse(server_name);
    const host = withoutRootDot(server_name);
    var names: GeneralNames = .{ .bytes = cert.alt_names orelse return error.CertificateNameMismatch };
    while (try names.next()) |name| switch (name.kind) {
        .dns => if (address == null and dnsMatches(name.value, host)) return,
        .ip => if (address) |a| if (std.mem.eql(u8, a.slice(), name.value)) return,
        else => {},
    };
    return error.CertificateNameMismatch;
}

/// RFC 9525 section 6.3: letters of either case, and "*" for exactly one whole leftmost label.
fn dnsMatches(pattern: []const u8, host: []const u8) bool {
    if (pattern.len == 0 or host.len == 0) return false;
    if (!std.mem.startsWith(u8, pattern, "*.")) return std.ascii.eqlIgnoreCase(pattern, host);
    const base = pattern[1..];
    if (base.len < 2 or std.mem.indexOfScalar(u8, base, '*') != null) return false;
    const dot = std.mem.indexOfScalar(u8, host, '.') orelse return false;
    return dot != 0 and std.ascii.eqlIgnoreCase(base, host[dot..]);
}

/// "example.com." is the same name as "example.com", which is how certificates and SNI
/// (RFC 6066 section 3) write it.
pub fn withoutRootDot(name: []const u8) []const u8 {
    return if (name.len > 1 and name[name.len - 1] == '.') name[0 .. name.len - 1] else name;
}

/// The octets of an IP address literal, as an iPAddress entry has them.
pub const Address = struct {
    buf: [16]u8 = @splat(0),
    len: u8,

    /// Null for a DNS name. Anything with a colon is no DNS name, so what does not parse as
    /// IPv6 becomes an address that no certificate matches.
    pub fn parse(name: []const u8) ?Address {
        if (std.mem.indexOfScalar(u8, name, ':') != null) {
            const ip = std.Io.net.Ip6Address.parse(name, 0) catch return .{ .len = 0 };
            return .{ .buf = ip.bytes, .len = 16 };
        }
        const ip = std.Io.net.Ip4Address.parse(name, 0) catch return null;
        var a: Address = .{ .len = 4 };
        a.buf[0..4].* = ip.bytes;
        return a;
    }

    fn slice(a: *const Address) []const u8 {
        return a.buf[0..a.len];
    }
};

/// A certificate as std parses it, and what a path needs besides.
const Cert = struct {
    parsed: Certificate.Parsed,
    /// The contents of subjectAltName's GeneralNames.
    alt_names: ?[]const u8 = null,
    /// The contents of NameConstraints.
    name_constraints: ?[]const u8 = null,
    /// keyUsage, if there is one, has digitalSignature.
    may_sign: bool = true,

    /// `der` is one certificate and nothing after it.
    fn parse(der: []const u8) Error!Cert {
        const outer = Element.parse(der, 0) catch return error.BadCertificate;
        if (outer.slice.end != der.len) return error.BadCertificate;
        return parseAt(der, 0);
    }

    fn parseAt(bytes: []const u8, index: u32) Error!Cert {
        var c: Cert = .{ .parsed = Certificate.parse(.{ .buffer = bytes, .index = index }) catch return error.BadCertificate };
        c.parsed.unknown_critical_extension = false; // `readExtensions` decides
        c.readExtensions(bytes) catch return error.BadCertificate;
        return c;
    }

    const ReadError = Element.ParseError || error{Malformed};

    /// An element that lies inside [at, end) and has this identifier octet.
    fn child(bytes: []const u8, at: u32, end: u32, identifier: u8) ReadError!Element {
        const e = try Element.parse(bytes, at);
        if (@as(u8, @bitCast(e.identifier)) != identifier or e.slice.end > end) return error.Malformed;
        return e;
    }

    fn readExtensions(c: *Cert, bytes: []const u8) ReadError!void {
        const tbs = try Element.parse(bytes, c.parsed.message_slice.start);
        // RFC 5280 section 4.1.1.2: the algorithm outside the signature is the one inside.
        const first = try Element.parse(bytes, tbs.slice.start);
        const serial = if (@as(u8, @bitCast(first.identifier)) == 0xa0) try Element.parse(bytes, first.slice.end) else first;
        const inside = try Element.parse(bytes, serial.slice.end);
        const outside = try Element.parse(bytes, tbs.slice.end);
        if (!std.mem.eql(u8, bytes[serial.slice.end..inside.slice.end], bytes[tbs.slice.end..outside.slice.end])) return error.Malformed;

        // Extensions are the last field, under [3], after the unique identifiers [1] and [2].
        var i = c.parsed.pub_key_slice.end;
        const wrapper = while (i < tbs.slice.end) {
            const e = try Element.parse(bytes, i);
            if (e.slice.end > tbs.slice.end) return error.Malformed;
            if (@as(u8, @bitCast(e.identifier)) == 0xa3) break e;
            i = e.slice.end;
        } else return;
        const list = try child(bytes, wrapper.slice.start, wrapper.slice.end, 0x30);
        i = list.slice.start;
        var seen: std.StaticBitSet(256) = .empty; // of id-ce, by its last octet
        while (i < list.slice.end) {
            const extension = try child(bytes, i, list.slice.end, 0x30);
            const end = extension.slice.end;
            i = end;
            const oid = try child(bytes, extension.slice.start, end, 0x06);
            var value = try Element.parse(bytes, oid.slice.end);
            const critical = @as(u8, @bitCast(value.identifier)) == 0x01;
            if (critical) {
                if (!std.mem.eql(u8, bytes[value.slice.start..value.slice.end], "\xff")) return error.Malformed;
                value = try Element.parse(bytes, value.slice.end);
            }
            if (@as(u8, @bitCast(value.identifier)) != 0x04 or value.slice.end != end) return error.Malformed;

            const id = bytes[oid.slice.start..oid.slice.end];
            const known = if (id.len == 3 and std.mem.startsWith(u8, id, &.{ 0x55, 0x1d })) known: {
                // RFC 5280 section 4.2: no extension twice.
                if (seen.isSet(id[2])) return error.Malformed;
                seen.set(id[2]);
                switch (id[2]) {
                    15 => {
                        const bits = try child(bytes, value.slice.start, end, 0x03);
                        // Unused-bit count, then the bits, digitalSignature first.
                        const b = bytes[bits.slice.start..bits.slice.end];
                        c.may_sign = b.len >= 2 and b[1] & 0x80 != 0;
                    },
                    17 => c.alt_names = try sequence(bytes, value),
                    30 => c.name_constraints = try sequence(bytes, value),
                    // basicConstraints, certificatePolicies and extKeyUsage, which std reads.
                    19, 32, 37 => {},
                    else => break :known false,
                }
                break :known true;
            } else false;
            if (critical and !known) c.parsed.unknown_critical_extension = true;
        }
    }

    /// The contents of the SEQUENCE that is all there is in an extension's value.
    fn sequence(bytes: []const u8, value: Element) ReadError![]const u8 {
        const s = try child(bytes, value.slice.start, value.slice.end, 0x30);
        if (s.slice.end != value.slice.end) return error.Malformed;
        return bytes[s.slice.start..s.slice.end];
    }

    /// Whether `c` issued `subject`, and may have, with `intermediates` certificates that are
    /// not self-issued between it and the leaf.
    fn issued(c: *const Cert, subject: *const Cert, intermediates: u32, now: i64) Error!void {
        switch (subject.parsed.signature_algorithm) {
            .sha256WithRSAEncryption,
            .sha384WithRSAEncryption,
            .sha512WithRSAEncryption,
            .ecdsa_with_SHA256,
            .ecdsa_with_SHA384,
            .ecdsa_with_SHA512,
            .curveEd25519,
            => {},
            // MD5 and SHA-1 do not stand up to collisions (RFC 8446 section 4.4.2.4); SHA-224 is
            // not among the algorithms a ClientHello offers.
            else => return error.UnsupportedCertificate,
        }
        if (c.parsed.pub_key_algo == .rsaEncryption) {
            const key = Certificate.rsa.PublicKey.parseDer(c.parsed.pubKey()) catch return error.BadCertificate;
            if (key.modulus.len * 8 < min_ca_rsa_bits) return error.UnsupportedCertificate;
        }
        subject.parsed.verify(c.parsed, now) catch |e| return pathError(e);
        // RFC 5280 section 6.1.4 (l) and (m).
        if (c.parsed.basic_constraints.path_len) |max| if (intermediates > max) return error.BadCertificate;
    }
};

const GeneralNames = struct {
    bytes: []const u8,
    at: u32 = 0,

    const Kind = enum(u8) {
        email = 0x81,
        dns = 0x82,
        directory = 0xa4,
        uri = 0x86,
        ip = 0x87,
        _,
    };
    const Name = struct { kind: Kind, value: []const u8 };

    fn next(g: *GeneralNames) Error!?Name {
        if (g.at == g.bytes.len) return null;
        const e = Element.parse(g.bytes, g.at) catch return error.BadCertificate;
        g.at = e.slice.end;
        return .{ .kind = @fromBackingInt(@as(u8, @bitCast(e.identifier))), .value = g.bytes[e.slice.start..e.slice.end] };
    }
};

/// Name comparisons one chain may cost.
const max_name_checks = 250_000;

/// RFC 5280 section 4.2.1.10, critical or not. `path` is leaf first, root last; what an issuer
/// says holds for every certificate below it but self-issued intermediates. DNS names and
/// addresses are compared. A limit on another kind of name is not understood here, so a
/// certificate that has such a name is refused.
fn checkNameConstraints(path: []const Cert) Error!void {
    // They are for CA certificates only.
    if (path[0].name_constraints != null and !path[0].parsed.isCa()) return error.BadCertificate;
    var budget: usize = max_name_checks;
    for (path[1..], 1..) |*issuer, n| {
        const constraints = issuer.name_constraints orelse continue;
        for (path[0..n], 0..) |*cert, i| {
            if (i != 0 and cert.parsed.isSelfIssued()) continue;
            // The subject is a directory name.
            if (cert.parsed.subject().len != 0) try checkName(constraints, .{ .kind = .directory, .value = cert.parsed.subject() }, &budget);
            var names: GeneralNames = .{ .bytes = cert.alt_names orelse continue };
            while (try names.next()) |name| try checkName(constraints, name, &budget);
        }
    }
}

fn checkName(constraints: []const u8, name: GeneralNames.Name, budget: *usize) Error!void {
    if (name.kind == .dns and (name.value.len == 0 or name.value[0] == '.')) return error.BadCertificate;
    if (constraints.len == 0) return error.BadCertificate;
    var at: u32 = 0;
    var last: u8 = 0;
    while (at < constraints.len) {
        const list = Element.parse(constraints, at) catch return error.BadCertificate;
        at = list.slice.end;
        const which: u8 = @bitCast(list.identifier);
        // permittedSubtrees [0], then excludedSubtrees [1], each at most once.
        if ((which != 0xa0 and which != 0xa1) or which <= last) return error.BadCertificate;
        last = which;
        if (list.slice.start == list.slice.end) return error.BadCertificate;
        const excluded = which == 0xa1;
        var limited = false;
        var inside = false;
        var i = list.slice.start;
        while (i < list.slice.end) {
            if (budget.* == 0) return error.BadCertificate;
            budget.* -= 1;
            const subtree = Element.parse(constraints, i) catch return error.BadCertificate;
            i = subtree.slice.end;
            if (@as(u8, @bitCast(subtree.identifier)) != 0x30 or i > list.slice.end) return error.BadCertificate;
            const base = Element.parse(constraints, subtree.slice.start) catch return error.BadCertificate;
            // `minimum` is always 0 and so left out, and `maximum` is not used.
            if (base.slice.end != i) return error.BadCertificate;
            const kind: GeneralNames.Kind = @fromBackingInt(@as(u8, @bitCast(base.identifier)));
            if (kind != name.kind) continue;
            limited = true;
            const value = constraints[base.slice.start..base.slice.end];
            inside = switch (kind) {
                .dns => dnsWithin(name.value, value, excluded),
                .ip => try ipWithin(name.value, value),
                else => return error.UnsupportedCertificate,
            } or inside;
        }
        if (limited and inside == excluded) return error.BadCertificate;
    }
}

/// Whether a dNSName lies in the subtree at `base`: that name, or with labels before it. A
/// `base` with a dot in front leaves out the name itself. A wildcard stands for every name it
/// matches: with `any` it is enough that one of them could lie in the subtree.
fn dnsWithin(name_in: []const u8, base_in: []const u8, any: bool) bool {
    const name = withoutRootDot(name_in);
    const base = withoutRootDot(base_in);
    if (base.len == 0) return true;
    if (any and std.mem.startsWith(u8, name, "*.")) {
        if (std.mem.indexOfScalar(u8, base, '.')) |dot| if (std.ascii.eqlIgnoreCase(base[dot..], name[1..])) return true;
    }
    if (base[0] == '.') return name.len > base.len and std.ascii.eqlIgnoreCase(name[name.len - base.len ..], base);
    if (std.ascii.eqlIgnoreCase(name, base)) return true;
    return name.len > base.len and name[name.len - base.len - 1] == '.' and
        std.ascii.eqlIgnoreCase(name[name.len - base.len ..], base);
}

/// `base` is an address and a mask, each as long as the addresses it is about.
fn ipWithin(address: []const u8, base: []const u8) Error!bool {
    if (base.len != 8 and base.len != 32) return error.BadCertificate;
    const n = base.len / 2;
    var ended = false;
    for (base[n..]) |mask| { // ones, then zeros
        if (@clz(~mask) + @ctz(mask) < 8 or (ended and mask != 0)) return error.BadCertificate;
        if (mask != 0xff) ended = true;
    }
    if (address.len != n) return false;
    for (address, base[0..n], base[n..]) |a, b, mask| if ((a ^ b) & mask != 0) return false;
    return true;
}

fn pathError(e: Certificate.Parsed.VerifyError) Error {
    return switch (e) {
        error.CertificateExpired, error.CertificateNotYetValid => error.CertificateExpired,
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

/// A server's public key, from its certificate.
pub const PublicKey = union(enum) {
    p256: EcdsaP256.PublicKey,
    p384: EcdsaP384.PublicKey,
    ed25519: Ed25519.PublicKey,
    rsa: struct { key: Certificate.rsa.PublicKey, modulus_len: usize },

    /// `min_rsa_bits` is 2048 except where a test replays an old recording.
    pub fn fromCertificate(der: []const u8, min_rsa_bits: usize) Error!PublicKey {
        const whole = try Cert.parse(der);
        // RFC 8446 section 4.4.2.2: the key signs CertificateVerify, so it must be one that may.
        if (!whole.may_sign) return error.UnsupportedCertificate;
        const cert = whole.parsed;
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

test "names: RFC 9525 section 6.3 and RFC 5280 section 4.2.1.10" {
    const expect = std.testing.expect;
    // RFC 9525's own examples of a wildcard, and what it must not cover.
    try expect(dnsMatches("*.example.com", "foo.example.com"));
    try expect(dnsMatches("*.example.com", "FOO.Example.COM"));
    for ([_][2][]const u8{
        .{ "*.example.com", "bar.foo.example.com" },
        .{ "*.example.com", "example.com" },
        .{ "*.example.com", ".example.com" },
        .{ "f*.example.com", "foo.example.com" },
        .{ "foo.*.com", "foo.example.com" },
        .{ "*.*.com", "foo.example.com" },
        .{ "*", "localhost" },
        .{ "*.", "localhost." },
        .{ "", "" },
    }) |case| try expect(!dnsMatches(case[0], case[1]));

    // "host.example.com" would satisfy the constraint "host.example.com", "my.host.example.com"
    // too, "host1.example.com" not.
    const Case = struct { []const u8, []const u8, bool, bool }; // name, base, permitted, excluded
    for ([_]Case{
        .{ "host.example.com", "host.example.com", true, true },
        .{ "my.host.example.com", "HOST.example.com", true, true },
        .{ "host1.example.com", "host.example.com", false, false },
        .{ "myhost.example.com", "host.example.com", false, false },
        .{ "host.example.com.", "example.com", true, true },
        .{ "anything", "", true, true },
        .{ "example.com", ".example.com", false, false },
        .{ "a.example.com", ".example.com", true, true },
        // Some of what the wildcard stands for lies in the subtree, not all.
        .{ "*.example.com", "a.example.com", false, true },
        .{ "*.example.com", "b.a.example.com", false, false },
        .{ "*.example.com", "example.com", true, true },
        .{ "*.example.com", "com", true, true },
    }) |c| {
        try std.testing.expectEqual(c[2], dnsWithin(c[0], c[1], false));
        try std.testing.expectEqual(c[3], dnsWithin(c[0], c[1], true));
    }

    // "192.0.2.0/24" is the RFC's example.
    const net = [_]u8{ 192, 0, 2, 0, 255, 255, 255, 0 };
    try expect(try ipWithin(&.{ 192, 0, 2, 7 }, &net));
    try expect(!try ipWithin(&.{ 192, 0, 3, 7 }, &net));
    try expect(!try ipWithin(&@as([16]u8, @splat(0)), &net));
    try expect(try ipWithin(&.{ 10, 1, 2, 3 }, &.{ 10, 0, 0, 0, 0xf0, 0, 0, 0 }) == true);
    for ([_][]const u8{ "", net[0..7], &.{ 1, 2, 3, 4, 255, 0, 255, 0 }, &.{ 1, 2, 3, 4, 0xfd, 0, 0, 0 } }) |bad|
        try std.testing.expectError(error.BadCertificate, ipWithin(&.{ 192, 0, 2, 7 }, bad));
}

test "server names: addresses are not host names" {
    try std.testing.expect(Address.parse("example.com") == null);
    try std.testing.expect(Address.parse("1.2.3") == null);
    try std.testing.expectEqualSlices(u8, &.{ 192, 0, 2, 1 }, Address.parse("192.0.2.1").?.slice());
    try std.testing.expectEqual(16, Address.parse("2001:db8::1").?.slice().len);
    try std.testing.expectEqual(0, Address.parse("host:443").?.slice().len);
    try std.testing.expectEqualStrings("a.test", withoutRootDot("a.test."));
}

test "NameConstraints that break the rules of RFC 5280 section 4.2.1.10" {
    const name: GeneralNames.Name = .{ .kind = .dns, .value = "a.test" };
    const base = "\x30\x08\x82\x06a.test";
    var budget: usize = 100;
    try checkName("\xa0\x0a" ++ base, name, &budget);
    for ([_][]const u8{
        "", // neither list
        "\xa0\x00", // an empty one
        "\xa1\x00",
        "\xa1\x0a\x30\x08\x82\x06b.test\xa0\x0a" ++ base, // in the wrong order
        "\xa0\x0a" ++ base ++ "\xa0\x0a" ++ base, // the same twice
        "\xa2\x0a" ++ base,
        "\xa0\x0a\x31\x08\x82\x06a.test", // no SEQUENCE
        "\xa0\x08" ++ base, // a subtree longer than its list
        "\xa0\x0d\x30\x0b\x82\x06a.test\x80\x01\x00", // with a minimum
        "\xa0\x0a\x30\x08\x82", // cut off
    }) |bad| try std.testing.expectError(error.BadCertificate, checkName(bad, name, &budget));
    for ([_][]const u8{ "", ".a.test" }) |bad|
        try std.testing.expectError(error.BadCertificate, checkName("\xa0\x0a" ++ base, .{ .kind = .dns, .value = bad }, &budget));
    budget = 1;
    try checkName("\xa0\x0a" ++ base, name, &budget);
    try std.testing.expectError(error.BadCertificate, checkName("\xa0\x0a" ++ base, name, &budget));
}

/// Extensions in a certificate that has only what `readExtensions` looks at.
const TestCert = struct {
    a: std.mem.Allocator,

    fn tlv(t: TestCert, tag: u8, parts: []const []const u8) ![]const u8 {
        const body = try std.mem.concat(t.a, u8, parts);
        return std.mem.concat(t.a, u8, &.{ &.{ tag, @intCast(body.len) }, body });
    }

    fn extension(t: TestCert, id: u8, rest: []const []const u8) ![]const u8 {
        return t.tlv(0x30, &.{ try t.tlv(0x06, &.{&.{ 0x55, 0x1d, id }}), try std.mem.concat(t.a, u8, rest) });
    }

    /// `after_key` is everything in the TBSCertificate behind the public key.
    fn read(t: TestCert, after_key: []const u8) !Cert {
        const algorithm = "\x30\x03\x06\x01\x2a";
        const head = "\x02\x01\x01" ++ algorithm ++ "\x03\x01\x00";
        const whole = try t.tlv(0x30, &.{ try t.tlv(0x30, &.{ head, after_key }), algorithm, "\x03\x01\x00" });
        var c: Cert = .{ .parsed = undefined };
        c.parsed.message_slice = .{ .start = 2, .end = @intCast(4 + head.len + after_key.len) };
        c.parsed.pub_key_slice = .{ .start = 4 + head.len - 1, .end = 4 + head.len };
        c.parsed.unknown_critical_extension = false;
        try c.readExtensions(whole);
        return c;
    }

    fn list(t: TestCert, extensions: []const []const u8) ![]const u8 {
        return t.tlv(0xa3, &.{try t.tlv(0x30, extensions)});
    }
};

test "extensions are read strictly" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const t: TestCert = .{ .a = arena.allocator() };
    const critical = "\x01\x01\xff";
    const signs = "\x04\x04\x03\x02\x07\x80";
    const names = "\x04\x05\x30\x03\x82\x01x";
    const usage = try t.extension(15, &.{ critical, signs });
    const san = try t.extension(17, &.{names});

    const good = try t.read(try t.list(&.{ usage, san }));
    try std.testing.expect(good.may_sign and !good.parsed.unknown_critical_extension);
    try std.testing.expectEqualStrings("\x82\x01x", good.alt_names.?);
    try std.testing.expect(!(try t.read(try t.list(&.{try t.extension(15, &.{"\x04\x04\x03\x02\x02\x04"})}))).may_sign);
    try std.testing.expect((try t.read(try t.list(&.{try t.extension(99, &.{ critical, names })}))).parsed.unknown_critical_extension);
    try std.testing.expect(!(try t.read(try t.list(&.{try t.extension(99, &.{names})}))).parsed.unknown_critical_extension);
    _ = try t.read("");
    // The issuer's unique identifier first.
    _ = try t.read(try std.mem.concat(t.a, u8, &.{ "\x81\x01\x00", try t.list(&.{usage}) }));

    for ([_][]const u8{
        try t.list(&.{ san, san }), // twice
        try t.list(&.{try t.extension(15, &.{ "\x01\x01\x01", signs })}), // DER has one TRUE
        try t.list(&.{try t.extension(15, &.{ "\x01\x01\x00", signs })}), // and leaves FALSE out
        try t.list(&.{try t.extension(15, &.{"\x05\x04\x03\x02\x07\x80"})}), // no OCTET STRING
        try t.list(&.{try t.extension(15, &.{ signs, "\x05\x00" })}), // more behind it
        try t.list(&.{try t.extension(17, &.{"\x04\x07\x30\x03\x82\x01x\x05\x00"})}), // more behind the names
        try t.list(&.{try t.extension(17, &.{"\x04\x05\x31\x03\x82\x01x"})}), // no SEQUENCE
        try t.list(&.{try t.tlv(0x31, &.{usage[2..]})}),
        "\xa3\x04\x30\x05\x05\x00", // a list longer than what holds it
        "\x81\x06\x00", // a field longer than the TBSCertificate
    }, 0..) |bad, i| {
        if (t.read(bad)) |_| {
            std.debug.print("case {d}\n", .{i});
            return error.TestUnexpectedResult;
        } else |e| try std.testing.expectEqual(error.Malformed, e);
    }
}
