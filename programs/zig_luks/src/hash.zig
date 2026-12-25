//! The hash functions a LUKS2 header may name, all from std.crypto.
const std = @import("std");
const h = std.crypto.hash;

pub const Hash = enum {
    sha1,
    sha224,
    sha256,
    sha384,
    sha512,
    @"sha3-224",
    @"sha3-256",
    @"sha3-384",
    @"sha3-512",
    @"blake2b-512",
    @"blake2s-256",

    pub const max_digest = 64;

    pub fn Type(comptime a: Hash) type {
        return switch (a) {
            .sha1 => h.Sha1,
            .sha224 => h.sha2.Sha224,
            .sha256 => h.sha2.Sha256,
            .sha384 => h.sha2.Sha384,
            .sha512 => h.sha2.Sha512,
            .@"sha3-224" => h.sha3.Sha3_224,
            .@"sha3-256" => h.sha3.Sha3_256,
            .@"sha3-384" => h.sha3.Sha3_384,
            .@"sha3-512" => h.sha3.Sha3_512,
            .@"blake2b-512" => h.blake2.Blake2b512,
            .@"blake2s-256" => h.blake2.Blake2s256,
        };
    }

    pub fn parse(text: []const u8) ?Hash {
        return std.meta.stringToEnum(Hash, text);
    }

    pub fn name(a: Hash) []const u8 {
        return @tagName(a);
    }

    pub fn digestLength(a: Hash) usize {
        return switch (a) {
            inline else => |t| Type(t).digest_length,
        };
    }

    /// Hash the concatenation of `parts`; returns the digest inside `out`.
    pub fn digest(a: Hash, parts: []const []const u8, out: *[max_digest]u8) []u8 {
        switch (a) {
            inline else => |t| {
                const H = Type(t);
                var state = H.init(.{});
                for (parts) |p| state.update(p);
                state.final(out[0..H.digest_length]);
                return out[0..H.digest_length];
            },
        }
    }
};
