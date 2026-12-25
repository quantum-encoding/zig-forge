//! Against answers from outside: RFC 9449, 9500 and 9773, and OpenSSL 4.1.1. How testdata/ was
//! made: tools/make_anchors.sh.

const std = @import("std");
const acme = @import("zig_acme");
const testing = std.testing;
const x509 = acme.x509;

const now_2026: i64 = 1_798_200_000; // 2026-12-25T12:00:00Z

fn rfcKey() !acme.KeyPair {
    return acme.keys.fromPem(testing.allocator, @embedFile("rfc9500-p256.sec1.txt"));
}

fn expectSigned(whole: []const u8, info: []const u8, key: acme.KeyPair) !void {
    var outer: acme.der.Reader = .{ .rest = whole };
    var r: acme.der.Reader = .{ .rest = try outer.expect(0x30) };
    try testing.expect(outer.done());
    try testing.expectEqualSlices(u8, info, (try r.any()).raw);
    _ = try r.expect(0x30);
    const bits = try r.expect(0x03);
    try testing.expect(r.done());
    const sig = try acme.jws.Ecdsa.Signature.fromDer(bits[1..]);
    try sig.verify(info, key.public_key);
}

/// What OpenSSL signed: the signature itself is random, all before it is not.
fn opensslInfo(whole: []const u8) ![]const u8 {
    var outer: acme.der.Reader = .{ .rest = whole };
    var r: acme.der.Reader = .{ .rest = try outer.expect(0x30) };
    return (try r.any()).raw;
}

test "thumbprint of RFC 9449's key" {
    // Section 4.1 has the key, section 6.1 the thumbprint.
    const url64 = std.base64.url_safe_no_pad.Decoder;
    var sec1: [65]u8 = undefined;
    sec1[0] = 4;
    try url64.decode(sec1[1..33], "l8tFrhx-34tV3hRICRDY9zCkDlpBhF42UQUfWVAWBFs");
    try url64.decode(sec1[33..65], "9VE4jf_Ok_o64zbTTlcuNJajHmt6v9TDVrU0CdvGRDA");
    const key = try acme.jws.Ecdsa.PublicKey.fromSec1(&sec1);
    try testing.expectEqualStrings("0ZcOCORZNYy-DWpqq30jZyJGHTN0d2HglBV3uiguA4I", &acme.jws.thumbprint(key));
}

test "private key file is OpenSSL's, byte for byte" {
    var key = try rfcKey();
    const pem = try acme.keys.toPem(testing.allocator, &key);
    defer testing.allocator.free(pem);
    try testing.expectEqualStrings(@embedFile("openssl-pkcs8.txt"), pem);
    const again = try acme.keys.fromPem(testing.allocator, pem);
    try testing.expectEqualSlices(u8, &key.secret_key.bytes, &again.secret_key.bytes);
}

test "certificate request is OpenSSL's" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const key = try rfcKey();
    const names = [_][]const u8{ "example.com", "www.example.com", "xn--bcher-kva.example" };
    const info = try opensslInfo(@embedFile("openssl-csr.der"));
    try testing.expectEqualSlices(u8, info, try x509.requestInfo(a, &key, &names));
    try expectSigned(try x509.request(a, &key, &names, @splat(1)), info, key);
}

test "tls-alpn-01 certificate is OpenSSL's" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const key = try rfcKey();
    const auth = "evaGxfADs6pSRb2LAv9IZf17Dt3juxGJ-PCt92wr-oA.example-thumbprint";
    const serial = "\x81\x02\x03\x04\x05\x06\x07\x08\x09\x0a\x0b\x0c\x0d\x0e\x0f\x10".*;
    const now = 1798070400 + 86400; // the file's notBefore, 2026-12-24T00:00:00Z, and a day
    const info = try opensslInfo(@embedFile("openssl-tls-alpn.der"));
    try testing.expectEqualSlices(u8, info, try x509.challengeInfo(a, &key, "example.org", auth, serial, now));
    try expectSigned(try x509.challengeCertificate(a, &key, "example.org", auth, serial, now, @splat(1)), info, key);
}

test "renewal identifier of RFC 9773's example" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var blocks = try acme.tls.credentials.PemIterator.init(@embedFile("rfc9773-example.txt"));
    const der = try (try blocks.next()).?.decode(a);
    const leaf = try x509.Leaf.walk(der);
    try testing.expectEqualStrings("aYhba4dGQEHhs3uEe6CuLN4ByNQ.AIdlQyE", (try leaf.renewalId(a)).?);
}

test "issued chain" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const key = try rfcKey();
    const names = [_][]const u8{ "example.com", "www.example.com" };
    const text = @embedFile("chain.txt");
    const chain = try x509.checkChain(a, text, key.public_key, &names, now_2026);
    try testing.expectEqualStrings(text, chain.pem);
    try testing.expectEqual(2, chain.certificates.len);
    try testing.expectEqual(1735689600, chain.leaf.not_before); // 2025-01-01
    try testing.expectEqual(4102444800, chain.leaf.not_after); // 2100-01-01
    // chain-leaf-openssl.txt has the key identifier as OpenSSL reads it.
    var hex: std.ArrayList(u8) = .empty;
    for (chain.leaf.authority_key_id, 0..) |b, i| try hex.print(a, "{s}{X:0>2}", .{ if (i == 0) "" else ":", b });
    try testing.expect(std.mem.indexOf(u8, @embedFile("chain-leaf-openssl.txt"), hex.items) != null);
    try testing.expectEqualSlices(u8, &.{ 0, 0xc0, 0xff, 0xee }, chain.leaf.serial);

    const other = acme.keys.generate(.{ .fillFn = counted });
    try testing.expectError(error.KeyMismatch, x509.checkChain(a, text, other.public_key, &names, now_2026));
    try testing.expectError(error.NameMissing, x509.checkChain(a, text, key.public_key, &.{ "example.com", "mail.example.com" }, now_2026));
    try testing.expectError(error.CertificateNotCurrent, x509.checkChain(a, text, key.public_key, &names, 1735689599));
    try testing.expectError(error.CertificateNotCurrent, x509.checkChain(a, text, key.public_key, &names, 4102444801));
    try testing.expectError(error.BadCertificate, x509.checkChain(a, @embedFile("chain-wrong-issuer.txt"), key.public_key, &names, now_2026));
    try testing.expectError(error.BadCertificate, x509.checkChain(a, "", key.public_key, &names, now_2026));
    // A private key among the certificates, or text around them, never reaches the file.
    try testing.expectError(error.BadCertificate, x509.checkChain(a, text ++ @embedFile("openssl-pkcs8.txt"), key.public_key, &names, now_2026));
    const around = try x509.checkChain(a, "hello\n" ++ text ++ "world", key.public_key, &names, now_2026);
    try testing.expectEqualStrings(text, around.pem);
    const one = text[0 .. std.mem.indexOf(u8, text, "-----END CERTIFICATE-----\n").? + 26];
    // A certificate that signed itself can follow itself: ten are the most.
    const self = @embedFile("self-signed.txt");
    const ten = try std.mem.concat(a, u8, &@as([10][]const u8, @splat(self)));
    try testing.expectEqual(10, (try x509.checkChain(a, ten, key.public_key, names[0..1], now_2026)).certificates.len);
    try testing.expectError(error.BadCertificate, x509.checkChain(a, try std.mem.concat(a, u8, &.{ ten, self }), key.public_key, names[0..1], now_2026));
    // A leaf alone has no link that would tell its time.
    _ = try x509.checkChain(a, one, key.public_key, &names, now_2026);
    try testing.expectError(error.CertificateNotCurrent, x509.checkChain(a, one, key.public_key, &names, 1735689599));
    try testing.expectError(error.CertificateNotCurrent, x509.checkChain(a, one, key.public_key, &names, 4102444801));
    // Good certificates under another label.
    const label = try std.mem.replaceOwned(u8, a, text, " CERTIFICATE-", " TRUSTED CERTIFICATE-");
    try testing.expectError(error.BadCertificate, x509.checkChain(a, label, key.public_key, &names, now_2026));
}

test "serial numbers: 20 octets and a zero, no more" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tlv = acme.der.tlv;
    const rest = try std.mem.concat(a, u8, &@as([5][]const u8, @splat(&.{ 0x30, 0 })));
    for ([_]usize{ 0, 1, 21, 22 }) |n| {
        const serial = try a.alloc(u8, n);
        @memset(serial, 1);
        const whole = try tlv(a, 0x30, &.{try tlv(a, 0x30, &.{ try tlv(a, 0x02, &.{serial}), rest })});
        if (n == 0 or n == 22) {
            try testing.expectError(error.BadDer, x509.Leaf.walk(whole));
        } else try testing.expectEqualSlices(u8, serial, (try x509.Leaf.walk(whole)).serial);
    }
}

fn counted(_: ?*anyopaque, out: []u8) void {
    for (out, 1..) |*b, i| b.* = @truncate(i);
}

test "damaged certificates" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var blocks = try acme.tls.credentials.PemIterator.init(@embedFile("chain.txt"));
    const der = try (try blocks.next()).?.decode(arena.allocator());
    var prng: std.Random.DefaultPrng = .init(0x3c60baf5);
    const r = prng.random();
    const buf = try arena.allocator().alloc(u8, der.len);
    var refused: usize = 0;
    const rounds: usize = if (@import("builtin").mode == .debug) 5_000 else 200_000;
    for (0..rounds) |_| {
        @memcpy(buf, der);
        for (0..r.intRangeAtMost(usize, 1, 4)) |_| buf[r.uintLessThan(usize, buf.len)] = r.int(u8);
        const len = if (r.boolean()) buf.len else r.uintAtMost(usize, buf.len);
        if (x509.Leaf.parse(buf[0..len])) |leaf| {
            try testing.expect(leaf.serial.len <= 21 and leaf.authority_key_id.len <= 64);
        } else |_| refused += 1;
    }
    try testing.expect(refused > rounds / 2);
}
