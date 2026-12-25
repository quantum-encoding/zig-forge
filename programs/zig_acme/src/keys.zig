//! ECDSA P-256 keys: made from the caller's randomness, kept as PKCS#8 PEM (RFC 5958, RFC 5915).

const std = @import("std");
const tls = @import("zig_tls");
const der = @import("der.zig");
const Allocator = std.mem.Allocator;
pub const KeyPair = @import("jws.zig").KeyPair;

pub const Error = error{ BadKey, OutOfMemory };

pub fn generate(entropy: tls.Entropy) KeyPair {
    while (true) {
        var seed: [KeyPair.seed_length]u8 = undefined;
        defer std.crypto.secureZero(u8, &seed);
        entropy.fill(&seed);
        return KeyPair.generateDeterministic(seed) catch continue; // one seed in 2^128
    }
}

pub fn wipe(key: *KeyPair) void {
    std.crypto.secureZero(u8, &key.secret_key.bytes);
}

const oid_ec_public_key = "\x06\x07\x2a\x86\x48\xce\x3d\x02\x01";
const oid_prime256v1 = "\x06\x08\x2a\x86\x48\xce\x3d\x03\x01\x07";

/// AlgorithmIdentifier of a P-256 key (RFC 5480 section 2.1.1).
pub const p256_algorithm = "\x30\x13" ++ oid_ec_public_key ++ oid_prime256v1;

pub fn toPem(a: Allocator, key: *const KeyPair) Allocator.Error![]u8 {
    const sec1 = "\x30\x6b\x02\x01\x01\x04\x20".*;
    // PrivateKeyInfo { 0, algorithm, OCTET STRING { ECPrivateKey { 1, d, [1] public } } }
    var info: [138]u8 = undefined;
    defer std.crypto.secureZero(u8, &info);
    const head = "\x30\x81\x87\x02\x01\x00" ++ p256_algorithm ++ "\x04\x6d" ++ sec1;
    const middle = "\xa1\x44\x03\x42\x00";
    comptime std.debug.assert(head.len + 32 + middle.len + 65 == info.len);
    info[0..head.len].* = head.*;
    info[head.len..][0..32].* = key.secret_key.bytes;
    info[head.len + 32 ..][0..middle.len].* = middle.*;
    info[head.len + 32 + middle.len ..][0..65].* = key.public_key.toUncompressedSec1();
    return pem(a, "PRIVATE KEY", &info);
}

pub fn fromPem(gpa: Allocator, text: []const u8) Error!KeyPair {
    var key = tls.credentials.keyFromPem(gpa, text) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.BadKey,
    };
    switch (key) {
        .ecdsa_p256 => |kp| return kp,
        else => {
            key.wipe();
            return error.BadKey;
        },
    }
}

/// RFC 7468: 64 characters a line. Encoded in constant time, since it may be a key.
pub fn pem(a: Allocator, comptime label: []const u8, bytes: []const u8) Allocator.Error![]u8 {
    const b64 = std.crypto.codecs.base64;
    const flat = try a.alloc(u8, (bytes.len + 2) / 3 * 4);
    defer {
        std.crypto.secureZero(u8, flat);
        a.free(flat);
    }
    const text = b64.encode(flat, bytes, .standard) catch return error.OutOfMemory; // does not happen: sized above
    const begin = "-----BEGIN " ++ label ++ "-----\n";
    const end = "-----END " ++ label ++ "-----\n";
    const out = try a.alloc(u8, begin.len + text.len + (text.len + 63) / 64 + end.len);
    @memcpy(out[0..begin.len], begin);
    var n = begin.len;
    var rest: []const u8 = text;
    while (rest.len != 0) {
        const line = rest[0..@min(64, rest.len)];
        @memcpy(out[n..][0..line.len], line);
        out[n + line.len] = '\n';
        n += line.len + 1;
        rest = rest[line.len..];
    }
    @memcpy(out[n..][0..end.len], end);
    return out;
}
