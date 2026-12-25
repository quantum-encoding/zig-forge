//! Tests against things zfsck did not produce: images made by mke2fs, trees read by debugfs,
//! hashes computed by debugfs (src/testdata, made by tools/gen_fixtures.py). Then hostile
//! input: the same images with random damage.

const std = @import("std");
const zfsck = @import("zfsck");
const testing = std.testing;
const gpa = testing.allocator;

const hostile = @import("hostile.zig");
const names = hostile.names;
const image = hostile.image;

test "directory hashes match debugfs dx_hash" {
    var lines = std.mem.tokenizeScalar(u8, @embedFile("testdata/dx_hash.txt"), '\n');
    var n: usize = 0;
    while (lines.next()) |line| : (n += 1) {
        var it = std.mem.splitScalar(u8, line, ' ');
        const kind = it.next().?;
        const seed_text = it.next().?;
        const name = it.next().?;
        const major = try std.fmt.parseInt(u32, it.next().?, 0);
        const minor = try std.fmt.parseInt(u32, it.next().?, 0);
        var seed: [4]u32 = @splat(0);
        if (seed_text.len > 1) {
            var raw: [16]u8 = undefined;
            var k: usize = 0;
            var i: usize = 0;
            while (i < seed_text.len) {
                if (seed_text[i] == '-') {
                    i += 1;
                    continue;
                }
                raw[k] = try std.fmt.parseInt(u8, seed_text[i..][0..2], 16);
                k += 1;
                i += 2;
            }
            for (&seed, 0..) |*s, w| s.* = std.mem.readInt(u32, raw[4 * w ..][0..4], .little);
        }
        const version: zfsck.hash.Version = if (std.mem.eql(u8, kind, "legacy")) .legacy else if (std.mem.eql(u8, kind, "tea")) .tea else .half_md4;
        const h = zfsck.hash.dirHash(version, name, seed).?;
        try testing.expectEqual(major, h.major);
        if (version != .legacy) try testing.expectEqual(minor, h.minor);
    }
    try testing.expectEqual(54, n);
}

test "trees match what debugfs reads" {
    inline for (names) |name| {
        const bytes = try image(gpa, name);
        defer gpa.free(bytes);
        var mem: zfsck.device.Mem = .{ .bytes = bytes, .read_only = true };
        var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
        defer fs.deinit();
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try zfsck.list.tree(gpa, &fs, .{}, &out.writer);
        // debugfs prints link targets elsewhere; compare up to the arrow. Both are sorted by
        // whole path or by name within a directory, so compare as sets.
        var want: std.StringHashMapUnmanaged(void) = .empty;
        defer want.deinit(gpa);
        var lines = std.mem.tokenizeScalar(u8, @embedFile("testdata/" ++ name ++ ".tree"), '\n');
        while (lines.next()) |l| try want.put(gpa, l, {});
        var got = std.mem.tokenizeScalar(u8, out.written(), '\n');
        var n: usize = 0;
        while (got.next()) |l| : (n += 1) {
            const line = l[0 .. std.mem.indexOf(u8, l, " -> ") orelse l.len];
            if (!want.contains(line)) {
                std.debug.print("{s}: debugfs has no line: {s}\n", .{ name, line });
                return error.TestUnexpectedResult;
            }
        }
        try testing.expectEqual(want.count(), n);
        try testing.expect(n > 120);
    }
}

test "images e2fsck calls clean are clean" {
    inline for (names) |name| {
        const bytes = try image(gpa, name);
        defer gpa.free(bytes);
        var mem: zfsck.device.Mem = .{ .bytes = bytes, .read_only = true };
        var overlay: zfsck.Overlay = .init(gpa, mem.device());
        defer overlay.deinit();
        var log: zfsck.problem.Log = .{ .gpa = gpa };
        defer log.deinit();
        const res = try zfsck.fsck.run(gpa, &overlay, .{}, &log);
        for (log.items.items) |p| std.debug.print("{s}: {f}\n", .{ name, p });
        try testing.expectEqual(0, log.damage);
        try testing.expect(res.clean);
        const changed = try overlay.changed(gpa);
        defer gpa.free(changed);
        try testing.expectEqual(0, changed.len);
    }
}
