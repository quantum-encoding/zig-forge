const std = @import("std");
const gcp = @import("gcp-auth");
const rsa = gcp.rsa;
const jwt = gcp.jwt;

// ============================================================================
// Test key — 2048-bit RSA (PKCS#8 PEM) — NOT for production use.
// Generated with: openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048
// ============================================================================

const test_pem_2048 =
    "-----BEGIN PRIVATE KEY-----\n" ++
    "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQCnUz7BuRTCm/VA\n" ++
    "IWa+KiDGcVe7jGM3f2OF8r9MkLOnmBI3eGSp8pkAnebeIdCgM8zSTwCirTbKcnLD\n" ++
    "MY1X+UzOA/KZi5k80X09uoX3Hpw31aHEEDIAZlhSNuwpR2TEGGKc5YPvtSjRHcFk\n" ++
    "a12zlyWboEUeTwi6SOSYP0hzvsH/FKhFuJfEPTFK3SbpwsDEYMPqD0fmAF06Gcc0\n" ++
    "Pe8CcGF2R8cG44zTNu2633E+nGNipcUdMT+HLv/6nWOttCDIFuBdrmcidf/Sqp9O\n" ++
    "JEnWRMxg0gFJ3phj4yjDSlvC/0yh1MtPTq+wbdvYzp8h924QR8tNgBuNTn6p4RoI\n" ++
    "bivs/RUlAgMBAAECggEAAmmHJFLoPoP9HPKMPOv7jsLpEVX0PbKlYh14waG1txIC\n" ++
    "lTidx/EAB7hxICbQmo+wcLvSApcREnkAIeT/DMLegvWOhfHEJ8HNp07hzMv9oY3p\n" ++
    "jvSVmSu/KBWovsDnoETfumAPYScDVWNlaBs6JKgpJock8xPM6d3mrT0KDj80iF/r\n" ++
    "sYgFH9GEx1Y6mYDTg1OUFfD3YeXzdNhyVbXqvFhX+bEyyIDT1oxXh8kmXvgMId4d\n" ++
    "Z/LVqh72dePcGFPEJIM4vpwLTpo1Tkdy7Tt4KfWv6Ym12xUDoxbl2kkjxko+yaj7\n" ++
    "UiKWAyRZev4NYUROT8ltBnGErUcWBGGCkTOmw5ZVEwKBgQDZjQ54E4Tip5AF1zZd\n" ++
    "9YqWiRHStenJXTahPwrOpmMAzFJD2XEaDdcl/qLRP7aUELKddRbLWGM8MHW+R2tz\n" ++
    "i1U8bD//R7JgCS5klpDLnwAD+U2OBn759z84vESH7s3zFDf15OS/oN5vn1wLgaz/\n" ++
    "cQy74uZ/R9whZEWLvs2qlxbJrwKBgQDE5cGSgeBn5kQ4+LE1PXrCarBrLndjq5N6\n" ++
    "zog4kw7sIaseQzwhH5O/Pf/OVo/pvl8A55PDoESu469nnj6PNBrcxAtn4rG+D5mB\n" ++
    "6uK1+zQ69qYZ4WlCxyjW3f+k2VFgyeFX7PsSMsTWqJVgQ6fzDYuezJFy/PiyM66P\n" ++
    "cZGru/0HawKBgBRnsZq7ofQsaUrS88t+U2BpPN25qFL1xkD7i8T0QEb74x9wDra1\n" ++
    "458xsg3UXwimREqWh+vMv4oOtYyCYGa3A+il8p68F9QAKHTQ1oXyxOqagJa4r0I8\n" ++
    "2ZY1umvRj0mkdNdAf+Alc5eep+CAajyPWvVog9weXlxXblp8LAg7Ia0LAoGAejAS\n" ++
    "hjau6gtNvwUmA2IZsli/DmSRlnq9VPKiOmmYUxU5udgDkpKj/4QcIRI60NVg45DS\n" ++
    "dA4bUWTeTzE2pWuyV9oZMejOYKIRozv+YOx5JzY1Mc5eoiAxydWOdeCeza+6dfQM\n" ++
    "guiampOXz1ts+DopsOxGPtOaCgxkgYP64FYS2e0CgYEApKvLy2OYdYtsyDrhaWdk\n" ++
    "vhBolaCawG8CFsG28VEC0l95Z4EKVeSxADAnYLKYWded4Ah8aZIC1kUfdzOGgUv0\n" ++
    "Zei66t7KvwqtByUK6/vBDYt61+XqBTqe94K2W99uZaUMrO2CjEZh41kvnfQVkGHC\n" ++
    "gQwdvS+8u/LVZuVweMwVXTM=\n" ++
    "-----END PRIVATE KEY-----\n";

// 512-bit key for weak-key rejection test
const test_pem_512 =
    "-----BEGIN PRIVATE KEY-----\n" ++
    "MIIBUwIBADANBgkqhkiG9w0BAQEFAASCAT0wggE5AgEAAkEAuJ53eeivJJ7a21Ju\n" ++
    "8Zj8BdGR/g0Q3GakWDg6DXcmR+7lFopfTWV/mWuUdMkChlwjGF9PM2ywiX9RizZh\n" ++
    "8Qq3YwIDAQABAkBogMLujei+GPGXnmTQeyGFhahXHzxBFhTHHyS1RJG1uyvaxEvc\n" ++
    "ddWYuSIXO7yKjo6x/8Ilg8byIA9ZsHvOwQIBAiEA84l4Hka1A/hzGvc/tZ7CVE1H\n" ++
    "VnXyrWK1S4q/h32iqQECIQDCER/fNWVzKFpX6I445ay/sofMbZRQqYvGUpzk52dc\n" ++
    "YwIgEh9/xdkDLXl2r2II5q4azgU2MtPyLD71ONrpZ97MlQECIFJY895CCR9ZUySU\n" ++
    "QK0yACCDwA3lvZaQqwfnjD2xV3GjAiAbEKLL0pR8horQJrNxzQcxsnr7PeUf1sBq\n" ++
    "cdH+B451Rw==\n" ++
    "-----END PRIVATE KEY-----\n";

// ============================================================================
// PEM / DER parsing
// ============================================================================

test "parse 2048-bit PEM private key" {
    var key = try rsa.parsePrivateKeyPem(std.testing.allocator, test_pem_2048);
    defer key.deinit();

    // 2048-bit key = 256 byte modulus
    try std.testing.expectEqual(@as(usize, 256), key.modulus_len);
    try std.testing.expect(key.d_bytes.len > 0);
}

test "RSA sign produces correct length output" {
    var key = try rsa.parsePrivateKeyPem(std.testing.allocator, test_pem_2048);
    defer key.deinit();

    const signature = try key.sign("test message to sign");
    defer std.testing.allocator.free(signature);

    try std.testing.expectEqual(@as(usize, 256), signature.len);
}

// ============================================================================
// EXTERNAL-ANCHORED VECTOR (CLAUDE.md golden rule #1)
//
// This is the one test that proves `sign()` produces a byte-CORRECT
// RSASSA-PKCS1-v1_5-SHA256 signature, not merely one that is 256 bytes and
// self-consistent. A wrong DigestInfo prefix, a PS padding off-by-one, or a
// byte-order error in the Fe.toBytes copy-out would pass every other RSA test
// here yet be rejected by Google. The golden bytes below were produced by a
// DIFFERENT implementation (OpenSSL) that this library's author did not write:
//
//   $ printf 'gcp_auth external vector: RSASSA-PKCS1-v1_5-SHA256' > msg.txt
//   $ openssl dgst -sha256 -sign test_key.pem -out sig.bin msg.txt
//   $ openssl dgst -sha256 -verify pub.pem -signature sig.bin msg.txt
//   Verified OK
//
// where test_key.pem is the exact 2048-bit `test_pem_2048` key above. Because
// PKCS#1 v1.5 is deterministic, a correct signer MUST reproduce these bytes
// exactly for this (key, message) pair.
// ============================================================================

const rsa_external_message = "gcp_auth external vector: RSASSA-PKCS1-v1_5-SHA256";

// OpenSSL `dgst -sha256 -sign` of `rsa_external_message` under `test_pem_2048`.
const rsa_external_golden_sig = [256]u8{
    0x73, 0x21, 0x94, 0x56, 0x43, 0xd5, 0x44, 0xe4, 0x8c, 0xc5, 0x1b, 0xdc,
    0x4c, 0xac, 0x73, 0xc3, 0x38, 0xab, 0xbb, 0x6d, 0xba, 0x7c, 0x5c, 0x77,
    0xd6, 0xb0, 0x3f, 0xf6, 0xf2, 0x7b, 0xe2, 0x0c, 0x40, 0x1a, 0xf6, 0x38,
    0xb8, 0xaa, 0x92, 0xa2, 0x4e, 0x3e, 0x6e, 0x2f, 0xf2, 0xfa, 0xef, 0x32,
    0x39, 0xe0, 0xc9, 0x44, 0x92, 0x07, 0xd5, 0x7d, 0x58, 0x2c, 0xcf, 0x6c,
    0x5e, 0xa7, 0x11, 0xd6, 0x15, 0x85, 0xd4, 0x18, 0x6c, 0x13, 0x6d, 0x4d,
    0x9d, 0x37, 0x20, 0x35, 0x1f, 0x4d, 0xb0, 0xff, 0x9e, 0x8a, 0x5a, 0x10,
    0x8f, 0xc0, 0xc7, 0xe2, 0xd8, 0x29, 0xdd, 0xc6, 0xa2, 0xb5, 0x79, 0x84,
    0x24, 0x80, 0x25, 0x5f, 0xb8, 0xad, 0xf1, 0x2f, 0x64, 0x1f, 0xc9, 0x9a,
    0x08, 0x54, 0x9d, 0x7f, 0x46, 0xaa, 0xdc, 0xa5, 0x79, 0x56, 0x05, 0xc5,
    0x1d, 0xa7, 0x64, 0x0f, 0xf5, 0x80, 0xc6, 0xa5, 0xf2, 0x75, 0x40, 0xa5,
    0x0c, 0xc2, 0xb1, 0xfb, 0x8a, 0x21, 0xd3, 0xd9, 0x67, 0x21, 0xe7, 0x7f,
    0x99, 0xc0, 0xa2, 0x6a, 0xc1, 0x3a, 0x46, 0x2b, 0x40, 0x0d, 0x94, 0xb7,
    0x5b, 0x56, 0xb4, 0x5e, 0xed, 0xd3, 0xa2, 0x7c, 0xc7, 0x50, 0x06, 0x55,
    0xc5, 0x1e, 0xac, 0xf9, 0xf0, 0xab, 0xbf, 0x80, 0xbd, 0x4c, 0x77, 0xc4,
    0x30, 0xfc, 0x1d, 0xac, 0x36, 0x60, 0x3d, 0xb5, 0x33, 0x67, 0xe5, 0x35,
    0x53, 0x17, 0x49, 0x05, 0xda, 0xae, 0xdc, 0x3c, 0xae, 0x90, 0xc5, 0x54,
    0x16, 0x64, 0x01, 0x5f, 0xf1, 0x5f, 0x50, 0x73, 0xdd, 0xf5, 0x70, 0xc8,
    0x6f, 0x69, 0x51, 0xf6, 0xa8, 0x34, 0xee, 0x09, 0x06, 0x49, 0x9e, 0xeb,
    0xd6, 0x00, 0x0a, 0xd6, 0x0d, 0xda, 0xb6, 0x78, 0x70, 0x33, 0xdc, 0xbd,
    0x26, 0x1a, 0x3b, 0x5a, 0xb9, 0xe0, 0x67, 0x6e, 0xb7, 0x66, 0x89, 0x9e,
    0x12, 0x31, 0x0b, 0x73,
};

test "RSA sign matches OpenSSL golden signature (external vector)" {
    var key = try rsa.parsePrivateKeyPem(std.testing.allocator, test_pem_2048);
    defer key.deinit();

    const signature = try key.sign(rsa_external_message);
    defer std.testing.allocator.free(signature);

    // Byte-exact equality against the OpenSSL-produced signature. This is the
    // external anchor: a padding/DigestInfo/endianness bug fails HERE.
    try std.testing.expectEqualSlices(u8, &rsa_external_golden_sig, signature);
}

test "RSA sign fails closed when public exponent mismatches (fault-injection guard)" {
    // The signer self-verifies sig^e mod n == EM before releasing the
    // signature (Bellcore countermeasure). Simulate a corrupted verify path by
    // swapping in a wrong public exponent (e=3 instead of the key's 65537):
    // sig^3 mod n cannot equal EM, so sign() MUST refuse rather than emit a
    // fault-corruptible signature.
    var key = try rsa.parsePrivateKeyPem(std.testing.allocator, test_pem_2048);
    defer key.deinit();

    const wrong_e = [_]u8{0x03};
    key.e_bytes = &wrong_e;

    const result = key.sign("this signature must not be released");
    try std.testing.expectError(error.SignatureVerificationFailed, result);
}

test "RSA sign is deterministic" {
    var key = try rsa.parsePrivateKeyPem(std.testing.allocator, test_pem_2048);
    defer key.deinit();

    const sig1 = try key.sign("deterministic signing test");
    defer std.testing.allocator.free(sig1);

    const sig2 = try key.sign("deterministic signing test");
    defer std.testing.allocator.free(sig2);

    try std.testing.expectEqualSlices(u8, sig1, sig2);
}

test "RSA sign different messages produce different signatures" {
    var key = try rsa.parsePrivateKeyPem(std.testing.allocator, test_pem_2048);
    defer key.deinit();

    const sig1 = try key.sign("message one");
    defer std.testing.allocator.free(sig1);

    const sig2 = try key.sign("message two");
    defer std.testing.allocator.free(sig2);

    try std.testing.expect(!std.mem.eql(u8, sig1, sig2));
}

test "reject invalid PEM" {
    const result = rsa.parsePrivateKeyPem(std.testing.allocator, "not a pem");
    try std.testing.expectError(error.InvalidPem, result);
}

test "reject truncated PEM" {
    const result = rsa.parsePrivateKeyPem(std.testing.allocator, "-----BEGIN PRIVATE KEY-----\nAAAA\n");
    try std.testing.expectError(error.InvalidPem, result);
}

// ============================================================================
// SECURITY: Weak key rejection (#4)
// ============================================================================

test "reject 512-bit RSA key as too weak" {
    const result = rsa.parsePrivateKeyPem(std.testing.allocator, test_pem_512);
    try std.testing.expectError(error.KeyTooWeak, result);
}

// ============================================================================
// JWT tests
// ============================================================================

test "JWT structure is valid (3 dot-separated parts)" {
    var key = try rsa.parsePrivateKeyPem(std.testing.allocator, test_pem_2048);
    defer key.deinit();

    const token = try jwt.createSignedJwt(std.testing.allocator, &key, .{
        .issuer = "test@test.iam.gserviceaccount.com",
        .scope = "https://www.googleapis.com/auth/cloud-platform",
        .audience = "https://oauth2.googleapis.com/token",
    }, 1700000000);
    defer std.testing.allocator.free(token);

    var parts: usize = 0;
    var it = std.mem.splitScalar(u8, token, '.');
    while (it.next()) |_| parts += 1;
    try std.testing.expectEqual(@as(usize, 3), parts);
}

test "JWT header is RS256" {
    var key = try rsa.parsePrivateKeyPem(std.testing.allocator, test_pem_2048);
    defer key.deinit();

    const token = try jwt.createSignedJwt(std.testing.allocator, &key, .{
        .issuer = "test@test.iam.gserviceaccount.com",
        .scope = "https://www.googleapis.com/auth/cloud-platform",
        .audience = "https://oauth2.googleapis.com/token",
    }, 1700000000);
    defer std.testing.allocator.free(token);

    var it = std.mem.splitScalar(u8, token, '.');
    const header_b64 = it.next().?;
    const header_len = try std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(header_b64);
    const header = try std.testing.allocator.alloc(u8, header_len);
    defer std.testing.allocator.free(header);
    try std.base64.url_safe_no_pad.Decoder.decode(header, header_b64);

    try std.testing.expectEqualStrings("{\"alg\":\"RS256\",\"typ\":\"JWT\"}", header);
}

test "JWT claims contain required fields" {
    var key = try rsa.parsePrivateKeyPem(std.testing.allocator, test_pem_2048);
    defer key.deinit();

    const token = try jwt.createSignedJwt(std.testing.allocator, &key, .{
        .issuer = "test@project.iam.gserviceaccount.com",
        .scope = "https://www.googleapis.com/auth/cloud-platform",
        .audience = "https://oauth2.googleapis.com/token",
    }, 1700000000);
    defer std.testing.allocator.free(token);

    var it = std.mem.splitScalar(u8, token, '.');
    _ = it.next();
    const claims_b64 = it.next().?;
    const claims_len = try std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(claims_b64);
    const claims = try std.testing.allocator.alloc(u8, claims_len);
    defer std.testing.allocator.free(claims);
    try std.base64.url_safe_no_pad.Decoder.decode(claims, claims_b64);

    try std.testing.expect(std.mem.indexOf(u8, claims, "\"iss\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, claims, "\"scope\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, claims, "\"aud\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, claims, "\"iat\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, claims, "\"exp\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, claims, "test@project.iam.gserviceaccount.com") != null);
}

// ============================================================================
// SECURITY: JWT claims injection (#1)
// ============================================================================

test "JWT claims injection via double-quote in issuer is escaped" {
    var key = try rsa.parsePrivateKeyPem(std.testing.allocator, test_pem_2048);
    defer key.deinit();

    // Attacker tries: evil","admin":true,"iss":"real
    // Without escaping, this would inject {"admin":true} into the claims.
    const token = try jwt.createSignedJwt(std.testing.allocator, &key, .{
        .issuer = "evil\",\"admin\":true,\"iss\":\"real",
        .scope = "https://www.googleapis.com/auth/cloud-platform",
        .audience = "https://oauth2.googleapis.com/token",
    }, 1700000000);
    defer std.testing.allocator.free(token);

    // Decode claims and verify it's valid JSON with NO injected admin field
    var it = std.mem.splitScalar(u8, token, '.');
    _ = it.next();
    const claims_b64 = it.next().?;
    const claims_len = try std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(claims_b64);
    const claims = try std.testing.allocator.alloc(u8, claims_len);
    defer std.testing.allocator.free(claims);
    try std.base64.url_safe_no_pad.Decoder.decode(claims, claims_b64);

    // Must parse as valid JSON (not broken by injection)
    const parsed = try std.json.parseFromSlice(struct {
        iss: []const u8,
        scope: []const u8,
        aud: []const u8,
        iat: i64,
        exp: i64,
    }, std.testing.allocator, claims, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    // The issuer must contain the raw attack string (escaped), NOT be split
    try std.testing.expect(std.mem.indexOf(u8, parsed.value.iss, "admin") != null);
    // There must NOT be a separate "admin" key in the JSON
    try std.testing.expect(std.mem.indexOf(u8, claims, "\"admin\":true") == null);
}

test "JWT claims injection via backslash in scope is escaped" {
    var key = try rsa.parsePrivateKeyPem(std.testing.allocator, test_pem_2048);
    defer key.deinit();

    const token = try jwt.createSignedJwt(std.testing.allocator, &key, .{
        .issuer = "test@test.iam.gserviceaccount.com",
        .scope = "scope\\\"},{\"injected\":true",
        .audience = "https://oauth2.googleapis.com/token",
    }, 1700000000);
    defer std.testing.allocator.free(token);

    var it = std.mem.splitScalar(u8, token, '.');
    _ = it.next();
    const claims_b64 = it.next().?;
    const claims_len = try std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(claims_b64);
    const claims = try std.testing.allocator.alloc(u8, claims_len);
    defer std.testing.allocator.free(claims);
    try std.base64.url_safe_no_pad.Decoder.decode(claims, claims_b64);

    // Must parse as valid JSON — injection was neutralized
    const parsed = try std.json.parseFromSlice(struct {
        iss: []const u8,
        scope: []const u8,
        aud: []const u8,
        iat: i64,
        exp: i64,
    }, std.testing.allocator, claims, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    // No injected field
    try std.testing.expect(std.mem.indexOf(u8, claims, "\"injected\":true") == null);
}

test "JWT claims with control characters produce parseable JSON" {
    // The claims path now emits via std.json.Stringify. A raw control char in a
    // field must be escaped (\u00XX) so the token stays valid JSON — regression
    // guard for the escaper swap.
    var key = try rsa.parsePrivateKeyPem(std.testing.allocator, test_pem_2048);
    defer key.deinit();

    const token = try jwt.createSignedJwt(std.testing.allocator, &key, .{
        .issuer = "svc\n\t\"acct",
        .scope = "a\\b",
        .audience = "https://oauth2.googleapis.com/token",
    }, 1700000000);
    defer std.testing.allocator.free(token);

    var it = std.mem.splitScalar(u8, token, '.');
    _ = it.next();
    const claims_b64 = it.next().?;
    const claims_len = try std.base64.url_safe_no_pad.Decoder.calcSizeForSlice(claims_b64);
    const claims = try std.testing.allocator.alloc(u8, claims_len);
    defer std.testing.allocator.free(claims);
    try std.base64.url_safe_no_pad.Decoder.decode(claims, claims_b64);

    const parsed = try std.json.parseFromSlice(struct {
        iss: []const u8,
        scope: []const u8,
        aud: []const u8,
        iat: i64,
        exp: i64,
    }, std.testing.allocator, claims, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try std.testing.expectEqualStrings("svc\n\t\"acct", parsed.value.iss);
    try std.testing.expectEqualStrings("a\\b", parsed.value.scope);
}

// ============================================================================
// SECURITY: Token URI SSRF (#2)
// ============================================================================

test "token URI allows googleapis.com" {
    try std.testing.expect(gcp.isAllowedTokenUri("https://oauth2.googleapis.com/token"));
}

test "token URI allows accounts.google.com" {
    try std.testing.expect(gcp.isAllowedTokenUri("https://accounts.google.com/o/oauth2/token"));
}

test "token URI rejects HTTP (non-TLS)" {
    try std.testing.expect(!gcp.isAllowedTokenUri("http://oauth2.googleapis.com/token"));
}

test "token URI rejects attacker domain" {
    try std.testing.expect(!gcp.isAllowedTokenUri("https://evil.com/steal?r=googleapis.com"));
}

test "token URI rejects internal service" {
    try std.testing.expect(!gcp.isAllowedTokenUri("https://10.0.0.1:8080/token"));
}

test "token URI rejects empty string" {
    try std.testing.expect(!gcp.isAllowedTokenUri(""));
}

// SSRF regression: the pre-fix substring (`indexOf`) match accepted any URI
// that merely *contained* the allowed host token. These payloads all start
// with `https://` and contain `oauth2.googleapis.com`/`accounts.google.com`
// somewhere, but the authority host is the attacker's — they MUST be rejected.
test "token URI rejects allowed host smuggled into query string" {
    // Classic bypass from the audit: allowed token appears in the query.
    try std.testing.expect(!gcp.isAllowedTokenUri("https://evil.com/?x=://oauth2.googleapis.com/"));
}

test "token URI rejects allowed host smuggled into userinfo" {
    // `user@host` — real authority host is evil.com.
    try std.testing.expect(!gcp.isAllowedTokenUri("https://oauth2.googleapis.com@evil.com/token"));
    try std.testing.expect(!gcp.isAllowedTokenUri("https://accounts.google.com@169.254.169.254/token"));
}

test "token URI rejects allowed host as a subdomain label of attacker domain" {
    try std.testing.expect(!gcp.isAllowedTokenUri("https://oauth2.googleapis.com.evil.com/token"));
}

test "token URI rejects allowed host in path" {
    try std.testing.expect(!gcp.isAllowedTokenUri("https://evil.com/oauth2.googleapis.com/token"));
}

test "token URI rejects allowed host in fragment" {
    try std.testing.expect(!gcp.isAllowedTokenUri("https://evil.com/#oauth2.googleapis.com/token"));
}

test "token URI accepts allowed host case-insensitively" {
    try std.testing.expect(gcp.isAllowedTokenUri("https://OAuth2.GoogleAPIs.com/token"));
    try std.testing.expect(gcp.isAllowedTokenUri("HTTPS://oauth2.googleapis.com/token"));
}

test "SA fromJson rejects malicious token_uri" {
    const sa_json =
        \\{"type":"service_account","project_id":"test",
    ++
        \\"client_email":"test@test.iam.gserviceaccount.com",
    ++
        \\"private_key":"-----BEGIN PRIVATE KEY-----\n
    ++ "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQCnUz7BuRTCm/VA\\n" ++
        "IWa+KiDGcVe7jGM3f2OF8r9MkLOnmBI3eGSp8pkAnebeIdCgM8zSTwCirTbKcnLD\\n" ++
        "MY1X+UzOA/KZi5k80X09uoX3Hpw31aHEEDIAZlhSNuwpR2TEGGKc5YPvtSjRHcFk\\n" ++
        "a12zlyWboEUeTwi6SOSYP0hzvsH/FKhFuJfEPTFK3SbpwsDEYMPqD0fmAF06Gcc0\\n" ++
        "Pe8CcGF2R8cG44zTNu2633E+nGNipcUdMT+HLv/6nWOttCDIFuBdrmcidf/Sqp9O\\n" ++
        "JEnWRMxg0gFJ3phj4yjDSlvC/0yh1MtPTq+wbdvYzp8h924QR8tNgBuNTn6p4RoI\\n" ++
        "bivs/RUlAgMBAAECggEAAmmHJFLoPoP9HPKMPOv7jsLpEVX0PbKlYh14waG1txIC\\n" ++
        "lTidx/EAB7hxICbQmo+wcLvSApcREnkAIeT/DMLegvWOhfHEJ8HNp07hzMv9oY3p\\n" ++
        "jvSVmSu/KBWovsDnoETfumAPYScDVWNlaBs6JKgpJock8xPM6d3mrT0KDj80iF/r\\n" ++
        "sYgFH9GEx1Y6mYDTg1OUFfD3YeXzdNhyVbXqvFhX+bEyyIDT1oxXh8kmXvgMId4d\\n" ++
        "Z/LVqh72dePcGFPEJIM4vpwLTpo1Tkdy7Tt4KfWv6Ym12xUDoxbl2kkjxko+yaj7\\n" ++
        "UiKWAyRZev4NYUROT8ltBnGErUcWBGGCkTOmw5ZVEwKBgQDZjQ54E4Tip5AF1zZd\\n" ++
        "9YqWiRHStenJXTahPwrOpmMAzFJD2XEaDdcl/qLRP7aUELKddRbLWGM8MHW+R2tz\\n" ++
        "i1U8bD//R7JgCS5klpDLnwAD+U2OBn759z84vESH7s3zFDf15OS/oN5vn1wLgaz/\\n" ++
        "cQy74uZ/R9whZEWLvs2qlxbJrwKBgQDE5cGSgeBn5kQ4+LE1PXrCarBrLndjq5N6\\n" ++
        "zog4kw7sIaseQzwhH5O/Pf/OVo/pvl8A55PDoESu469nnj6PNBrcxAtn4rG+D5mB\\n" ++
        "6uK1+zQ69qYZ4WlCxyjW3f+k2VFgyeFX7PsSMsTWqJVgQ6fzDYuezJFy/PiyM66P\\n" ++
        "cZGru/0HawKBgBRnsZq7ofQsaUrS88t+U2BpPN25qFL1xkD7i8T0QEb74x9wDra1\\n" ++
        "458xsg3UXwimREqWh+vMv4oOtYyCYGa3A+il8p68F9QAKHTQ1oXyxOqagJa4r0I8\\n" ++
        "2ZY1umvRj0mkdNdAf+Alc5eep+CAajyPWvVog9weXlxXblp8LAg7Ia0LAoGAejAS\\n" ++
        "hjau6gtNvwUmA2IZsli/DmSRlnq9VPKiOmmYUxU5udgDkpKj/4QcIRI60NVg45DS\\n" ++
        "dA4bUWTeTzE2pWuyV9oZMejOYKIRozv+YOx5JzY1Mc5eoiAxydWOdeCeza+6dfQM\\n" ++
        "guiampOXz1ts+DopsOxGPtOaCgxkgYP64FYS2e0CgYEApKvLy2OYdYtsyDrhaWdk\\n" ++
        "vhBolaCawG8CFsG28VEC0l95Z4EKVeSxADAnYLKYWded4Ah8aZIC1kUfdzOGgUv0\\n" ++
        "Zei66t7KvwqtByUK6/vBDYt61+XqBTqe94K2W99uZaUMrO2CjEZh41kvnfQVkGHC\\n" ++
        "gQwdvS+8u/LVZuVweMwVXTM=\\n-----END PRIVATE KEY-----\\n" ++
        \\",
    ++
        \\"token_uri":"https://evil.com/steal-jwt"}
    ;

    const result = gcp.ServiceAccountProvider.fromJson(
        std.testing.allocator,
        sa_json,
        gcp.SCOPE_CLOUD_PLATFORM,
    );
    try std.testing.expectError(error.InvalidCredentials, result);
}

// ============================================================================
// SECURITY: Token expiry bounds (#5, #7)
// ============================================================================

test "isExpired with normal values" {
    const now: i64 = 1700000000;

    var valid = gcp.Token{
        .access_token = try std.testing.allocator.dupe(u8, "t"),
        .expires_at = now + 3600,
        .allocator = std.testing.allocator,
    };
    defer valid.deinit();
    try std.testing.expect(!valid.isExpired(now));

    var expired = gcp.Token{
        .access_token = try std.testing.allocator.dupe(u8, "t"),
        .expires_at = now - 100,
        .allocator = std.testing.allocator,
    };
    defer expired.deinit();
    try std.testing.expect(expired.isExpired(now));
}

test "isExpired does not underflow near i64 min" {
    // If expires_at is very small, (expires_at - 60) would underflow with
    // wrapping arithmetic, producing a huge positive number. An expired
    // token would appear valid. Saturating arithmetic prevents this.
    var token = gcp.Token{
        .access_token = try std.testing.allocator.dupe(u8, "t"),
        .expires_at = std.math.minInt(i64) + 10, // near minimum
        .allocator = std.testing.allocator,
    };
    defer token.deinit();

    // Should be expired (token is from the deep past), not valid
    try std.testing.expect(token.isExpired(0));
}

test "isExpired within 60s grace window triggers refresh" {
    const now: i64 = 1700000000;
    var token = gcp.Token{
        .access_token = try std.testing.allocator.dupe(u8, "t"),
        .expires_at = now + 30, // expires in 30s, but 60s grace window
        .allocator = std.testing.allocator,
    };
    defer token.deinit();

    // Should be considered expired (within 60s grace)
    try std.testing.expect(token.isExpired(now));
}

// ============================================================================
// SECURITY: Token-exchange response parsing + expires_in clamp
// (audit upgrade #4 — the token-exchange response path was previously untested)
// ============================================================================

test "parseTokenResponse: normal response sets expires_at = now + expires_in" {
    const now: i64 = 1700000000;
    var token = try gcp.parseTokenResponse(
        std.testing.allocator,
        "{\"access_token\":\"ya29.abc\",\"expires_in\":3600,\"token_type\":\"Bearer\"}",
        now,
    );
    defer token.deinit();
    try std.testing.expectEqualStrings("ya29.abc", token.access_token);
    try std.testing.expectEqual(now + 3600, token.expires_at);
}

test "parseTokenResponse: missing expires_in defaults to 3600" {
    const now: i64 = 1700000000;
    var token = try gcp.parseTokenResponse(
        std.testing.allocator,
        "{\"access_token\":\"ya29.abc\"}",
        now,
    );
    defer token.deinit();
    try std.testing.expectEqual(now + 3600, token.expires_at);
}

test "parseTokenResponse: oversized expires_in is clamped to 7200 (no stale-token pinning)" {
    const now: i64 = 1700000000;
    // A hostile endpoint returning a huge lifetime must not pin the token far
    // into the future — the clamp caps it at 7200s.
    var token = try gcp.parseTokenResponse(
        std.testing.allocator,
        "{\"access_token\":\"ya29.abc\",\"expires_in\":999999999}",
        now,
    );
    defer token.deinit();
    try std.testing.expectEqual(now + 7200, token.expires_at);
}

test "parseTokenResponse: negative expires_in is clamped to 0 (no overflow, token immediately stale)" {
    const now: i64 = 1700000000;
    var token = try gcp.parseTokenResponse(
        std.testing.allocator,
        "{\"access_token\":\"ya29.abc\",\"expires_in\":-100}",
        now,
    );
    defer token.deinit();
    // Clamped to now + 0; isExpired(now) is true (already within grace window).
    try std.testing.expectEqual(now, token.expires_at);
    try std.testing.expect(token.isExpired(now));
}

test "parseTokenResponse: malformed JSON fails closed" {
    const result = gcp.parseTokenResponse(std.testing.allocator, "not json{{", 1700000000);
    try std.testing.expectError(error.InvalidTokenResponse, result);
}

test "parseTokenResponse: missing access_token fails closed" {
    // A response without the required access_token must not yield an empty-token
    // Token — it must error.
    const result = gcp.parseTokenResponse(
        std.testing.allocator,
        "{\"expires_in\":3600,\"token_type\":\"Bearer\"}",
        1700000000,
    );
    try std.testing.expectError(error.InvalidTokenResponse, result);
}

// ============================================================================
// URL encoding
// ============================================================================

test "URL encode special characters" {
    const encoded = try jwt.urlEncode(std.testing.allocator, "urn:ietf:params:oauth:grant-type:jwt-bearer");
    defer std.testing.allocator.free(encoded);
    try std.testing.expectEqualStrings("urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer", encoded);
}

// ============================================================================
// Static provider
// ============================================================================

test "static provider returns token" {
    var provider = gcp.StaticProvider.init("ya29.test-token");
    const token = try provider.getToken();
    try std.testing.expectEqualStrings("ya29.test-token", token);
}

// ============================================================================
// Service account JSON parsing
// ============================================================================

test "parse service account JSON" {
    const sa_json =
        \\{"type":"service_account","project_id":"test-project",
    ++
        \\"client_email":"test@test.iam.gserviceaccount.com",
    ++
        \\"private_key":"-----BEGIN PRIVATE KEY-----\n
    ++ "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQCnUz7BuRTCm/VA\\n" ++
        "IWa+KiDGcVe7jGM3f2OF8r9MkLOnmBI3eGSp8pkAnebeIdCgM8zSTwCirTbKcnLD\\n" ++
        "MY1X+UzOA/KZi5k80X09uoX3Hpw31aHEEDIAZlhSNuwpR2TEGGKc5YPvtSjRHcFk\\n" ++
        "a12zlyWboEUeTwi6SOSYP0hzvsH/FKhFuJfEPTFK3SbpwsDEYMPqD0fmAF06Gcc0\\n" ++
        "Pe8CcGF2R8cG44zTNu2633E+nGNipcUdMT+HLv/6nWOttCDIFuBdrmcidf/Sqp9O\\n" ++
        "JEnWRMxg0gFJ3phj4yjDSlvC/0yh1MtPTq+wbdvYzp8h924QR8tNgBuNTn6p4RoI\\n" ++
        "bivs/RUlAgMBAAECggEAAmmHJFLoPoP9HPKMPOv7jsLpEVX0PbKlYh14waG1txIC\\n" ++
        "lTidx/EAB7hxICbQmo+wcLvSApcREnkAIeT/DMLegvWOhfHEJ8HNp07hzMv9oY3p\\n" ++
        "jvSVmSu/KBWovsDnoETfumAPYScDVWNlaBs6JKgpJock8xPM6d3mrT0KDj80iF/r\\n" ++
        "sYgFH9GEx1Y6mYDTg1OUFfD3YeXzdNhyVbXqvFhX+bEyyIDT1oxXh8kmXvgMId4d\\n" ++
        "Z/LVqh72dePcGFPEJIM4vpwLTpo1Tkdy7Tt4KfWv6Ym12xUDoxbl2kkjxko+yaj7\\n" ++
        "UiKWAyRZev4NYUROT8ltBnGErUcWBGGCkTOmw5ZVEwKBgQDZjQ54E4Tip5AF1zZd\\n" ++
        "9YqWiRHStenJXTahPwrOpmMAzFJD2XEaDdcl/qLRP7aUELKddRbLWGM8MHW+R2tz\\n" ++
        "i1U8bD//R7JgCS5klpDLnwAD+U2OBn759z84vESH7s3zFDf15OS/oN5vn1wLgaz/\\n" ++
        "cQy74uZ/R9whZEWLvs2qlxbJrwKBgQDE5cGSgeBn5kQ4+LE1PXrCarBrLndjq5N6\\n" ++
        "zog4kw7sIaseQzwhH5O/Pf/OVo/pvl8A55PDoESu469nnj6PNBrcxAtn4rG+D5mB\\n" ++
        "6uK1+zQ69qYZ4WlCxyjW3f+k2VFgyeFX7PsSMsTWqJVgQ6fzDYuezJFy/PiyM66P\\n" ++
        "cZGru/0HawKBgBRnsZq7ofQsaUrS88t+U2BpPN25qFL1xkD7i8T0QEb74x9wDra1\\n" ++
        "458xsg3UXwimREqWh+vMv4oOtYyCYGa3A+il8p68F9QAKHTQ1oXyxOqagJa4r0I8\\n" ++
        "2ZY1umvRj0mkdNdAf+Alc5eep+CAajyPWvVog9weXlxXblp8LAg7Ia0LAoGAejAS\\n" ++
        "hjau6gtNvwUmA2IZsli/DmSRlnq9VPKiOmmYUxU5udgDkpKj/4QcIRI60NVg45DS\\n" ++
        "dA4bUWTeTzE2pWuyV9oZMejOYKIRozv+YOx5JzY1Mc5eoiAxydWOdeCeza+6dfQM\\n" ++
        "guiampOXz1ts+DopsOxGPtOaCgxkgYP64FYS2e0CgYEApKvLy2OYdYtsyDrhaWdk\\n" ++
        "vhBolaCawG8CFsG28VEC0l95Z4EKVeSxADAnYLKYWded4Ah8aZIC1kUfdzOGgUv0\\n" ++
        "Zei66t7KvwqtByUK6/vBDYt61+XqBTqe94K2W99uZaUMrO2CjEZh41kvnfQVkGHC\\n" ++
        "gQwdvS+8u/LVZuVweMwVXTM=\\n-----END PRIVATE KEY-----\\n" ++
        \\",
    ++
        \\"token_uri":"https://oauth2.googleapis.com/token"}
    ;

    var provider = try gcp.ServiceAccountProvider.fromJson(
        std.testing.allocator,
        sa_json,
        gcp.SCOPE_CLOUD_PLATFORM,
    );
    defer provider.deinit();

    try std.testing.expectEqualStrings("test@test.iam.gserviceaccount.com", provider.client_email);
    try std.testing.expectEqualStrings("https://oauth2.googleapis.com/token", provider.token_uri);
}

// ============================================================================
// SECURITY: RSA timing side-channel (#6)
// ============================================================================

// The comptime assertion in rsa.zig ensures side_channels_mitigations != .none.
// We can't test the "bad" case (it's a @compileError), but we CAN verify the
// build flag is set correctly in the test binary itself.
test "side-channel mitigations are enabled" {
    // This test documents the requirement. If it fails, the build config is wrong.
    try std.testing.expect(std.options.side_channels_mitigations != .none);
}

// Verify signing uses constant-time path by checking determinism across
// runs (a variable-time implementation might still be deterministic, but
// a non-deterministic one definitely isn't constant-time).
test "RSA sign timing model: deterministic across repeated calls" {
    var key = try rsa.parsePrivateKeyPem(std.testing.allocator, test_pem_2048);
    defer key.deinit();

    const msg = "timing side-channel test message that exercises the full modular exponentiation";
    var signatures: [4][]u8 = undefined;
    for (&signatures) |*s| {
        s.* = try key.sign(msg);
    }
    defer for (&signatures) |s| std.testing.allocator.free(s);

    // All signatures must be identical (deterministic PKCS1v1.5)
    for (signatures[1..]) |s| {
        try std.testing.expectEqualSlices(u8, signatures[0], s);
    }
}

// ============================================================================
// SECURITY: ASN.1/DER parsing DoS (#7) — fuzz-style tests
// ============================================================================

test "DER DoS: empty input does not panic" {
    const result = rsa.parsePrivateKeyPem(std.testing.allocator, "-----BEGIN PRIVATE KEY-----\n-----END PRIVATE KEY-----\n");
    // Empty base64 decodes to 0 bytes, which hits bounds check in parseDerElement
    try std.testing.expectError(error.InvalidDer, result);
}

test "DER DoS: single byte DER does not panic" {
    // Craft a PEM that base64-decodes to a single byte
    const result = rsa.parsePrivateKeyPem(std.testing.allocator, "-----BEGIN PRIVATE KEY-----\nAA==\n-----END PRIVATE KEY-----\n");
    try std.testing.expectError(error.InvalidDer, result);
}

test "DER DoS: length field claims more bytes than buffer" {
    // Craft DER: SEQUENCE tag (0x30) + length 0xFF (claims 255 bytes follow)
    // but only 2 bytes of actual data. Without bounds checking, the parser
    // would index past the buffer and panic.
    // Base64 of [0x30, 0x81, 0xFF, 0x02, 0x01, 0x00]: "MIHFAQEAAA=="
    // This is: SEQUENCE(len=255) containing INTEGER(0), but buffer is only 6 bytes.
    const result = rsa.parsePrivateKeyPem(std.testing.allocator, "-----BEGIN PRIVATE KEY-----\nMIH/AgEA\n-----END PRIVATE KEY-----\n");
    // Should return a clean error, NOT panic
    try std.testing.expect(result == error.InvalidDer or result == error.InvalidPkcs8 or
        result == error.InvalidRsaKey or result == error.KeyTooWeak);
}

test "DER DoS: nested sequence with inflated lengths does not panic" {
    // SEQUENCE(len=4) { SEQUENCE(len=200) {} } — inner length exceeds outer
    // Base64 of [0x30, 0x04, 0x30, 0x81, 0xC8, 0x00]: "MAQQMIHIAA=="
    const result = rsa.parsePrivateKeyPem(std.testing.allocator,
        "-----BEGIN PRIVATE KEY-----\nMAQwgcgA\n-----END PRIVATE KEY-----\n");
    try std.testing.expect(result == error.InvalidDer or result == error.InvalidPkcs8 or
        result == error.InvalidRsaKey or result == error.KeyTooWeak);
}

test "DER DoS: random garbage bytes do not panic" {
    // Feed 64 bytes of deterministic "garbage" through the parser.
    // The parser must return an error, never panic or infinite-loop.
    const garbage = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
    const result = rsa.parsePrivateKeyPem(std.testing.allocator,
        "-----BEGIN PRIVATE KEY-----\n" ++ garbage ++ "\n-----END PRIVATE KEY-----\n");
    try std.testing.expect(result == error.InvalidDer or result == error.InvalidPkcs8 or
        result == error.InvalidRsaKey or result == error.KeyTooWeak);
}

test "DER DoS: valid PKCS8 structure but truncated RSA key does not panic" {
    // Minimal valid PKCS#8 outer structure pointing to truncated inner data.
    // SEQUENCE { INTEGER(0), SEQUENCE { OID(rsaEncryption), NULL }, OCTET STRING(empty) }
    //
    // 30 11         SEQUENCE (17 bytes)
    //   02 01 00    INTEGER 0
    //   30 0D       SEQUENCE (13 bytes) — algorithm
    //     06 09 2A864886F70D010101  OID rsaEncryption
    //     05 00     NULL
    //   04 00       OCTET STRING (0 bytes) — empty RSA key!
    const pem = "-----BEGIN PRIVATE KEY-----\nMBECAQAwDQYJKoZIhvcNAQEBBAA=\n-----END PRIVATE KEY-----\n";
    const result = rsa.parsePrivateKeyPem(std.testing.allocator, pem);
    // Should fail cleanly — empty OCTET STRING means no RSA key to parse
    try std.testing.expect(result == error.InvalidDer or result == error.InvalidRsaKey or result == error.KeyTooWeak);
}

// ============================================================================
// Answers of a server that is broken or hostile
// ============================================================================

test "parseTokenResponse: only a bearer token of visible characters" {
    for ([_][]const u8{
        "{\"access_token\":\"\"}",
        "{\"access_token\":\"a\\r\\nX-Other: 1\"}",
        "{\"access_token\":\"a b\"}",
        "{\"access_token\":\"a\\u0001b\"}",
        "{\"access_token\":\"a\\r\\nb\"}",
        "{\"access_token\":\"\\u00e9\"}",
        "{\"access_token\":[65,66,67]}",
        "{\"access_token\":null}",
        "{\"access_token\":\"a\",\"token_type\":\"mac\"}",
    }) |body| try std.testing.expectError(error.InvalidTokenResponse, gcp.parseTokenResponse(std.testing.allocator, body, 0));

    var token = try gcp.parseTokenResponse(std.testing.allocator, "{\"access_token\":\"a\",\"token_type\":\"bearer\"}", std.math.maxInt(i64));
    defer token.deinit();
    try std.testing.expectEqual(std.math.maxInt(i64), token.expires_at);
}

test "a refresh token and a client secret keep their characters in the form" {
    var user = try gcp.ADCProvider.initFromJson(std.testing.allocator,
        \\{"client_id":"i&grant_type=x","client_secret":"s+e/c=r","refresh_token":"1//0r%41"}
    );
    defer user.deinit();
    const form = try user.form();
    defer std.testing.allocator.free(form);
    try std.testing.expectEqualStrings("client_id=i%26grant_type%3Dx&client_secret=s%2Be%2Fc%3Dr&refresh_token=1%2F%2F0r%2541&grant_type=refresh_token", form);
}

fn tlv(list: *std.ArrayList(u8), tag: u8, content: []const u8) !void {
    try list.appendSlice(std.testing.allocator, &.{ tag, 0x82, @intCast(content.len >> 8), @intCast(content.len & 0xff) });
    try list.appendSlice(std.testing.allocator, content);
}

fn parseKeyWithExponents(e: []const u8, d: []const u8) !void {
    const a = std.testing.allocator;
    var n: [256]u8 = @splat(0xff);
    var numbers: std.ArrayList(u8) = .empty;
    defer numbers.deinit(a);
    try numbers.appendSlice(a, &.{ 2, 1, 0 });
    for ([_][]const u8{ &n, e, d }) |number| try tlv(&numbers, 2, number);
    var key: std.ArrayList(u8) = .empty;
    defer key.deinit(a);
    try tlv(&key, 0x30, numbers.items);
    var info: std.ArrayList(u8) = .empty;
    defer info.deinit(a);
    try info.appendSlice(a, &.{ 2, 1, 0, 0x30, 13, 6, 9, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 1, 1, 1, 5, 0 });
    try tlv(&info, 4, key.items);
    var der: std.ArrayList(u8) = .empty;
    defer der.deinit(a);
    try tlv(&der, 0x30, info.items);
    const text = try a.alloc(u8, std.base64.standard.Encoder.calcSize(der.items.len));
    defer a.free(text);
    const pem = try std.fmt.allocPrint(a, "-----BEGIN PRIVATE KEY-----\n{s}\n-----END PRIVATE KEY-----\n", .{std.base64.standard.Encoder.encode(text, der.items)});
    defer a.free(pem);
    var parsed = try rsa.parsePrivateKeyPem(a, pem);
    parsed.deinit();
}

test "exponents longer than the modulus are refused" {
    const long: [257]u8 = @splat(0x7f);
    try parseKeyWithExponents(&.{ 1, 0, 1 }, long[0..256]);
    try std.testing.expectError(error.InvalidRsaKey, parseKeyWithExponents(&.{ 1, 0, 1 }, &long));
    try std.testing.expectError(error.InvalidRsaKey, parseKeyWithExponents(&long, long[0..256]));
}
