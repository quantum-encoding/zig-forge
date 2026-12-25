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
