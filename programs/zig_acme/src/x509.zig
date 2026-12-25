//! Certificate requests (RFC 2986), the tls-alpn-01 certificate (RFC 8737), and the few fields
//! of an issued certificate that renewal and the final checks need.

const std = @import("std");
const der = @import("der.zig");
const keys = @import("keys.zig");
const jws = @import("jws.zig");
const names_mod = @import("names.zig");
const limits = @import("limits.zig");
const Allocator = std.mem.Allocator;
const KeyPair = jws.KeyPair;
const t = der.tag;

pub const SignError = error{ OutOfMemory, SigningFailed };

const oid = struct {
    const ecdsa_sha256 = "\x06\x08\x2a\x86\x48\xce\x3d\x04\x03\x02";
    const extension_request = "\x06\x09\x2a\x86\x48\x86\xf7\x0d\x01\x09\x0e";
    const subject_alt_name = "\x06\x03\x55\x1d\x11";
    /// id-pe-acmeIdentifier, 1.3.6.1.5.5.7.1.31
    const acme_identifier = "\x06\x08\x2b\x06\x01\x05\x05\x07\x01\x1f";
    const authority_key_identifier = "\x55\x1d\x23";
};

fn publicKeyInfo(a: Allocator, key: *const KeyPair) ![]u8 {
    return der.tlv(a, t.sequence, &.{
        keys.p256_algorithm,
        try der.tlv(a, t.bit_string, &.{ &.{0}, &key.public_key.toUncompressedSec1() }),
    });
}

/// Extension { subjectAltName, dNSName… }, not critical.
fn subjectAltName(a: Allocator, names: []const []const u8) ![]u8 {
    const list = try a.alloc([]const u8, names.len);
    for (names, list) |n, *out| out.* = try der.tlv(a, 0x82, &.{n});
    return der.tlv(a, t.sequence, &.{
        oid.subject_alt_name,
        try der.tlv(a, t.octet_string, &.{try der.tlv(a, t.sequence, list)}),
    });
}

fn signed(a: Allocator, key: *const KeyPair, body: []const u8, noise: [32]u8) SignError![]u8 {
    const signature = key.sign(body, noise) catch return error.SigningFailed;
    var buf: [jws.Ecdsa.Signature.der_encoded_length_max]u8 = undefined;
    return der.tlv(a, t.sequence, &.{
        body,
        try der.tlv(a, t.sequence, &.{oid.ecdsa_sha256}),
        try der.tlv(a, t.bit_string, &.{ &.{0}, signature.toDer(&buf) }),
    });
}

/// The part of a request that is signed. The subject is empty: the names are all in the
/// subjectAltName extension.
pub fn requestInfo(a: Allocator, key: *const KeyPair, names: []const []const u8) Allocator.Error![]u8 {
    return der.tlv(a, t.sequence, &.{
        &.{ t.integer, 1, 0 },
        &.{ t.sequence, 0 },
        try publicKeyInfo(a, key),
        try der.tlv(a, 0xa0, &.{try der.tlv(a, t.sequence, &.{
            oid.extension_request,
            try der.tlv(a, t.set, &.{try der.tlv(a, t.sequence, &.{try subjectAltName(a, names)})}),
        })}),
    });
}

pub fn request(a: Allocator, key: *const KeyPair, names: []const []const u8, noise: [32]u8) SignError![]u8 {
    return signed(a, key, try requestInfo(a, key, names), noise);
}

/// The signed part of the certificate a tls-alpn-01 check wants to see (RFC 8737 section 3):
/// for `name` alone, with the hash of the key authorization in a critical extension.
pub fn challengeInfo(a: Allocator, key: *const KeyPair, name: []const u8, key_authorization: []const u8, serial: [16]u8, now: i64) Allocator.Error![]u8 {
    var hash: [34]u8 = undefined;
    hash[0..2].* = .{ t.octet_string, 32 };
    std.crypto.hash.sha2.Sha256.hash(key_authorization, hash[2..], .{});
    const subject = try der.tlv(a, t.sequence, &.{try der.tlv(a, t.set, &.{try der.tlv(a, t.sequence, &.{
        "\x06\x03\x55\x04\x03", try der.tlv(a, t.utf8_string, &.{"ACME challenge"}),
    })})});
    const day = 24 * 60 * 60;
    return der.tlv(a, t.sequence, &.{
        &.{ 0xa0, 3, t.integer, 1, 2 }, // version 3
        try der.unsigned(a, &serial),
        try der.tlv(a, t.sequence, &.{oid.ecdsa_sha256}),
        subject,
        try der.tlv(a, t.sequence, &.{ &time(now -| day), &time(now +| 7 * day) }),
        subject,
        try publicKeyInfo(a, key),
        try der.tlv(a, 0xa3, &.{try der.tlv(a, t.sequence, &.{
            try subjectAltName(a, &.{name}),
            try der.tlv(a, t.sequence, &.{ oid.acme_identifier, &.{ t.boolean, 1, 0xff }, try der.tlv(a, t.octet_string, &.{&hash}) }),
        })}),
    });
}

pub fn challengeCertificate(a: Allocator, key: *const KeyPair, name: []const u8, key_authorization: []const u8, serial: [16]u8, now: i64, noise: [32]u8) SignError![]u8 {
    return signed(a, key, try challengeInfo(a, key, name, key_authorization, serial, now), noise);
}

/// UTCTime, for 1970 to 2049 (RFC 5280 section 4.1.2.5.1); times outside are moved to its ends.
fn time(unix: i64) [15]u8 {
    const secs: u64 = @intCast(std.math.clamp(unix, 0, 2524607999));
    const es: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    const parts = [6]u16{
        yd.year % 100, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    };
    var out: [15]u8 = undefined;
    out[0..2].* = .{ 0x17, 13 };
    for (parts, 0..) |v, i| out[2 + 2 * i ..][0..2].* = std.fmt.digits2(@truncate(v));
    out[14] = 'Z';
    return out;
}

pub const Leaf = struct {
    /// The INTEGER's contents, with the zero byte in front if it has one.
    serial: []const u8,
    /// Empty when the certificate has none.
    authority_key_id: []const u8,
    not_before: i64,
    not_after: i64,

    pub const Error = error{BadCertificate};

    /// `bytes` is one DER certificate; the result points into it.
    pub fn parse(bytes: []const u8) Error!Leaf {
        const parsed = std.crypto.Certificate.parse(.{ .buffer = bytes, .index = 0 }) catch return error.BadCertificate;
        var leaf = walk(bytes) catch return error.BadCertificate;
        leaf.not_before = std.math.cast(i64, parsed.validity.not_before) orelse return error.BadCertificate;
        leaf.not_after = std.math.cast(i64, parsed.validity.not_after) orelse return error.BadCertificate;
        if (leaf.not_after < leaf.not_before) return error.BadCertificate;
        return leaf;
    }

    /// Serial and authorityKeyIdentifier, which std's parser does not keep.
    pub fn walk(bytes: []const u8) der.Error!Leaf {
        var outer: der.Reader = .{ .rest = bytes };
        var cert: der.Reader = .{ .rest = try outer.expect(t.sequence) };
        if (!outer.done()) return error.BadDer;
        var tbs: der.Reader = .{ .rest = try cert.expect(t.sequence) };
        _ = try tbs.optional(0xa0);
        const serial = try tbs.expect(t.integer);
        // RFC 5280 section 4.1.2.2 allows 20 octets; a leading zero may make it 21.
        if (serial.len == 0 or serial.len > 21) return error.BadDer;
        var leaf: Leaf = .{ .serial = serial, .authority_key_id = "", .not_before = 0, .not_after = 0 };
        for (0..5) |_| _ = try tbs.expect(t.sequence); // algorithm, issuer, validity, subject, key
        while (!tbs.done()) {
            const e = try tbs.any();
            if (e.tag != 0xa3) continue;
            var wrapper: der.Reader = .{ .rest = e.body };
            var list: der.Reader = .{ .rest = try wrapper.expect(t.sequence) };
            while (!list.done()) {
                var ext: der.Reader = .{ .rest = try list.expect(t.sequence) };
                if (!std.mem.eql(u8, try ext.expect(t.oid), oid.authority_key_identifier)) continue;
                _ = try ext.optional(t.boolean);
                var value: der.Reader = .{ .rest = try ext.expect(t.octet_string) };
                var aki: der.Reader = .{ .rest = try value.expect(t.sequence) };
                leaf.authority_key_id = try aki.optional(0x80) orelse "";
                if (leaf.authority_key_id.len > 64) return error.BadDer;
            }
        }
        return leaf;
    }

    /// RFC 9773 section 4.1. Null without an authority key identifier: such a certificate has
    /// no renewal information.
    pub fn renewalId(leaf: *const Leaf, a: Allocator) Allocator.Error!?[]const u8 {
        if (leaf.authority_key_id.len == 0) return null;
        return try std.mem.concat(a, u8, &.{ try jws.base64url(a, leaf.authority_key_id), ".", try jws.base64url(a, leaf.serial) });
    }
};

/// A chain as the server sent it, checked and written again, so that nothing else in the
/// server's answer reaches a file.
pub const Chain = struct {
    /// DER, leaf first.
    certificates: []const []const u8,
    pem: []const u8,
    leaf: Leaf,
};

pub const ChainError = error{
    OutOfMemory,
    BadCertificate,
    /// The certificate is for another key.
    KeyMismatch,
    /// The certificate lacks a name that was asked for.
    NameMissing,
    /// Not valid now, by this machine's clock.
    CertificateNotCurrent,
};

/// RFC 8555 section 7.4.2: only certificates, the leaf first, for our key and our names, and
/// each signed by the next.
pub fn checkChain(a: Allocator, text: []const u8, public_key: jws.Ecdsa.PublicKey, names: []const []const u8, now: i64) ChainError!Chain {
    const credentials = @import("zig_tls").credentials;
    if (text.len > limits.max_chain_pem) return error.BadCertificate;
    var list: std.ArrayList([]const u8) = .empty;
    var out: std.ArrayList(u8) = .empty;
    var blocks = credentials.PemIterator.init(text) catch return error.BadCertificate;
    while (blocks.next() catch return error.BadCertificate) |b| {
        if (!std.mem.eql(u8, b.label, "CERTIFICATE") or list.items.len == limits.max_chain_len) return error.BadCertificate;
        const bytes = b.decode(a) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.BadCertificate;
        try list.append(a, bytes);
        try out.appendSlice(a, try keys.pem(a, "CERTIFICATE", bytes));
    }
    if (list.items.len == 0) return error.BadCertificate;
    var below: ?std.crypto.Certificate.Parsed = null;
    for (list.items) |bytes| {
        const cert = std.crypto.Certificate.parse(.{ .buffer = bytes, .index = 0 }) catch return error.BadCertificate;
        if (below) |b| {
            b.verify(cert, now) catch |e| return switch (e) {
                error.CertificateExpired, error.CertificateNotYetValid => error.CertificateNotCurrent,
                else => error.BadCertificate,
            };
        } else {
            if (cert.pub_key_algo != .X9_62_id_ecPublicKey) return error.KeyMismatch;
            if (!std.mem.eql(u8, cert.pubKey(), &public_key.toUncompressedSec1())) return error.KeyMismatch;
            for (names) |n| cert.verifyHostName(n) catch return error.NameMissing;
        }
        below = cert;
    }
    const leaf = try Leaf.parse(list.items[0]);
    if (now < leaf.not_before or now > leaf.not_after) return error.CertificateNotCurrent;
    return .{ .certificates = list.items, .pem = out.items, .leaf = leaf };
}

test time {
    try std.testing.expectEqualStrings("\x17\x0d991231235959Z", &time(946684799)); // 1999-12-31T23:59:59Z
    try std.testing.expectEqualStrings("\x17\x0d240229120000Z", &time(1709208000));
}
