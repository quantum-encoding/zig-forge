//! Fast commits: an image a Linux kernel left when its power was cut, compared with what the
//! same kernel makes of it (`tools/fast_kernel.py`), and operations built by hand for what a
//! kernel does not write, or not in so small an image.

const std = @import("std");
const zfsck = @import("zfsck");
const hostile = @import("hostile.zig");
const f = zfsck.format;
const I = f.I;
const testing = std.testing;
const gpa = testing.allocator;

const Outcome = struct {
    bytes: []u8,
    log: zfsck.problem.Log,
    commits: u32,

    fn deinit(o: *Outcome) void {
        gpa.free(o.bytes);
        o.log.deinit();
    }

    fn fs(o: *Outcome, mem: *zfsck.device.Mem) !zfsck.Fs {
        mem.* = .{ .bytes = o.bytes, .read_only = true };
        return .open(gpa, mem.device(), .{});
    }
};

/// Repair a copy.
fn mend(bytes: []const u8) !Outcome {
    var o: Outcome = .{ .bytes = try gpa.dupe(u8, bytes), .log = .{ .gpa = gpa }, .commits = 0 };
    errdefer o.deinit();
    var mem: zfsck.device.Mem = .{ .bytes = o.bytes };
    var overlay: zfsck.Overlay = .init(gpa, mem.device());
    defer overlay.deinit();
    const res = try zfsck.fsck.run(gpa, &overlay, .{ .now = 1_800_000_000, .until_clean = true, .replay = true }, &o.log);
    try testing.expect(res.clean);
    o.commits = res.replayed.?.fast_commits;
    const pieces = try zfsck.repair.plan(gpa, &overlay);
    defer gpa.free(pieces);
    for (pieces) |p| try mem.device().write(p * 1024, overlay.pieces.get(p).?[0..overlay.pieceLen(p)]);
    return o;
}

/// The superblock's own totals are behind after any power cut; nothing else may be wrong.
fn expectNoDamage(o: *const Outcome) !void {
    for (o.log.items.items) |p| switch (p.kind) {
        .super_free_blocks, .super_free_inodes, .journal_needs_recovery => {},
        else => {
            std.debug.print("{f}\n", .{p});
            return error.TestUnexpectedResult;
        },
    };
}

test "fast commits written by Linux replay to what Linux makes of them" {
    const bytes = try hostile.image(gpa, "journal_fast");
    defer gpa.free(bytes);
    var o = try mend(bytes);
    defer o.deinit();
    try expectNoDamage(&o);
    try testing.expect(o.commits > 10);
    var mem: zfsck.device.Mem = undefined;
    var fs = try o.fs(&mem);
    defer fs.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try zfsck.list.tree(gpa, &fs, .{ .digest = true }, &out.writer);
    var have = std.mem.tokenizeScalar(u8, out.written(), '\n');
    var want = std.mem.tokenizeScalar(u8, @embedFile("testdata/journal_fast.tree"), '\n');
    while (want.next()) |w| {
        const h = have.next() orelse return error.TestUnexpectedResult;
        if (w[0] != 'd') {
            try testing.expectEqualStrings(w, h);
            continue;
        }
        // The kernel leaves a directory's link count wrong, and stamps it with the time.
        var a = std.mem.splitScalar(u8, w, ' ');
        var b = std.mem.splitScalar(u8, h, ' ');
        while (a.next()) |x| {
            const y = b.next().?;
            if (!std.mem.eql(u8, x, "-")) try testing.expectEqualStrings(x, y);
        }
    }
    try testing.expectEqual(null, have.next());
}

fn listing(o: *Outcome) ![]u8 {
    var mem: zfsck.device.Mem = undefined;
    var fs = try o.fs(&mem);
    defer fs.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try zfsck.list.tree(gpa, &fs, .{ .digest = true }, &out.writer);
    return out.toOwnedSlice();
}

/// Operations for `hostile.putFast`.
const Ops = struct {
    list: std.ArrayList(u8) = .empty,

    fn put(o: *Ops, tag: u16, parts: []const []const u8) !void {
        var len: usize = 0;
        for (parts) |p| len += p.len;
        var head: [4]u8 = undefined;
        std.mem.writeInt(u16, head[0..2], tag, .little);
        std.mem.writeInt(u16, head[2..4], @intCast(len), .little);
        try o.list.appendSlice(gpa, &head);
        for (parts) |p| try o.list.appendSlice(gpa, p);
    }

    fn name(o: *Ops, tag: u16, parent: u32, ino: u32, text: []const u8) !void {
        try o.put(tag, &.{ &num(parent), &num(ino), text });
    }

    fn inode(o: *Ops, ino: u32, raw: []const u8) !void {
        try o.put(6, &.{ &num(ino), raw[0..160] });
    }

    fn range(o: *Ops, ino: u32, e: f.Extent) !void {
        var x: [12]u8 = undefined;
        e.encode(&x);
        try o.put(1, &.{ &num(ino), &x });
    }

    fn num(v: u32) [4]u8 {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, v, .little);
        return b;
    }
};
const creat = 3;
const link = 4;
const unlink = 5;

const Base = struct {
    bytes: []u8,
    area: []usize,
    tid: u32,
    /// The inode of an empty regular file, to make others from.
    file: [256]u8,
    ops: Ops = .{},

    fn init() !Base {
        const bytes = try hostile.image(gpa, "journal_fast");
        errdefer gpa.free(bytes);
        const area = try hostile.fastArea(gpa, bytes);
        errdefer gpa.free(area);
        var b: Base = .{ .bytes = bytes, .area = area, .tid = std.mem.readInt(u32, bytes[area[0] + 8 ..][0..4], .little), .file = @splat(0) };
        // "keep" is in the image before any fast commit.
        var mem: zfsck.device.Mem = .{ .bytes = bytes, .read_only = true };
        var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
        defer fs.deinit();
        const n = try fs.readInode(13, &b.file);
        try testing.expect(n.isReg() and n.links() == 1);
        n.setSize(0);
        n.setSectors(&fs.geo, 0);
        return b;
    }

    fn deinit(b: *Base) void {
        gpa.free(b.bytes);
        gpa.free(b.area);
        b.ops.list.deinit(gpa);
    }

    fn mended(b: *Base) !Outcome {
        hostile.putFast(b.bytes, b.area, 1024, b.tid, 0, b.ops.list.items);
        return mend(b.bytes);
    }
};

test "a fast commit may need room: a directory grows, a file gets an extent tree" {
    var b: Base = try .init();
    defer b.deinit();
    var text: [90]u8 = @splat('n');
    for (300..500) |i| {
        _ = try std.fmt.bufPrint(&text, "{d}", .{i});
        try b.ops.inode(@intCast(i), &b.file);
        try b.ops.name(creat, 2, @intCast(i), &text);
    }
    // Every other block of one file, where nothing else is.
    std.mem.writeInt(u32, b.file[I.size_lo..][0..4], 800 * 1024, .little);
    try b.ops.inode(300, &b.file);
    for (0..400) |i| try b.ops.range(300, .{ .lblk = @intCast(2 * i), .len = 1, .pblk = 4000 - 2 * i });
    var o = try b.mended();
    defer o.deinit();
    try expectNoDamage(&o);
    var mem: zfsck.device.Mem = undefined;
    var fs = try o.fs(&mem);
    defer fs.deinit();
    var raw: [256]u8 = undefined;
    const root = try fs.readInode(2, &raw);
    for (300..500) |i| {
        _ = try std.fmt.bufPrint(&text, "{d}", .{i});
        try testing.expectEqual(i, try fs.lookup(root, &text));
    }
    const n = try fs.readInode(300, &raw);
    for (0..800) |i| {
        const m = try fs.map(n, @intCast(i));
        try testing.expectEqual(if (i % 2 == 0) @as(?u64, 4000 - i) else null, m.pblk);
    }
    // What was there before is.
    _ = try fs.resolve("/keep");
}

test "ranges replace, split and remove what was mapped" {
    var b: Base = try .init();
    defer b.deinit();
    std.mem.writeInt(u32, b.file[I.size_lo..][0..4], 100 * 1024, .little);
    try b.ops.inode(300, &b.file);
    try b.ops.name(creat, 2, 300, "split");
    try b.ops.range(300, .{ .lblk = 0, .len = 100, .pblk = 3000 });
    try b.ops.range(300, .{ .lblk = 10, .len = 5, .pblk = 3500 });
    try b.ops.put(2, &.{ &Ops.num(300), &Ops.num(50), &Ops.num(20) });
    try b.ops.range(300, .{ .lblk = 90, .len = 20, .pblk = 3600, .unwritten = true });
    var o = try b.mended();
    defer o.deinit();
    var mem: zfsck.device.Mem = undefined;
    var fs = try o.fs(&mem);
    defer fs.deinit();
    var raw: [256]u8 = undefined;
    const n = try fs.readInode(try fs.resolve("/split"), &raw);
    for ([_]struct { u32, ?u64 }{ .{ 9, 3009 }, .{ 10, 3500 }, .{ 14, 3504 }, .{ 15, 3015 }, .{ 49, 3049 }, .{ 50, null }, .{ 69, null }, .{ 70, 3070 }, .{ 89, 3089 }, .{ 90, 3600 } }) |x|
        try testing.expectEqual(x[1], (try fs.map(n, x[0])).pblk);
    try testing.expect((try fs.map(n, 90)).unwritten);
}

test "the last name lost is the end of a file, a rename is not" {
    var b: Base = try .init();
    defer b.deinit();
    try b.ops.name(unlink, 2, 13, "keep");
    try b.ops.name(unlink, 2, 14, "gone");
    try b.ops.name(link, 2, 14, "stays");
    // Made, renamed and removed within one commit: there never was an inode.
    try b.ops.name(link, 2, 310, "brief");
    try b.ops.name(unlink, 2, 310, "brief");
    // Not the file of that name, so nothing happens.
    try b.ops.name(unlink, 2, 13, "under");
    var o = try b.mended();
    defer o.deinit();
    try expectNoDamage(&o);
    var mem: zfsck.device.Mem = undefined;
    var fs = try o.fs(&mem);
    defer fs.deinit();
    var raw: [256]u8 = undefined;
    const root = try fs.readInode(2, &raw);
    try testing.expectError(error.NotFound, fs.lookup(root, "keep"));
    try testing.expectError(error.NotFound, fs.lookup(root, "gone"));
    try testing.expectEqual(14, try fs.lookup(root, "stays"));
    _ = try fs.lookup(root, "under");
    var other: [256]u8 = undefined;
    try testing.expectEqual(0, (try fs.readInode(13, &other)).links());
}

test "an index root that still ends like a leaf is no damage" {
    var b: Base = try .init();
    defer b.deinit();
    {
        // Linux turns the first block of a directory into the root of its index in place.
        var mem: zfsck.device.Mem = .{ .bytes = b.bytes };
        var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
        defer fs.deinit();
        var raw: [256]u8 = undefined;
        const n = try fs.readInode(11, &raw); // lost+found has blocks enough
        n.set(u32, I.flags, n.flags() | f.InodeFlags.index);
        try fs.writeInode(n);
        for (0..2) |i| {
            const block = b.bytes[@intCast((try fs.map(n, @intCast(i))).pblk.? * 1024)..][0..1024];
            if (i == 1) { // the only leaf, empty
                f.sealDirBlock(n.blockSeed(fs.seed), block);
                continue;
            }
            std.mem.writeInt(u16, block[16..18], 1012, .little);
            @memset(block[24..1012], 0);
            block[0x1C..0x20].* = .{ 1, 8, 0, 0 };
            block[0x20..0x24].* = .{ 123, 0, 1, 0 };
            block[0x24] = 1;
            block[1016..1020].* = .{ 12, 0, 0, 0xDE };
            std.mem.writeInt(u32, block[1020..1024], f.dxCsum(n.blockSeed(fs.seed), block, 0x20).?, .little);
            try testing.expect(f.hasDirTail(block));
        }
    }
    try b.ops.inode(300, &b.file);
    try b.ops.name(creat, 11, 300, "found");
    var o = try b.mended();
    defer o.deinit();
    try testing.expect(!o.log.has(.journal_corrupt));
    var mem: zfsck.device.Mem = undefined;
    var fs = try o.fs(&mem);
    defer fs.deinit();
    try testing.expectEqual(300, try fs.resolve("/lost+found/found"));
}

test "a number used again is another file" {
    var b: Base = try .init();
    defer b.deinit();
    try b.ops.name(unlink, 2, 13, "keep");
    b.file[I.generation] ^= 1;
    std.mem.writeInt(u32, b.file[I.size_lo..][0..4], 1024, .little);
    try b.ops.inode(13, &b.file);
    try b.ops.name(creat, 2, 13, "second");
    var o = try b.mended();
    defer o.deinit();
    try expectNoDamage(&o);
    var mem: zfsck.device.Mem = undefined;
    var fs = try o.fs(&mem);
    defer fs.deinit();
    var raw: [256]u8 = undefined;
    const n = try fs.readInode(try fs.resolve("/second"), &raw);
    // Nothing of the first one's.
    try testing.expectEqual(null, (try fs.map(n, 0)).pblk);
}

test "an inode table never written holds nothing" {
    var b: Base = try .init();
    defer b.deinit();
    {
        // The last group is unused. Give its table what an old filesystem could have left.
        var mem: zfsck.device.Mem = .{ .bytes = b.bytes };
        var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
        defer fs.deinit();
        try testing.expect(fs.desc(2).flags() & f.G.inode_uninit != 0);
        for (337..345) |i| {
            const at: usize = @intCast(try fs.inodeOffset(@intCast(i)));
            @memcpy(b.bytes[at..][0..256], &b.file);
        }
    }
    try b.ops.inode(341, &b.file);
    try b.ops.name(creat, 2, 341, "far");
    var o = try b.mended();
    defer o.deinit();
    try expectNoDamage(&o);
    var mem: zfsck.device.Mem = undefined;
    var fs = try o.fs(&mem);
    defer fs.deinit();
    try testing.expectEqual(341, try fs.resolve("/far"));
    try testing.expectEqual(168 - 5, fs.desc(2).itableUnused());
}

test "operations that make no sense are left out, and that is said" {
    const bad = [_]struct { u16, u32, u32, []const u8 }{
        .{ creat, 2, 300, "a/b" },    .{ creat, 2, 300, ".." },       .{ creat, 2, 300, "nul\x00" }, .{ creat, 2, 0, "zero" },
        .{ creat, 2, 9999, "high" },  .{ creat, 2, 8, "journal" },    .{ creat, 13, 300, "in-file" }, .{ creat, 0, 300, "nowhere" },
        .{ link, 2, 2, "root" },      .{ link, 2, 499, "no-inode" }, .{ unlink, 7, 300, "resize" },  .{ 42, 2, 300, "unknown" },
    };
    for (bad) |x| {
        var b: Base = try .init();
        defer b.deinit();
        try b.ops.inode(300, &b.file);
        try b.ops.name(x[0], x[1], x[2], x[3]);
        try b.ops.name(creat, 2, 300, "fine");
        // An unknown tag ends the log: nothing of it is replayed.
        if (x[0] == 42) {
            var o = try b.mended();
            defer o.deinit();
            try testing.expectEqual(0, o.commits);
            continue;
        }
        var o = try b.mended();
        defer o.deinit();
        try testing.expect(o.log.has(.journal_corrupt));
        var mem: zfsck.device.Mem = undefined;
        var fs = try o.fs(&mem);
        defer fs.deinit();
        try testing.expectEqual(300, try fs.resolve("/fine"));
    }
    for ([_]f.Extent{ .{ .lblk = 0, .len = 0, .pblk = 5000 }, .{ .lblk = 0, .len = 10, .pblk = 6140 }, .{ .lblk = 0, .len = 1, .pblk = 0 }, .{ .lblk = 0xffffffff, .len = 2, .pblk = 5000 } }) |e| {
        var b: Base = try .init();
        defer b.deinit();
        try b.ops.range(13, e);
        var o = try b.mended();
        defer o.deinit();
        try testing.expect(o.log.has(.journal_corrupt));
    }
}

test "only whole commits of the next transaction count, and only of a kind that is known" {
    var b: Base = try .init();
    defer b.deinit();
    const all = b.area.len;
    var whole = try mend(b.bytes);
    defer whole.deinit();
    // One byte of the fourth block.
    b.bytes[b.area[3] + 40] ^= 1;
    var o = try mend(b.bytes);
    defer o.deinit();
    try testing.expectEqual(3, o.commits);
    try testing.expect(whole.commits > 3 and whole.commits <= all);
    // Nothing of what follows the third is there, as if it had not been written.
    @memset(b.bytes[b.area[3]..][0..1024], 0);
    var cut = try mend(b.bytes);
    defer cut.deinit();
    const x = try listing(&o);
    defer gpa.free(x);
    const y = try listing(&cut);
    defer gpa.free(y);
    try testing.expectEqualStrings(y, x);

    try b.ops.name(unlink, 2, 13, "keep");
    // An older one, and one of a kind to come.
    hostile.putFast(b.bytes, b.area, 1024, b.tid - 1, 1, b.ops.list.items);
    var old = try mend(b.bytes);
    defer old.deinit();
    try testing.expectEqual(0, old.commits);
    hostile.putFast(b.bytes, b.area, 1024, b.tid, 1, b.ops.list.items);
    var mem: zfsck.device.Mem = .{ .bytes = b.bytes, .read_only = true };
    var overlay: zfsck.Overlay = .init(gpa, mem.device());
    defer overlay.deinit();
    var log: zfsck.problem.Log = .{ .gpa = gpa };
    defer log.deinit();
    try testing.expectError(error.Unsupported, zfsck.fsck.run(gpa, &overlay, .{ .replay = true }, &log));
    try testing.expectEqual(0, overlay.pieces.count());
}
