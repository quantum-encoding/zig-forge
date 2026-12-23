//! Checksum algorithms behind one streaming interface. Most hashes are Zig's own;
//! here are only SM3 and the CRCs, which it lacks or does one byte at a time, and in
//! sha.zig those that processors have instructions for.

const std = @import("std");
const h = std.crypto.hash;
const sha = @import("sha.zig");

pub const Alg = enum {
    bsd,
    sysv,
    crc,
    crc32b,
    md5,
    sha1,
    sha224,
    sha256,
    sha384,
    sha512,
    blake2b,
    sm3,
    blake2s,
    blake3,

    /// The name used in BSD-style lines, "SHA256 (file) = ...".
    pub fn tag(a: Alg) []const u8 {
        return switch (a) {
            .bsd => "BSD",
            .sysv => "SYSV",
            .crc => "CRC",
            .crc32b => "CRC32B",
            .md5 => "MD5",
            .sha1 => "SHA1",
            .sha224 => "SHA224",
            .sha256 => "SHA256",
            .sha384 => "SHA384",
            .sha512 => "SHA512",
            .blake2b => "BLAKE2b",
            .sm3 => "SM3",
            .blake2s => "BLAKE2s",
            .blake3 => "BLAKE3",
        };
    }

    /// Digest length in bytes; for BLAKE2b the longest and usual one.
    pub fn bytes(a: Alg) usize {
        return switch (a) {
            .bsd, .sysv => 2,
            .crc, .crc32b => 4,
            .md5 => 16,
            .sha1 => 20,
            .sha224 => 28,
            .sha256, .sm3, .blake2s, .blake3 => 32,
            .sha384 => 48,
            .sha512, .blake2b => 64,
        };
    }

    /// Sums too weak to verify a file with; `--check` refuses them.
    pub fn isLegacy(a: Alg) bool {
        return switch (a) {
            .bsd, .sysv, .crc, .crc32b => true,
            else => false,
        };
    }
};

pub const max_bytes = 64;

pub const Hasher = struct {
    state: State,
    /// Input bytes so far.
    len: u64 = 0,

    const State = union(Alg) {
        bsd: u16,
        sysv: u32,
        crc: u32,
        crc32b: Crc32,
        md5: h.Md5,
        sha1: sha.Sha1,
        sha224: sha.Sha224,
        sha256: sha.Sha256,
        sha384: h.sha2.Sha384,
        sha512: h.sha2.Sha512,
        blake2b: h.blake2.Blake2b512,
        sm3: Sm3,
        blake2s: h.blake2.Blake2s256,
        blake3: h.Blake3,
    };

    /// `size` is the digest length in bytes, which matters only for BLAKE2b.
    pub fn init(a: Alg, size: usize) Hasher {
        return .{
            .state = switch (a) {
                .bsd => .{ .bsd = 0 },
                .sysv => .{ .sysv = 0 },
                .crc => .{ .crc = 0 },
                .crc32b => .{ .crc32b = .init() },
                // The length is part of BLAKE2b's parameters, so a short digest is not
                // a prefix of the long one.
                .blake2b => .{ .blake2b = .init(.{ .expected_out_bits = size * 8 }) },
                inline else => |t| @unionInit(State, @tagName(t), .init(.{})),
            },
        };
    }

    pub fn update(x: *Hasher, b: []const u8) void {
        x.len +%= b.len;
        switch (x.state) {
            .bsd => |*s| {
                var c = s.*;
                for (b) |v| c = std.math.rotr(u16, c, 1) +% v;
                s.* = c;
            },
            .sysv => |*s| {
                var c = s.*;
                for (b) |v| c +%= v;
                s.* = c;
            },
            .crc => |*s| s.* = crcUpdate(s.*, b),
            inline else => |*s| s.update(b),
        }
    }

    /// The digest, most significant byte first for the numeric sums.
    pub fn final(x: *Hasher, out: *[max_bytes]u8) void {
        switch (x.state) {
            .bsd => |s| std.mem.writeInt(u16, out[0..2], s, .big),
            .sysv => |s| {
                const r = (s & 0xffff) + (s >> 16);
                std.mem.writeInt(u16, out[0..2], @truncate((r & 0xffff) + (r >> 16)), .big);
            },
            .crc => |s| {
                // POSIX appends the length, least significant byte first, without
                // leading zero bytes, and complements the result.
                var c = s;
                var n = x.len;
                while (n != 0) : (n >>= 8) c = crcUpdate(c, &.{@truncate(n)});
                std.mem.writeInt(u32, out[0..4], ~c, .big);
            },
            .crc32b => |*s| std.mem.writeInt(u32, out[0..4], s.final(), .big),
            inline else => |*s| s.final(out[0..@TypeOf(s.*).digest_length]),
        }
    }
};

// ── CRC of POSIX cksum ──────────────────────────────────────────────────────

/// tables[k][b] is the CRC of byte b followed by k zero bytes.
const crc_tables: [8][256]u32 = blk: {
    @setEvalBranchQuota(40000);
    var t: [8][256]u32 = undefined;
    for (0..256) |i| {
        var c: u32 = @as(u32, i) << 24;
        for (0..8) |_| c = if (c >> 31 != 0) (c << 1) ^ 0x04c11db7 else c << 1;
        t[0][i] = c;
    }
    for (1..8) |k| for (0..256) |i| {
        t[k][i] = (t[k - 1][i] << 8) ^ t[0][t[k - 1][i] >> 24];
    };
    break :blk t;
};

fn crcUpdate(start: u32, b: []const u8) u32 {
    const t = &crc_tables;
    var c = start;
    var i: usize = 0;
    while (b.len - i >= 8) : (i += 8) {
        const x = c ^ std.mem.readInt(u32, b[i..][0..4], .big);
        const y = std.mem.readInt(u32, b[i + 4 ..][0..4], .big);
        c = t[7][x >> 24] ^ t[6][x >> 16 & 255] ^ t[5][x >> 8 & 255] ^ t[4][x & 255] ^
            t[3][y >> 24] ^ t[2][y >> 16 & 255] ^ t[1][y >> 8 & 255] ^ t[0][y & 255];
    }
    for (b[i..]) |v| c = (c << 8) ^ t[0][(c >> 24) ^ v];
    return c;
}

// ── Reflected CRCs, of gzip and xz ──────────────────────────────────────────

/// CRC-32/ISO-HDLC, as in gzip, zip and PNG.
pub const Crc32 = Reflected(u32, 0xedb88320);
/// CRC-64/XZ.
pub const Crc64 = Reflected(u64, 0xc96c5795d7870f42);

/// A CRC with the lowest bit first, initial value and final inversion all ones.
/// Takes eight bytes at a time.
fn Reflected(comptime T: type, comptime poly: T) type {
    return struct {
        const Self = @This();
        c: T = ~@as(T, 0),

        /// tables[k][b] is the CRC of byte b followed by k zero bytes.
        const tables: [8][256]T = blk: {
            @setEvalBranchQuota(40000);
            var t: [8][256]T = undefined;
            for (0..256) |i| {
                var c: T = i;
                for (0..8) |_| c = if (c & 1 != 0) (c >> 1) ^ poly else c >> 1;
                t[0][i] = c;
            }
            for (1..8) |k| for (0..256) |i| {
                t[k][i] = (t[k - 1][i] >> 8) ^ t[0][t[k - 1][i] & 255];
            };
            break :blk t;
        };

        pub fn init() Self {
            return .{};
        }

        pub fn update(x: *Self, b: []const u8) void {
            const t = &tables;
            var c = x.c;
            var i: usize = 0;
            while (b.len - i >= 8) : (i += 8) {
                const v = std.mem.readInt(u64, b[i..][0..8], .little) ^ c;
                c = t[7][@intCast(v & 255)] ^ t[6][@intCast(v >> 8 & 255)] ^
                    t[5][@intCast(v >> 16 & 255)] ^ t[4][@intCast(v >> 24 & 255)] ^
                    t[3][@intCast(v >> 32 & 255)] ^ t[2][@intCast(v >> 40 & 255)] ^
                    t[1][@intCast(v >> 48 & 255)] ^ t[0][@intCast(v >> 56)];
            }
            for (b[i..]) |v| c = (c >> 8) ^ t[0][@intCast((c ^ v) & 255)];
            x.c = c;
        }

        pub fn final(x: Self) T {
            return ~x.c;
        }

        pub fn hash(b: []const u8) T {
            var x: Self = .{};
            x.update(b);
            return x.final();
        }
    };
}

// ── SM3, GB/T 32905-2016 ────────────────────────────────────────────────────

pub const Sm3 = struct {
    pub const digest_length = 32;
    pub const block_length = 64;
    pub const Options = struct {};

    s: [8]u32 = .{
        0x7380166f, 0x4914b2b9, 0x172442d7, 0xda8a0600,
        0xa96f30bc, 0x163138aa, 0xe38dee4d, 0xb0fb0e4e,
    },
    buf: [64]u8 = undefined,
    fill: usize = 0,
    len: u64 = 0,

    pub fn init(_: Options) Sm3 {
        return .{};
    }

    pub fn update(d: *Sm3, input: []const u8) void {
        var b = input;
        d.len +%= b.len;
        if (d.fill > 0) {
            const n = @min(64 - d.fill, b.len);
            @memcpy(d.buf[d.fill..][0..n], b[0..n]);
            d.fill += n;
            b = b[n..];
            if (d.fill < 64) return;
            d.block(&d.buf);
            d.fill = 0;
        }
        while (b.len >= 64) : (b = b[64..]) d.block(b[0..64]);
        @memcpy(d.buf[0..b.len], b);
        d.fill = b.len;
    }

    pub fn final(d: *Sm3, out: *[32]u8) void {
        d.buf[d.fill] = 0x80;
        @memset(d.buf[d.fill + 1 ..], 0);
        if (d.fill >= 56) {
            d.block(&d.buf);
            @memset(&d.buf, 0);
        }
        std.mem.writeInt(u64, d.buf[56..64], d.len *% 8, .big);
        d.block(&d.buf);
        for (d.s, 0..) |v, i| std.mem.writeInt(u32, out[i * 4 ..][0..4], v, .big);
    }

    fn rol(x: u32, comptime n: u5) u32 {
        return std.math.rotl(u32, x, n);
    }

    fn block(d: *Sm3, b: *const [64]u8) void {
        var w: [68]u32 = undefined;
        for (w[0..16], 0..) |*x, i| x.* = std.mem.readInt(u32, b[i * 4 ..][0..4], .big);
        for (16..68) |j| {
            const x = w[j - 16] ^ w[j - 9] ^ rol(w[j - 3], 15);
            w[j] = x ^ rol(x, 15) ^ rol(x, 23) ^ rol(w[j - 13], 7) ^ w[j - 6];
        }
        var v = d.s;
        for (0..64) |j| {
            const low = j < 16;
            const t: u32 = if (low) 0x79cc4519 else 0x7a879d8a;
            const a12 = rol(v[0], 12);
            const ss1 = rol(a12 +% v[4] +% std.math.rotl(u32, t, j % 32), 7);
            const ff = if (low) v[0] ^ v[1] ^ v[2] else (v[0] & v[1]) | (v[0] & v[2]) | (v[1] & v[2]);
            const gg = if (low) v[4] ^ v[5] ^ v[6] else (v[4] & v[5]) | (~v[4] & v[6]);
            const tt1 = ff +% v[3] +% (ss1 ^ a12) +% (w[j] ^ w[j + 4]);
            const tt2 = gg +% v[7] +% ss1 +% w[j];
            const o = v;
            v = .{ tt1, o[0], rol(o[1], 9), o[2], tt2 ^ rol(tt2, 9) ^ rol(tt2, 17), o[4], rol(o[5], 19), o[6] };
        }
        for (&d.s, v) |*x, y| x.* ^= y;
    }
};

// ── Tests against published vectors ─────────────────────────────────────────

fn expect(a: Alg, size: usize, input: []const u8, hex: []const u8) !void {
    // Every split of the input must give the same digest.
    for ([_]usize{ 1, 3, 63, 64, 65, 4096 }) |step| {
        var x: Hasher = .init(a, size);
        var i: usize = 0;
        while (i < input.len) : (i += step) x.update(input[i..@min(i + step, input.len)]);
        var out: [max_bytes]u8 = undefined;
        x.final(&out);
        var want: [max_bytes]u8 = undefined;
        try std.testing.expectEqualSlices(u8, try std.fmt.hexToBytes(&want, hex), out[0..size]);
    }
}

test {
    _ = sha;
}

test "published vectors" {
    const two = "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq";
    const four = "abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu";
    // RFC 1321, section A.5
    try expect(.md5, 16, "", "d41d8cd98f00b204e9800998ecf8427e");
    try expect(.md5, 16, "abc", "900150983cd24fb0d6963f7d28e17f72");
    try expect(.md5, 16, "12345678901234567890123456789012345678901234567890123456789012345678901234567890", "57edf4a22be3c955ac49da2e2107b67a");
    // FIPS 180-4 examples
    try expect(.sha1, 20, "abc", "a9993e364706816aba3e25717850c26c9cd0d89d");
    try expect(.sha1, 20, two, "84983e441c3bd26ebaae4aa1f95129e5e54670f1");
    try expect(.sha224, 28, "abc", "23097d223405d8228642a477bda255b32aadbce4bda0b3f7e36c9da7");
    try expect(.sha224, 28, two, "75388b16512776cc5dba5da1fd890150b0c6455cb4f58b1952522525");
    try expect(.sha256, 32, "", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
    try expect(.sha256, 32, "abc", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    try expect(.sha256, 32, two, "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1");
    try expect(.sha384, 48, "abc", "cb00753f45a35e8bb5a03d699ac65007272c32ab0eded1631a8b605a43ff5bed8086072ba1e7cc2358baeca134c825a7");
    try expect(.sha384, 48, four, "09330c33f71147e83d192fc782cd1b4753111b173b3b05d22fa08086e3b0f712fcc7c71a557e2db966c3e9fa91746039");
    try expect(.sha512, 64, "abc", "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f");
    try expect(.sha512, 64, four, "8e959b75dae313da8cf4f72814fc143f8f7779c6eb9f7fa17299aeadb6889018501d289e4900f7e4331b99dec4b5433ac7d329eeb6dd26545e96e55b874be909");
    // RFC 7693, appendices A and B
    try expect(.blake2b, 64, "abc", "ba80a53f981c4d0d6a2797b69f12f6e94c212f14685ac4b74b12bb6fdbffa2d17d87c5392aab792dc252d5de4533cc9518d38aa8dbf1925ab92386edd4009923");
    try expect(.blake2s, 32, "abc", "508c5e8c327c14e2e1a72ba34eeb452f37458b209ed63a294d999b4c86675982");
    // GB/T 32905-2016, appendix A
    try expect(.sm3, 32, "abc", "66c7f0f462eeedd9d1f2d46bdc10e4e24167c4875cf2f7a2297da02b8f4ba8e0");
    try expect(.sm3, 32, "abcdabcdabcdabcdabcdabcdabcdabcdabcdabcdabcdabcdabcdabcdabcdabcd", "debe9ff92275b8a138604889c18e5a4d6fdb70e5387e5765293dcba39c0c5732");
    // The BLAKE3 team's test_vectors.json, input lengths 0 and 1
    try expect(.blake3, 32, "", "af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262");
    try expect(.blake3, 32, "\x00", "2d3adedff11b61f14c886e35afa036736dcd87a74d27b5c1510225d0f592e213");
    // The check values of CRC-32/CKSUM (without its length bytes) and CRC-32/ISO-HDLC
    try std.testing.expectEqual(0x765e7680, ~crcUpdate(0, "123456789"));
    try expect(.crc32b, 4, "123456789", "cbf43926");
    // Check value of CRC-64/XZ, from the xz file format's own code and the CRC catalogue
    try std.testing.expectEqual(0x995dc9bbdf1939fa, Crc64.hash("123456789"));
    // POSIX cksum of nothing
    try expect(.crc, 4, "", "ffffffff");
}

test "a million letters" {
    // FIPS 180-4 examples and RFC 1321-era test suites
    const x = [_]struct { Alg, []const u8 }{
        .{ .sha1, "34aa973cd4c4daa4f61eeb2bdbad27316534016f" },
        .{ .sha256, "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0" },
        .{ .sha512, "e718483d0ce769644e2e42c7bc15b4638e1f98b13b2044285632a803afa973ebde0ff244877ea60a4cb0432ce577c31beb009c5c2c49aa2e4eadb217ad8cc09b" },
    };
    const a: [1000]u8 = @splat('a');
    for (x) |v| {
        var k: Hasher = .init(v[0], v[0].bytes());
        for (0..1000) |_| k.update(&a);
        var out: [max_bytes]u8 = undefined;
        k.final(&out);
        var want: [max_bytes]u8 = undefined;
        try std.testing.expectEqualSlices(u8, try std.fmt.hexToBytes(&want, v[1]), out[0..v[0].bytes()]);
    }
}
