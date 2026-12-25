//! Undoing the compression of pages.

const std = @import("std");
const zstd = @import("zstd");
const inflate = @import("inflate");
const format = @import("format.zig");
const snappy = @import("snappy.zig");
const lz4 = @import("lz4.zig");

pub const Error = error{
    /// The compressed data is damaged, or has another size than its header says.
    InvalidCompressedData,
    UnsupportedCodec,
    OutOfMemory,
};

pub const Codec = struct {
    gpa: std.mem.Allocator,
    zstd: ?zstd.Decoder = null,
    window: []u8 = &.{},

    pub fn deinit(c: *Codec) void {
        if (c.zstd) |*d| d.deinit();
        c.gpa.free(c.window);
        c.* = undefined;
    }

    /// Whether `in` bytes can become `out` at all: to be asked before memory is taken.
    pub fn plausible(kind: format.Codec, in: usize, out: usize) bool {
        return out <= switch (kind) {
            .snappy => snappy.most(in),
            .lz4, .lz4_raw => lz4.most(in),
            // A match of 258 bytes takes two bits.
            .gzip => in *| 1032 +| 1032,
            // A block is 128 KiB at most, and takes three bytes and one that is repeated.
            .zstd => in / 4 *| (128 << 10),
            else => std.math.maxInt(usize),
        };
    }

    /// Decode all of `in` to exactly `out`. Not for what is not compressed.
    pub fn decode(c: *Codec, kind: format.Codec, in: []const u8, out: []u8) Error!void {
        switch (kind) {
            .snappy => snappy.decode(in, out) catch return error.InvalidCompressedData,
            .lz4 => lz4.decodeHadoop(in, out) catch return error.InvalidCompressedData,
            .lz4_raw => {
                const n = lz4.decode(in, out) catch return error.InvalidCompressedData;
                if (n != out.len) return error.InvalidCompressedData;
            },
            .zstd => {
                if (c.zstd == null) {
                    const d: zstd.Decoder = try .init(c.gpa, .{});
                    c.zstd = d;
                }
                const n = c.zstd.?.decodeAll(in, out) catch return error.InvalidCompressedData;
                if (n != out.len) return error.InvalidCompressedData;
            },
            .gzip => {
                if (c.window.len == 0) c.window = try c.gpa.alloc(u8, inflate.Inflate.buffer_len);
                var r: std.Io.Reader = .fixed(in);
                var d: inflate.Inflate = .init(&r, .gzip, .reject, c.window);
                d.reader.readSliceAll(out) catch return error.InvalidCompressedData;
                // Only at its end is the checksum compared.
                _ = d.reader.peekByte() catch |e| switch (e) {
                    error.EndOfStream => return,
                    error.ReadFailed => return error.InvalidCompressedData,
                };
                return error.InvalidCompressedData;
            },
            else => return error.UnsupportedCodec,
        }
    }
};

test "data that is shorter or longer than its page" {
    const gpa = std.testing.allocator;
    var c: Codec = .{ .gpa = gpa };
    defer c.deinit();
    // "abc" in each format; gzip and zstd by the tools of these names (gzip 1.12, zstd 1.5.4).
    const all = .{
        .{ format.Codec.snappy, "\x03\x08abc" },
        .{ format.Codec.lz4_raw, "\x30abc" },
        .{ format.Codec.lz4, "\x30abc" },
        .{ format.Codec.lz4, "\x00\x00\x00\x03\x00\x00\x00\x04\x30abc" },
        .{ format.Codec.gzip, "\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x03\x4b\x4c\x4a\x06\x00\xc2\x41\x24\x35\x03\x00\x00\x00" },
        .{ format.Codec.zstd, "\x28\xb5\x2f\xfd\x04\x58\x19\x00\x00\x61\x62\x63\x99\x09\x77\xad" },
    };
    inline for (all) |x| for (2..5) |n| {
        var out: [4]u8 = undefined;
        const got = c.decode(x[0], x[1], out[0..n]);
        if (n == 3) {
            try got;
            try std.testing.expectEqualStrings("abc", out[0..3]);
        } else try std.testing.expectError(error.InvalidCompressedData, got);
    };
    try std.testing.expectError(error.UnsupportedCodec, c.decode(.brotli, "", &.{}));
}

test "the most that Zstandard can make of a few bytes" {
    // One block of 128 KiB of the same byte, by RFC 8878: no checksum, a window of 128 KiB.
    const frame = "\x28\xb5\x2f\xfd\x00\x38" ++ "\x03\x00\x10" ++ "a";
    const gpa = std.testing.allocator;
    var c: Codec = .{ .gpa = gpa };
    defer c.deinit();
    const out = try gpa.alloc(u8, 128 << 10);
    defer gpa.free(out);
    try c.decode(.zstd, frame, out);
    try std.testing.expect(std.mem.allEqual(u8, out, 'a'));
    try std.testing.expect(Codec.plausible(.zstd, 4, out.len));
    try std.testing.expect(!Codec.plausible(.zstd, 4, out.len + 1));
}
