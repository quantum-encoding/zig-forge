//! Attestation statement formats (WebAuthn Level 3 section 8): each verification procedure, in
//! the order of the specification. Whether the certificates are to be believed is decided
//! afterwards, in registration.zig.

const std = @import("std");
const cbor = @import("cbor.zig");
const cose = @import("cose.zig");
const der = @import("der.zig");
const tpm = @import("tpm.zig");
const x509 = @import("x509.zig");
const AuthenticatorData = @import("authenticator_data.zig").AuthenticatorData;
const Certificate = x509.Certificate;
const Sha256 = std.crypto.hash.sha2.Sha256;
const eql = std.mem.eql;

pub const Format = enum {
    none,
    packed_,
    tpm,
    android_key,
    fido_u2f,
    apple,

    const names = std.StaticStringMap(Format).initComptime(.{
        .{ "none", .none },         .{ "packed", .packed_ }, .{ "tpm", .tpm }, .{ "android-key", .android_key },
        .{ "fido-u2f", .fido_u2f }, .{ "apple", .apple },
    });

    pub fn from(identifier: []const u8) ?Format {
        return names.get(identifier);
    }
};

pub const Type = enum {
    none,
    /// Signed by the credential's own key.
    self,
    /// Basic or AttCA: only the authenticator's metadata can tell which.
    certified,
    /// Apple's.
    anonymization_ca,
};

/// The certificates of a statement, first the one that signed.
pub const TrustPath = struct {
    storage: [x509.max_chain]Certificate = undefined,
    len: usize = 0,

    pub fn certificates(p: *const TrustPath) []const Certificate {
        return p.storage[0..p.len];
    }
};

pub const Options = struct {
    /// Accept SHA-1 in "tpm" statements (algorithm RS1, names) and in certificate signatures.
    sha1: bool = false,
    /// Read "android-key" properties only from the list that secure hardware enforces.
    android_hardware_only: bool = true,
};

pub const Error = error{
    /// The statement does not have the form of its format.
    BadAttestationStatement,
    BadAttestationSignature,
    /// The certificate lacks what its format demands.
    BadAttestationCertificate,
    /// The statement is about another credential or another ceremony.
    AttestationMismatch,
    UnsupportedAttestation,
};

pub const Input = struct {
    statement: cbor.Map,
    data: *const AuthenticatorData,
    key: *const cose.Key,
    client_data_hash: *const [32]u8,
    options: Options,
};

/// Fills `path` for the formats that have certificates.
pub fn verify(format: Format, in: Input, path: *TrustPath) Error!Type {
    path.len = 0;
    return switch (format) {
        .none => if (in.statement.count() == 0) .none else error.BadAttestationStatement,
        .packed_ => verifyPacked(in, path),
        .tpm => verifyTpm(in, path),
        .android_key => verifyAndroidKey(in, path),
        .fido_u2f => verifyU2f(in, path),
        .apple => verifyApple(in, path),
    };
}

fn algorithmOf(in: Input) Error!cose.Algorithm {
    return cose.Algorithm.from(in.statement.get("alg") orelse return error.BadAttestationStatement) orelse error.BadAttestationStatement;
}

fn bytesOf(in: Input, name: []const u8) Error![]const u8 {
    return (in.statement.get(name) orelse return error.BadAttestationStatement).bytes() orelse error.BadAttestationStatement;
}

fn certificatesOf(in: Input, path: *TrustPath) Error!*const Certificate {
    var list = (in.statement.get("x5c") orelse return error.BadAttestationStatement).array() orelse return error.BadAttestationStatement;
    while (list.next()) |item| {
        if (path.len == path.storage.len) return error.BadAttestationStatement;
        path.storage[path.len] = Certificate.parse(item.bytes() orelse return error.BadAttestationStatement) catch |e| switch (e) {
            error.BadCertificate => return error.BadAttestationCertificate,
            error.UnsupportedKey => return error.UnsupportedAttestation,
        };
        path.len += 1;
    }
    if (path.len == 0) return error.BadAttestationStatement;
    return &path.storage[0];
}

fn publicKeyOf(c: *const Certificate) Error!cose.PublicKey {
    return c.publicKey() catch |e| switch (e) {
        error.BadCertificate => error.BadAttestationCertificate,
        error.UnsupportedKey => error.UnsupportedAttestation,
    };
}

fn checkSignature(key: cose.PublicKey, algorithm: cose.Algorithm, signature: []const u8, parts: []const []const u8) Error!void {
    key.verify(algorithm, signature, parts) catch |e| return switch (e) {
        error.BadSignature => error.BadAttestationSignature,
        error.UnsupportedAlgorithm, error.UnsupportedKey => error.UnsupportedAttestation,
    };
}

/// id-fido-gen-ce-aaguid.
const aaguid_extension = "\x2b\x06\x01\x04\x01\x82\xe5\x1c\x01\x01\x04";

/// If the certificate names an authenticator model, it is the one in the data.
fn checkAaguid(c: *const Certificate, data: *const AuthenticatorData) Error!void {
    const extension = c.extension(aaguid_extension) orelse return;
    var r: der.Reader = .{ .rest = extension.value };
    const aaguid = r.expect(der.octet_string) catch return error.BadAttestationCertificate;
    if (!r.done() or aaguid.len != 16) return error.BadAttestationCertificate;
    if (!eql(u8, aaguid, &data.attested.?.aaguid)) return error.AttestationMismatch;
}

/// Section 8.2.
fn verifyPacked(in: Input, path: *TrustPath) Error!Type {
    const algorithm = try algorithmOf(in);
    const signature = try bytesOf(in, "sig");
    const signed: []const []const u8 = &.{ in.data.raw, in.client_data_hash };
    if (in.statement.get("x5c") == null) {
        // ECDAA was removed after Level 1.
        if (in.statement.get("ecdaaKeyId") != null) return error.UnsupportedAttestation;
        if (algorithm != in.key.algorithm) return error.AttestationMismatch;
        try checkSignature(in.key.public, algorithm, signature, signed);
        return .self;
    }
    const c = try certificatesOf(in, path);
    try checkSignature(try publicKeyOf(c), algorithm, signature, signed);
    // Section 8.2.1.
    const country = c.subjectAttribute("\x55\x04\x06") orelse return error.BadAttestationCertificate;
    const organization = c.subjectAttribute("\x55\x04\x0a") orelse return error.BadAttestationCertificate;
    const unit = c.subjectAttribute("\x55\x04\x0b") orelse return error.BadAttestationCertificate;
    const name = c.subjectAttribute("\x55\x04\x03") orelse return error.BadAttestationCertificate;
    if (!c.isV3() or c.saysCa() or country.len != 2 or organization.len == 0 or name.len == 0 or
        !eql(u8, unit, "Authenticator Attestation")) return error.BadAttestationCertificate;
    if (c.extension(aaguid_extension)) |e| if (e.critical) return error.BadAttestationCertificate;
    try checkAaguid(c, in.data);
    return .certified;
}

/// Section 8.3.
fn verifyTpm(in: Input, path: *TrustPath) Error!Type {
    const version = (in.statement.get("ver") orelse return error.BadAttestationStatement).text() orelse return error.BadAttestationStatement;
    if (!eql(u8, version, "2.0")) return error.UnsupportedAttestation;
    const algorithm = try algorithmOf(in);
    const signature = try bytesOf(in, "sig");
    const cert_info = try bytesOf(in, "certInfo");
    const public = tpm.Public.parse(try bytesOf(in, "pubArea")) catch return error.BadAttestationStatement;
    if (!public.matches(in.key.public)) return error.AttestationMismatch;

    const c = try certificatesOf(in, path);
    try checkAikCertificate(c);
    try checkAaguid(c, in.data);
    if (algorithm == .rs1 and !in.options.sha1) return error.UnsupportedAttestation;
    try checkSignature(try publicKeyOf(c), algorithm, signature, &.{cert_info});

    const info = tpm.Certify.parse(cert_info) catch return error.BadAttestationStatement;
    const sha2 = std.crypto.hash.sha2;
    const bound = switch (algorithm) {
        .es256, .esp256, .rs256, .ps256, .es256k => boundTo(Sha256, info, in),
        .es384, .esp384, .rs384, .ps384 => boundTo(sha2.Sha384, info, in),
        .rs512, .ps512 => boundTo(sha2.Sha512, info, in),
        .rs1 => boundTo(std.crypto.hash.Sha1, info, in),
        else => return error.UnsupportedAttestation,
    };
    if (!bound or !public.hasName(info.name, in.options.sha1)) return error.AttestationMismatch;
    return .certified;
}

fn boundTo(comptime Hash: type, info: tpm.Certify, in: Input) bool {
    var h: Hash = .init(.{});
    h.update(in.data.raw);
    h.update(in.client_data_hash);
    return eql(u8, &h.finalResult(), info.extra_data);
}

/// Section 8.3.1.
fn checkAikCertificate(c: *const Certificate) Error!void {
    const bad = error.BadAttestationCertificate;
    if (!c.isV3() or c.saysCa() or c.subject.len != 0) return bad;
    if (c.extension("\x55\x1d\x13") == null) return bad;
    const usage = c.extension("\x55\x1d\x25") orelse return bad;
    if (!(listsPurpose(usage.value, "\x67\x81\x05\x08\x03") catch return bad)) return bad;
    const names = c.extension("\x55\x1d\x11") orelse return bad;
    // RFC 5280 section 4.1.2.6: critical when the subject is empty. Certificates in use do not
    // all keep to it, and nothing here depends on it.
    const device = (directoryName(names.value) catch return bad) orelse return bad;
    // TPM manufacturer, model and version, each "id:" and hexadecimal digits for the first.
    const manufacturer = x509.attribute(device, "\x67\x81\x05\x02\x01") orelse return bad;
    if (manufacturer.len != 11 or !eql(u8, manufacturer[0..3], "id:")) return bad;
    for (manufacturer[3..]) |ch| if (!std.ascii.isHex(ch)) return bad;
    if (x509.attribute(device, "\x67\x81\x05\x02\x02") == null or x509.attribute(device, "\x67\x81\x05\x02\x03") == null) return bad;
}

fn listsPurpose(value: []const u8, id: []const u8) der.Error!bool {
    var outer: der.Reader = .{ .rest = value };
    var list = try outer.enter(der.sequence);
    try outer.finish();
    var found = false;
    while (!list.done()) if (eql(u8, try list.expect(der.oid), id)) {
        found = true;
    };
    return found;
}

/// The one directoryName, [4], among GeneralNames.
fn directoryName(value: []const u8) der.Error!?[]const u8 {
    var outer: der.Reader = .{ .rest = value };
    var list = try outer.enter(der.sequence);
    try outer.finish();
    var found: ?[]const u8 = null;
    while (!list.done()) {
        const e = try list.any();
        if (!e.tag.eql(der.context(4))) continue;
        if (found != null) return error.BadDer;
        var name: der.Reader = .{ .rest = e.body };
        found = try name.expect(der.sequence);
        try name.finish();
    }
    return found;
}

/// Section 8.4.
fn verifyAndroidKey(in: Input, path: *TrustPath) Error!Type {
    const algorithm = try algorithmOf(in);
    const signature = try bytesOf(in, "sig");
    const c = try certificatesOf(in, path);
    const key = try publicKeyOf(c);
    try checkSignature(key, algorithm, signature, &.{ in.data.raw, in.client_data_hash });
    if (!key.eql(in.key.public)) return error.AttestationMismatch;

    const extension = c.extension("\x2b\x06\x01\x04\x01\xd6\x79\x02\x01\x11") orelse return error.BadAttestationCertificate;
    const description = KeyDescription.parse(extension.value) catch return error.BadAttestationCertificate;
    if (!eql(u8, description.challenge, in.client_data_hash)) return error.AttestationMismatch;
    const software = description.software;
    const hardware = description.hardware;
    if (software.all_applications or hardware.all_applications) return error.AttestationMismatch;
    // KM_ORIGIN_GENERATED and KM_PURPOSE_SIGN. What either list says must be so; it must be said
    // by secure hardware, unless the caller settles for less.
    for ([_]KeyDescription.List{ hardware, software }) |list| {
        if (list.origin) |o| if (o != 0) return error.AttestationMismatch;
        if (list.purpose) |p| if (p != .only_sign) return error.AttestationMismatch;
    }
    const either = !in.options.android_hardware_only;
    if (hardware.origin == null and !(either and software.origin != null)) return error.AttestationMismatch;
    if (hardware.purpose == null and !(either and software.purpose != null)) return error.AttestationMismatch;
    return .certified;
}

/// The key attestation extension of Android's documentation.
const KeyDescription = struct {
    challenge: []const u8,
    software: List,
    hardware: List,

    const List = struct {
        all_applications: bool = false,
        purpose: ?enum { only_sign, other } = null,
        origin: ?u32 = null,
    };

    fn parse(value: []const u8) der.Error!KeyDescription {
        var outer: der.Reader = .{ .rest = value };
        var r = try outer.enter(der.sequence);
        try outer.finish();
        _ = try r.expect(der.integer); // attestationVersion
        _ = try r.expect(der.enumerated); // attestationSecurityLevel
        _ = try r.expect(der.integer); // keymasterVersion
        _ = try r.expect(der.enumerated); // keymasterSecurityLevel
        const challenge = try r.expect(der.octet_string);
        _ = try r.expect(der.octet_string); // uniqueId
        const software = try readList(try r.expect(der.sequence));
        const hardware = try readList(try r.expect(der.sequence));
        return .{ .challenge = challenge, .software = software, .hardware = hardware };
    }

    fn readList(body: []const u8) der.Error!List {
        var r: der.Reader = .{ .rest = body };
        var list: List = .{};
        while (!r.done()) {
            const e = try r.any();
            var inner: der.Reader = .{ .rest = e.body };
            if (e.tag.eql(der.context(1))) {
                if (list.purpose != null) return error.BadDer;
                var purposes = try inner.enter(der.set);
                try inner.finish();
                list.purpose = if (try der.small(try purposes.expect(der.integer)) == 2 and purposes.done()) .only_sign else .other;
            } else if (e.tag.number == 600) {
                list.all_applications = true;
            } else if (e.tag.eql(der.context(702))) {
                if (list.origin != null) return error.BadDer;
                list.origin = try der.small(try inner.expect(der.integer));
                try inner.finish();
            }
        }
        return list;
    }
};

/// Section 8.6.
fn verifyU2f(in: Input, path: *TrustPath) Error!Type {
    const signature = try bytesOf(in, "sig");
    const c = try certificatesOf(in, path);
    if (path.len != 1) return error.BadAttestationStatement;
    const key = try publicKeyOf(c);
    if (key != .p256) return error.BadAttestationCertificate;
    if (in.key.public != .p256) return error.AttestationMismatch;
    const point = in.key.public.p256.toUncompressedSec1();
    try checkSignature(key, .es256, signature, &.{
        &.{0}, in.data.rp_id_hash, in.client_data_hash, in.data.attested.?.credential_id, &point,
    });
    return .certified;
}

/// Section 8.8.
fn verifyApple(in: Input, path: *TrustPath) Error!Type {
    const c = try certificatesOf(in, path);
    var h: Sha256 = .init(.{});
    h.update(in.data.raw);
    h.update(in.client_data_hash);
    const extension = c.extension("\x2a\x86\x48\x86\xf7\x63\x64\x08\x02") orelse return error.BadAttestationCertificate;
    const nonce = appleNonce(extension.value) catch return error.BadAttestationCertificate;
    if (!eql(u8, nonce, &h.finalResult())) return error.AttestationMismatch;
    if (!(try publicKeyOf(c)).eql(in.key.public)) return error.AttestationMismatch;
    return .anonymization_ca;
}

/// SEQUENCE { [1] { OCTET STRING } }
fn appleNonce(value: []const u8) der.Error![]const u8 {
    var outer: der.Reader = .{ .rest = value };
    var list = try outer.enter(der.sequence);
    try outer.finish();
    var wrapped = try list.enter(der.context(1));
    try list.finish();
    const nonce = try wrapped.expect(der.octet_string);
    try wrapped.finish();
    return nonce;
}
