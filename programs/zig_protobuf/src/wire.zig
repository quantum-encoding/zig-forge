//! The wire format: tags, varints, fixed-size values and length-prefixed ranges, read from a
//! slice with every bound checked in every build mode.

const std = @import("std");

pub const WireType = enum(u3) { varint = 0, i64 = 1, len = 2, sgroup = 3, egroup = 4, i32 = 5 };

pub const max_field_number = (1 << 29) - 1;

pub const Tag = struct { number: u32, wire: WireType };

pub const Error = error{
    /// The input ends inside a value, or a length goes past the end.
    Truncated,
    /// A varint of more than ten octets.
    InvalidVarint,
    /// Field number 0 or over 2^29-1, a wire type that does not exist, or a tag over 32 bits.
    InvalidTag,
    /// An end-group tag without its start.
    UnexpectedEndGroup,
    /// Messages or groups inside one another past the limit.
    TooDeep,
};

pub const Cursor = struct {
    buf: []const u8,
    pos: usize = 0,

    pub fn atEnd(c: *const Cursor) bool {
        return c.pos >= c.buf.len;
    }

    /// Bits past the 64th are dropped, as every implementation does.
    pub fn varint(c: *Cursor) Error!u64 {
        const rest = c.buf[c.pos..];
        if (rest.len > 0 and rest[0] < 0x80) {
            c.pos += 1;
            return rest[0];
        }
        var value: u64 = 0;
        for (rest[0..@min(rest.len, 10)], 0..) |octet, i| {
            value |= @as(u64, octet & 0x7f) << @intCast(7 * i);
            if (octet < 0x80) {
                c.pos += i + 1;
                return value;
            }
        }
        return if (rest.len < 10) error.Truncated else error.InvalidVarint;
    }

    pub fn tag(c: *Cursor) Error!Tag {
        const start = c.pos;
        const raw = try c.varint();
        if (raw > std.math.maxInt(u32) or c.pos - start > 5) return error.InvalidTag;
        const number: u32 = @intCast(raw >> 3);
        if (number == 0) return error.InvalidTag;
        return .{ .number = number, .wire = switch (@as(u3, @truncate(raw))) {
            0 => .varint,
            1 => .i64,
            2 => .len,
            3 => .sgroup,
            4 => .egroup,
            5 => .i32,
            6, 7 => return error.InvalidTag,
        } };
    }

    pub fn take(c: *Cursor, n: u64) Error![]const u8 {
        if (n > c.buf.len - c.pos) return error.Truncated;
        const at = c.pos;
        c.pos += @intCast(n);
        return c.buf[at..c.pos];
    }

    /// A length and as many octets.
    pub fn range(c: *Cursor) Error![]const u8 {
        return c.take(try c.varint());
    }

    pub fn fixed(c: *Cursor, comptime U: type) Error!U {
        const n = @divExact(@bitSizeOf(U), 8);
        const s = try c.take(n);
        return std.mem.readInt(U, s[0..n], .little);
    }

    /// Past the value that belongs to `t`. A group is walked without recursion.
    pub fn skip(c: *Cursor, t: Tag, max_depth: usize) Error!void {
        var open: [128]u32 = undefined;
        const limit = @min(max_depth, open.len);
        var depth: usize = 0;
        var at = t;
        while (true) {
            switch (at.wire) {
                .varint => _ = try c.varint(),
                .i64 => _ = try c.take(8),
                .i32 => _ = try c.take(4),
                .len => _ = try c.range(),
                .sgroup => {
                    if (depth >= limit) return error.TooDeep;
                    open[depth] = at.number;
                    depth += 1;
                },
                .egroup => {
                    if (depth == 0 or open[depth - 1] != at.number) return error.UnexpectedEndGroup;
                    depth -= 1;
                },
            }
            if (depth == 0) return;
            at = try c.tag();
        }
    }
};

pub fn varintLen(value: u64) usize {
    return (@as(usize, 64 - @clz(value | 1)) + 6) / 7;
}

pub fn tagValue(number: u32, wire: WireType) u32 {
    return number << 3 | @intFromEnum(wire);
}

pub fn tagLen(number: u32) usize {
    return varintLen(@as(u64, number) << 3);
}

pub fn zigzag(value: i64) u64 {
    return @bitCast((value << 1) ^ (value >> 63));
}

pub fn unzigzag(value: u64) i64 {
    return @as(i64, @bitCast(value >> 1)) ^ -@as(i64, @intCast(value & 1));
}

/// Writes from the end of a buffer to its start, so that a length is known when its prefix is
/// due and no size is computed twice.
pub const Back = struct {
    buf: []u8,
    /// Everything from here on is written.
    pos: usize,

    pub fn init(buf: []u8) Back {
        return .{ .buf = buf, .pos = buf.len };
    }

    pub fn bytes(b: *Back, s: []const u8) error{NoSpaceLeft}!void {
        if (s.len > b.pos) return error.NoSpaceLeft;
        b.pos -= s.len;
        @memcpy(b.buf[b.pos..][0..s.len], s);
    }

    pub fn varint(b: *Back, value: u64) error{NoSpaceLeft}!void {
        const n = varintLen(value);
        if (n > b.pos) return error.NoSpaceLeft;
        b.pos -= n;
        putVarint(b.buf[b.pos..][0..n], value);
    }

    pub fn fixed(b: *Back, comptime U: type, value: U) error{NoSpaceLeft}!void {
        var octets: [@divExact(@bitSizeOf(U), 8)]u8 = undefined;
        std.mem.writeInt(U, &octets, value, .little);
        try b.bytes(&octets);
    }

    pub fn tag(b: *Back, number: u32, wire: WireType) error{NoSpaceLeft}!void {
        try b.varint(tagValue(number, wire));
    }
};

/// `out.len` is `varintLen(value)`.
pub fn putVarint(out: []u8, value: u64) void {
    var v = value;
    for (out, 1..) |*octet, i| {
        octet.* = @as(u8, @as(u7, @truncate(v))) | @as(u8, if (i < out.len) 0x80 else 0);
        v >>= 7;
    }
}

/// A tag and the varint after it: at most 5 and 10 octets.
pub fn putHead(buf: *[15]u8, number: u32, w: WireType, value: u64) []const u8 {
    const t = @as(u64, number) << 3 | @intFromEnum(w);
    const n = varintLen(t);
    putVarint(buf[0..n], t);
    const m = varintLen(value);
    putVarint(buf[n..][0..m], value);
    return buf[0 .. n + m];
}
