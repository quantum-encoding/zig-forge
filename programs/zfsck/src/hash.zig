//! Directory index (htree) name hashes. The versions are the on-disk `hash_version` values;
//! `signed` matters because the original code hashed `char`, whose sign depends on the CPU
//! (the superblock's flags field records which).

const std = @import("std");

pub const Version = enum(u8) {
    legacy = 0,
    half_md4 = 1,
    tea = 2,
    legacy_unsigned = 3,
    half_md4_unsigned = 4,
    tea_unsigned = 5,
    siphash = 6,
    _,
};

pub const Hash = struct { major: u32, minor: u32 };

/// The hash of `name`, or null for a version this library does not compute (siphash needs the
/// directory's encryption key; anything above it is unknown).
pub fn dirHash(version: Version, name: []const u8, seed: [4]u32) ?Hash {
    var buf: [4]u32 = .{ 0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476 };
    if (seed[0] | seed[1] | seed[2] | seed[3] != 0) buf = seed;
    var h: Hash = .{ .major = 0, .minor = 0 };
    const signed = switch (version) {
        .legacy, .half_md4, .tea => true,
        else => false,
    };
    switch (version) {
        .legacy, .legacy_unsigned => h.major = legacy(name, signed),
        .half_md4, .half_md4_unsigned => {
            var rest = name;
            while (true) {
                var in: [8]u32 = undefined;
                fill(rest, &in, signed);
                halfMd4(&buf, &in);
                if (rest.len <= 32) break;
                rest = rest[32..];
            }
            if (name.len == 0) return null;
            h = .{ .major = buf[1], .minor = buf[2] };
        },
        .tea, .tea_unsigned => {
            var rest = name;
            while (true) {
                var in: [4]u32 = undefined;
                fill(rest, &in, signed);
                tea(&buf, &in);
                if (rest.len <= 16) break;
                rest = rest[16..];
            }
            if (name.len == 0) return null;
            h = .{ .major = buf[0], .minor = buf[1] };
        },
        else => return null,
    }
    h.major &= ~@as(u32, 1);
    // The all-ones hash marks the end of the directory for readers, so no name may have it.
    if (h.major == 0xfffffffe) h.major = 0xfffffffc;
    return h;
}

fn ext(c: u8, signed: bool) u32 {
    return if (signed) @bitCast(@as(i32, @as(i8, @bitCast(c)))) else c;
}

fn legacy(name: []const u8, signed: bool) u32 {
    var h0: u32 = 0x12a3fe2d;
    var h1: u32 = 0x37abe8f9;
    for (name) |c| {
        var h = h1 +% (h0 ^ (ext(c, signed) *% 7152373));
        if (h & 0x80000000 != 0) h -%= 0x7fffffff;
        h1 = h0;
        h0 = h;
    }
    return h0 << 1;
}

/// Pack up to 4*out.len bytes of `s` into words, padding with the length.
fn fill(s: []const u8, out: []u32, signed: bool) void {
    const n: u32 = @truncate(s.len);
    var pad: u32 = n | n << 8;
    pad |= pad << 16;
    @memset(out, pad);
    const used = s[0..@min(s.len, out.len * 4)];
    var val = pad;
    for (used, 0..) |c, i| {
        val = ext(c, signed) +% (val << 8);
        if (i % 4 == 3) {
            out[i / 4] = val;
            val = pad;
        }
    }
    if (used.len % 4 != 0) out[used.len / 4] = val;
}

fn tea(buf: *[4]u32, in: *const [4]u32) void {
    var sum: u32 = 0;
    var b0 = buf[0];
    var b1 = buf[1];
    for (0..16) |_| {
        sum +%= 0x9E3779B9;
        b0 +%= ((b1 << 4) +% in[0]) ^ (b1 +% sum) ^ ((b1 >> 5) +% in[1]);
        b1 +%= ((b0 << 4) +% in[2]) ^ (b0 +% sum) ^ ((b0 >> 5) +% in[3]);
    }
    buf[0] +%= b0;
    buf[1] +%= b1;
}

fn halfMd4(buf: *[4]u32, in: *const [8]u32) void {
    const F = struct {
        fn f(x: u32, y: u32, z: u32) u32 {
            return z ^ (x & (y ^ z));
        }
        fn g(x: u32, y: u32, z: u32) u32 {
            return (x & y) +% ((x ^ y) & z);
        }
        fn h(x: u32, y: u32, z: u32) u32 {
            return x ^ y ^ z;
        }
    };
    var v = buf.*;
    const rounds = .{
        .{ F.f, 0, [8]u8{ 0, 1, 2, 3, 4, 5, 6, 7 }, [4]u5{ 3, 7, 11, 19 } },
        .{ F.g, 0x5A827999, [8]u8{ 1, 3, 5, 7, 0, 2, 4, 6 }, [4]u5{ 3, 5, 9, 13 } },
        .{ F.h, 0x6ED9EBA1, [8]u8{ 3, 7, 2, 6, 1, 5, 0, 4 }, [4]u5{ 3, 9, 11, 15 } },
    };
    inline for (rounds) |r| {
        for (r[2], 0..) |word, i| {
            // The register updated cycles a, d, c, b.
            const a = (4 - i % 4) % 4;
            v[a] +%= r[0](v[(a + 1) % 4], v[(a + 2) % 4], v[(a + 3) % 4]) +% in[word] +% r[1];
            v[a] = std.math.rotl(u32, v[a], r[3][i % 4]);
        }
    }
    for (buf, v) |*b, x| b.* +%= x;
}
