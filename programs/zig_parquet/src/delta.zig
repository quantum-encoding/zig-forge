//! DELTA_BINARY_PACKED, and the encodings of strings that are made of it.

const std = @import("std");
const bits = @import("bits.zig");

pub const Error = error{InvalidEncoding};

fn varint(in: []const u8, at: *usize) Error!u64 {
    var v: u64 = 0;
    for (0..10) |k| {
        if (at.* == in.len) return error.InvalidEncoding;
        const c = in[at.*];
        at.* += 1;
        if (k == 9 and c > 1) return error.InvalidEncoding;
        v |= @as(u64, c & 0x7f) << @intCast(7 * k);
        if (c < 0x80) return v;
    }
    return error.InvalidEncoding;
}

/// Integers of 32 or 64 bits, unsigned here: all arithmetic wraps around.
pub fn Delta(comptime T: type) type {
    return struct {
        in: []const u8,
        at: usize,
        /// Values in a miniblock.
        mini: usize,
        /// Miniblocks in a block.
        minis: usize,
        /// All values, and those not yet given out.
        total: usize,
        left: usize,
        last: T,
        first: bool = true,
        min: T = 0,
        /// Where the widths of the current block are, and which comes next.
        widths: usize = 0,
        next: usize,
        width: u7 = 0,
        mini_at: usize = 0,
        /// Values of the current miniblock that were given out.
        used: usize,

        const Self = @This();

        pub fn init(in: []const u8) Error!Self {
            var at: usize = 0;
            const block = try varint(in, &at);
            const minis = try varint(in, &at);
            const total = try varint(in, &at);
            const zigzag = try varint(in, &at);
            if (block == 0 or block % 128 != 0 or block > std.math.maxInt(i32)) return error.InvalidEncoding;
            if (minis == 0 or block % minis != 0 or block / minis % 32 != 0) return error.InvalidEncoding;
            if (total > std.math.maxInt(i32)) return error.InvalidEncoding;
            const mini: usize = @intCast(block / minis);
            return .{
                .in = in,
                .at = at,
                .mini = mini,
                .minis = @intCast(minis),
                .total = @intCast(total),
                .left = @intCast(total),
                .last = @truncate(zigzag >> 1 ^ -%(zigzag & 1)),
                .next = @intCast(minis),
                .used = mini,
            };
        }

        fn advance(d: *Self) Error!void {
            if (d.next == d.minis) {
                const zigzag = try varint(d.in, &d.at);
                d.min = @truncate(zigzag >> 1 ^ -%(zigzag & 1));
                if (d.in.len - d.at < d.minis) return error.InvalidEncoding;
                d.widths = d.at;
                d.at += d.minis;
                d.next = 0;
            }
            const width = d.in[d.widths + d.next];
            if (width > @bitSizeOf(T)) return error.InvalidEncoding;
            d.width = @intCast(width);
            const size = bits.size(d.mini, d.width);
            if (size > d.in.len - d.at) return error.InvalidEncoding;
            d.mini_at = d.at;
            d.at += size;
            d.next += 1;
            d.used = 0;
        }

        /// Fill all of `out`.
        pub fn read(d: *Self, out: []T) Error!void {
            if (out.len > d.left) return error.InvalidEncoding;
            var i: usize = 0;
            if (d.first and out.len > 0) {
                out[0] = d.last;
                d.first = false;
                i = 1;
            }
            while (i < out.len) {
                if (d.used == d.mini) try d.advance();
                const part = out[i..][0..@min(out.len - i, d.mini - d.used)];
                bits.unpack(T, part, d.in[d.mini_at..d.at], d.used, d.width);
                var v = d.last;
                for (part) |*o| {
                    v +%= o.* +% d.min;
                    o.* = v;
                }
                d.last = v;
                d.used += part.len;
                i += part.len;
            }
            d.left -= out.len;
        }

        /// Where the data behind the integers begins. Looks at every miniblock, at no value.
        pub fn end(d: Self) Error!usize {
            var c = d;
            var n = c.total -| 1;
            while (n > 0) : (n -|= c.mini) try c.advance();
            return c.at;
        }
    };
}

/// DELTA_LENGTH_BYTE_ARRAY: all lengths, then all bytes.
pub const Lengths = struct {
    lengths: Delta(u32),
    data: []const u8,
    at: usize = 0,

    pub fn init(in: []const u8) Error!Lengths {
        const d: Delta(u32) = try .init(in);
        return .{ .lengths = d, .data = in[try d.end()..] };
    }

    pub fn read(l: *Lengths, out: [][]const u8) Error!void {
        var some: [128]u32 = undefined;
        var i: usize = 0;
        while (i < out.len) {
            const part = some[0..@min(some.len, out.len - i)];
            try l.lengths.read(part);
            for (part, out[i..][0..part.len]) |n, *o| {
                // A negative length is above everything that is left, too.
                if (n > l.data.len - l.at) return error.InvalidEncoding;
                o.* = l.data[l.at..][0..n];
                l.at += n;
            }
            i += part.len;
        }
    }
};

/// DELTA_BYTE_ARRAY: how much each string shares with the one before, and the rest of it.
pub const Prefixed = struct {
    gpa: std.mem.Allocator,
    prefixes: Delta(u32),
    rest: Lengths,
    /// The last value of the call before, in one of the two. The other has that of the call
    /// before that, which values of the last call may still be parts of.
    kept: [2]std.ArrayList(u8) = .{ .empty, .empty },
    now: u1 = 0,
    /// Holds the values put together in this call.
    space: []u8,
    /// A value that did not fit any more.
    waiting: ?struct { prefix: u32, rest: []const u8 } = null,

    /// `space` is how much memory a call may fill, unless one value alone needs more.
    pub fn init(gpa: std.mem.Allocator, in: []const u8, space: usize) (Error || error{OutOfMemory})!Prefixed {
        const p: Delta(u32) = try .init(in);
        const rest: Lengths = try .init(in[try p.end()..]);
        return .{ .gpa = gpa, .prefixes = p, .rest = rest, .space = try gpa.alloc(u8, space) };
    }

    pub fn deinit(p: *Prefixed) void {
        for (&p.kept) |*k| k.deinit(p.gpa);
        p.gpa.free(p.space);
        p.* = undefined;
    }

    /// Returns how many values it gives: fewer than asked for if the space is used up, but
    /// at least one. They are good until the next call.
    pub fn read(p: *Prefixed, out: [][]const u8) (Error || error{OutOfMemory})!usize {
        var used: usize = 0;
        var last: []const u8 = p.kept[p.now].items;
        var n: usize = 0;
        while (n < out.len) : (n += 1) {
            if (p.waiting == null) {
                var prefix: [1]u32 = undefined;
                var rest: [1][]const u8 = undefined;
                try p.prefixes.read(&prefix);
                try p.rest.read(&rest);
                p.waiting = .{ .prefix = prefix[0], .rest = rest[0] };
            }
            const w = p.waiting.?;
            if (w.prefix > last.len) return error.InvalidEncoding;
            if (w.prefix == 0) {
                last = w.rest;
            } else if (w.rest.len == 0) {
                last = last[0..w.prefix];
            } else {
                const len = w.prefix + w.rest.len;
                if (len > p.space.len - used) {
                    if (used > 0) break;
                    // Nothing of this call lies in the space, and so `last` does not either.
                    p.gpa.free(p.space);
                    p.space = &.{};
                    p.space = try p.gpa.alloc(u8, len);
                }
                const v = p.space[used..][0..len];
                @memcpy(v[0..w.prefix], last[0..w.prefix]);
                @memcpy(v[w.prefix..], w.rest);
                used += len;
                last = v;
            }
            out[n] = last;
            p.waiting = null;
        }
        const other = &p.kept[p.now ^ 1];
        other.clearRetainingCapacity();
        try other.appendSlice(p.gpa, last);
        p.now ^= 1;
        return n;
    }
};

fn testDelta(comptime T: type, in: []const u8, want: []const T) !void {
    for (1..want.len + 1) |piece| {
        var d: Delta(T) = try .init(in);
        try std.testing.expectEqual(in.len, try d.end());
        var out: [200]T = undefined;
        var i: usize = 0;
        while (i < want.len) : (i += @min(piece, want.len - i)) try d.read(out[i..@min(i + piece, want.len)]);
        try std.testing.expectEqualSlices(T, want, out[0..want.len]);
        try std.testing.expectError(error.InvalidEncoding, d.read(out[0..1]));
    }
}

test "the examples of Encodings.md, with a block size that is allowed" {
    // 1 to 5: all differences are 1, and the width is 0.
    try testDelta(u32, &.{ 0x80, 0x01, 4, 5, 2, 2, 0, 0, 0, 0 }, &.{ 1, 2, 3, 4, 5 });
    // The smallest difference is -2, and what is above it takes two bits: 0, 0, 0, 3, 3, 3, 3.
    const in = [_]u8{ 0x80, 0x01, 4, 8, 14, 3, 2, 0, 0, 0, 0b11000000, 0b00111111, 0, 0, 0, 0, 0, 0 };
    try testDelta(u64, &in, &.{ 7, 5, 3, 1, 2, 3, 4, 5 });
}

test "strings of Encodings.md" {
    const gpa = std.testing.allocator;
    // The widths are of miniblocks of 32 values.
    const lengths = [_]u8{ 0x80, 0x01, 4, 4, 10, 0, 1, 0, 0, 0, 0b010, 0, 0, 0 };
    var l: Lengths = try .init(&(lengths ++ "HelloWorldFoobarABCDEF".*));
    var out: [4][]const u8 = undefined;
    try l.read(&out);
    for ([_][]const u8{ "Hello", "World", "Foobar", "ABCDEF" }, out) |w, g| try std.testing.expectEqualStrings(w, g);

    // 0, 2, 0, 3: differences 2, -2, 3. Then 4, 2, 6, 5: differences -2, 4, -1.
    const prefixes = [_]u8{ 0x80, 0x01, 4, 4, 0, 3, 3, 0, 0, 0, 0b01_000_100, 0b1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    const suffixes = [_]u8{ 0x80, 0x01, 4, 4, 8, 3, 3, 0, 0, 0, 0b01_110_000, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    const want = [_][]const u8{ "axis", "axle", "babble", "babyhood" };
    for ([_]usize{ 0, 1, 8, 100 }) |space| for (1..5) |piece| {
        var p: Prefixed = try .init(gpa, &(prefixes ++ suffixes ++ "axislebabbleyhood".*), space);
        defer p.deinit();
        var i: usize = 0;
        while (i < 4) {
            const n = try p.read(out[i..@min(4, i + piece)]);
            for (want[i..][0..n], out[i..][0..n]) |w, g| try std.testing.expectEqualStrings(w, g);
            i += n;
        }
    };
}

test "headers and blocks that are none" {
    const all = [_][]const u8{
        // Block sizes of 0, 64 and 2^31, and miniblocks of none, of 16 and of no whole number.
        &.{ 0, 1, 1, 0 },
        &.{ 64, 2, 1, 0 },
        &.{ 0x80, 0x80, 0x80, 0x80, 0x08, 4, 1, 0 },
        &.{ 0x80, 1, 0, 1, 0 },
        &.{ 0x80, 1, 8, 1, 0 },
        &.{ 0x80, 1, 3, 1, 0 },
        // 2^31 values, and a header that ends early.
        &.{ 0x80, 1, 4, 0x80, 0x80, 0x80, 0x80, 0x08, 0 },
        &.{ 0x80, 1, 4, 1 },
        &.{ 0x80, 1, 4, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x02, 0 },
    };
    for (all) |in| try std.testing.expectError(error.InvalidEncoding, Delta(u32).init(in));
    const blocks = [_][]const u8{
        // Widths that are not there, one that is too large, and a miniblock that is cut off.
        &.{ 0x80, 1, 4, 2, 0, 0, 0, 0, 0 },
        &([_]u8{ 0x80, 1, 4, 2, 0, 0, 33, 0, 0, 0 } ++ @as([132]u8, @splat(0))),
        &.{ 0x80, 1, 4, 2, 0, 0, 1, 0, 0, 0, 0, 0, 0 },
    };
    for (blocks) |in| {
        var d: Delta(u32) = try .init(in);
        try std.testing.expectError(error.InvalidEncoding, d.end());
        var out: [2]u32 = undefined;
        try std.testing.expectError(error.InvalidEncoding, d.read(&out));
    }
}
