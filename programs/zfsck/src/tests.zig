//! Tests against things zfsck did not produce: images made by mke2fs, trees read by debugfs,
//! hashes computed by debugfs (src/testdata, made by tools/gen_fixtures.py). Then hostile
//! input: the same images with random damage.

const std = @import("std");
const zfsck = @import("zfsck");
const testing = std.testing;
const gpa = testing.allocator;

const hostile = @import("hostile.zig");
const names = [_][]const u8{ "ext2", "ext3", "ext4", "ext4_plain" };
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

test "journals written by debugfs replay to the blocks e2fsck leaves" {
    inline for (.{ "journal_plain", "journal_v1", "journal_v2", "journal_v3" }) |name| {
        const bytes = try hostile.inflate(gpa, @embedFile("testdata/" ++ name ++ ".img.gz"));
        defer gpa.free(bytes);
        var mem: zfsck.device.Mem = .{ .bytes = bytes, .read_only = true };
        var overlay: zfsck.Overlay = .init(gpa, mem.device());
        defer overlay.deinit();
        var log: zfsck.problem.Log = .{ .gpa = gpa };
        defer log.deinit();
        const res = try zfsck.fsck.run(gpa, &overlay, .{ .replay = true, .until_clean = true }, &log);
        try testing.expect(res.clean and !log.has(.journal_corrupt));
        // The last transaction has no commit. Two of the images have one that only revokes.
        const revokes = comptime std.mem.endsWith(u8, name, "plain") or std.mem.endsWith(u8, name, "v3");
        try testing.expectEqual(if (revokes) 4 else 3, res.replayed.?.transactions);
        var lines = std.mem.tokenizeAny(u8, @embedFile("testdata/" ++ name ++ ".blocks"), " \n");
        while (lines.next()) |number| {
            const blk = try std.fmt.parseInt(u64, number, 10);
            var data: [1024]u8 = undefined;
            try overlay.device().read(blk * 1024, &data);
            var sum: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(&data, &sum, .{});
            const hex = std.fmt.bytesToHex(sum, .lower);
            testing.expectEqualStrings(lines.next().?, &hex) catch |e| {
                std.debug.print("{s}: block {d}\n", .{ name, blk });
                return e;
            };
        }
    }
}

test "a journal damaged by one bit is noticed when it has checksums" {
    inline for (.{ "journal_v2", "journal_v3" }) |name| {
        const clean = try hostile.inflate(gpa, @embedFile("testdata/" ++ name ++ ".img.gz"));
        defer gpa.free(clean);
        // The payload "two" + 0x01.. of block 3001 is unique; find it in the log.
        const at = std.mem.indexOf(u8, clean, "two\x01\x01\x01\x01").?;
        clean[at + 100] ^= 0x10;
        var mem: zfsck.device.Mem = .{ .bytes = clean, .read_only = true };
        var overlay: zfsck.Overlay = .init(gpa, mem.device());
        defer overlay.deinit();
        var log: zfsck.problem.Log = .{ .gpa = gpa };
        defer log.deinit();
        _ = try zfsck.fsck.run(gpa, &overlay, .{ .replay = true, .until_clean = true }, &log);
        try testing.expect(log.has(.journal_corrupt));
    }
}

test "a transaction with a damaged revoke block ends the replay" {
    const bytes = try hostile.inflate(gpa, @embedFile("testdata/journal_plain.img.gz"));
    defer gpa.free(bytes);
    // The revoke block of transaction 2: magic, type 5, sequence 2, then its length.
    const at = std.mem.indexOf(u8, bytes, &.{ 0xc0, 0x3b, 0x39, 0x98, 0, 0, 0, 5, 0, 0, 0, 2 }).?;
    bytes[at + 14] = 0xff;
    var mem: zfsck.device.Mem = .{ .bytes = bytes, .read_only = true };
    var overlay: zfsck.Overlay = .init(gpa, mem.device());
    defer overlay.deinit();
    var log: zfsck.problem.Log = .{ .gpa = gpa };
    defer log.deinit();
    const res = try zfsck.fsck.run(gpa, &overlay, .{ .replay = true, .until_clean = true }, &log);
    try testing.expect(res.clean and log.has(.journal_corrupt));
    try testing.expectEqual(1, res.replayed.?.transactions);
}
