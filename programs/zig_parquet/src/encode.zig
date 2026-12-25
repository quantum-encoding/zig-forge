//! The encodings, in the direction of the file. Each appends to a list.

const std = @import("std");
const bits = @import("bits.zig");

const Allocator = std.mem.Allocator;
const List = std.ArrayList(u8);
pub const Error = error{OutOfMemory};

pub fn varint(gpa: Allocator, out: *List, value: u64) Error!void {
    var v = value;
    var b: [10]u8 = undefined;
    var n: usize = 0;
    while (v >= 0x80) : (v >>= 7) {
        b[n] = @as(u8, @truncate(v)) | 0x80;
        n += 1;
    }
    b[n] = @truncate(v);
    try out.appendSlice(gpa, b[0 .. n + 1]);
}

pub fn zigzag(v: i64) u64 {
    return @bitCast((v << 1) ^ (v >> 63));
}

/// Values with `width` bits each, the lowest first. Zeros fill the last byte.
pub fn pack(comptime T: type, gpa: Allocator, out: *List, in: []const T, width: u7) Error!void {
    const size = bits.size(in.len, width);
    try out.ensureUnusedCapacity(gpa, size + 8);
    const to = out.unusedCapacitySlice();
    var held: u64 = 0;
    var n: u7 = 0;
    var at: usize = 0;
    for (in) |x| {
        const v: u64 = x;
        std.debug.assert(width == 64 or v >> @intCast(width) == 0);
        held |= std.math.shl(u64, v, n);
        n += width;
        if (n >= 64) {
            std.mem.writeInt(u64, to[at..][0..8], held, .little);
            at += 8;
            n -= 64;
            held = std.math.shr(u64, v, width - n);
        }
    }
    std.mem.writeInt(u64, to[at..][0..8], held, .little);
    out.items.len += size;
}

/// The bits that a value up to `most` needs.
pub fn widthOf(most: u64) u7 {
    return 64 - @as(u7, @clz(most));
}

/// Runs of at least eight equal values, and groups of eight packed ones between them.
pub fn hybrid(comptime T: type, gpa: Allocator, out: *List, in: []const T, width: u7) Error!void {
    var i: usize = 0;
    // Values from here to `i` are to be packed, always a multiple of eight.
    var waiting: usize = 0;
    while (i < in.len) {
        var n: usize = 1;
        while (i + n < in.len and in[i + n] == in[i]) n += 1;
        // The groups before the run end only after eight, so it gives some of its own.
        const fill = (8 - (i - waiting) % 8) % 8;
        if (n >= fill + 8) {
            i += fill;
            try packed_(T, gpa, out, in[waiting..i], width);
            try varint(gpa, out, @as(u64, n - fill) << 1);
            try out.ensureUnusedCapacity(gpa, 8);
            std.mem.writeInt(u64, out.unusedCapacitySlice()[0..8], in[i], .little);
            out.items.len += (@as(usize, width) + 7) / 8;
            i += n - fill;
            waiting = i;
        } else i += n;
    }
    try packed_(T, gpa, out, in[waiting..], width);
}

fn packed_(comptime T: type, gpa: Allocator, out: *List, in: []const T, width: u7) Error!void {
    if (in.len == 0) return;
    const whole = in.len / 8 * 8;
    try varint(gpa, out, (in.len + 7) / 8 << 1 | 1);
    try pack(T, gpa, out, in[0..whole], width);
    if (whole == in.len) return;
    var last: [8]T = @splat(0);
    @memcpy(last[0 .. in.len - whole], in[whole..]);
    try pack(T, gpa, out, &last, width);
}

const block = 128;
const minis = 4;
const mini = block / minis;

/// DELTA_BINARY_PACKED, of the integers' bits.
pub fn delta(comptime T: type, gpa: Allocator, out: *List, in: []const T) Error!void {
    const I = if (T == u32) i32 else i64;
    try varint(gpa, out, block);
    try varint(gpa, out, minis);
    try varint(gpa, out, in.len);
    try varint(gpa, out, zigzag(if (in.len > 0) @as(I, @bitCast(in[0])) else 0));
    var i: usize = 1;
    while (i < in.len) {
        var d: [block]T = @splat(0);
        const n = @min(block, in.len - i);
        var least: I = std.math.maxInt(I);
        for (d[0..n], in[i..][0..n], in[i - 1 ..][0..n]) |*x, v, before| {
            x.* = v -% before;
            least = @min(least, @as(I, @bitCast(x.*)));
        }
        for (d[0..n]) |*x| x.* -%= @bitCast(least);
        try varint(gpa, out, zigzag(least));
        const used = (n + mini - 1) / mini;
        var widths: [minis]u8 = @splat(0);
        for (widths[0..used], 0..) |*w, k| {
            var all: T = 0;
            for (d[k * mini ..][0..mini]) |x| all |= x;
            w.* = widthOf(all);
        }
        try out.appendSlice(gpa, &widths);
        for (widths[0..used], 0..) |w, k| try pack(T, gpa, out, d[k * mini ..][0..mini], @intCast(w));
        i += n;
    }
}

/// How many bytes two strings have in common at their beginning.
pub fn common(a: []const u8, b: []const u8) usize {
    return std.mem.findDiff(u8, a, b) orelse a.len;
}

/// First the first bytes of all values, then the second ones, and so on.
pub fn split(gpa: Allocator, out: *List, in: []const u8, size: usize) Error!void {
    const n = in.len / size;
    const to = try out.addManyAsSlice(gpa, in.len);
    for (0..size) |k| {
        for (to[k * n ..][0..n], 0..) |*o, i| o.* = in[i * size + k];
    }
}

const testing = std.testing;

test "the examples of Encodings.md" {
    const gpa = testing.allocator;
    var out: List = .empty;
    defer out.deinit(gpa);
    // "The numbers 1 through 7 using bit width 3", with a 0 before them.
    try pack(u8, gpa, &out, &.{ 0, 1, 2, 3, 4, 5, 6, 7 }, 3);
    try testing.expectEqualSlices(u8, &.{ 0b10001000, 0b11000110, 0b11111010 }, out.items);
    out.clearRetainingCapacity();
    try hybrid(u8, gpa, &out, &.{ 0, 1, 2, 3, 4, 5, 6, 7 }, 3);
    try testing.expectEqualSlices(u8, &.{ 3, 0b10001000, 0b11000110, 0b11111010 }, out.items);
    out.clearRetainingCapacity();
    // The examples have the values 1, 2, 3, 4, 5 and 7, 5, 3, 1, 2, 3, 4, 5: deltas of 1 with
    // a least delta of 1; and least delta -2 with the packed values 0, 0, 0, 3, 3, 3, 3.
    try delta(u32, gpa, &out, &.{ 1, 2, 3, 4, 5 });
    try testing.expectEqualSlices(u8, &.{ 0x80, 1, 4, 5, 2, 2, 0, 0, 0, 0 }, out.items);
    out.clearRetainingCapacity();
    try delta(u64, gpa, &out, &.{ 7, 5, 3, 1, 2, 3, 4, 5 });
    try testing.expectEqualSlices(u8, &[_]u8{ 0x80, 1, 4, 8, 14, 3, 2, 0, 0, 0, 0b11_00_00_00, 0b00_11_11_11 } ++ &@as([6]u8, @splat(0)), out.items);
    out.clearRetainingCapacity();
    // BYTE_STREAM_SPLIT, three values of four bytes.
    try split(gpa, &out, &.{ 0xaa, 0xbb, 0xcc, 0xdd, 0x00, 0x11, 0x22, 0x33, 0xa3, 0xb4, 0xc5, 0xd6 }, 4);
    try testing.expectEqualSlices(u8, &.{ 0xaa, 0x00, 0xa3, 0xbb, 0x11, 0xb4, 0xcc, 0x22, 0xc5, 0xdd, 0x33, 0xd6 }, out.items);
}

test "what is encoded, decoded" {
    const Hybrid = @import("hybrid.zig").Hybrid;
    const Delta = @import("delta.zig").Delta;
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    var out: List = .empty;
    defer out.deinit(gpa);
    for (0..3000) |round| {
        const width: u7 = @intCast(round % 65);
        var in: [400]u64 = undefined;
        const n = r.uintAtMost(usize, in.len);
        var v: u64 = 0;
        for (in[0..n]) |*x| {
            if (r.uintLessThan(u8, 20) < round % 21) v = if (width == 0) 0 else r.int(u64) >> @intCast(64 - width);
            x.* = v;
        }
        var got: [400]u64 = undefined;
        out.clearRetainingCapacity();
        try delta(u64, gpa, &out, in[0..n]);
        var d: Delta(u64) = try .init(out.items);
        try testing.expectEqual(out.items.len, try d.end());
        try d.read(got[0..n]);
        try testing.expectEqualSlices(u64, in[0..n], got[0..n]);
        if (width > 32) continue;
        var small: [400]u32 = undefined;
        for (small[0..n], in[0..n]) |*s, x| s.* = @intCast(x);
        var back: [400]u32 = undefined;
        out.clearRetainingCapacity();
        try hybrid(u32, gpa, &out, small[0..n], width);
        var h: Hybrid = try .init(out.items, width);
        try h.read(u32, back[0..n]);
        try testing.expectEqualSlices(u32, small[0..n], back[0..n]);
        try testing.expectEqual(out.items.len, h.at);
        out.clearRetainingCapacity();
        try delta(u32, gpa, &out, small[0..n]);
        var e: Delta(u32) = try .init(out.items);
        try e.read(back[0..n]);
        try testing.expectEqualSlices(u32, small[0..n], back[0..n]);
    }
}
