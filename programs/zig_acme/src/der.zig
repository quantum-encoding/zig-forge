//! The little DER (X.690) that certificate requests need: values built from their parts, and a
//! bounded reader for certificates. Lengths are definite and minimal, both ways.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const tag = struct {
    pub const boolean = 0x01;
    pub const integer = 0x02;
    pub const bit_string = 0x03;
    pub const octet_string = 0x04;
    pub const oid = 0x06;
    pub const utf8_string = 0x0c;
    pub const utc_time = 0x17;
    pub const generalized_time = 0x18;
    pub const sequence = 0x30;
    pub const set = 0x31;
};

/// One element whose contents are `parts`, one after the other.
pub fn tlv(a: Allocator, t: u8, parts: []const []const u8) Allocator.Error![]u8 {
    var len: usize = 0;
    for (parts) |p| len += p.len;
    var head: [2 + @sizeOf(usize)]u8 = undefined;
    head[0] = t;
    var n: usize = 2;
    if (len < 0x80) {
        head[1] = @intCast(len);
    } else {
        const bytes = (@as(usize, @bitSizeOf(usize)) - @clz(len) + 7) / 8;
        head[1] = 0x80 | @as(u8, @intCast(bytes));
        for (0..bytes) |i| head[2 + i] = @truncate(len >> @intCast(8 * (bytes - 1 - i)));
        n += bytes;
    }
    const out = try a.alloc(u8, n + len);
    @memcpy(out[0..n], head[0..n]);
    for (parts) |p| {
        @memcpy(out[n..][0..p.len], p);
        n += p.len;
    }
    return out;
}

/// A non-negative INTEGER from big-endian bytes.
pub fn unsigned(a: Allocator, big_endian: []const u8) Allocator.Error![]u8 {
    var v = big_endian;
    while (v.len > 1 and v[0] == 0) v = v[1..];
    if (v.len == 0) return tlv(a, tag.integer, &.{&.{0}});
    return tlv(a, tag.integer, &.{ if (v[0] & 0x80 != 0) &.{0} else "", v });
}

pub const Error = error{BadDer};

pub const Element = struct {
    tag: u8,
    /// The contents.
    body: []const u8,
    /// Tag, length and contents.
    raw: []const u8,
};

/// Reads elements off the front of `rest`. Tags above 30 are refused; X.509 has none.
pub const Reader = struct {
    rest: []const u8,

    pub fn done(r: *const Reader) bool {
        return r.rest.len == 0;
    }

    pub fn any(r: *Reader) Error!Element {
        const b = r.rest;
        if (b.len < 2 or b[0] & 0x1f == 0x1f) return error.BadDer;
        var head: usize = 2;
        var len: usize = b[1];
        if (len >= 0x80) {
            const n = len & 0x7f;
            if (n == 0 or n > 4 or b.len < 2 + n) return error.BadDer;
            len = 0;
            for (b[2..][0..n]) |c| len = len << 8 | c;
            if (b[2] == 0 or len < 0x80) return error.BadDer; // not minimal
            head += n;
        }
        if (len > b.len - head) return error.BadDer;
        r.rest = b[head + len ..];
        return .{ .tag = b[0], .body = b[head..][0..len], .raw = b[0 .. head + len] };
    }

    pub fn expect(r: *Reader, t: u8) Error![]const u8 {
        const e = try r.any();
        return if (e.tag == t) e.body else error.BadDer;
    }

    /// The element, if the next one has this tag.
    pub fn optional(r: *Reader, t: u8) Error!?[]const u8 {
        if (r.rest.len == 0 or r.rest[0] != t) return null;
        return try r.expect(t);
    }
};

test "lengths" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // X.690 section 8.1.3.5 gives 201 as 81 C9.
    const v = try tlv(a, 0x04, &.{&@as([201]u8, @splat(7))});
    try std.testing.expectEqualSlices(u8, &.{ 0x04, 0x81, 0xc9, 7 }, v[0..4]);
    const w = try tlv(a, 0x04, &.{ &@as([200]u8, @splat(7)), &@as([100]u8, @splat(8)) });
    try std.testing.expectEqualSlices(u8, &.{ 0x04, 0x82, 0x01, 0x2c, 7 }, w[0..5]);
    var r: Reader = .{ .rest = w };
    try std.testing.expectEqual(300, (try r.expect(0x04)).len);
    try std.testing.expect(r.done());
}

test "malformed elements" {
    for ([_][]const u8{
        "", "\x04", "\x04\x01", "\x04\x80\x00\x00", // indefinite
        "\x04\x81\x05aaaaa", // not minimal
        "\x04\x82\x00\x81",
        "\x04\x84\xff\xff\xff\xff",
        "\x04\x85\x01\x00\x00\x00\x00",
        "\x1f\x01\x00",
    }) |bytes| {
        var r: Reader = .{ .rest = bytes };
        try std.testing.expectError(error.BadDer, r.any());
    }
}
