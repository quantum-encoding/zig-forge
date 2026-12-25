//! Quota files. The image was filled by a Linux kernel that kept the accounts itself, what is
//! in them was read by debugfs, and what they look like written anew is e2fsck's
//! (`tools/quota_kernel.py`).

const std = @import("std");
const zfsck = @import("zfsck");
const hostile = @import("hostile.zig");
const f = zfsck.format;
const quota = zfsck.quota;
const S = f.S;
const I = f.I;
const Kind = zfsck.problem.Kind;
const testing = std.testing;
const gpa = testing.allocator;
const inos = [_]u32{ 3, 4, 12 };
const now = 1_800_000_000;

const Lab = struct {
    bytes: []u8,
    mem: zfsck.device.Mem,
    fs: zfsck.Fs,
    raw: [256]u8 = undefined,
    log: zfsck.problem.Log = .{ .gpa = gpa },

    fn init() !*Lab {
        const l = try gpa.create(Lab);
        errdefer gpa.destroy(l);
        const bytes = try hostile.image(gpa, "quota");
        errdefer gpa.free(bytes);
        l.* = .{ .bytes = bytes, .mem = .{ .bytes = bytes }, .fs = undefined };
        l.fs = try .open(gpa, l.mem.device(), .{});
        return l;
    }

    fn deinit(l: *Lab) void {
        l.fs.deinit();
        l.log.deinit();
        gpa.free(l.bytes);
        gpa.destroy(l);
    }

    /// Block `lblk` of a quota file, in the image.
    fn block(l: *Lab, kind: quota.Kind, lblk: u32) ![]u8 {
        const n = try l.fs.readInode(inos[@intFromEnum(kind)], &l.raw);
        return l.bytes[@intCast((try l.fs.map(n, lblk)).pblk.? * 1024)..][0..1024];
    }

    /// Repair the image itself.
    fn mend(l: *Lab, opt: zfsck.fsck.Options) !zfsck.fsck.Result {
        var overlay: zfsck.Overlay = .init(gpa, l.mem.device());
        defer overlay.deinit();
        const res = try zfsck.fsck.run(gpa, &overlay, opt, &l.log);
        if (!res.clean) return res;
        const pieces = try zfsck.repair.plan(gpa, &overlay);
        defer gpa.free(pieces);
        for (pieces) |p| try l.mem.device().write(p * 1024, overlay.pieces.get(p).?[0..overlay.pieceLen(p)]);
        l.fs.deinit();
        l.fs = try .open(gpa, l.mem.device(), .{});
        return res;
    }

    fn repair(l: *Lab, want: ?Kind) !void {
        const res = try l.mend(.{ .now = now, .until_clean = true });
        try testing.expect(res.clean);
        if (want) |k| if (!l.log.has(k)) {
            for (l.log.items.items) |p| std.debug.print("{f}\n", .{p});
            return error.NotFound;
        };
    }

    /// Everything debugfs read from the undamaged image is there; `lost` ids may be without
    /// their limits.
    fn expectList(l: *Lab, lost: []const u32) !void {
        var files: [3]quota.File = undefined;
        for (&files, std.enums.values(quota.Kind), inos) |*q, k, ino| {
            q.* = try quota.read(gpa, &l.fs, try l.fs.readInode(ino, &l.raw), k);
        }
        defer for (&files) |*q| q.deinit(gpa);
        var lines = std.mem.tokenizeScalar(u8, @embedFile("testdata/quota.list"), '\n');
        var count: usize = 0;
        while (lines.next()) |line| : (count += 1) {
            var w = std.mem.tokenizeScalar(u8, line, ' ');
            const k = std.meta.stringToEnum(quota.Kind, w.next().?).?;
            const id = try std.fmt.parseInt(u32, w.next().?, 10);
            var v: [6]u64 = undefined;
            for (&v) |*x| x.* = try std.fmt.parseInt(u64, w.next().?, 10);
            const held = files[@intFromEnum(k)].entries.get(id);
            const gone = std.mem.indexOfScalar(u32, lost, id) != null;
            if (gone and v[0] == 0 and v[3] == 0 and held == null) continue;
            const d = held.?.d;
            try testing.expectEqual(v[0], d.space);
            try testing.expectEqual(v[3], d.inodes);
            if (gone) continue;
            try testing.expectEqual([4]u64{ v[1], v[2], v[4], v[5] }, [4]u64{ d.space_soft, d.space_hard, d.inodes_soft, d.inodes_hard });
        }
        var have: usize = 0;
        for (files) |q| {
            try testing.expect(q.sound);
            have += q.entries.count();
        }
        if (lost.len == 0) try testing.expectEqual(count, have);
    }
};

test "quota files kept by Linux are right, and hold what debugfs reads" {
    const l = try Lab.init();
    defer l.deinit();
    (try l.block(.user, 5))[16 + 72 + 4] = 7; // padding, which old tools left as it was
    const res = try l.mend(.{ .now = now });
    try testing.expect(res.clean);
    try testing.expectEqual(0, l.log.damage);
    try l.expectList(&.{});
}

test "wrong usage is corrected; limits and running grace periods stay" {
    const l = try Lab.init();
    defer l.deinit();
    const before = try quota.read(gpa, &l.fs, try l.fs.readInode(3, &l.raw), .user);
    var b = before;
    defer b.deinit(gpa);
    const ends = b.entries.get(1002).?.d.space_time;
    try testing.expect(ends != 0);
    (try l.block(.user, 5))[16 + 48] ^= 4;
    (try l.block(.group, 5))[16 + 24] += 1;
    try l.repair(.quota_space);
    try testing.expect(l.log.has(.quota_inodes));
    try testing.expect(!l.log.has(.quota_file));
    try l.expectList(&.{});
    var after = try quota.read(gpa, &l.fs, try l.fs.readInode(3, &l.raw), .user);
    defer after.deinit(gpa);
    try testing.expectEqual(ends, after.entries.get(1002).?.d.space_time);
}

test "a quota file is written as e2fsck writes it" {
    const l = try Lab.init();
    defer l.deinit();
    for (std.enums.values(quota.Kind)) |k| (try l.block(k, 5))[16 + 48] ^= 1;
    try l.repair(.quota_space);
    const made = try hostile.inflate(gpa, @embedFile("testdata/quota.made.gz"));
    defer gpa.free(made);
    var at: usize = 0;
    for (inos, 0..) |ino, i| {
        const n = try l.fs.readInode(ino, &l.raw);
        const have = try gpa.alloc(u8, @intCast(n.size()));
        defer gpa.free(have);
        try testing.expectEqual(have.len, try l.fs.read(n, 0, have));
        const want = made[at..][0..have.len];
        at += have.len;
        // e2fsck starts the grace period of 1002 again, in the fifth entry of the first leaf.
        if (i == 0) {
            const time = 5 * 1024 + 16 + 4 * 72 + 56;
            try testing.expect(std.mem.readInt(u32, have[time - 56 ..][0..4], .little) == 1002);
            @memcpy(want[time..][0..8], have[time..][0..8]);
        }
        try testing.expectEqualSlices(u8, want, have);
    }
    try testing.expectEqual(made.len, at);
}

test "a grace period starts and ends with what it is about" {
    const l = try Lab.init();
    defer l.deinit();
    const leaf = try l.block(.user, 5);
    // 1002 is over its limit and has no end to it; 1003 is not, and has one.
    for (0..14) |i| {
        const e = leaf[16 + 72 * i ..][0..72];
        switch (std.mem.readInt(u32, e[0..4], .little)) {
            1002 => @memset(e[56..64], 0),
            1003 => e[56] = 9,
            0 => e[48] ^= 1, // so that the file is written
            else => {},
        }
    }
    try l.repair(.quota_space);
    var q = try quota.read(gpa, &l.fs, try l.fs.readInode(3, &l.raw), .user);
    defer q.deinit(gpa);
    try testing.expectEqual(now + 7 * 24 * 60 * 60, q.entries.get(1002).?.d.space_time);
    try testing.expectEqual(0, q.entries.get(1003).?.d.space_time);
}

test "damage to the structure is found, and costs no limit that can still be read" {
    const Case = struct { block: u32, at: usize, value: u32, lost: []const u32 = &.{} };
    // Blocks 1 to 4 lead to the ids below 256, 5 is the first leaf.
    for ([_]Case{
        .{ .block = 0, .at = 0, .value = 0xd9c01927 }, // another kind's magic
        .{ .block = 0, .at = 4, .value = 2 },
        .{ .block = 0, .at = 20, .value = 15 }, // more blocks than the file has
        .{ .block = 0, .at = 20, .value = 1 },
        .{ .block = 0, .at = 24, .value = 14 }, // lists that lead out of the file
        .{ .block = 0, .at = 24, .value = 5 }, // a leaf in use called free
        .{ .block = 0, .at = 28, .value = 14 },
        .{ .block = 0, .at = 28, .value = 2 }, // not a leaf
        .{ .block = 1, .at = 0, .value = 0 }, // everything lost its way
        .{ .block = 1, .at = 4, .value = 2 }, // two ways into one branch
        .{ .block = 1, .at = 0, .value = 14 },
        .{ .block = 1, .at = 0, .value = 1 }, // a circle
        .{ .block = 2, .at = 0, .value = 5 }, // a leaf for a branch
        .{ .block = 4, .at = 4, .value = 5 }, // an id its leaf does not hold
        .{ .block = 6, .at = 4 * (1020 - 768), .value = 5 }, // an id that another leaf holds
        .{ .block = 4, .at = 0, .value = 0 }, // an entry nothing leads to
        .{ .block = 5, .at = 16, .value = 1003 }, // one id twice
        .{ .block = 5, .at = 8, .value = 3, .lost = &.{ 0, 1000, 1001, 1002, 1003, 1004, 1005, 1006, 1007, 1008, 1009, 1010, 1011, 1012 } },
    }) |c| {
        const l = try Lab.init();
        defer l.deinit();
        std.mem.writeInt(u32, (try l.block(.user, c.block))[c.at..][0..4], c.value, .little);
        errdefer std.debug.print("block {d} at {d}: {d}\n", .{ c.block, c.at, c.value });
        try l.repair(.quota_file);
        try l.expectList(c.lost);
    }
}

test "a number that is no quota file's leaves the file alone" {
    const l = try Lab.init();
    defer l.deinit();
    const ino = try l.fs.resolve("/f2");
    for ([_]usize{ S.usr_quota_inum, S.grp_quota_inum, S.prj_quota_inum }) |off| l.fs.sb.set(u32, off, ino);
    try zfsck.check.writeSupers(&l.fs, false);
    var was: [4096]u8 = undefined;
    const size = try l.fs.read(try l.fs.readInode(ino, &l.raw), 0, &was);
    try testing.expect(size > 0);
    try l.repair(.super_quota_ino);
    var is: [4096]u8 = undefined;
    const n = try l.fs.readInode(try l.fs.resolve("/f2"), &l.raw);
    try testing.expectEqual(1002, n.uid());
    try testing.expectEqualSlices(u8, was[0..size], is[0..try l.fs.read(n, 0, &is)]);
    // The reserved inodes hold quota files, so those are the ones that were meant.
    try testing.expectEqual(3, l.fs.sb.get(u32, S.usr_quota_inum));
    try testing.expectEqual(4, l.fs.sb.get(u32, S.grp_quota_inum));
    try testing.expectEqual(0, l.fs.sb.get(u32, S.prj_quota_inum));
}

test "a quota file with a name goes to its reserved inode" {
    const l = try Lab.init();
    defer l.deinit();
    const ino = try l.fs.resolve("/f3");
    var raw: [256]u8 = undefined;
    _ = try l.fs.readInode(3, &raw);
    try l.fs.writeInode(.{ .ino = ino, .raw = &raw });
    @memset(&raw, 0);
    try l.fs.writeInode(.{ .ino = 3, .raw = &raw });
    l.fs.sb.set(u32, S.usr_quota_inum, ino);
    try zfsck.check.writeSupers(&l.fs, false);
    try l.repair(.quota_visible);
    try testing.expectError(error.NotFound, l.fs.resolve("/f3"));
    try testing.expectEqual(3, l.fs.sb.get(u32, S.usr_quota_inum));
    var q = try quota.read(gpa, &l.fs, try l.fs.readInode(3, &l.raw), .user);
    defer q.deinit(gpa);
    try testing.expect(q.sound);
    try testing.expectEqual(50, q.entries.get(1003).?.d.space_soft);
    // f3 was the only file of that user.
    try testing.expectEqual(0, q.entries.get(1003).?.d.inodes);
}

test "a missing quota file is made from the inodes" {
    const l = try Lab.init();
    defer l.deinit();
    @memset(&l.raw, 0);
    try l.fs.writeInode(.{ .ino = 3, .raw = &l.raw });
    try l.repair(.quota_file);
    try l.expectList(&.{ 1002, 1003, 77 });
    const n = try l.fs.readInode(3, &l.raw);
    try testing.expectEqual(f.Mode.reg | 0o600, n.mode());
    try testing.expectEqual(1, n.links());
}
