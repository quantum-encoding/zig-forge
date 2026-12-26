//! Attestation certificates. std.crypto.Certificate reads and verifies them; the frame is
//! checked here first, strictly, so that both see the same fields, and the parts it does not
//! keep (subject attributes, extensions by identifier) are found here.

const std = @import("std");
const der = @import("der.zig");
const cose = @import("cose.zig");
const Std = std.crypto.Certificate;

pub const Error = error{
    /// Not a certificate, or not in DER.
    BadCertificate,
    UnsupportedKey,
};

pub const max_size = 16 * 1024;

pub const Extension = struct {
    critical: bool,
    /// The contents of extnValue.
    value: []const u8,
};

pub const Certificate = struct {
    der: []const u8,
    parsed: Std.Parsed,
    /// The contents of the Name: relative distinguished names.
    subject: []const u8,
    /// The contents of Extensions; empty if there are none.
    extensions: []const u8,

    pub fn parse(bytes: []const u8) Error!Certificate {
        if (bytes.len > max_size) return error.BadCertificate;
        var c = frame(bytes) catch return error.BadCertificate;
        c.parsed = Std.parse(.{ .buffer = bytes, .index = 0 }) catch return error.BadCertificate;
        return c;
    }

    fn frame(bytes: []const u8) der.Error!Certificate {
        var outer: der.Reader = .{ .rest = bytes };
        var cert = try outer.enter(der.sequence);
        try outer.finish();
        var tbs = try cert.enter(der.sequence);
        const algorithm = try cert.expect(der.sequence);
        _ = try cert.expect(der.bit_string);
        try cert.finish();

        _ = try tbs.optional(der.context(0));
        _ = try tbs.expect(der.integer);
        // RFC 5280 section 4.1.1.2: the two must be the same.
        if (!std.mem.eql(u8, algorithm, try tbs.expect(der.sequence))) return error.BadDer;
        _ = try tbs.expect(der.sequence); // issuer
        var validity = try tbs.enter(der.sequence);
        _ = try validity.any();
        _ = try validity.any();
        try validity.finish();
        const subject = try tbs.expect(der.sequence);
        var key = try tbs.enter(der.sequence);
        _ = try key.expect(der.sequence);
        _ = try key.expect(der.bit_string);
        try key.finish();
        for ([_]u8{ 0x81, 0x82 }) |t| _ = try tbs.optional(.{ .first = t, .number = t & 0x1f });
        var extensions: []const u8 = "";
        if (try tbs.optional(der.context(3))) |wrapped| {
            var w: der.Reader = .{ .rest = wrapped };
            extensions = try w.expect(der.sequence);
            try w.finish();
        }
        try tbs.finish();

        const c: Certificate = .{ .der = bytes, .parsed = undefined, .subject = subject, .extensions = extensions };
        var names: Attributes = .{ .names = .{ .rest = subject } };
        while (try names.next()) |_| {}
        // Each extension once (RFC 5280 section 4.2).
        var list: der.Reader = .{ .rest = extensions };
        var n: usize = 0;
        while (!list.done()) : (n += 1) {
            if (n == max_extensions) return error.BadDer;
            const e = try oneExtension(&list);
            var later = list;
            while (!later.done()) if (std.mem.eql(u8, (try oneExtension(&later)).id, e.id)) return error.BadDer;
        }
        return c;
    }

    const max_extensions = 32;
    const Named = struct { id: []const u8, extension: Extension };

    fn oneExtension(list: *der.Reader) der.Error!Named {
        var e = try list.enter(der.sequence);
        const id = try e.expect(der.oid);
        const critical = if (try e.optional(der.boolean)) |b| flag: {
            if (b.len != 1) return error.BadDer;
            break :flag b[0] != 0;
        } else false;
        const value = try e.expect(der.octet_string);
        try e.finish();
        return .{ .id = id, .extension = .{ .critical = critical, .value = value } };
    }

    /// `id` is the contents of the object identifier.
    pub fn extension(c: *const Certificate, id: []const u8) ?Extension {
        var list: der.Reader = .{ .rest = c.extensions };
        while (!list.done()) {
            const e = oneExtension(&list) catch return null;
            if (std.mem.eql(u8, e.id, id)) return e.extension;
        }
        return null;
    }

    /// The value of the one subject attribute with this identifier; null when there is none or
    /// more than one.
    pub fn subjectAttribute(c: *const Certificate, id: []const u8) ?[]const u8 {
        return attribute(c.subject, id);
    }

    pub fn isV3(c: *const Certificate) bool {
        return c.parsed.version == .v3;
    }

    /// Whether basicConstraints says it is a certificate authority.
    pub fn saysCa(c: *const Certificate) bool {
        return c.parsed.basic_constraints.ca;
    }

    pub fn publicKey(c: *const Certificate) Error!cose.PublicKey {
        const bytes = c.parsed.pubKey();
        switch (c.parsed.pub_key_algo) {
            .X9_62_id_ecPublicKey => |curve| switch (curve) {
                .X9_62_prime256v1 => return .{ .p256 = cose.P256.PublicKey.fromSec1(bytes) catch return error.BadCertificate },
                .secp384r1 => return .{ .p384 = cose.P384.PublicKey.fromSec1(bytes) catch return error.BadCertificate },
                .secp521r1 => return error.UnsupportedKey,
            },
            .curveEd25519 => {
                if (bytes.len != 32) return error.BadCertificate;
                return .{ .ed25519 = std.crypto.sign.Ed25519.PublicKey.fromBytes(bytes[0..32].*) catch return error.BadCertificate };
            },
            .rsaEncryption => {
                const parts = Std.rsa.PublicKey.parseDer(bytes) catch return error.BadCertificate;
                return cose.rsaKey(parts.modulus, parts.exponent) catch |e| switch (e) {
                    error.UnsupportedKey => error.UnsupportedKey,
                    else => error.BadCertificate,
                };
            },
            .rsassa_pss => return error.UnsupportedKey,
        }
    }
};

const Attribute = struct { id: []const u8, value: []const u8 };

/// Goes through the contents of a Name. A relative name may hold several attributes.
const Attributes = struct {
    names: der.Reader,
    one: der.Reader = .{ .rest = "" },

    fn next(a: *Attributes) der.Error!?Attribute {
        if (a.one.done()) {
            if (a.names.done()) return null;
            a.one = try a.names.enter(der.set);
        }
        var pair = try a.one.enter(der.sequence);
        const id = try pair.expect(der.oid);
        const value = (try pair.any()).body;
        try pair.finish();
        return .{ .id = id, .value = value };
    }
};

pub fn attribute(name: []const u8, id: []const u8) ?[]const u8 {
    var all: Attributes = .{ .names = .{ .rest = name } };
    var found: ?[]const u8 = null;
    while (all.next() catch return null) |a| {
        if (!std.mem.eql(u8, a.id, id)) continue;
        if (found != null) return null;
        found = a.value;
    }
    return found;
}

pub const max_chain = 8;

pub const PathError = error{
    /// The chain does not lead to an anchor.
    UntrustedCertificate,
    /// Not valid at the time given.
    CertificateExpired,
    /// One of the caller's anchors cannot be read.
    BadAnchor,
};

pub const PathOptions = struct {
    /// Seconds since 1970.
    now: i64,
    /// Accept certificates signed with SHA-1.
    sha1: bool = false,
};

/// Level 3 section 7.1 step 24: the first certificate is an anchor itself, or a path of
/// signatures leads from it, in the order given, to one. `anchors` are DER certificates.
/// Revocation is not looked at.
pub fn verifyPath(chain: []const Certificate, anchors: []const []const u8, options: PathOptions) PathError!void {
    // Certificates between the first one and the issuer at hand that are not self-issued
    // (RFC 5280 section 6.1.4 (l) and (m)).
    var between: u32 = 0;
    for (chain, 0..) |*c, i| {
        if (c.parsed.unknown_critical_extension) return error.UntrustedCertificate;
        if (options.now < 0 or options.now < c.parsed.validity.not_before or options.now > c.parsed.validity.not_after) return error.CertificateExpired;
        for (anchors) |bytes| if (std.mem.eql(u8, bytes, c.der)) return;
        if (i > 0 and !c.parsed.isSelfIssued()) between += 1;
        for (anchors) |bytes| {
            const anchor = Certificate.parse(bytes) catch return error.BadAnchor;
            if (issued(c, &anchor, between, options)) return;
        }
        if (i + 1 == chain.len or !issued(c, &chain[i + 1], between, options)) return error.UntrustedCertificate;
    }
    return error.UntrustedCertificate;
}

fn issued(c: *const Certificate, issuer: *const Certificate, between: u32, options: PathOptions) bool {
    // First, because reading the key is slow and the caller may have hundreds of anchors.
    if (!std.mem.eql(u8, c.parsed.issuer(), issuer.parsed.subject())) return false;
    if (issuer.parsed.basic_constraints.path_len) |max| if (between > max) return false;
    switch (c.parsed.signature_algorithm) {
        .sha1WithRSAEncryption => if (!options.sha1) return false,
        else => {},
    }
    // Refuses RSA keys below 2048 bits.
    _ = issuer.publicKey() catch return false;
    c.parsed.verify(issuer.parsed, options.now) catch return false;
    return true;
}
