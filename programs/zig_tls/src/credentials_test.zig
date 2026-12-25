//! Loading published keys, and refusing everything else.

const std = @import("std");
const tls = @import("zig_tls");
const keys = @import("test_keys.zig");
const expect = std.testing.expect;
const expectError = std.testing.expectError;
const gpa = std.testing.allocator;

test "RFC 8410 section 10.3: the Ed25519 key, plain and with attributes" {
    // The last 32 bytes of the second form, which carries the public key.
    var want: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&want, "19bf44096984cdfe8541bac167dc3b96c85086aa30b6b6cb0c5c38ad703166e1");
    for ([_][]const u8{ keys.ed25519, keys.ed25519_v2 }) |pem| {
        const k = try tls.credentials.keyFromPem(gpa, pem);
        try std.testing.expectEqualSlices(u8, &want, &k.ed25519.public_key.bytes);
    }
}

test "RFC 9500 section 2.3: the P-256 key, as SEC1 and as PKCS#8" {
    // The public point, from the structure RFC 9500 prints.
    const x = [_]u8{ 0x42, 0x25, 0x48, 0xF8, 0x8F, 0xB7, 0x82, 0xFF, 0xB5, 0xEC, 0xA3, 0x74, 0x44, 0x52, 0xC7, 0x2A, 0x1E, 0x55, 0x8F, 0xBD, 0x6F, 0x73, 0xBE, 0x5E, 0x48, 0xE9, 0x32, 0x32, 0xCC, 0x45, 0xC5, 0xB1 };
    for ([_][]const u8{ keys.p256_sec1, keys.p256_pkcs8 }) |pem| {
        const k = try tls.credentials.keyFromPem(gpa, pem);
        try std.testing.expectEqualSlices(u8, &x, k.ecdsa_p256.public_key.toUncompressedSec1()[1..33]);
    }
}

test "keys this library does not sign with are named as such" {
    for ([_][]const u8{ keys.rsa, keys.p384_sec1, keys.ed25519_encrypted }) |pem| {
        try expectError(error.UnsupportedKey, tls.credentials.keyFromPem(gpa, pem));
    }
    try expectError(error.BadKeyPem, tls.credentials.keyFromPem(gpa, keys.p256_cert));
    try expectError(error.BadKeyPem, tls.credentials.keyFromPem(gpa, ""));
}

test "chain and key must belong together" {
    var c = try tls.Credential.fromPem(gpa, keys.p256_cert, keys.p256_sec1);
    c.deinit(gpa);
    try expectError(error.KeyMismatch, tls.Credential.fromPem(gpa, keys.p256_cert, keys.ed25519));
    try expectError(error.KeyMismatch, tls.Credential.fromPem(gpa, keys.ed25519_cert, keys.p256_pkcs8));
    // The same algorithm but another key: the last byte of the seed changed.
    const other = "-----BEGIN PRIVATE KEY-----\nMC4CAQAwBQYDK2VwBCIEINTuctv5E1hK1bbY8fdp+K06/nwoy/HU++CXqI9EdVhD\n-----END PRIVATE KEY-----\n";
    try expectError(error.KeyMismatch, tls.Credential.fromPem(gpa, keys.ed25519_cert, other));
    try expectError(error.BadCertificatePem, tls.Credential.fromPem(gpa, keys.ed25519, keys.ed25519));
    // Key and chain in one file, in either order, is common.
    var both = try tls.Credential.fromPem(gpa, keys.ed25519 ++ keys.ed25519_cert ++ keys.p256_cert, keys.ed25519 ++ keys.ed25519_cert);
    defer both.deinit(gpa);
    try std.testing.expectEqual(2, both.chain.len);
}

test "bounds on PEM, chains and signatures" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const C = tls.credentials;
    // Too long by spaces alone.
    const long = try a.alloc(u8, C.max_bundle_len + 1);
    @memset(long, ' ');
    @memcpy(long[0..keys.p256_cert.len], keys.p256_cert);
    var fits = try tls.Credential.fromPem(gpa, long[0..C.max_pem_len], keys.p256_pkcs8);
    fits.deinit(gpa);
    try expectError(error.BadCertificatePem, tls.Credential.fromPem(gpa, long[0 .. C.max_pem_len + 1], keys.p256_pkcs8));
    _ = try C.PemIterator.init(long[0..C.max_bundle_len]);
    try expectError(error.BadCertificatePem, C.PemIterator.init(long));
    @memset(long, ' ');
    @memcpy(long[0..keys.p256_pkcs8.len], keys.p256_pkcs8);
    _ = try C.keyFromPem(gpa, long[0..C.max_pem_len]);
    try expectError(error.BadKeyPem, C.keyFromPem(gpa, long[0 .. C.max_pem_len + 1]));

    var many: std.ArrayListUnmanaged(u8) = .empty;
    for (0..C.max_chain_len) |_| try many.appendSlice(a, keys.p256_cert);
    var c = try tls.Credential.fromPem(gpa, many.items, keys.p256_pkcs8);
    c.deinit(gpa);
    try many.appendSlice(a, keys.p256_cert);
    try expectError(error.ChainTooLong, tls.Credential.fromPem(gpa, many.items, keys.p256_pkcs8));

    for ([_][]const u8{
        "-----BEGIN PRIVATE\nKEY-----\n-----END PRIVATE\nKEY-----" ++ keys.ed25519,
        "-----BEGIN " ++ @as([65]u8, @splat('x')) ++ "-----\n-----END " ++ @as([65]u8, @splat('x')) ++ "-----" ++ keys.ed25519,
    }) |pem| try expectError(error.BadKeyPem, C.keyFromPem(gpa, pem));
    // No content; base64 that is not in fours.
    for ([_][]const u8{ "", "MC4CA\n" }) |body| {
        const block: C.PemBlock = .{ .label = "X", .body = body };
        try expectError(error.BadPem, block.decode(gpa));
    }

    const Signer = struct {
        fn sign(ctx: *anyopaque, _: []const u8, _: *[C.max_signature_len]u8) error{SigningFailed}!usize {
            return @as(*const usize, @ptrCast(@alignCast(ctx))).*;
        }
    };
    var out: [C.max_signature_len]u8 = undefined;
    for ([_]struct { usize, bool }{ .{ 0, false }, .{ 1, true }, .{ C.max_signature_len, true }, .{ C.max_signature_len + 1, false } }) |case| {
        var n = case[0];
        const k: tls.PrivateKey = .{ .external = .{ .ctx = @ptrCast(&n), .scheme = .ed25519, .signFn = Signer.sign } };
        if (case[1]) try std.testing.expectEqual(n, (try k.sign("", @splat(0), &out)).len) else try expectError(error.SigningFailed, k.sign("", @splat(0), &out));
    }
}

/// One DER element with a short length.
fn tlv(comptime tag: u8, comptime parts: []const []const u8) []const u8 {
    const whole = comptime whole: {
        var body: []const u8 = "";
        for (parts) |p| body = body ++ p;
        break :whole [_]u8{ tag, body.len } ++ body;
    };
    return whole;
}

test "keys with one thing wrong" {
    const C = tls.credentials;
    const v0 = "\x02\x01\x00";
    const v1 = "\x02\x01\x01";
    const v2 = "\x02\x01\x02";
    const nothing = "\x05\x00";
    const ed = "\x06\x03\x2b\x65\x70";
    const ec = "\x06\x07\x2a\x86\x48\xce\x3d\x02\x01";
    const p256 = "\x06\x08\x2a\x86\x48\xce\x3d\x03\x01\x07";
    const p384 = "\x06\x05\x2b\x81\x04\x00\x22";
    const seed = comptime tlv(4, &.{tlv(4, &.{&@as([32]u8, @splat(1))})});
    const scalar = comptime tlv(4, &.{&@as([32]u8, @splat(1))});
    const sec1 = comptime tlv(0x30, &.{ v1, scalar });
    const inner = comptime tlv(4, &.{sec1});
    // As they should be (RFC 8410 section 7, RFC 5915 section 3).
    _ = try C.keyFromPkcs8(tlv(0x30, &.{ v0, tlv(0x30, &.{ed}), seed }));
    _ = try C.keyFromPkcs8(tlv(0x30, &.{ v0, tlv(0x30, &.{ ec, p256 }), inner }));
    _ = try C.keyFromSec1(tlv(0x30, &.{ v1, scalar, tlv(0xa0, &.{p256}) }), false);
    _ = try C.keyFromSec1(sec1, true);
    for (comptime [_][]const u8{
        tlv(0x30, &.{ v2, tlv(0x30, &.{ed}), seed }),
        tlv(0x30, &.{ v0, tlv(0x30, &.{ ed, nothing }), seed }),
        tlv(0x30, &.{ v0, tlv(0x30, &.{ ec, p256, nothing }), inner }),
        tlv(0x30, &.{ v0, tlv(0x30, &.{ed}), seed }) ++ nothing,
    }) |der| try expectError(error.BadKey, C.keyFromPkcs8(der));
    try expectError(error.UnsupportedKey, C.keyFromPkcs8(tlv(0x30, &.{ v0, tlv(0x30, &.{ ec, p384 }), inner })));
    for (comptime [_][]const u8{
        sec1 ++ nothing,
        tlv(0x30, &.{ v2, scalar }),
        tlv(0x30, &.{ v1, tlv(4, &.{&@as([31]u8, @splat(1))}) }),
        tlv(0x30, &.{ v1, tlv(4, &.{&@as([33]u8, @splat(1))}) }),
        tlv(0x30, &.{ v1, tlv(4, &.{&@as([32]u8, @splat(0))}) }), // zero
        tlv(0x30, &.{ v1, tlv(4, &.{&@as([32]u8, @splat(0xff))}) }), // above the order
    }) |der| try expectError(error.BadKey, C.keyFromSec1(der, true));
    try expectError(error.BadKey, C.keyFromSec1(sec1, false)); // no curve named
}

test "names come from the certificate" {
    var c = try tls.Credential.fromPem(gpa, keys.p256_cert, keys.p256_pkcs8);
    defer c.deinit(gpa);
    try expect(c.answersFor("EC.example.test"));
    try expect(c.answersFor("a.wild.example.test"));
    try expect(!c.answersFor("a.b.wild.example.test"));
    try expect(!c.answersFor("example.test"));
}

/// Debug builds (tools/mutate.py) try every 16th position; `zig build test` tries them all.
const Optimize = std.builtin.OptimizeMode;
const stride = if (@import("builtin").mode == Optimize.Debug) 16 else 1;

test "damaged PEM and DER are errors, never crashes" {
    const pems = [_][]const u8{ keys.ed25519, keys.ed25519_v2, keys.p256_sec1, keys.p256_pkcs8, keys.p256_cert };
    for (pems) |pem| {
        for (0..pem.len / stride) |i| tryLoad(pem[0 .. i * stride]);
        for (0..pem.len / stride) |i| {
            const at = i * stride;
            const copy = try gpa.dupe(u8, pem);
            defer gpa.free(copy);
            for ([_]u8{ 'A', 0xff }) |b| {
                copy[at] = b;
                tryLoad(copy);
            }
        }
    }
    // DER directly, every single-bit change and every truncation.
    var der_buf: [256]u8 = undefined;
    const begin = "-----BEGIN PRIVATE KEY-----".len;
    const body = keys.p256_pkcs8[begin..std.mem.indexOf(u8, keys.p256_pkcs8, "-----END").?];
    const der = der_buf[0..try std.base64.standard.decoderWithIgnore("\n").decode(&der_buf, body)];
    try expect((try tls.credentials.keyFromPkcs8(der)) == .ecdsa_p256);
    for (0..der.len / stride) |i| {
        const at = i * stride;
        _ = tls.credentials.keyFromPkcs8(der[0..at]) catch {};
        for (0..8) |bit| {
            der[at] ^= @as(u8, 1) << @intCast(bit);
            _ = tls.credentials.keyFromPkcs8(der) catch {};
            der[at] ^= @as(u8, 1) << @intCast(bit);
        }
    }
}

fn tryLoad(pem: []const u8) void {
    if (tls.credentials.keyFromPem(gpa, pem)) |_| {} else |_| {}
    if (tls.Credential.fromPem(gpa, pem, keys.p256_pkcs8)) |ok| {
        var c = ok;
        c.deinit(gpa);
    } else |_| {}
}
