//! mkfs in memory, judged by the checker and read back by the reader. Both are zfsck's own,
//! so this guards against regressions; that they agree with e2fsck and debugfs about zmkfs
//! images is what `tools/anchors.py mkfs` shows.

const std = @import("std");
const zfsck = @import("zfsck");
const mkfs = zfsck.mkfs;
const Mode = zfsck.format.Mode;
const testing = std.testing;
const gpa = testing.allocator;

/// Reads as `fill` everywhere; an overlay holds what is written.
const Blank = struct {
    fill: u8 = 0,

    fn device(b: *Blank, size: u64) zfsck.Device {
        return .{ .ptr = b, .vtable = &.{ .read = read, .write = write, .flush = flush }, .size = size };
    }
    fn read(ptr: *anyopaque, _: u64, buf: []u8) zfsck.device.Error!void {
        const b: *Blank = @ptrCast(@alignCast(ptr));
        @memset(buf, b.fill);
    }
    fn write(_: *anyopaque, _: u64, _: []const u8) zfsck.device.Error!void {
        return error.ReadOnly;
    }
    fn flush(_: *anyopaque) zfsck.device.Error!void {}
};

/// File contents: byte `i` is a function of `i`, with a hole of zeros in the middle.
const Pattern = struct {
    var self: u8 = 0;
    fn byte(i: u64) u8 {
        return if (i >= 20_000 and i < 90_000) 0 else @truncate(i * 31 + i / 256 + 1);
    }
    fn read(_: *anyopaque, off: u64, buf: []u8) zfsck.device.Error!void {
        for (buf, off..) |*b, i| b.* = byte(i);
    }
};

const base: mkfs.Params = .{ .uuid = @splat(7), .hash_seed = @splat(9), .time = 1_700_000_000, .zeroed = true };

fn sample(arena: std.mem.Allocator) !*mkfs.Node {
    const when: mkfs.Time = .{ .sec = 1_600_000_000, .nsec = 5 };
    const many = try arena.alloc(mkfs.Node, 700);
    for (many, 0..) |*n, i| n.* = .{ .name = try std.fmt.allocPrint(arena, "entry-{d:0>5}", .{i}), .mode = Mode.reg | 0o600, .mtime = when };
    const top = try arena.alloc(mkfs.Node, 7);
    const attrs = try arena.dupe(mkfs.Attr, &.{
        .{ .index = 6, .name = "capability", .value = "0123456789" },
        .{ .index = 1, .name = "large", .value = try arena.dupe(u8, &@as([700]u8, @splat('v'))) },
    });
    top[0] = .{ .name = "a-link", .mode = Mode.reg | 0o4755, .mtime = when, .link_to = &top[2] };
    top[1] = .{ .name = "dev", .mode = Mode.chr | 0o666, .uid = 70_000, .gid = 6, .mtime = when, .device = .{ 300, 70_000 } };
    top[2] = .{ .name = "file", .mode = Mode.reg | 0o4755, .uid = 5, .mtime = when, .size = 123_456, .content = .{ .ptr = &Pattern.self, .readFn = Pattern.read }, .attrs = attrs };
    top[3] = .{ .name = "long", .mode = Mode.lnk | 0o777, .mtime = when, .target = try arena.dupe(u8, &@as([90]u8, @splat('t'))) };
    top[4] = .{ .name = "many", .mode = Mode.dir | 0o1777, .mtime = when, .children = many };
    top[5] = .{ .name = "old", .mode = Mode.fifo | 0o600, .mtime = .{ .sec = -86_400 } };
    top[6] = .{ .name = "short", .mode = Mode.lnk | 0o777, .mtime = when, .target = "../x" };
    const root = try arena.create(mkfs.Node);
    root.* = .{ .mode = Mode.dir | 0o755, .mtime = when, .children = top };
    return root;
}

fn expectClean(d: zfsck.Device) !void {
    var overlay: zfsck.Overlay = .init(gpa, d);
    defer overlay.deinit();
    var log: zfsck.problem.Log = .{ .gpa = gpa };
    defer log.deinit();
    const res = try zfsck.fsck.run(gpa, &overlay, .{ .now = 1_800_000_000 }, &log);
    for (log.items.items) |p| std.debug.print("  {f}\n", .{p});
    try testing.expect(res.clean and log.damage == 0);
}

test "every version, block size and feature choice is clean and reads back" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const Choice = struct { mkfs.Version, u32, bool, u16 };
    const choices = [_]Choice{
        .{ .ext2, 1024, true, 128 }, .{ .ext2, 4096, true, 256 }, .{ .ext3, 1024, true, 256 }, .{ .ext3, 2048, true, 128 },
        .{ .ext4, 1024, true, 256 }, .{ .ext4, 2048, true, 512 }, .{ .ext4, 4096, true, 256 }, .{ .ext4, 1024, false, 128 },
    };
    for (choices) |c| {
        var p = base;
        p.version, p.block_size, const csum, p.inode_size = c;
        p.metadata_csum = csum;
        p.@"64bit" = csum;
        const root = try sample(arena.allocator());
        var blank: Blank = .{};
        var disk: zfsck.Overlay = .init(gpa, blank.device(12 << 20));
        defer disk.deinit();
        const r = try mkfs.make(gpa, disk.device(), p, root);
        try testing.expectEqual(p.block_size, r.block_size);
        try expectClean(disk.device());

        var fs: zfsck.Fs = try .open(gpa, disk.device(), .{});
        defer fs.deinit();
        const raw = try gpa.alloc(u8, fs.geo.inode_size);
        defer gpa.free(raw);
        const n = try fs.readInode(try fs.resolve("/a-link"), raw);
        try testing.expectEqual(try fs.resolve("/file"), n.ino);
        try testing.expectEqual(Mode.reg | 0o4755, n.mode());
        try testing.expectEqual(2, n.links());
        try testing.expectEqual(5, n.uid());
        const data = try gpa.alloc(u8, 123_456);
        defer gpa.free(data);
        try testing.expectEqual(data.len, try fs.read(n, 0, data));
        for (data, 0..) |b, i| if (b != Pattern.byte(i)) return error.WrongContents;
        // The zeros in the middle take no blocks.
        try testing.expect(n.sectors(&fs.geo) * 512 < 80_000);
        const dev = try fs.readInode(try fs.resolve("/dev"), raw);
        try testing.expectEqual([2]u32{ 300, 70_000 }, zfsck.list.deviceNumber(dev));
        try testing.expectEqual(70_000, dev.uid());
        var text: [128]u8 = undefined;
        try testing.expectEqual(90, (try fs.readLink(try fs.readInode(try fs.resolve("/long"), raw), &text)).len);
        try testing.expectEqualStrings("../x", try fs.readLink(try fs.readInode(try fs.resolve("/short"), raw), &text));
        const many = try fs.readInode(try fs.resolve("/many"), raw);
        try testing.expect(many.has(zfsck.format.InodeFlags.index));
        _ = try fs.resolve("/many/entry-00699");
    }
}

test "tables of many groups: 3 GB, ext4 and ext3" {
    for ([_]mkfs.Version{ .ext4, .ext3 }) |v| {
        var p = base;
        p.version = v;
        p.bytes_per_inode = 1 << 20;
        var blank: Blank = .{};
        var disk: zfsck.Overlay = .init(gpa, blank.device(3 << 30));
        defer disk.deinit();
        const r = try mkfs.make(gpa, disk.device(), p, null);
        try testing.expectEqual(786_432, r.blocks);
        try expectClean(disk.device());
    }
}

test "only an empty group's block bitmap is marked unwritten, as mke2fs does" {
    var blank: Blank = .{};
    var disk: zfsck.Overlay = .init(gpa, blank.device(8 << 30));
    defer disk.deinit();
    var p = base;
    p.bytes_per_inode = 1 << 20;
    _ = try mkfs.make(gpa, disk.device(), p, null);
    var fs: zfsck.Fs = try .open(gpa, disk.device(), .{});
    defer fs.deinit();
    const geo = &fs.geo;
    const map = try gpa.alloc(u8, geo.block_size);
    defer gpa.free(map);
    var copies: u32 = 0;
    for (0..geo.groups - 1) |gi| {
        const g: u32 = @intCast(gi);
        const d = fs.desc(g);
        const blocks: u32 = @intCast(geo.groupEnd(g) - geo.groupFirst(g));
        try testing.expectEqual(d.freeBlocks() == blocks, d.flags() & zfsck.format.G.block_uninit != 0);
        if (geo.groupMeta(g).super == null or g % 16 == 0) continue;
        copies += 1;
        // At the group's start: the superblock's copy, the descriptors' and the blocks reserved for more.
        const x = geo.groupMeta(g);
        try fs.dev.read(d.blockBitmap() * geo.block_size, map);
        for (0..1 + x.desc_blocks + x.reserved_blocks) |i| try testing.expect(map[i / 8] >> @intCast(i % 8) & 1 == 1);
    }
    // 1, 3, 5, 7, 9, 25, 27, 49
    try testing.expectEqual(8, copies);
}

test "a group that hosts other groups' tables must have a real bitmap" {
    var blank: Blank = .{};
    var disk: zfsck.Overlay = .init(gpa, blank.device(3 << 30));
    defer disk.deinit();
    var p = base;
    p.bytes_per_inode = 1 << 20;
    _ = try mkfs.make(gpa, disk.device(), p, null);
    var fs: zfsck.Fs = try .open(gpa, disk.device(), .{});
    defer fs.deinit();
    // Group 16 starts the second flexible group, so it has the tables of eight.
    const d = fs.desc(16);
    d.setFlags(d.flags() | zfsck.format.G.block_uninit);
    try zfsck.check.writeSupers(&fs, false);
    var overlay: zfsck.Overlay = .init(gpa, disk.device());
    defer overlay.deinit();
    var log: zfsck.problem.Log = .{ .gpa = gpa };
    defer log.deinit();
    const res = try zfsck.fsck.run(gpa, &overlay, .{ .until_clean = true }, &log);
    try testing.expect(log.damage == 1 and log.has(.block_uninit) and res.clean);
}

test "a device full of old data" {
    var p = base;
    p.zeroed = false;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var blank: Blank = .{ .fill = 0xA5 };
    var disk: zfsck.Overlay = .init(gpa, blank.device(6 << 20));
    defer disk.deinit();
    _ = try mkfs.make(gpa, disk.device(), p, try sample(arena.allocator()));
    try expectClean(disk.device());
}

test "any size and options: refused or clean" {
    var prng: std.Random.DefaultPrng = .init(11);
    const r = prng.random();
    var made: u32 = 0;
    for (0..250) |_| {
        var p = base;
        p.version = r.enumValue(mkfs.Version);
        p.block_size = ([_]u32{ 0, 1024, 2048, 4096, 8192, 1000, 1 << 20 })[r.uintLessThan(usize, 7)];
        p.inode_size = ([_]u16{ 128, 256, 512, 1024, 100, 4096 })[r.uintLessThan(usize, 6)];
        p.inodes = if (r.boolean()) 0 else r.uintLessThan(u32, 5000);
        p.bytes_per_inode = ([_]u32{ 16384, 4096, 1024, 0, 1 << 22 })[r.uintLessThan(usize, 5)];
        p.journal_blocks = if (r.boolean()) 0 else r.uintLessThan(u32, 3000);
        p.metadata_csum = r.boolean();
        p.@"64bit" = r.boolean();
        p.resize_inode = r.boolean();
        p.reserved_percent = r.uintLessThan(u8, 60);
        const size = (@as(u64, 1) << r.intRangeAtMost(u6, 10, 26)) + r.uintLessThan(u64, 1 << 20);
        var blank: Blank = .{};
        var disk: zfsck.Overlay = .init(gpa, blank.device(size));
        defer disk.deinit();
        _ = mkfs.make(gpa, disk.device(), p, null) catch |e| switch (e) {
            error.TooSmall, error.BadParameter, error.NoInodes, error.NoSpace => continue,
            else => return e,
        };
        made += 1;
        try expectClean(disk.device());
    }
    try testing.expect(made > 15);
}

test "bad trees are refused" {
    var blank: Blank = .{};
    const T = struct {
        fn go(b: *Blank, children: []mkfs.Node) anyerror!mkfs.Result {
            var disk: zfsck.Overlay = .init(gpa, b.device(8 << 20));
            defer disk.deinit();
            var root: mkfs.Node = .{ .mode = Mode.dir | 0o755, .mtime = .{ .sec = 0 }, .children = children };
            return mkfs.make(gpa, disk.device(), base, &root);
        }
    };
    const f: mkfs.Node = .{ .mode = Mode.reg | 0o644, .mtime = .{ .sec = 0 } };
    for ([_][]const u8{ "", ".", "..", "a/b", "nul\x00", &@as([256]u8, @splat('x')) }) |name| {
        var one = [_]mkfs.Node{f};
        one[0].name = name;
        try testing.expectError(error.BadNode, T.go(&blank, &one));
    }
    var two = [_]mkfs.Node{ f, f };
    two[0].name = "b";
    two[1].name = "a";
    try testing.expectError(error.BadNode, T.go(&blank, &two));
    two[1].name = "b";
    try testing.expectError(error.BadNode, T.go(&blank, &two));
    var link = [_]mkfs.Node{f};
    link[0].name = "l";
    link[0].mode = Mode.lnk | 0o777;
    try testing.expectError(error.BadNode, T.go(&blank, &link));
}

test "a tree with a lost+found of its own" {
    const when: mkfs.Time = .{ .sec = 1_600_000_000 };
    var inner = [_]mkfs.Node{.{ .name = "kept", .mode = Mode.dir | 0o755, .mtime = when }};
    var top = [_]mkfs.Node{.{ .name = "lost+found", .mode = Mode.dir | 0o700, .mtime = when, .children = &inner }};
    var root: mkfs.Node = .{ .mode = Mode.dir | 0o755, .mtime = when, .children = &top };
    for ([_]mkfs.Version{ .ext2, .ext4 }) |v| {
        var p = base;
        p.version = v;
        var blank: Blank = .{};
        var disk: zfsck.Overlay = .init(gpa, blank.device(8 << 20));
        defer disk.deinit();
        _ = try mkfs.make(gpa, disk.device(), p, &root);
        try expectClean(disk.device());
        var fs: zfsck.Fs = try .open(gpa, disk.device(), .{});
        defer fs.deinit();
        _ = try fs.resolve("/lost+found/kept");
        try testing.expectEqual(11, try fs.resolve("/lost+found"));
    }
}
