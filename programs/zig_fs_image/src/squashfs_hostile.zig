//! Damaged SquashFS images. Whatever an image says, reading it ends, with an answer or an error,
//! and what `check` calls clean can be read to the end.

const std = @import("std");
const sq = @import("squashfs.zig");
const f = @import("squashfs_format.zig");
const Mem = @import("device.zig").Mem;
const Walker = @import("walk.zig").Walker(sq);
const rd = @import("bytes.zig").rd;

pub const Image = struct { []const u8, []const u8 };

pub fn one(gpa: std.mem.Allocator, images: []const Image, seed: u64) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    // Most changes of a packed image only show that its blocks do not unpack.
    const image = images[if (r.uintLessThan(u32, 4) != 0) 3 else r.uintLessThan(usize, images.len)][1];
    const bytes = try gpa.dupe(u8, image);
    defer gpa.free(bytes);
    const used: usize = @intCast(rd(u64, bytes, 40));
    const tables: usize = @intCast(rd(u64, bytes, 64));
    for (0..r.uintLessThan(u32, 4) + 1) |_| {
        const at = switch (r.uintLessThan(u32, 8)) {
            0 => r.uintLessThan(usize, 96),
            1 => r.uintLessThan(usize, tables),
            else => r.intRangeLessThan(usize, tables, used),
        };
        const len = @min(@as(usize, 1) << r.uintLessThan(u3, 4), used - at);
        var value = r.int(u64);
        switch (r.uintLessThan(u32, 5)) {
            0 => value = 0,
            1 => value = std.math.maxInt(u64),
            2 => value = r.uintLessThan(u64, 70000),
            3 => {
                var old: [8]u8 = @splat(0);
                @memcpy(old[0..len], bytes[at..][0..len]);
                value = std.mem.readInt(u64, &old, .little) +% r.uintLessThan(u64, 17) -% 8;
            },
            else => {},
        }
        var new: [8]u8 = undefined;
        std.mem.writeInt(u64, &new, value, .little);
        // From another place, where it had a meaning.
        if (r.uintLessThan(u32, 4) == 0) @memcpy(new[0..len], bytes[r.uintLessThan(usize, used - 8)..][0..len]);
        @memcpy(bytes[at..][0..len], new[0..len]);
    }
    const size = if (r.uintLessThan(u32, 20) == 0) r.uintLessThan(usize, bytes.len) else bytes.len;
    try look(gpa, bytes[0..size]);
}

pub fn look(gpa: std.mem.Allocator, bytes: []u8) !void {
    var mem: Mem = .{ .bytes = bytes, .read_only = true };
    var v = sq.Volume.open(gpa, mem.device(), .{}) catch |e| return refused(e);
    defer v.deinit();
    var report = try sq.check(&v);
    defer report.deinit();
    readAll(gpa, &v) catch |e| {
        if (report.damage != 0) return refused(e);
        std.debug.print("clean, but {s}\n", .{@errorName(e)});
        if (@errorReturnTrace()) |t| std.debug.dumpErrorReturnTrace(t);
        return error.TestUnexpectedResult;
    };
}

fn refused(e: anyerror) !void {
    switch (e) {
        error.NotSquashfs, error.Corrupt, error.UnsupportedCompression => {},
        else => return e,
    }
}

fn readAll(gpa: std.mem.Allocator, v: *sq.Volume) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var w: Walker = try .init(v, v.root());
    defer w.deinit();
    const buf = try gpa.alloc(u8, 1 << 17);
    defer gpa.free(buf);
    while (try w.next()) |found| {
        var n = found;
        switch (n.kind) {
            .file => {
                // A hole can be larger than there is time for.
                _ = try v.read(&n, 0, buf);
                if (n.size < 1 << 24) _ = try v.read(&n, n.size -| 5000, buf);
            },
            .symlink => _ = try v.target(&n, buf),
            else => {},
        }
        var it = try v.xattrs(&n);
        while (try it.next(arena.allocator())) |_| _ = arena.reset(.retain_capacity);
    }
}
