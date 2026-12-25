//! Compressing pages: Snappy and LZ4 blocks here, gzip by std, Zstandard by zig_zstd.

const std = @import("std");
const zstd = @import("zstd");
const encode = @import("encode.zig");
const format = @import("format.zig");

const Allocator = std.mem.Allocator;
const List = std.ArrayList(u8);

pub const Error = error{ OutOfMemory, UnsupportedCodec };

pub const Compressor = struct {
    gpa: Allocator,
    /// Of Zstandard, 1 to 22 or below 0, and of gzip, 1 to 9.
    level: i32,
    table: []u32 = &.{},
    zstd: ?zstd.Encoder = null,
    window: []u8 = &.{},

    pub fn deinit(c: *Compressor) void {
        if (c.zstd) |*e| e.deinit();
        c.gpa.free(c.table);
        c.gpa.free(c.window);
        c.* = undefined;
    }

    pub fn supports(kind: format.Codec) bool {
        return switch (kind) {
            .uncompressed, .snappy, .gzip, .zstd, .lz4_raw => true,
            else => false,
        };
    }

    /// Append `in` to `out`, compressed.
    pub fn compress(c: *Compressor, kind: format.Codec, in: []const u8, out: *List) Error!void {
        switch (kind) {
            .uncompressed => try out.appendSlice(c.gpa, in),
            .snappy => {
                try encode.varint(c.gpa, out, in.len);
                // Each piece by itself, so that no offset has more than 16 bits.
                var i: usize = 0;
                while (i < in.len) {
                    const n = @min(in.len - i, 1 << 16);
                    try c.pairs(Snappy, in[i..][0..n], out);
                    i += n;
                }
            },
            .lz4_raw => try c.pairs(Lz4, in, out),
            .zstd => {
                if (c.zstd == null) {
                    const e: zstd.Encoder = zstd.Encoder.init(c.gpa, .{ .level = c.level, .checksum = false }) catch return error.OutOfMemory;
                    c.zstd = e;
                }
                c.zstd.?.encodeAll(in, out) catch return error.OutOfMemory;
            },
            .gzip => {
                const flate = std.compress.flate;
                if (c.window.len == 0) c.window = try c.gpa.alloc(u8, flate.max_window_len);
                var w: std.Io.Writer.Allocating = .fromArrayList(c.gpa, out);
                defer out.* = w.toArrayList();
                // The compressor wants room for a few bytes from the start.
                w.ensureUnusedCapacity(64) catch return error.OutOfMemory;
                const level: flate.Compress.Options = switch (c.level) {
                    std.math.minInt(i32)...1 => .level_1,
                    2 => .level_2,
                    3 => .level_3,
                    4 => .level_4,
                    5 => .level_5,
                    6 => .level_6,
                    7 => .level_7,
                    8 => .level_8,
                    else => .level_9,
                };
                var z = flate.Compress.init(&w.writer, c.window, .gzip, level) catch return error.OutOfMemory;
                z.writer.writeAll(in) catch return error.OutOfMemory;
                z.finish() catch return error.OutOfMemory;
            },
            else => return error.UnsupportedCodec,
        }
    }

    /// Append a frame of LZ4, with the length but without checksums.
    pub fn frame(c: *Compressor, in: []const u8, out: *List) error{OutOfMemory}!void {
        // Version 1, blocks by themselves, of 4 MiB at most.
        var head: [15]u8 = .{ 0x04, 0x22, 0x4d, 0x18, 0x68, 0x70, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
        std.mem.writeInt(u64, head[6..14], in.len, .little);
        head[14] = @truncate(std.hash.XxHash32.hash(0, head[4..14]) >> 8);
        try out.appendSlice(c.gpa, &head);
        var i: usize = 0;
        while (i < in.len) {
            const block = in[i..][0..@min(in.len - i, 4 << 20)];
            const at = out.items.len;
            try out.appendNTimes(c.gpa, 0, 4);
            c.pairs(Lz4, block, out) catch return error.OutOfMemory;
            var n: u32 = @intCast(out.items.len - at - 4);
            if (n >= block.len) {
                out.shrinkRetainingCapacity(at + 4);
                try out.appendSlice(c.gpa, block);
                n = @as(u32, @intCast(block.len)) | 1 << 31;
            }
            std.mem.writeInt(u32, out.items[at..][0..4], n, .little);
            i += block.len;
        }
        try out.appendNTimes(c.gpa, 0, 4);
    }

    const log = 13;

    /// Greedy matches by a table of where four bytes were last seen.
    fn pairs(c: *Compressor, comptime Format: type, in: []const u8, out: *List) Error!void {
        if (c.table.len == 0) c.table = try c.gpa.alloc(u32, 1 << log);
        @memset(c.table, 0);
        const end = in.len -| Format.start_margin;
        const match_end = in.len -| Format.end_margin;
        var from: usize = 0;
        var i: usize = 1;
        // The longer nothing is found, the larger the steps.
        var missed: usize = 0;
        while (i + 4 <= end) {
            const four = std.mem.readInt(u32, in[i..][0..4], .little);
            const slot = &c.table[four *% 0x9e3779b1 >> (32 - log)];
            const old = slot.*;
            slot.* = @intCast(i);
            if (i - old > std.math.maxInt(u16) or std.mem.readInt(u32, in[old..][0..4], .little) != four) {
                missed += 1;
                i += 1 + missed / 64;
                continue;
            }
            missed = 0;
            var n: usize = 4;
            while (i + n + 8 <= match_end) {
                const x = std.mem.readInt(u64, in[i + n ..][0..8], .little) ^ std.mem.readInt(u64, in[old + n ..][0..8], .little);
                if (x != 0) {
                    n += @ctz(x) / 8;
                    break;
                }
                n += 8;
            } else while (i + n < match_end and in[i + n] == in[old + n]) n += 1;
            try Format.pair(c.gpa, out, in[from..i], i - old, n);
            i += n;
            from = i;
        }
        try Format.last(c.gpa, out, in[from..]);
    }
};

const Snappy = struct {
    const start_margin = 0;
    const end_margin = 0;

    fn pair(gpa: Allocator, out: *List, literal: []const u8, offset: usize, len: usize) Error!void {
        try last(gpa, out, literal);
        var left = len;
        while (left > 0) {
            if (left >= 4 and left <= 11 and offset < 2048) {
                return out.appendSlice(gpa, &.{ @intCast(offset >> 8 << 5 | (left - 4) << 2 | 1), @truncate(offset) });
            }
            const n: usize = @min(left, 64);
            try out.appendSlice(gpa, &.{ @intCast((n - 1) << 2 | 2), @truncate(offset), @intCast(offset >> 8) });
            left -= n;
        }
    }

    fn last(gpa: Allocator, out: *List, literal: []const u8) Error!void {
        if (literal.len == 0) return;
        const n = literal.len - 1;
        if (n < 60) try out.append(gpa, @intCast(n << 2)) else {
            const bytes: usize = if (n < 256) 1 else 2;
            try out.append(gpa, @intCast((59 + bytes) << 2));
            try out.append(gpa, @truncate(n));
            if (bytes == 2) try out.append(gpa, @intCast(n >> 8));
        }
        try out.appendSlice(gpa, literal);
    }
};

const Lz4 = struct {
    // lz4_Block_format.md: the last match begins 12 bytes before the end or earlier, and the
    // last five bytes are literals.
    const start_margin = 12 - 4;
    const end_margin = 5;

    fn pair(gpa: Allocator, out: *List, literal: []const u8, offset: usize, len: usize) Error!void {
        try sequence(gpa, out, literal, len - 4);
        try out.appendSlice(gpa, &.{ @truncate(offset), @intCast(offset >> 8) });
        if (len - 4 >= 15) try length(gpa, out, len - 4 - 15);
    }

    fn last(gpa: Allocator, out: *List, literal: []const u8) Error!void {
        try sequence(gpa, out, literal, 0);
    }

    fn sequence(gpa: Allocator, out: *List, literal: []const u8, match: usize) Error!void {
        const high: u8 = @min(literal.len, 15);
        const low: u8 = @min(match, 15);
        try out.append(gpa, high << 4 | low);
        if (literal.len >= 15) try length(gpa, out, literal.len - 15);
        try out.appendSlice(gpa, literal);
    }

    fn length(gpa: Allocator, out: *List, n: usize) Error!void {
        try out.appendNTimes(gpa, 255, n / 255);
        try out.append(gpa, @intCast(n % 255));
    }
};

test "what is compressed, decompressed" {
    const Codec = @import("codec.zig").Codec;
    const gpa = std.testing.allocator;
    var c: Compressor = .{ .gpa = gpa, .level = 3 };
    defer c.deinit();
    var d: Codec = .{ .gpa = gpa };
    defer d.deinit();
    var prng: std.Random.DefaultPrng = .init(3);
    const r = prng.random();
    const plain = try gpa.alloc(u8, 200000);
    defer gpa.free(plain);
    const back = try gpa.alloc(u8, plain.len);
    defer gpa.free(back);
    var out: List = .empty;
    defer out.deinit(gpa);
    for (0..60) |round| {
        const n = if (round < 40) round else r.uintAtMost(usize, plain.len);
        // Noise, and pieces that were there before, near and far.
        var i: usize = 0;
        while (i < n) {
            const len = @min(n - i, 1 + r.uintLessThan(usize, if (r.boolean()) 20 else 1000));
            if (i > 0 and r.uintLessThan(u8, 4) != 0) {
                const back_to = i - 1 - r.uintLessThan(usize, if (r.boolean()) i else @min(i, 10));
                for (0..len) |k| plain[i + k] = plain[back_to + k];
            } else r.bytes(plain[i..][0..len]);
            i += len;
        }
        for ([_]format.Codec{ .snappy, .lz4_raw, .zstd, .gzip }) |kind| {
            out.clearRetainingCapacity();
            try c.compress(kind, plain[0..n], &out);
            try d.decode(kind, out.items, back[0..n]);
            try std.testing.expectEqualSlices(u8, plain[0..n], back[0..n]);
            try std.testing.expect(Codec.plausible(kind, out.items.len, n));
        }
    }
    try std.testing.expectError(error.UnsupportedCodec, c.compress(.brotli, "", &out));
}

fn roundTrip(c: *Compressor, kind: format.Codec, plain: []const u8, out: *List) !void {
    const gpa = c.gpa;
    out.clearRetainingCapacity();
    try c.compress(kind, plain, out);
    const back = try gpa.alloc(u8, plain.len);
    defer gpa.free(back);
    var d: @import("codec.zig").Codec = .{ .gpa = gpa };
    defer d.deinit();
    try d.decode(kind, out.items, back);
    try std.testing.expectEqualSlices(u8, plain, back);
}

test "distances and lengths where the formats have their limits" {
    const gpa = std.testing.allocator;
    var c: Compressor = .{ .gpa = gpa, .level = 3 };
    defer c.deinit();
    var out: List = .empty;
    defer out.deinit(gpa);
    const plain = try gpa.alloc(u8, 200_000);
    defer gpa.free(plain);
    // The same eight bytes twice, with nothing but zeros between them.
    for ([_]usize{ 2047, 2048, 2049, 65535, 65536 }) |distance| for ([_]format.Codec{ .snappy, .lz4_raw }) |kind| {
        @memset(plain[0 .. distance + 30], 0);
        // One of them alone gives a match with the next: the first four bytes are not looked up.
        for ([_]usize{ 1, 1 + distance }) |at| @memcpy(plain[at..][0..8], "abcdefgh");
        try roundTrip(&c, kind, plain[0 .. distance + 30], &out);
        if (kind == .snappy) {
            // 72 bytes: a copy of 64, and one of 8, which is a length for the short kind.
            const long = plain[0 .. distance + 73];
            @memset(long[distance + 30 ..], 0);
            try roundTrip(&c, kind, long, &out);
            try roundTrip(&c, kind, plain[0 .. distance + 30], &out);
        }
        // The second time they are a match, if it is not too far.
        const found = std.mem.count(u8, out.items, "abcdefgh") == 1;
        if (distance < 65535) try std.testing.expect(found);
    };
    // One literal over all pieces.
    var prng: std.Random.DefaultPrng = .init(9);
    prng.random().bytes(plain);
    for ([_]format.Codec{ .snappy, .lz4_raw }) |kind| try roundTrip(&c, kind, plain, &out);
}

test "LZ4 blocks end as their format wants it" {
    const gpa = std.testing.allocator;
    var c: Compressor = .{ .gpa = gpa, .level = 3 };
    defer c.deinit();
    var out: List = .empty;
    defer out.deinit(gpa);
    const plain: [100]u8 = @splat('a');
    for (1..plain.len + 1) |n| {
        try roundTrip(&c, .lz4_raw, plain[0..n], &out);
        const b = out.items;
        // Up to the last sequence, whose match begins at `match` and ends at `at`.
        var i: usize = 0;
        var at: usize = 0;
        var match: ?usize = null;
        while (true) {
            const token = b[i];
            i += 1;
            var literals: usize = token >> 4;
            if (literals == 15) {
                literals += b[i];
                i += 1;
            }
            i += literals;
            if (i == b.len) {
                if (match) |m| {
                    try std.testing.expect(literals >= 5);
                    try std.testing.expect(n - m >= 12);
                }
                try std.testing.expectEqual(n, at + literals);
                break;
            }
            at += literals;
            match = at;
            i += 2;
            var len: usize = token & 15;
            if (len == 15) {
                len += b[i];
                i += 1;
            }
            at += len + 4;
        }
    }
}
