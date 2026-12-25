//! CRC-64/XZ, the ECMA-182 polynomial reflected, eight bytes at a time. That of std has
//! different names in different versions, and takes them one by one.

const std = @import("std");

const Crc64 = @This();

const tables: [8][256]u64 = blk: {
    @setEvalBranchQuota(40000);
    var t: [8][256]u64 = undefined;
    for (&t[0], 0..) |*x, i| {
        var c: u64 = i;
        for (0..8) |_| c = (c >> 1) ^ (0xc96c5795d7870f42 & (0 -% (c & 1)));
        x.* = c;
    }
    for (1..8) |k| for (0..256) |i| {
        t[k][i] = (t[k - 1][i] >> 8) ^ t[0][t[k - 1][i] & 255];
    };
    break :blk t;
};

c: u64 = ~@as(u64, 0),

pub fn init() Crc64 {
    return .{};
}

pub fn update(h: *Crc64, b: []const u8) void {
    var c = h.c;
    var i: usize = 0;
    while (i + 8 <= b.len) : (i += 8) {
        c ^= std.mem.readInt(u64, b[i..][0..8], .little);
        var next: u64 = 0;
        inline for (0..8) |k| next ^= tables[7 - k][c >> (8 * k) & 255];
        c = next;
    }
    for (b[i..]) |x| c = (c >> 8) ^ tables[0][(c ^ x) & 255];
    h.c = c;
}

pub fn final(h: Crc64) u64 {
    return ~h.c;
}

test "the check value of the catalogue of parametrised CRC algorithms" {
    // https://reveng.sourceforge.io/crc-catalogue/17plus.htm#crc.cat.crc-64-xz
    const text = "123456789";
    for (0..text.len + 1) |n| {
        var h: Crc64 = .init();
        h.update(text[0..n]);
        h.update(text[n..]);
        try std.testing.expectEqual(0x995dc9bbdf1939fa, h.final());
    }
}
