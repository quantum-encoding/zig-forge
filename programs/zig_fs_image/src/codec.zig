//! Unpacks the blocks of a SquashFS image. Memory is taken once, for the kind at hand.

const std = @import("std");
const inflate = @import("zig_inflate");
const zstd = @import("zig_zstd");
const Compression = @import("squashfs_format.zig").Compression;

pub const Error = error{ OutOfMemory, UnsupportedCompression, Corrupt };

/// Blocks have at most 1 MiB, and no use for a larger window.
const window_max = 8 << 20;

pub const Unpacker = union(enum) {
    gzip: []u8,
    xz: zstd.Xz,
    zstd: zstd.Decoder,

    pub fn init(gpa: std.mem.Allocator, kind: Compression) Error!Unpacker {
        return switch (kind) {
            .gzip => .{ .gzip = try gpa.alloc(u8, inflate.Inflate.buffer_len) },
            .xz => .{ .xz = try .init(gpa, .{ .memory_max = 2 * window_max }) },
            .zstd => .{ .zstd = try .init(gpa, .{ .window_max = window_max }) },
            else => error.UnsupportedCompression,
        };
    }

    pub fn deinit(u: *Unpacker, gpa: std.mem.Allocator) void {
        switch (u.*) {
            .gzip => |b| gpa.free(b),
            inline else => |*d| d.deinit(),
        }
    }

    /// All of `in`, which has to fit in `out`. Returns how much it is.
    pub fn unpack(u: *Unpacker, in: []const u8, out: []u8) Error!usize {
        switch (u.*) {
            .gzip => |buffer| {
                var r: std.Io.Reader = .fixed(in);
                var w: std.Io.Writer = .fixed(out);
                var i: inflate.Inflate = .init(&r, .zlib, .reject, buffer);
                return i.reader.streamRemaining(&w) catch return error.Corrupt;
            },
            inline else => |*d| {
                d.reset();
                var taken: usize = 0;
                var done: usize = 0;
                while (true) {
                    const s = d.decode(in[taken..], out[done..]) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Corrupt;
                    taken += s.in;
                    done += s.out;
                    if (s.in == 0 and s.out == 0) break;
                }
                // Input that is left over, or did not fit, leaves it in the middle of something.
                d.finish() catch return error.Corrupt;
                return done;
            },
        }
    }
};

/// Packs blocks for a SquashFS image.
pub const Packer = union(enum) {
    gzip: *Gzip,
    zstd: zstd.Encoder,
    /// Everything is stored as it is.
    none,

    const flate = std.compress.flate;
    const Gzip = struct { level: flate.Compress.Options, window: [flate.max_window_len]u8, c: flate.Compress };

    /// `level`: 1 to 9 for gzip, 1 to 22 for zstd.
    pub fn init(gpa: std.mem.Allocator, kind: ?Compression, level: ?u8) (Error || error{BadOption})!Packer {
        switch (kind orelse return .none) {
            .gzip => {
                const C = flate.Compress.Options;
                const levels = [_]C{ .level_1, .level_2, .level_3, .level_4, .level_5, .level_6, .level_7, .level_8, .level_9 };
                const n = level orelse 9;
                if (n < 1 or n > 9) return error.BadOption;
                const g = try gpa.create(Gzip);
                g.level = levels[n - 1];
                return .{ .gzip = g };
            },
            .zstd => {
                const n = level orelse 15;
                if (n < 1 or n > 22) return error.BadOption;
                return .{ .zstd = zstd.Encoder.init(gpa, .{ .level = n, .window_log = 20, .checksum = false }) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.BadOption };
            },
            else => return error.UnsupportedCompression,
        }
    }

    pub fn deinit(p: *Packer, gpa: std.mem.Allocator) void {
        switch (p.*) {
            .gzip => |g| gpa.destroy(g),
            .zstd => |*e| e.deinit(),
            .none => {},
        }
    }

    /// Null if it does not fit into `out`.
    pub fn pack(p: *Packer, in: []const u8, out: []u8) error{OutOfMemory}!?usize {
        switch (p.*) {
            .none => return null,
            .gzip => |g| {
                // The compressor wants more room than that to begin with.
                if (out.len < 16) return null;
                var w: std.Io.Writer = .fixed(out);
                g.c = flate.Compress.init(&w, &g.window, .zlib, g.level) catch return null;
                g.c.writer.writeAll(in) catch return null;
                g.c.finish() catch return null;
                return w.end;
            },
            .zstd => |*e| {
                e.reset(in.len);
                var taken: usize = 0;
                var done: usize = 0;
                while (true) {
                    const s = e.encode(in[taken..], out[done..], .end) catch |x| return if (x == error.OutOfMemory) error.OutOfMemory else null;
                    taken += s.in;
                    done += s.out;
                    if (s.done) return done;
                    if (done == out.len or (s.in == 0 and s.out == 0)) return null;
                }
            },
        }
    }
};

test "SquashFS: a packed block is all there is, and fits" {
    const gpa = std.testing.allocator;
    const plain = "some text, some text, some text, some text";
    const zstd_block = try zstd.compressAlloc(gpa, plain, .{});
    defer gpa.free(zstd_block);
    // By `xz --check=crc32` 5.4.1 and Python's zlib, of the same text.
    const Case = struct { Compression, []const u8 };
    for ([_]Case{ .{ .zstd, zstd_block }, .{ .gzip, &gzip_block }, .{ .xz, &xz_block } }) |c| {
        errdefer std.debug.print("{t}\n", .{c[0]});
        var u: Unpacker = try .init(gpa, c[0]);
        defer u.deinit(gpa);
        var out: [100]u8 = undefined;
        // Twice, as nothing of one block may be left for the next.
        for (0..2) |_| {
            try std.testing.expectEqualStrings(plain, out[0..try u.unpack(c[1], &out)]);
            try std.testing.expectEqual(plain.len, try u.unpack(c[1], out[0..plain.len]));
            try std.testing.expectError(error.Corrupt, u.unpack(c[1], out[0 .. plain.len - 1]));
            try std.testing.expectError(error.Corrupt, u.unpack(c[1][0 .. c[1].len - 1], &out));
            const more = try std.mem.concat(gpa, u8, &.{ c[1], "x" });
            defer gpa.free(more);
            try std.testing.expectError(error.Corrupt, u.unpack(more, &out));
        }
    }
}

const gzip_block = [_]u8{ 0x78, 0x9c, 0x2b, 0xce, 0xcf, 0x4d, 0x55, 0x28, 0x49, 0xad, 0x28, 0xd1, 0x51, 0x28, 0xc6, 0xcf, 0x4, 0x0, 0x48, 0x5f, 0xf, 0x49 };
const xz_block = [_]u8{ 0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x0, 0x0, 0x1, 0x69, 0x22, 0xde, 0x36, 0x2, 0x0, 0x21, 0x1, 0x16, 0x0, 0x0, 0x0, 0x74, 0x2f, 0xe5, 0xa3, 0xe0, 0x0, 0x29, 0x0, 0x12, 0x5d, 0x0, 0x39, 0x9b, 0xc9, 0xf2, 0xe7, 0x50, 0xb8, 0xc5, 0xe2, 0x5c, 0xc2, 0xe0, 0x63, 0xc9, 0x9, 0x45, 0x0, 0x0, 0x0, 0x0, 0x0, 0xfb, 0x50, 0xe1, 0x58, 0x0, 0x1, 0x2a, 0x2a, 0xd5, 0xb0, 0x56, 0x94, 0x90, 0x42, 0x99, 0xd, 0x1, 0x0, 0x0, 0x0, 0x0, 0x1, 0x59, 0x5a };
