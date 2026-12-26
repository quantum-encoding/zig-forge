//! Damaged ISO 9660 images. Whatever an image says, reading it ends, with an answer or an error,
//! and what `check` calls clean can be read to the end.

const std = @import("std");
const iso = @import("iso.zig");
const Mem = @import("device.zig").Mem;
const Walker = @import("walk.zig").Walker(iso);

pub const Image = struct { []const u8, []const u8 };

pub fn one(gpa: std.mem.Allocator, images: []const Image, seed: u64) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    const bytes = try gpa.dupe(u8, images[r.uintLessThan(usize, images.len)][1]);
    defer gpa.free(bytes);
    for (0..r.uintLessThan(u32, 5) + 1) |_| {
        // Where something is said: most of an image is empty.
        const at = while (true) {
            const i = r.intRangeLessThan(usize, 16 * 2048, bytes.len - 8);
            if (bytes[i] != 0) break i;
        };
        const len = @as(usize, 1) << r.uintLessThan(u2, 3);
        var new: [8]u8 = undefined;
        switch (r.uintLessThan(u32, 6)) {
            0 => new = @splat(0),
            1 => new = @splat(0xff),
            2 => {
                // Another block, or a size, in both forms.
                const x = r.uintLessThan(u32, @intCast(bytes.len / 2048 + 2));
                std.mem.writeInt(u32, new[0..4], x, .little);
                std.mem.writeInt(u32, new[4..8], x, .big);
                const start = at - at % 2;
                @memcpy(bytes[start..][0..8], &new);
                continue;
            },
            3 => {
                new = bytes[at..][0..8].*;
                new[0] = new[0] +% r.uintLessThan(u8, 17) -% 8;
            },
            4 => @memcpy(&new, bytes[r.intRangeLessThan(usize, 16 * 2048, bytes.len - 8)..][0..8]),
            else => r.bytes(&new),
        }
        @memcpy(bytes[at..][0..len], new[0..len]);
    }
    const size = if (r.uintLessThan(u32, 20) == 0) r.uintLessThan(usize, bytes.len) else bytes.len;
    try look(gpa, bytes[0..size]);
}

pub fn look(gpa: std.mem.Allocator, bytes: []u8) !void {
    var mem: Mem = .{ .bytes = bytes, .read_only = true };
    for ([_]?iso.Tree{ null, .joliet, .plain }) |tree| {
        var v = iso.Volume.open(gpa, mem.device(), .{ .tree = tree }) catch |e| {
            try refused(e);
            continue;
        };
        defer v.deinit();
        var report = try iso.check(&v);
        defer report.deinit();
        readAll(gpa, &v) catch |e| {
            if (report.damage != 0) {
                try refused(e);
                continue;
            }
            std.debug.print("clean, but {s}\n", .{@errorName(e)});
            if (@errorReturnTrace()) |t| std.debug.dumpErrorReturnTrace(t);
            return error.TestUnexpectedResult;
        };
    }
}

fn refused(e: anyerror) !void {
    switch (e) {
        error.NotIso, error.Corrupt, error.UnsupportedLayout, error.NoSuchTree => {},
        else => return e,
    }
}

fn readAll(gpa: std.mem.Allocator, v: *iso.Volume) !void {
    var w: Walker = try .init(v, v.root());
    defer w.deinit();
    const buf = try gpa.alloc(u8, 1 << 17);
    defer gpa.free(buf);
    while (try w.next()) |found| {
        var n = found;
        switch (n.kind) {
            .file => {
                _ = try v.read(&n, 0, buf);
                _ = try v.read(&n, n.size -| 5000, buf);
            },
            .symlink => _ = try v.target(&n, buf),
            else => {},
        }
    }
    var out: std.Io.Writer.Discarding = .init(&.{});
    try v.info(&out.writer);
}
