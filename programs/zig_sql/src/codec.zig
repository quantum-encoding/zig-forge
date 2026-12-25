//! Bytes on disk: records (a row's values) and order-preserving keys.
//!
//! Record: varint column count, then per value a tag byte and its payload.
//! Key: comparing two encoded keys with memcmp orders them as SQL orders the values.
//! SPEC.md gives both layouts.

const std = @import("std");
const value = @import("value.zig");
const Value = value.Value;
const Collation = value.Collation;
const Allocator = std.mem.Allocator;

pub const DecodeError = error{Corrupt};

pub fn putVarint(out: *std.ArrayList(u8), a: Allocator, v0: u64) Allocator.Error!void {
    var v = v0;
    while (v >= 0x80) : (v >>= 7) try out.append(a, @as(u8, @truncate(v)) | 0x80);
    try out.append(a, @intCast(v));
}

pub fn getVarint(bytes: []const u8, at: *usize) DecodeError!u64 {
    var v: u64 = 0;
    var shift: u7 = 0;
    while (true) : (shift += 7) {
        if (at.* >= bytes.len) return error.Corrupt;
        const b = bytes[at.*];
        at.* += 1;
        // The tenth byte: one bit is left, and it must be the last.
        if (shift == 63 and b > 1) return error.Corrupt;
        v |= @as(u64, b & 0x7f) << @intCast(shift);
        if (b < 0x80) return v;
    }
}

const Tag = struct {
    const null_: u8 = 0;
    const int8: u8 = 1;
    const int16: u8 = 2;
    const int32: u8 = 3;
    const int64: u8 = 4;
    const real: u8 = 5;
    const zero: u8 = 6;
    const one: u8 = 7;
    const text: u8 = 8;
    const blob: u8 = 9;
    /// 0x10 + n: text of n bytes, n < 0xf0.
    const short: u8 = 0x10;
};

pub fn encodeRecord(out: *std.ArrayList(u8), a: Allocator, row: []const Value) Allocator.Error!void {
    try putVarint(out, a, row.len);
    for (row) |v| switch (v) {
        .null => try out.append(a, Tag.null_),
        .int => |i| {
            if (i == 0 or i == 1) {
                try out.append(a, if (i == 0) Tag.zero else Tag.one);
            } else if (std.math.cast(i8, i)) |x| {
                try putInt(out, a, Tag.int8, i8, x);
            } else if (std.math.cast(i16, i)) |x| {
                try putInt(out, a, Tag.int16, i16, x);
            } else if (std.math.cast(i32, i)) |x| {
                try putInt(out, a, Tag.int32, i32, x);
            } else try putInt(out, a, Tag.int64, i64, i);
        },
        .real => |r| try putInt(out, a, Tag.real, u64, @bitCast(r)),
        .text => |t| {
            if (t.len < 0x100 - @as(usize, Tag.short)) {
                try out.append(a, Tag.short + @as(u8, @intCast(t.len)));
            } else {
                try out.append(a, Tag.text);
                try putVarint(out, a, t.len);
            }
            try out.appendSlice(a, t);
        },
        .blob => |b| {
            try out.append(a, Tag.blob);
            try putVarint(out, a, b.len);
            try out.appendSlice(a, b);
        },
    };
}

fn putInt(out: *std.ArrayList(u8), a: Allocator, tag: u8, comptime T: type, v: T) Allocator.Error!void {
    var buf: [1 + @sizeOf(T)]u8 = undefined;
    buf[0] = tag;
    std.mem.writeInt(T, buf[1..], v, .little);
    try out.appendSlice(a, &buf);
}

/// Decode the first `row.len` values of a record (text and blobs point into `bytes`). A
/// record with fewer columns is corrupt.
pub fn decodeRecord(bytes: []const u8, row: []Value) DecodeError!void {
    var at: usize = 0;
    const n = try getVarint(bytes, &at);
    if (n < row.len) return error.Corrupt;
    for (row) |*v| {
        if (at >= bytes.len) return error.Corrupt;
        const tag = bytes[at];
        at += 1;
        v.* = switch (tag) {
            Tag.null_ => .null,
            Tag.zero => .{ .int = 0 },
            Tag.one => .{ .int = 1 },
            Tag.int8 => .{ .int = try getInt(i8, bytes, &at) },
            Tag.int16 => .{ .int = try getInt(i16, bytes, &at) },
            Tag.int32 => .{ .int = try getInt(i32, bytes, &at) },
            Tag.int64 => .{ .int = try getInt(i64, bytes, &at) },
            Tag.real => blk: {
                const r: f64 = @bitCast(try getInt(u64, bytes, &at));
                if (std.math.isNan(r)) return error.Corrupt;
                break :blk .{ .real = r };
            },
            Tag.text => .{ .text = try getBytes(bytes, &at, try getVarint(bytes, &at)) },
            Tag.blob => .{ .blob = try getBytes(bytes, &at, try getVarint(bytes, &at)) },
            10...Tag.short - 1 => return error.Corrupt,
            Tag.short...0xff => .{ .text = try getBytes(bytes, &at, tag - Tag.short) },
        };
    }
}

fn getInt(comptime T: type, bytes: []const u8, at: *usize) DecodeError!T {
    const s = try getBytes(bytes, at, @sizeOf(T));
    return std.mem.readInt(T, s[0..@sizeOf(T)], .little);
}

fn getBytes(bytes: []const u8, at: *usize, n: u64) DecodeError![]const u8 {
    if (n > bytes.len - at.*) return error.Corrupt;
    const s = bytes[at.*..][0..@intCast(n)];
    at.* += s.len;
    return s;
}

// ---- ordered keys -------------------------------------------------------------------

/// First byte of an encoded key value. Gaps leave room; 0x00 and 0xff are never used, so
/// a prefix can be bounded on both sides.
pub const KeyTag = struct {
    pub const null_: u8 = 0x05;
    pub const number: u8 = 0x15;
    pub const text: u8 = 0x25;
    pub const blob: u8 = 0x35;
};

/// Append `v` so that memcmp order of the bytes is SQL order. Equal values (1 and 1.0, or
/// texts equal under `coll`) encode alike.
pub fn encodeKey(out: *std.ArrayList(u8), a: Allocator, v: Value, coll: Collation) Allocator.Error!void {
    switch (v) {
        .null => try out.append(a, KeyTag.null_),
        .int, .real => {
            var buf: [11]u8 = undefined;
            buf[0] = KeyTag.number;
            const n = splitNumber(v);
            std.mem.writeInt(u64, buf[1..9], n.bits, .big);
            std.mem.writeInt(u16, buf[9..11], n.rest, .big);
            try out.appendSlice(a, &buf);
        },
        .text => |t| {
            try out.append(a, KeyTag.text);
            switch (coll) {
                .binary => try escaped(out, a, t, false),
                .nocase => try escaped(out, a, t, true),
                .rtrim => try escaped(out, a, std.mem.trimEnd(u8, t, " "), false),
            }
        },
        .blob => |b| {
            try out.append(a, KeyTag.blob);
            try escaped(out, a, b, false);
        },
    }
}

/// 0x00 becomes 0x00 0xff and the end is 0x00 0x01, so a string sorts before its extensions.
fn escaped(out: *std.ArrayList(u8), a: Allocator, s: []const u8, fold: bool) Allocator.Error!void {
    try out.ensureUnusedCapacity(a, s.len + 2);
    if (!fold and std.mem.findScalar(u8, s, 0) == null) {
        try out.appendSlice(a, s);
    } else for (s) |c| {
        try out.append(a, if (fold) std.ascii.toLower(c) else c);
        if (c == 0) try out.append(a, 0xff);
    }
    try out.appendSlice(a, &.{ 0x00, 0x01 });
}

/// A number as the largest double not above it plus the exact integer distance to it (0 for
/// every double, under 1024 for any i64), so integers beyond 2^53 keep their order.
fn splitNumber(v: Value) struct { bits: u64, rest: u16 } {
    var d: f64 = undefined;
    var rest: u16 = 0;
    switch (v) {
        .real => |r| d = if (r == 0) 0 else r, // -0.0 equals 0
        .int => |i| {
            d = @floatFromInt(i);
            if (@as(i128, @intFromFloat(d)) > i) d = std.math.nextAfter(f64, d, -std.math.inf(f64));
            rest = @intCast(@as(i128, i) - @as(i128, @intFromFloat(d)));
        },
        else => unreachable,
    }
    const b: u64 = @bitCast(d);
    return .{ .bits = if (b >> 63 == 1) ~b else b | (1 << 63), .rest = rest };
}

/// A signed 64-bit integer whose big-endian bytes sort numerically.
pub fn orderedInt(i: i64) [8]u8 {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, @as(u64, @bitCast(i)) ^ (1 << 63), .big);
    return buf;
}

pub fn readOrderedInt(b: *const [8]u8) i64 {
    return @bitCast(std.mem.readInt(u64, b, .big) ^ (1 << 63));
}

/// The least byte string above every string that starts with `key`: increments it in place
/// and returns its new length (0 if there is none).
pub fn successor(key: []u8) usize {
    var n = key.len;
    while (n > 0) : (n -= 1) if (key[n - 1] != 0xff) {
        key[n - 1] += 1;
        return n;
    };
    return 0;
}

test "key order is value order for every pair" {
    const a = std.testing.allocator;
    const vs = [_]Value{
        .null,                                .{ .int = 0 },                    .{ .int = 1 },
        .{ .int = -1 },                       .{ .int = std.math.maxInt(i64) }, .{ .int = std.math.minInt(i64) },
        .{ .int = std.math.maxInt(i64) - 1 }, .{ .int = 9007199254740993 },     .{ .int = 9007199254740992 },
        .{ .int = -9007199254740993 },        .{ .real = 9007199254740992.0 },  .{ .real = 1.0 },
        .{ .real = 1.5 },                     .{ .real = -1.5 },                .{ .real = 9223372036854775808.0 },
        .{ .real = -9223372036854775808.0 },  .{ .real = std.math.inf(f64) },   .{ .real = -std.math.inf(f64) },
        .{ .real = 5e-324 },                  .{ .real = -0.0 },                .{ .text = "" },
        .{ .text = "a" },                     .{ .text = "a\x00" },             .{ .text = "a\x00b" },
        .{ .text = "a\x01" },                 .{ .text = "A" },                 .{ .text = "ab" },
        .{ .text = "a  " },                   .{ .text = "\xff" },              .{ .blob = "" },
        .{ .blob = "\x00" },                  .{ .blob = "\x00\xff" },          .{ .blob = "a" },
    };
    for ([_]Collation{ .binary, .nocase, .rtrim }) |coll| for (vs) |x| for (vs) |y| {
        var kx: std.ArrayList(u8) = .empty;
        defer kx.deinit(a);
        var ky: std.ArrayList(u8) = .empty;
        defer ky.deinit(a);
        try encodeKey(&kx, a, x, coll);
        try encodeKey(&ky, a, y, coll);
        try std.testing.expectEqual(value.order(x, y, coll), std.mem.order(u8, kx.items, ky.items));
    };
}

test "damaged records are refused, never read past their end" {
    const a = std.testing.allocator;
    var rec: std.ArrayList(u8) = .empty;
    defer rec.deinit(a);
    const long: [300]u8 = @splat('x');
    try encodeRecord(&rec, a, &.{ .{ .int = 70000 }, .{ .text = "abc" }, .{ .real = 1.5 }, .{ .text = &long }, .{ .blob = "zz" } });
    var row: [5]Value = undefined;
    for (0..rec.items.len) |n| try std.testing.expectError(error.Corrupt, decodeRecord(rec.items[0..n], &row));
    try decodeRecord(rec.items, &row);
    try std.testing.expectEqual(@as(i64, 70000), row[0].int);
    var six: [6]Value = undefined;
    try std.testing.expectError(error.Corrupt, decodeRecord(rec.items, &six));
    var prng = std.Random.DefaultPrng.init(3);
    for (0..50000) |_| {
        const bad = try a.dupe(u8, rec.items);
        defer a.free(bad);
        for (0..prng.random().uintLessThan(usize, 4) + 1) |_| bad[prng.random().uintLessThan(usize, bad.len)] = prng.random().int(u8);
        decodeRecord(bad, &row) catch {};
    }
}

test "key order of two columns: the first decides before the second" {
    const a = std.testing.allocator;
    const firsts = [_]Value{ .{ .text = "a" }, .{ .text = "a\x00" }, .{ .text = "a\x00\x01" }, .{ .text = "a\x01" }, .{ .blob = "a" }, .{ .blob = "a\x00" }, .{ .int = 1 }, .null };
    const seconds = [_]Value{ .null, .{ .int = -1 }, .{ .text = "" }, .{ .text = "z" }, .{ .blob = "\xff" } };
    for (firsts) |x1| for (seconds) |x2| for (firsts) |y1| for (seconds) |y2| {
        var kx: std.ArrayList(u8) = .empty;
        defer kx.deinit(a);
        var ky: std.ArrayList(u8) = .empty;
        defer ky.deinit(a);
        for ([_]Value{ x1, x2 }) |v| try encodeKey(&kx, a, v, .binary);
        for ([_]Value{ y1, y2 }) |v| try encodeKey(&ky, a, v, .binary);
        const first = value.order(x1, y1, .binary);
        const want = if (first == .eq) value.order(x2, y2, .binary) else first;
        try std.testing.expectEqual(want, std.mem.order(u8, kx.items, ky.items));
    };
}
