//! The three CRCs ext4 and jbd2 use, in their raw form: the caller passes the running value
//! and nothing is inverted at the end, because ext4 stores it that way and chains seeds.

const std = @import("std");

fn reflectedTables(comptime poly: u32) [8][256]u32 {
    @setEvalBranchQuota(100_000);
    var t: [8][256]u32 = undefined;
    for (0..256) |i| {
        var c: u32 = i;
        for (0..8) |_| c = if (c & 1 != 0) (c >> 1) ^ poly else c >> 1;
        t[0][i] = c;
    }
    for (1..8) |k| for (0..256) |i| {
        const p = t[k - 1][i];
        t[k][i] = (p >> 8) ^ t[0][p & 0xff];
    };
    return t;
}

const castagnoli = reflectedTables(0x82F63B78);

/// CRC-32C, slicing by 8. ext4 starts with `~0` (or a seed from a previous call).
pub fn crc32c(seed: u32, data: []const u8) u32 {
    const t = &castagnoli;
    var c = seed;
    var b = data;
    while (b.len >= 8) : (b = b[8..]) {
        const lo = c ^ std.mem.readInt(u32, b[0..4], .little);
        const hi = std.mem.readInt(u32, b[4..8], .little);
        c = t[7][lo & 0xff] ^ t[6][(lo >> 8) & 0xff] ^ t[5][(lo >> 16) & 0xff] ^ t[4][lo >> 24] ^
            t[3][hi & 0xff] ^ t[2][(hi >> 8) & 0xff] ^ t[1][(hi >> 16) & 0xff] ^ t[0][hi >> 24];
    }
    for (b) |x| c = t[0][(c ^ x) & 0xff] ^ (c >> 8);
    return c;
}

pub fn crc32cInt(seed: u32, comptime T: type, v: T) u32 {
    var b: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &b, v, .little);
    return crc32c(seed, &b);
}

const crc16_table = blk: {
    @setEvalBranchQuota(10_000);
    var t: [256]u16 = undefined;
    for (0..256) |i| {
        var c: u16 = i;
        for (0..8) |_| c = if (c & 1 != 0) (c >> 1) ^ 0xA001 else c >> 1;
        t[i] = c;
    }
    break :blk t;
};

/// CRC-16/ARC polynomial, for `uninit_bg` group descriptor checksums.
pub fn crc16(seed: u16, data: []const u8) u16 {
    var c = seed;
    for (data) |x| c = crc16_table[(c ^ x) & 0xff] ^ (c >> 8);
    return c;
}

const crc32be_table = blk: {
    @setEvalBranchQuota(10_000);
    var t: [256]u32 = undefined;
    for (0..256) |i| {
        var c: u32 = @as(u32, i) << 24;
        for (0..8) |_| c = if (c & 0x8000_0000 != 0) (c << 1) ^ 0x04C1_1DB7 else c << 1;
        t[i] = c;
    }
    break :blk t;
};

/// CRC-32, most significant bit first, for jbd2's original (v1) commit checksum.
pub fn crc32be(seed: u32, data: []const u8) u32 {
    var c = seed;
    for (data) |x| c = crc32be_table[(c >> 24) ^ x] ^ (c << 8);
    return c;
}

test "check values from the CRC RevEng catalogue" {
    // https://reveng.sourceforge.io/crc-catalogue/ : CRC-32/ISCSI, CRC-16/ARC, CRC-32/MPEG-2.
    const s = "123456789";
    try std.testing.expectEqual(@as(u32, 0xE3069283), ~crc32c(~@as(u32, 0), s));
    try std.testing.expectEqual(@as(u16, 0xBB3D), crc16(0, s));
    try std.testing.expectEqual(@as(u32, 0x0376E6E7), crc32be(~@as(u32, 0), s));
}

test "crc32c: RFC 3720 B.4 vectors" {
    const zeros: [32]u8 = @splat(0);
    const ones: [32]u8 = @splat(0xff);
    var inc: [32]u8 = undefined;
    for (&inc, 0..) |*b, i| b.* = @intCast(i);
    try std.testing.expectEqual(@as(u32, 0x8A9136AA), ~crc32c(~@as(u32, 0), &zeros));
    try std.testing.expectEqual(@as(u32, 0x62A8AB43), ~crc32c(~@as(u32, 0), &ones));
    try std.testing.expectEqual(@as(u32, 0x46DD794E), ~crc32c(~@as(u32, 0), &inc));
}
