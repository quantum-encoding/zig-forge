const std = @import("std");
const testing = std.testing;
const sq = @import("squashfs.zig");
const f = @import("squashfs_format.zig");
const Mem = @import("device.zig").Mem;
const Listing = @import("listing.zig").Listing(sq);
const hostile = @import("squashfs_hostile.zig");
const gpa = testing.allocator;

/// Made by tools/anchors_squashfs.py with squashfs-tools 4.5.1 and squashfs-tools-ng 1.2.0.
pub const images = [_]hostile.Image{
    .{ "mk-gzip", @embedFile("vectors/mk-gzip.sqfs") },
    .{ "mk-xz", @embedFile("vectors/mk-xz.sqfs") },
    .{ "mk-zstd", @embedFile("vectors/mk-zstd.sqfs") },
    .{ "mk-plain", @embedFile("vectors/mk-plain.sqfs") },
    .{ "ng-zstd", @embedFile("vectors/ng-zstd.sqfs") },
};
/// What Linux 6.1 says is in each of them.
const listings = .{ .mk = @embedFile("vectors/mk.txt"), .ng = @embedFile("vectors/ng.txt") };

/// Lines that begin with a space belong to the one before; in the order of their bytes.
fn sorted(a: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    for (text, 0..) |c, i| if (c == '\n' and (i + 1 == text.len or text[i + 1] != ' ')) {
        var record: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, text[start..i], '\n');
        while (it.next()) |x| try record.append(a, x);
        std.mem.sort([]const u8, record.items[1..], {}, less);
        try out.append(a, try std.mem.join(a, "\n", record.items));
        start = i + 1;
    };
    std.mem.sort([]const u8, out.items, {}, less);
    return out.items;
}

fn less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

test "SquashFS: images of two other programs hold what Linux finds in them" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (images) |x| {
        const want = try sorted(arena.allocator(), if (std.mem.startsWith(u8, x[0], "mk")) listings.mk else listings.ng);
        try testing.expectEqual(65, want.len);
        errdefer std.debug.print("in {s}\n", .{x[0]});
        var mem: Mem = .{ .bytes = @constCast(x[1]), .read_only = true };
        var v: sq.Volume = try .open(gpa, mem.device(), .{});
        defer v.deinit();
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try Listing.all(&v, "", .{ .sums = true, .long = true }, &out.writer);
        const got = try sorted(arena.allocator(), out.written());
        for (want, 0..) |line, i| try testing.expectEqualStrings(line, if (i < got.len) got[i] else "");
        try testing.expectEqual(want.len, got.len);
        var r = try sq.check(&v);
        defer r.deinit();
        for (r.problems.items) |p| std.debug.print("{any}\n", .{p});
        try testing.expectEqual(@as(u64, 0), r.damage);
        try testing.expectEqual(@as(u64, 3 + 1), r.dirs);
    }
}

test "SquashFS: any part of a file, in any order" {
    for (images) |x| {
        var mem: Mem = .{ .bytes = @constCast(x[1]), .read_only = true };
        var v: sq.Volume = try .open(gpa, mem.device(), .{});
        defer v.deinit();
        var prng: std.Random.DefaultPrng = .init(5);
        const r = prng.random();
        for ([_][]const u8{ "text", "dir/sparse", "tail", "exact" }) |path| {
            var n = try v.lookup(path);
            const whole = try gpa.alloc(u8, @intCast(n.size));
            defer gpa.free(whole);
            try testing.expectEqual(whole.len, try v.read(&n, 0, whole));
            var buf: [9000]u8 = undefined;
            for (0..200) |_| {
                const off = r.uintAtMost(usize, whole.len + 10);
                const got = try v.read(&n, off, buf[0..r.uintAtMost(usize, buf.len)]);
                const at = @min(off, whole.len);
                try testing.expect(got <= whole.len - at);
                try testing.expectEqualSlices(u8, whole[at..][0..got], buf[0..got]);
            }
        }
    }
}

/// A copy of the image with nothing packed, with other bytes at one place.
fn altered(at: usize, bytes: []const u8) ![]u8 {
    const copy = try gpa.dupe(u8, images[3][1]);
    @memcpy(copy[at..][0..bytes.len], bytes);
    return copy;
}

test "SquashFS: a packed block of metadata may be larger than a block of data" {
    // The names take more than 8 KiB, so that there is room for what this says.
    const table: usize = @intCast(std.mem.readInt(u64, images[3][1][72..80], .little));
    const copy = try altered(table, &.{ 0x88, 0x13 });
    defer gpa.free(copy);
    var mem: Mem = .{ .bytes = copy };
    var v: sq.Volume = try .open(gpa, mem.device(), .{});
    defer v.deinit();
    try testing.expect(v.super.dirEnd() - table > 5002 and v.super.block_size < 5000);
    var c: sq.Cursor = .{ .at = table, .off = 0, .end = v.super.dirEnd() };
    var some: [8]u8 = undefined;
    try testing.expectError(error.Corrupt, v.take(&c, &some));
}

/// Bytes 88 on of the superblock.
fn exportTable() usize {
    return @intCast(std.mem.readInt(u64, images[3][1][88..96], .little));
}

test "SquashFS: after a block that cannot be read, no other is taken for it" {
    const list = exportTable();
    const first: usize = @intCast(std.mem.readInt(u64, images[3][1][list..][0..8], .little));
    // Not marked as stored plainly, which it is.
    const copy = try altered(first + 1, &.{images[3][1][first + 1] & 0x7f});
    defer gpa.free(copy);
    var mem: Mem = .{ .bytes = copy };
    var v: sq.Volume = try .open(gpa, mem.device(), .{});
    defer v.deinit();
    var ref: [8]u8 = undefined;
    try testing.expectError(error.Corrupt, v.entry(list, 0, &ref));
    var c: sq.Cursor = .{ .at = 0, .off = 0, .end = list };
    try testing.expectError(error.Corrupt, v.take(&c, &ref));
}

test "SquashFS: a directory that calls a file something else is damaged" {
    const image = images[3][1];
    const at = std.mem.indexOf(u8, image, "exact").? - 4;
    try testing.expectEqual(@as(u8, 2), image[at]);
    const copy = try altered(at, &.{3});
    defer gpa.free(copy);
    var mem: Mem = .{ .bytes = copy };
    var v: sq.Volume = try .open(gpa, mem.device(), .{});
    defer v.deinit();
    var r = try sq.check(&v);
    defer r.deinit();
    try testing.expect(r.has(.bad_directory));
    try testing.expectError(error.Corrupt, v.lookup("exact"));
}

/// Where the inode of a file is in the image with nothing packed.
fn inodeAt(v: *sq.Volume, path: []const u8) !usize {
    const ref = (try v.lookup(path)).ref;
    return @intCast(v.super.inode_table + (ref >> 16) + 2 + (ref & 0xffff));
}

test "SquashFS: a block with less in it than the file needs is no part of it" {
    var mem: Mem = .{ .bytes = @constCast(images[3][1]), .read_only = true };
    var v: sq.Volume = try .open(gpa, mem.device(), .{});
    defer v.deinit();
    var n = try v.lookup("exact");
    var buf: [4096]u8 = undefined;
    try testing.expectEqual(4096, try v.read(&n, 0, &buf));
    // The same place with another size is another block.
    try testing.expectEqual(4096, try v.unpacked(n.start, 4096 | f.plain_block));
    try testing.expectEqual(100, try v.unpacked(n.start, 100 | f.plain_block));

    const copy = try altered(try inodeAt(&v, "exact") + 32, &.{ 100, 0, 0, 1 });
    defer gpa.free(copy);
    var bad: Mem = .{ .bytes = copy };
    var w: sq.Volume = try .open(gpa, bad.device(), .{});
    defer w.deinit();
    n = try w.lookup("exact");
    try testing.expectError(error.Corrupt, w.read(&n, 0, &buf));
}

test "SquashFS: a tail that begins in its fragment has to end there" {
    var mem: Mem = .{ .bytes = @constCast(images[3][1]), .read_only = true };
    var v: sq.Volume = try .open(gpa, mem.device(), .{});
    defer v.deinit();
    var n = try v.lookup("tail");
    var buf: [1000]u8 = undefined;
    try testing.expectEqual(880, try v.read(&n, 0, &buf));
    for ([_]struct { u32, bool }{ .{ 880, true }, .{ 879, false }, .{ 0, false } }) |c| {
        var off: [4]u8 = undefined;
        std.mem.writeInt(u32, &off, @as(u32, @intCast(v.fragment.len)) - c[0], .little);
        const copy = try altered(try inodeAt(&v, "tail") + 16 + 32, &off);
        defer gpa.free(copy);
        var bad: Mem = .{ .bytes = copy };
        var w: sq.Volume = try .open(gpa, bad.device(), .{});
        defer w.deinit();
        n = try w.lookup("tail");
        if (c[1]) try testing.expectEqual(880, try w.read(&n, 0, &buf)) else try testing.expectError(error.Corrupt, w.read(&n, 0, &buf));
    }
}

test "SquashFS: what the checker finds" {
    const image = images[3][1];
    var mem: Mem = .{ .bytes = @constCast(image), .read_only = true };
    var v: sq.Volume = try .open(gpa, mem.device(), .{});
    defer v.deinit();
    const names: usize = @intCast(v.super.dir_table);
    const exact = std.mem.indexOfPos(u8, image, names, "exact").?;
    const dir = std.mem.indexOfPos(u8, image, names, "dir").? - 8;
    const long = std.mem.indexOfPos(u8, image, names, "long").? - 8;
    const text = try inodeAt(&v, "text");
    const tail = try inodeAt(&v, "tail");
    const plain = try inodeAt(&v, "exact");
    const block = std.mem.readInt(u32, image[plain + 16 ..][0..4], .little);
    var moved: [4]u8 = undefined;
    std.mem.writeInt(u32, &moved, block - 1, .little);
    const Case = struct { at: usize, bytes: []const u8, kind: @import("squashfs_check.zig").Kind };
    for ([_]Case{
        .{ .at = 4, .bytes = &.{image[4] - 1}, .kind = .bad_inode },
        .{ .at = 4, .bytes = &.{image[4] + 1}, .kind = .bad_inode },
        .{ .at = plain + 12, .bytes = &.{ 0, 0 }, .kind = .bad_number },
        .{ .at = plain + 12, .bytes = image[text + 12 ..][0..4], .kind = .bad_number },
        .{ .at = text + 16 + 24, .bytes = &.{3}, .kind = .bad_links },
        .{ .at = tail + 16 + 28, .bytes = &.{ 99, 0 }, .kind = .bad_fragment },
        .{ .at = tail + 16 + 32, .bytes = &.{ 0xa0, 0x0f }, .kind = .bad_fragment },
        .{ .at = tail + 16 + 36, .bytes = &.{ 77, 0 }, .kind = .bad_xattr },
        .{ .at = try inodeAt(&v, "dir") + 16 + 12, .bytes = &.{ 1, 0 }, .kind = .bad_parent },
        .{ .at = plain + 16, .bytes = &moved, .kind = .shared_block },
        .{ .at = plain + 32, .bytes = &.{ 100, 0, 0, 1 }, .kind = .bad_block },
        .{ .at = plain + 32, .bytes = &.{ 1, 16, 0, 1 }, .kind = .bad_block },
        .{ .at = exact, .bytes = "z", .kind = .unsorted_directory },
        .{ .at = exact, .bytes = "/", .kind = .bad_directory },
        .{ .at = long, .bytes = image[dir..][0..4], .kind = .shared_directory },
        .{ .at = long, .bytes = image[dir..][0..4], .kind = .lost_inode },
        .{ .at = @intCast(std.mem.readInt(u64, image[exportTable()..][0..8], .little) + 2), .bytes = &.{ 1, 2, 3 }, .kind = .bad_export },
    }) |c| {
        errdefer std.debug.print("{t} at {d}\n", .{ c.kind, c.at });
        const copy = try altered(c.at, c.bytes);
        defer gpa.free(copy);
        var bad: Mem = .{ .bytes = copy };
        var w: sq.Volume = try .open(gpa, bad.device(), .{});
        defer w.deinit();
        var r = try sq.check(&w);
        defer r.deinit();
        errdefer for (r.problems.items) |p| std.debug.print("  {any}\n", .{p});
        try testing.expect(r.has(c.kind));
    }
}

test "SquashFS: images that are not what they say are refused" {
    const S = struct {
        fn refused(at: usize, bytes: []const u8) !void {
            const copy = try altered(at, bytes);
            defer gpa.free(copy);
            var mem: Mem = .{ .bytes = copy };
            try testing.expectError(error.NotSquashfs, sq.Volume.open(gpa, mem.device(), .{}));
        }
    };
    const huge: [8]u8 = @splat(0x7f);
    try S.refused(0, "x");
    try S.refused(12, &.{ 1, 0x10 });
    try S.refused(22, &.{21});
    try S.refused(26, &.{ 0, 0 });
    try S.refused(28, &.{3});
    // The places of the tables, and their sizes.
    for ([_]usize{ 40, 48, 56, 72, 80, 88 }) |at| try S.refused(at, &huge);
    // Everything has owners, so their table has to be there. Fragments can do without.
    const absent: [8]u8 = @splat(0xff);
    for ([_]usize{ 48, 80 }) |at| try S.refused(at, &absent);
    try S.refused(64, &.{ 0, 0 });
    try S.refused(4, &.{ 0xff, 0xff, 0xff, 0xff });
    try S.refused(16, &.{ 0xff, 0xff, 0xff, 0xff });
    var mem: Mem = .{ .bytes = @constCast(images[3][1][0 .. images[3][1].len - 5000]) };
    try testing.expectError(error.NotSquashfs, sq.Volume.open(gpa, mem.device(), .{}));
}

test "SquashFS: damaged images" {
    for (0..3000) |seed| hostile.one(gpa, &images, seed) catch |e| {
        std.debug.print("seed {d}\n", .{seed});
        return e;
    };
}

test "SquashFS: no memory" {
    const S = struct {
        fn all(a: std.mem.Allocator, bytes: []const u8) !void {
            var mem: Mem = .{ .bytes = @constCast(bytes), .read_only = true };
            var v: sq.Volume = try .open(a, mem.device(), .{});
            defer v.deinit();
            var sink: std.Io.Writer.Discarding = .init(&.{});
            try Listing.all(&v, "", .{ .sums = true, .long = true }, &sink.writer);
            var r = try sq.check(&v);
            r.deinit();
        }
    };
    for (images) |x| try testing.checkAllAllocationFailures(gpa, S.all, .{x[1]});
}
