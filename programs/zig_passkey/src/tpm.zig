//! The two TPM 2.0 structures of a "tpm" attestation statement: TPMT_PUBLIC (Part 2 section
//! 12.2.4) and TPMS_ATTEST with TPMS_CERTIFY_INFO (sections 10.12.8 and 10.12.3).

const std = @import("std");
const cose = @import("cose.zig");

pub const Error = error{BadTpmStructure};

const alg = struct {
    const rsa = 0x0001;
    const sha1 = 0x0004;
    const sha256 = 0x000b;
    const sha384 = 0x000c;
    const sha512 = 0x000d;
    const none = 0x0010;
    const ecdaa = 0x001a;
    const ecc = 0x0023;
};

const Reader = struct {
    rest: []const u8,

    fn take(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.rest.len) return error.BadTpmStructure;
        defer r.rest = r.rest[n..];
        return r.rest[0..n];
    }

    fn int(r: *Reader, comptime T: type) Error!T {
        return std.mem.readInt(T, (try r.take(@sizeOf(T)))[0..@sizeOf(T)], .big);
    }

    /// A TPM2B: two bytes of length, then the contents.
    fn sized(r: *Reader) Error![]const u8 {
        return r.take(try r.int(u16));
    }
};

pub const Public = struct {
    raw: []const u8,
    name_algorithm: u16,
    key: union(enum) {
        rsa: struct { n: []const u8, exponent: u32 },
        ecc: struct { curve: u16, x: []const u8, y: []const u8 },
    },

    pub fn parse(bytes: []const u8) Error!Public {
        var r: Reader = .{ .rest = bytes };
        const kind = try r.int(u16);
        const name_algorithm = try r.int(u16);
        _ = try r.int(u32); // objectAttributes
        _ = try r.sized(); // authPolicy
        // TPMT_SYM_DEF_OBJECT: key bits and mode, unless there is no algorithm.
        if (try r.int(u16) != alg.none) _ = try r.int(u32);
        // The signing scheme: a hash, and for ECDAA a count.
        switch (try r.int(u16)) {
            alg.none => {},
            alg.ecdaa => _ = try r.int(u32),
            else => _ = try r.int(u16),
        }
        var p: Public = .{ .raw = bytes, .name_algorithm = name_algorithm, .key = undefined };
        switch (kind) {
            alg.rsa => {
                _ = try r.int(u16); // keyBits; the modulus says it too
                const exponent = try r.int(u32);
                p.key = .{ .rsa = .{ .n = try r.sized(), .exponent = if (exponent == 0) 65537 else exponent } };
            },
            alg.ecc => {
                const curve = try r.int(u16);
                if (try r.int(u16) != alg.none) _ = try r.int(u16); // kdf
                const x = try r.sized();
                p.key = .{ .ecc = .{ .curve = curve, .x = x, .y = try r.sized() } };
            },
            else => return error.BadTpmStructure,
        }
        if (r.rest.len != 0) return error.BadTpmStructure;
        return p;
    }

    /// Whether this is the key a credential has.
    pub fn matches(p: Public, key: cose.PublicKey) bool {
        switch (p.key) {
            .rsa => |k| {
                if (key != .rsa) return false;
                var e: [4]u8 = undefined;
                std.mem.writeInt(u32, &e, k.exponent, .big);
                return std.mem.eql(u8, std.mem.trimStart(u8, k.n, &.{0}), key.rsa.n) and
                    std.mem.eql(u8, std.mem.trimStart(u8, &e, &.{0}), key.rsa.e);
            },
            .ecc => |k| switch (key) {
                .p256 => |c| return k.curve == 0x0003 and samePoint(&c.toUncompressedSec1(), k.x, k.y),
                .p384 => |c| return k.curve == 0x0004 and samePoint(&c.toUncompressedSec1(), k.x, k.y),
                else => return false,
            },
        }
    }

    /// Part 1 section 16: the algorithm's number, then the hash of the public area.
    pub fn hasName(p: Public, name: []const u8, allow_sha1: bool) bool {
        const sha2 = std.crypto.hash.sha2;
        return switch (p.name_algorithm) {
            alg.sha1 => allow_sha1 and p.nameIs(std.crypto.hash.Sha1, name),
            alg.sha256 => p.nameIs(sha2.Sha256, name),
            alg.sha384 => p.nameIs(sha2.Sha384, name),
            alg.sha512 => p.nameIs(sha2.Sha512, name),
            else => false,
        };
    }

    fn nameIs(p: Public, comptime Hash: type, name: []const u8) bool {
        var expected: [2 + Hash.digest_length]u8 = undefined;
        std.mem.writeInt(u16, expected[0..2], p.name_algorithm, .big);
        Hash.hash(p.raw, expected[2..], .{});
        return std.mem.eql(u8, &expected, name);
    }
};

/// A TPM may leave out leading zeros.
fn samePoint(sec1: []const u8, x: []const u8, y: []const u8) bool {
    const len = (sec1.len - 1) / 2;
    const zero: []const u8 = &.{0};
    return std.mem.eql(u8, std.mem.trimStart(u8, sec1[1..][0..len], zero), std.mem.trimStart(u8, x, zero)) and
        std.mem.eql(u8, std.mem.trimStart(u8, sec1[1 + len ..], zero), std.mem.trimStart(u8, y, zero));
}

/// What TPM2_Certify signed.
pub const Certify = struct {
    extra_data: []const u8,
    name: []const u8,

    pub fn parse(bytes: []const u8) Error!Certify {
        var r: Reader = .{ .rest = bytes };
        // TPM_GENERATED_VALUE: made inside a TPM, not handed to it for signing.
        if (try r.int(u32) != 0xff544347) return error.BadTpmStructure;
        // TPM_ST_ATTEST_CERTIFY
        if (try r.int(u16) != 0x8017) return error.BadTpmStructure;
        _ = try r.sized(); // qualifiedSigner
        const extra_data = try r.sized();
        _ = try r.take(17); // clockInfo
        _ = try r.take(8); // firmwareVersion
        const name = try r.sized();
        _ = try r.sized(); // qualifiedName
        if (r.rest.len != 0) return error.BadTpmStructure;
        return .{ .extra_data = extra_data, .name = name };
    }
};
