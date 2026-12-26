//! What a repair must not lose. Each test damages one thing whose right value can still be
//! found elsewhere on the disk, repairs, and compares every name and every file's contents
//! with those of the image before the damage (made by mke2fs and debugfs).

const std = @import("std");
const zfsck = @import("zfsck");
const hostile = @import("hostile.zig");
const f = zfsck.format;
const S = f.S;
const I = f.I;
const testing = std.testing;
const gpa = testing.allocator;
const opt: zfsck.fsck.Options = .{ .now = 1_800_000_000, .until_clean = true, .replay = true };

fn listing(d: zfsck.Device) ![]u8 {
    var fs: zfsck.Fs = try .open(gpa, d, .{});
    defer fs.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try zfsck.list.tree(gpa, &fs, .{ .digest = true, .xattrs = true }, &out.writer);
    return out.toOwnedSlice();
}

/// Repair `bytes` in place.
fn mend(bytes: []u8) !void {
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    var overlay: zfsck.Overlay = .init(gpa, mem.device());
    defer overlay.deinit();
    var log: zfsck.problem.Log = .{ .gpa = gpa };
    defer log.deinit();
    const res = try zfsck.fsck.run(gpa, &overlay, opt, &log);
    if (!res.clean) for (log.items.items[log.items.items.len -| 12..]) |x| std.debug.print("  {f}\n", .{x});
    try testing.expect(res.clean);
    const pieces = try zfsck.repair.plan(gpa, &overlay);
    defer gpa.free(pieces);
    for (pieces) |p| try mem.device().write(p * 1024, overlay.pieces.get(p).?[0..overlay.pieceLen(p)]);
}

fn expectSame(want: []u8, bytes: []u8) !void {
    var a: zfsck.device.Mem = .{ .bytes = want, .read_only = true };
    var b: zfsck.device.Mem = .{ .bytes = bytes, .read_only = true };
    const x = try listing(a.device());
    defer gpa.free(x);
    const y = try listing(b.device());
    defer gpa.free(y);
    try testing.expectEqualStrings(x, y);
}

const Field = enum { block_bitmap, inode_bitmap, inode_table };

/// Point one of group 0's tables at `to`, with every checksum right.
fn redirect(bytes: []u8, which: Field, to: u64) !void {
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
    defer fs.deinit();
    const d = fs.desc(0);
    switch (which) {
        .block_bitmap => d.setBlockBitmap(to),
        .inode_bitmap => d.setInodeBitmap(to),
        .inode_table => d.setInodeTable(to),
    }
    try zfsck.check.writeSupers(&fs, false);
}

test "a bitmap address inside the inode table costs the bitmap, not the table" {
    inline for (.{ .{ "ext2", 14 }, .{ "ext4", 60 }, .{ "ext4_plain", 36 } }) |x| for ([_]Field{ .block_bitmap, .inode_bitmap }) |which| {
        const clean = try hostile.image(gpa, x[0]);
        defer gpa.free(clean);
        const bytes = try gpa.dupe(u8, clean);
        defer gpa.free(bytes);
        try redirect(bytes, which, x[1]);
        try mend(bytes);
        try expectSame(clean, bytes);
    };
}

test "an inode table that is not where the only descriptor says is found by its root" {
    // Out of range, on zeros, on data, and a little off, where half of it still looks right.
    inline for (.{ .{ "ext2", .{ 4000, 1900, 100, 14 } }, .{ "ext4", .{ 9000, 2900, 200, 57 } }, .{ "ext4_plain", .{ 511, 300, 60, 35 } } }) |x| inline for (x[1]) |to| {
        const clean = try hostile.image(gpa, x[0]);
        defer gpa.free(clean);
        const bytes = try gpa.dupe(u8, clean);
        defer gpa.free(bytes);
        try redirect(bytes, .inode_table, to);
        try mend(bytes);
        expectSame(clean, bytes) catch |e| {
            std.debug.print("{s}: table at {d}\n", .{ x[0], to });
            return e;
        };
    };
}

test "group 0 has inodes, whatever its descriptor says" {
    const clean = try hostile.image(gpa, "ext4");
    defer gpa.free(clean);
    const bytes = try gpa.dupe(u8, clean);
    defer gpa.free(bytes);
    {
        var mem: zfsck.device.Mem = .{ .bytes = bytes };
        var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
        defer fs.deinit();
        fs.desc(0).setFlags(0x9ff);
        try zfsck.check.writeSupers(&fs, false);
    }
    try mend(bytes);
    try expectSame(clean, bytes);
}

test "a first inode number other than 11 does not turn files into reserved inodes" {
    inline for (.{ "ext2", "ext4" }) |name| {
        const clean = try hostile.image(gpa, name);
        defer gpa.free(clean);
        const bytes = try gpa.dupe(u8, clean);
        defer gpa.free(bytes);
        var sb: f.Super = undefined;
        sb.raw = bytes[1024..2048].*;
        sb.set(u32, S.first_ino, 22);
        sb.seal();
        bytes[1024..2048].* = sb.raw;
        try mend(bytes);
        try expectSame(clean, bytes);
    }
}

test "features this library does not know are left to a program that does" {
    for ([_]usize{ S.compat, S.ro_compat, S.incompat }) |off| {
        const bytes = try hostile.image(gpa, "ext4");
        defer gpa.free(bytes);
        var sb: f.Super = undefined;
        sb.raw = bytes[1024..2048].*;
        sb.set(u32, off, sb.get(u32, off) | 1 << 30);
        sb.seal();
        bytes[1024..2048].* = sb.raw;
        try testing.expectError(error.UnsupportedFeature, mend(bytes));
    }
    for ([_]u16{ 0, 1, 2 }) |encoding| {
        const bytes = try hostile.image(gpa, "ext4");
        defer gpa.free(bytes);
        var sb: f.Super = undefined;
        sb.raw = bytes[1024..2048].*;
        sb.set(u32, S.incompat, sb.get(u32, S.incompat) | f.Incompat.casefold);
        sb.set(u16, S.encoding, encoding);
        sb.seal();
        bytes[1024..2048].* = sb.raw;
        if (encoding == 1) try mend(bytes) else try testing.expectError(error.UnsupportedFeature, mend(bytes));
    }
}

test "superblock numbers that e2fsprogs refuses are put right" {
    for ([_]struct { usize, u32, u32, zfsck.problem.Kind }{
        .{ S.log_groups_per_flex, 32, 0, .super_flex_size },
        .{ S.log_groups_per_flex, 31, 31, .super_checksum },
        .{ S.usr_quota_inum, 2, 0, .super_quota_ino },
        .{ S.grp_quota_inum, 7, 0, .super_quota_ino },
        .{ S.prj_quota_inum, 0xffffffff, 0, .super_quota_ino },
        .{ S.usr_quota_inum, 3, 3, .super_checksum },
        .{ S.prj_quota_inum, 12, 0, .super_quota_ino },
    }) |x| {
        const at, const value, const after, const kind = x;
        const bytes = try hostile.image(gpa, "ext4");
        defer gpa.free(bytes);
        var sb: f.Super = undefined;
        sb.raw = bytes[1024..2048].*;
        if (at == S.log_groups_per_flex) sb.raw[at] = @intCast(value) else sb.set(u32, at, value);
        // Without its seal the checksum is all there is to find where the number is fine.
        if (kind != .super_checksum) sb.seal();
        bytes[1024..2048].* = sb.raw;
        var mem: zfsck.device.Mem = .{ .bytes = bytes };
        var overlay: zfsck.Overlay = .init(gpa, mem.device());
        defer overlay.deinit();
        var log: zfsck.problem.Log = .{ .gpa = gpa };
        defer log.deinit();
        const res = try zfsck.fsck.run(gpa, &overlay, .{ .until_clean = true }, &log);
        try testing.expect(res.clean and log.has(kind));
        for (log.items.items) |p| try testing.expectEqual(kind, p.kind);
        var fs: zfsck.Fs = try .open(gpa, overlay.device(), .{});
        defer fs.deinit();
        const have = if (at == S.log_groups_per_flex) fs.sb.raw[at] else fs.sb.get(u32, at);
        try testing.expectEqual(after, have);
    }
}

test "geometry: an inode table larger than 4 GiB of inodes per group" {
    const bytes = try hostile.image(gpa, "ext4_plain");
    defer gpa.free(bytes);
    var sb: f.Super = undefined;
    sb.raw = bytes[1024..2048].*;
    sb.set(u32, S.log_block_size, 6);
    sb.set(u32, S.log_cluster_size, 6);
    sb.set(u16, S.inode_size, 32768);
    sb.set(u32, S.blocks_per_group, 65536 * 8);
    sb.set(u32, S.clusters_per_group, 65536 * 8);
    sb.set(u32, S.inodes_per_group, 131072);
    sb.set(u32, S.blocks_count_lo, 1 << 20);
    const geo: f.Geometry = try .parse(&sb.raw);
    try testing.expectEqual(65536, geo.itable_blocks);
}

test "a revision number without features does not undo the features" {
    inline for (.{ "ext2", "ext4" }) |name| {
        const clean = try hostile.image(gpa, name);
        defer gpa.free(clean);
        const bytes = try gpa.dupe(u8, clean);
        defer gpa.free(bytes);
        var sb: f.Super = undefined;
        sb.raw = bytes[1024..2048].*;
        sb.set(u32, S.rev_level, 0);
        sb.seal();
        bytes[1024..2048].* = sb.raw;
        try mend(bytes);
        try testing.expectEqual(1, bytes[1024 + S.rev_level]);
        try expectSame(clean, bytes);
    }
}

fn changeInode(bytes: []u8, path: []const u8, off: usize, v: u16) !void {
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
    defer fs.deinit();
    var raw: [256]u8 = undefined;
    const n = try fs.readInode(try fs.resolve(path), &raw);
    n.set(u16, off, v);
    try fs.writeInode(n);
}

test "a directory with a nonsense type is still a directory" {
    const clean = try hostile.image(gpa, "ext4");
    defer gpa.free(clean);
    const bytes = try gpa.dupe(u8, clean);
    defer gpa.free(bytes);
    try changeInode(bytes, "/names", I.mode, 0xf000 | 0o755);
    try mend(bytes);
    try expectSame(clean, bytes);
}

test "a junk entry after an extent does not cost the extent" {
    const clean = try hostile.image(gpa, "ext4");
    defer gpa.free(clean);
    var one: ?[]const u8 = null;
    {
        var mem: zfsck.device.Mem = .{ .bytes = clean };
        var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
        defer fs.deinit();
        var raw: [256]u8 = undefined;
        for ([_][]const u8{ "/names", "/slow", "/frag", "/lost+found" }) |path| {
            const n = try fs.readInode(fs.resolve(path) catch continue, &raw);
            const h = f.ExtentHeader.parse(n.blockArea()) catch continue;
            if (h.depth == 0 and h.entries == 1 and n.isDir()) one = path;
        }
    }
    const bytes = try gpa.dupe(u8, clean);
    defer gpa.free(bytes);
    try changeInode(bytes, one.?, I.block + 2, 2); // the entry count: the second is all zero
    try mend(bytes);
    try expectSame(clean, bytes);
}

test "a dot entry whose length covers the dot-dot entry loses nothing" {
    const clean = try hostile.image(gpa, "ext2");
    defer gpa.free(clean);
    const bytes = try gpa.dupe(u8, clean);
    defer gpa.free(bytes);
    {
        var mem: zfsck.device.Mem = .{ .bytes = bytes };
        var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
        defer fs.deinit();
        var raw: [256]u8 = undefined;
        const at: usize = @intCast((try fs.map(try fs.readInode(2, &raw), 0)).pblk.? * 1024);
        const second = std.mem.readInt(u16, bytes[at + 16 ..][0..2], .little);
        const third = std.mem.readInt(u16, bytes[at + 12 + second + 4 ..][0..2], .little);
        std.mem.writeInt(u16, bytes[at + 4 ..][0..2], 12 + second + third, .little);
    }
    try mend(bytes);
    try expectSame(clean, bytes);
}

test "a dot-dot entry with an impossible number does not stop the repair" {
    inline for (.{ "ext2", "ext4" }) |name| for ([_][]const u8{ "/", "/names", "/lost+found" }) |path| {
        const clean = try hostile.image(gpa, name);
        defer gpa.free(clean);
        const bytes = try gpa.dupe(u8, clean);
        defer gpa.free(bytes);
        {
            var mem: zfsck.device.Mem = .{ .bytes = bytes };
            var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
            defer fs.deinit();
            var raw: [256]u8 = undefined;
            const n = try fs.readInode(try fs.resolve(path), &raw);
            const at: usize = @intCast((try fs.map(n, 0)).pblk.? * 1024);
            std.mem.writeInt(u32, bytes[at + 12 ..][0..4], 0x7aa12616, .little);
            if (fs.geo.metadataCsum()) f.sealDirBlock(n.blockSeed(fs.seed), bytes[at..][0..1024]);
        }
        try mend(bytes);
        try expectSame(clean, bytes);
    };
}

/// 10 MiB, which is two groups with blocks of 1 KiB, and two files, `a` and `b`, of `len` KiB
/// of their own letter.
fn twoFiles(version: zfsck.mkfs.Version, block_size: u32, len: u32) ![]u8 {
    return twoFilesOn(10 << 20, version, block_size, len);
}

fn twoFilesOn(size: usize, version: zfsck.mkfs.Version, block_size: u32, len: u32) ![]u8 {
    const Fill = struct {
        fn read(ptr: *anyopaque, _: u64, buf: []u8) zfsck.device.Error!void {
            @memset(buf, @as(*const u8, @ptrCast(ptr)).*);
        }
        var bytes: [2]u8 = "ab".*;
    };
    const out = try gpa.alloc(u8, size);
    errdefer gpa.free(out);
    @memset(out, 0);
    var mem: zfsck.device.Mem = .{ .bytes = out };
    var files: [2]zfsck.mkfs.Node = undefined;
    for (&files, &Fill.bytes, 0..) |*n, *b, i| n.* = .{
        .name = "ab"[i..][0..1],
        .mode = f.Mode.reg | 0o644,
        .mtime = .{ .sec = 1_600_000_000 },
        .size = len * 1024,
        .content = .{ .ptr = b, .readFn = Fill.read },
    };
    var root: zfsck.mkfs.Node = .{ .mode = f.Mode.dir | 0o755, .mtime = .{ .sec = 1_600_000_000 }, .children = &files };
    _ = try zfsck.mkfs.make(gpa, mem.device(), .{
        .version = version,
        .block_size = block_size,
        .journal = version == .ext3,
        .uuid = @splat(7),
        .hash_seed = @splat(9),
        .time = 1_700_000_000,
        .zeroed = true,
    }, &root);
    return out;
}

test "an inode table that two descriptors agree on stays, whatever lies behind it" {
    const clean = try twoFiles(.ext2, 1024, 4);
    defer gpa.free(clean);
    const bytes = try gpa.dupe(u8, clean);
    defer gpa.free(bytes);
    const at = blk: {
        var mem: zfsck.device.Mem = .{ .bytes = bytes };
        var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
        defer fs.deinit();
        const d = fs.desc(1);
        const at = d.inodeTable();
        // What follows the table could be an inode.
        const next: usize = @intCast((at + fs.geo.itable_blocks) * 1024);
        std.mem.writeInt(u16, bytes[next + I.mode ..][0..2], f.Mode.reg | 0o644, .little);
        std.mem.writeInt(u16, bytes[next + I.links ..][0..2], 1, .little);
        d.setInodeBitmap(at);
        try zfsck.check.writeSupers(&fs, false);
        break :blk at;
    };
    try mend(bytes);
    try expectSame(clean, bytes);
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
    defer fs.deinit();
    try testing.expectEqual(at, fs.desc(1).inodeTable());
}

test "the resize inode needs the large file feature too" {
    const bytes = try twoFiles(.ext4, 4096, 4);
    defer gpa.free(bytes);
    var sb: f.Super = undefined;
    sb.raw = bytes[1024..2048].*;
    try testing.expect(sb.get(u32, S.compat) & f.Compat.resize_inode != 0);
    sb.set(u32, S.ro_compat, sb.get(u32, S.ro_compat) & ~f.RoCompat.large_file);
    sb.seal();
    bytes[1024..2048].* = sb.raw;
    try mend(bytes);
    const ro = std.mem.readInt(u32, bytes[1024 + S.ro_compat ..][0..4], .little);
    try testing.expect(ro & f.RoCompat.large_file != 0);
}

test "correcting a file's mapping does not write into a later file's data" {
    // `a` takes its indirect block from the middle of `b`: as pointers, b's bytes are all
    // out of range, and clearing them there would clear b.
    const clean = try twoFiles(.ext2, 1024, 20);
    defer gpa.free(clean);
    const bytes = try gpa.dupe(u8, clean);
    defer gpa.free(bytes);
    {
        var mem: zfsck.device.Mem = .{ .bytes = bytes };
        var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
        defer fs.deinit();
        var raw: [256]u8 = undefined;
        const b = try fs.readInode(try fs.resolve("/b"), &raw);
        const target: u32 = @intCast((try fs.map(b, 5)).pblk.?);
        const a = try fs.readInode(try fs.resolve("/a"), &raw);
        a.set(u32, I.block + 4 * 12, target);
        try fs.writeInode(a);
    }
    try mend(bytes);
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
    defer fs.deinit();
    var raw: [256]u8 = undefined;
    const b = try fs.readInode(try fs.resolve("/b"), &raw);
    var data: [20 * 1024]u8 = undefined;
    try testing.expectEqual(data.len, try fs.read(b, 0, &data));
    try testing.expect(std.mem.allEqual(u8, &data, 'b'));
}

/// Counts what is read through it.
const Meter = struct {
    base: zfsck.Device,
    bytes: u64 = 0,

    fn device(m: *Meter) zfsck.Device {
        return .{ .ptr = m, .vtable = &.{ .read = read, .write = write, .flush = flush }, .size = m.base.size };
    }
    fn read(ptr: *anyopaque, off: u64, buf: []u8) zfsck.device.Error!void {
        const m: *Meter = @ptrCast(@alignCast(ptr));
        m.bytes += buf.len;
        return m.base.read(off, buf);
    }
    fn write(_: *anyopaque, _: u64, _: []const u8) zfsck.device.Error!void {
        return error.ReadOnly;
    }
    fn flush(_: *anyopaque) zfsck.device.Error!void {}
};

test "many files without a name, and many with the same one, are named in one go" {
    const count = 3000;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const when: zfsck.mkfs.Time = .{ .sec = 1_600_000_000 };
    const files = try arena.alloc(zfsck.mkfs.Node, count);
    for (files, 0..) |*n, i| n.* = .{ .name = try std.fmt.allocPrint(arena, "{d:0>6}", .{i}), .mode = f.Mode.reg | 0o644, .mtime = when, .size = 1, .content = .{ .ptr = &letter, .readFn = readOne } };
    var top = [_]zfsck.mkfs.Node{.{ .name = "d", .mode = f.Mode.dir | 0o755, .mtime = when, .children = files }};
    var root: zfsck.mkfs.Node = .{ .mode = f.Mode.dir | 0o755, .mtime = when, .children = &top };
    const bytes = try arena.alloc(u8, 10 << 20);
    for ([_]bool{ false, true }) |same| {
        @memset(bytes, 0);
        var mem: zfsck.device.Mem = .{ .bytes = bytes };
        _ = try zfsck.mkfs.make(gpa, mem.device(), .{ .version = .ext2, .block_size = 1024, .uuid = @splat(7), .hash_seed = @splat(9), .time = 1_700_000_000, .zeroed = true }, &root);
        {
            var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
            defer fs.deinit();
            var raw: [256]u8 = undefined;
            const n = try fs.readInode(try fs.resolve("/d"), &raw);
            if (same) {
                // An index would be judged wrong first; without one the names are all there is.
                n.set(u32, I.flags, n.flags() & ~f.InodeFlags.index);
                try fs.writeInode(n);
                var at: usize = 0;
                while (std.mem.indexOfPos(u8, bytes, at, "\x06\x01000")) |x| : (at = x + 1) @memcpy(bytes[x + 2 ..][0..6], "000000");
                while (std.mem.indexOfPos(u8, bytes, at, "\x06\x01001")) |x| : (at = x + 1) @memcpy(bytes[x + 2 ..][0..6], "000000");
            } else {
                @memset(n.raw, 0);
                try fs.writeInode(n);
            }
        }
        var meter: Meter = .{ .base = mem.device() };
        var overlay: zfsck.Overlay = .init(gpa, meter.device());
        defer overlay.deinit();
        var log: zfsck.problem.Log = .{ .gpa = gpa };
        defer log.deinit();
        const res = try zfsck.fsck.run(gpa, &overlay, opt, &log);
        try testing.expect(res.clean);
        try testing.expect(meter.bytes < 20 * bytes.len);
        const text = try listing(overlay.device());
        defer gpa.free(text);
        // Every file, the root, lost+found, and "d" where that still exists.
        try testing.expectEqual(count + 2 + @as(usize, @intFromBool(same)), std.mem.count(u8, text, "\n"));
    }
}

var letter: u8 = 'x';
fn readOne(_: *anyopaque, _: u64, buf: []u8) zfsck.device.Error!void {
    @memset(buf, letter);
}

test "a damaged protection block is made good, and a foreign one is not written" {
    const clean = try twoFiles(.ext4, 1024, 4);
    defer gpa.free(clean);
    for ([_]bool{ false, true }) |foreign| {
        const bytes = try gpa.dupe(u8, clean);
        defer gpa.free(bytes);
        var mem: zfsck.device.Mem = .{ .bytes = bytes };
        const at: u64 = blk: {
            var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
            defer fs.deinit();
            const at = if (foreign) fs.desc(0).inodeTable() + 1 else 7000; // a free block
            fs.sb.set(u32, S.incompat, fs.sb.get(u32, S.incompat) | f.Incompat.mmp);
            fs.sb.set(u64, S.mmp_block, at);
            fs.sb.seal();
            try mem.device().write(1024, &fs.sb.raw);
            break :blk at;
        };
        try mend(bytes);
        try expectSame(clean, bytes);
        try testing.expectEqual(zfsck.mmp.State.free, try zfsck.mmp.state(mem.device()));
        const magic = std.mem.readInt(u32, bytes[@intCast(at * 1024)..][0..4], .little) == 0x004d4d50;
        try testing.expectEqual(!foreign, magic);
        const incompat = std.mem.readInt(u32, bytes[1024 + S.incompat ..][0..4], .little);
        try testing.expectEqual(!foreign, incompat & f.Incompat.mmp != 0);
    }
}

/// The byte address of the record named `name` in the first block of directory `dir`.
fn recordAt(bytes: []u8, dir: []const u8, name: []const u8) !usize {
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
    defer fs.deinit();
    var raw: [256]u8 = undefined;
    const n = try fs.readInode(try fs.resolve(dir), &raw);
    const bs = fs.geo.block_size;
    var at: usize = @intCast((try fs.map(n, 0)).pblk.? * bs);
    const end = at + bs;
    while (at < end) : (at += std.mem.readInt(u16, bytes[at + 4 ..][0..2], .little)) {
        if (std.mem.eql(u8, bytes[at + 8 ..][0..bytes[at + 6]], name)) return at;
    }
    return error.NotFound;
}

test "a name length that is too long costs neither this name nor the next one" {
    const when: zfsck.mkfs.Time = .{ .sec = 1_600_000_000 };
    // Without padding behind it the longer name runs into the next record.
    for ([_][]const u8{ "abcd", "abc" }) |first| for (1..9) |more| {
        var files = [_]zfsck.mkfs.Node{
            .{ .name = first, .mode = f.Mode.reg | 0o644, .mtime = when },
            .{ .name = "next", .mode = f.Mode.reg | 0o644, .mtime = when },
        };
        for (&files) |*x| x.size, x.content = .{ 1, .{ .ptr = &letter, .readFn = readOne } };
        var root: zfsck.mkfs.Node = .{ .mode = f.Mode.dir | 0o755, .mtime = when, .children = &files };
        const clean = try gpa.alloc(u8, 1 << 20);
        defer gpa.free(clean);
        @memset(clean, 0);
        var mem: zfsck.device.Mem = .{ .bytes = clean };
        _ = try zfsck.mkfs.make(gpa, mem.device(), .{ .version = .ext2, .block_size = 1024, .uuid = @splat(7), .hash_seed = @splat(9), .time = 1_700_000_000, .zeroed = true }, &root);
        const bytes = try gpa.dupe(u8, clean);
        defer gpa.free(bytes);
        bytes[try recordAt(bytes, "/", first) + 6] += @intCast(more);
        try mend(bytes);
        try expectSame(clean, bytes);
    };
}

test "a name is never repaired into one of the special ones" {
    for ([_][]const u8{ "/", "//", "\x00", "/\x00" }) |junk| {
        const bytes = try twoFiles(.ext2, 1024, 4);
        defer gpa.free(bytes);
        const at = try recordAt(bytes, "/", "a");
        bytes[at + 6] = @intCast(junk.len);
        @memcpy(bytes[at + 8 ..][0..junk.len], junk);
        try mend(bytes);
        var mem: zfsck.device.Mem = .{ .bytes = bytes };
        const text = try listing(mem.device());
        defer gpa.free(text);
        try testing.expectEqual(4, std.mem.count(u8, text, "\n"));
        try testing.expect(std.mem.indexOf(u8, text, "lost+found/#") == null);
    }
}

test "of two entries for a directory the one its dot-dot names stays" {
    const when: zfsck.mkfs.Time = .{ .sec = 1_600_000_000 };
    var inner = [_]zfsck.mkfs.Node{.{ .name = "sub", .mode = f.Mode.dir | 0o755, .mtime = when }};
    var file = [_]zfsck.mkfs.Node{.{ .name = "sib", .mode = f.Mode.reg | 0o644, .mtime = when }};
    var top = [_]zfsck.mkfs.Node{
        .{ .name = "one", .mode = f.Mode.dir | 0o755, .mtime = when, .children = &file },
        .{ .name = "two", .mode = f.Mode.dir | 0o755, .mtime = when, .children = &inner },
    };
    var root: zfsck.mkfs.Node = .{ .mode = f.Mode.dir | 0o755, .mtime = when, .children = &top };
    const bytes = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(bytes);
    @memset(bytes, 0);
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    _ = try zfsck.mkfs.make(gpa, mem.device(), .{ .version = .ext2, .block_size = 1024, .uuid = @splat(7), .hash_seed = @splat(9), .time = 1_700_000_000, .zeroed = true }, &root);
    // The entry in "one", which is looked at first, comes to name the directory in "two".
    const a = try recordAt(bytes, "/one", "sib");
    const b = try recordAt(bytes, "/two", "sub");
    @memcpy(bytes[a..][0..4], bytes[b..][0..4]);
    try mend(bytes);
    const text = try listing(mem.device());
    defer gpa.free(text);
    try testing.expect(std.mem.indexOf(u8, text, " /two/sub") != null);
    try testing.expect(std.mem.indexOf(u8, text, " /one/s") == null);
}

test "blocks claimed past the end of a file are left to their owner" {
    const clean = try twoFiles(.ext4, 1024, 4);
    defer gpa.free(clean);
    const bytes = try gpa.dupe(u8, clean);
    defer gpa.free(bytes);
    // More than could be copied.
    try changeInode(bytes, "/a", I.block + 12 + 4, 6000);
    try mend(bytes);
    try expectSame(clean, bytes);
}

test "a block of pointers to itself costs other files nothing" {
    const clean = try twoFiles(.ext2, 1024, 4);
    defer gpa.free(clean);
    const bytes = try gpa.dupe(u8, clean);
    defer gpa.free(bytes);
    const loop: u32 = 7000;
    for (0..256) |i| std.mem.writeInt(u32, bytes[loop * 1024 + 4 * i ..][0..4], loop, .little);
    {
        var mem: zfsck.device.Mem = .{ .bytes = bytes };
        var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
        defer fs.deinit();
        var raw: [256]u8 = undefined;
        const b = try fs.map(try fs.readInode(try fs.resolve("/b"), &raw), 0);
        const n = try fs.readInode(try fs.resolve("/a"), &raw);
        n.set(u32, I.block + 4 * 14, loop);
        // That "b" is claimed twice is what makes it depend on the budget.
        n.set(u32, I.block + 4 * 3, @intCast(b.pblk.?));
        try fs.writeInode(n);
    }
    try mend(bytes);
    const was = try fileOf(clean, "/b");
    defer gpa.free(was);
    const is = try fileOf(bytes, "/b");
    defer gpa.free(is);
    try testing.expectEqualSlices(u8, was, is);
}

fn fileOf(bytes: []u8, path: []const u8) ![]u8 {
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
    defer fs.deinit();
    var raw: [256]u8 = undefined;
    const n = try fs.readInode(try fs.resolve(path), &raw);
    const out = try gpa.alloc(u8, @intCast(n.size()));
    errdefer gpa.free(out);
    try testing.expectEqual(out.len, try fs.read(n, 0, out));
    return out;
}

test "a pointer into the superblock is not followed" {
    const clean = try twoFiles(.ext2, 1024, 20);
    defer gpa.free(clean);
    const bytes = try gpa.dupe(u8, clean);
    defer gpa.free(bytes);
    try changeInode(bytes, "/a", I.block + 4 * 14, 1);
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    var overlay: zfsck.Overlay = .init(gpa, mem.device());
    defer overlay.deinit();
    var log: zfsck.problem.Log = .{ .gpa = gpa };
    defer log.deinit();
    _ = try zfsck.fsck.run(gpa, &overlay, .{ .now = 1_800_000_000 }, &log);
    // The pointer and the block count, not what the superblock's fields would point to.
    try testing.expect(log.damage <= 2);
}

test "a mapping copied over another file's costs its owner nothing" {
    const clean = try twoFiles(.ext2, 1024, 20);
    defer gpa.free(clean);
    const bytes = try gpa.dupe(u8, clean);
    defer gpa.free(bytes);
    {
        // "a", smaller than "b", gets all of b's mapping, indirect block included.
        var mem: zfsck.device.Mem = .{ .bytes = bytes };
        var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
        defer fs.deinit();
        var one: [256]u8 = undefined;
        var two: [256]u8 = undefined;
        const a = try fs.readInode(try fs.resolve("/a"), &one);
        const b = try fs.readInode(try fs.resolve("/b"), &two);
        @memcpy(a.blockArea(), b.blockArea());
        a.setSize(14 * 1024); // which still needs an indirect block
        try fs.writeInode(a);
    }
    try mend(bytes);
    const was = try fileOf(clean, "/b");
    defer gpa.free(was);
    const is = try fileOf(bytes, "/b");
    defer gpa.free(is);
    try testing.expectEqualSlices(u8, was, is);
}

test "a file whose type became another one is still a file" {
    const clean = try twoFiles(.ext4, 1024, 1);
    defer gpa.free(clean);
    const bytes = try gpa.dupe(u8, clean);
    defer gpa.free(bytes);
    for ([_]u16{ f.Mode.lnk, f.Mode.fifo, f.Mode.chr }) |kind| {
        try changeInode(bytes, "/a", I.mode, kind | 0o644);
        // Shorter than what a link keeps in the inode.
        try changeInode(bytes, "/a", I.size_lo, 40);
        try mend(bytes);
        const text = try fileOf(bytes, "/a");
        defer gpa.free(text);
        try testing.expectEqualStrings("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", text);
    }
}

test "blocks that cannot be separated for lack of room are not written to" {
    const probe = try twoFiles(.ext2, 1024, 4);
    const free = std.mem.readInt(u32, probe[1024 + S.free_blocks_lo ..][0..4], .little);
    gpa.free(probe);
    // Two files that leave a few blocks: each takes one in 256 more for its mapping.
    const len = (free - free / 256 - 2) / 2;
    const bytes = try twoFiles(.ext2, 1024, len);
    defer gpa.free(bytes);
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    {
        var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
        defer fs.deinit();
        try testing.expect(fs.sb.freeBlocks() < 12);
        var one: [256]u8 = undefined;
        var two: [256]u8 = undefined;
        const d = try fs.readInode(try fs.resolve("/lost+found"), &one);
        const b = try fs.readInode(try fs.resolve("/b"), &two);
        // The directory, which is looked at first, has b's first blocks behind its own, and a
        // hole, for which it is rewritten.
        @memset(d.blockArea()[4..8], 0);
        @memcpy(d.blockArea()[8..48], b.blockArea()[0..40]);
        d.setSize(12 * 1024);
        try fs.writeInode(d);
    }
    var overlay: zfsck.Overlay = .init(gpa, mem.device());
    defer overlay.deinit();
    var log: zfsck.problem.Log = .{ .gpa = gpa };
    defer log.deinit();
    const res = try zfsck.fsck.run(gpa, &overlay, opt, &log);
    try testing.expect(!res.clean);
}

test "a superblock that contradicts itself is settled by what is found" {
    // With a backup, without checksums; and one group without a backup.
    inline for (.{ .{ .ext2, 1024, 8 }, .{ .ext4, 1024, 8 }, .{ .ext4, 1024, 1 }, .{ .ext4, 4096, 1 } }) |x| {
        const clean = try twoFiles(x[0], x[1], 4);
        defer gpa.free(clean);
        const bytes = try gpa.dupe(u8, clean);
        defer gpa.free(bytes);
        var sb: f.Super = undefined;
        sb.raw = bytes[1024..2048].*;
        const ipg = sb.get(u32, S.inodes_per_group);
        sb.set(u32, S.inodes_per_group, ipg + x[2]);
        sb.seal();
        bytes[1024..2048].* = sb.raw;
        try mend(bytes);
        try testing.expectEqual(ipg, std.mem.readInt(u32, bytes[1024 + S.inodes_per_group ..][0..4], .little));
        try expectSame(clean, bytes);
    }
}

test "blocks claimed past the end of a directory are left to their owners" {
    const clean = try twoFiles(.ext4, 1024, 4);
    defer gpa.free(clean);
    const bytes = try gpa.dupe(u8, clean);
    defer gpa.free(bytes);
    try changeInode(bytes, "/lost+found", I.block + 12 + 4, 4000);
    try mend(bytes);
    try expectSame(clean, bytes);
}

test "the resize inode's size is corrected" {
    const bytes = try twoFiles(.ext4, 1024, 4);
    defer gpa.free(bytes);
    for ([_]bool{ true, false }) |damage| {
        var mem: zfsck.device.Mem = .{ .bytes = bytes };
        var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
        defer fs.deinit();
        var raw: [256]u8 = undefined;
        const n = try fs.readInode(f.Ino.resize, &raw);
        if (damage) {
            n.setSize(1 << 49);
            try fs.writeInode(n);
            try mend(bytes);
        } else try testing.expectEqual((12 + 256 + 256 * 256) * 1024, n.size());
    }
}

// ---- journals ----

const journals = .{ "journal_plain", "journal_v1", "journal_v2", "journal_v3" };

fn journal(comptime name: []const u8) ![]u8 {
    return hostile.inflate(gpa, @embedFile("testdata/" ++ name ++ ".img.gz"));
}

/// The blocks the log was written to change hold what e2fsck's replay leaves there.
fn expectReplayed(comptime name: []const u8, bytes: []const u8) !void {
    var lines = std.mem.tokenizeAny(u8, @embedFile("testdata/" ++ name ++ ".blocks"), " \n");
    while (lines.next()) |number| {
        const blk = try std.fmt.parseInt(usize, number, 10);
        var sum: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes[blk * 1024 ..][0..1024], &sum, .{});
        try testing.expectEqualStrings(lines.next().?, &std.fmt.bytesToHex(sum, .lower));
    }
}

test "a damaged journal inode is rebuilt from the superblock's copy, then replayed" {
    inline for (journals) |name| for ([_]usize{ I.mode, I.size_lo, I.block, I.block + 12, I.block + 20 }) |off| {
        const bytes = try journal(name);
        defer gpa.free(bytes);
        {
            var mem: zfsck.device.Mem = .{ .bytes = bytes };
            var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
            defer fs.deinit();
            var raw: [256]u8 = undefined;
            const n = try fs.readInode(8, &raw);
            n.set(u32, off, 0xffff_ffff);
            try fs.writeInode(n);
        }
        try mend(bytes);
        try expectReplayed(name, bytes);
        var mem: zfsck.device.Mem = .{ .bytes = bytes };
        var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
        defer fs.deinit();
        try testing.expect(fs.geo.hasCompat(f.Compat.has_journal));
    };
}

test "a log with transactions is replayed although the recovery flag is lost" {
    inline for (journals) |name| {
        const bytes = try journal(name);
        defer gpa.free(bytes);
        var sb: f.Super = undefined;
        sb.raw = bytes[1024..2048].*;
        sb.set(u32, S.incompat, sb.get(u32, S.incompat) & ~f.Incompat.recover);
        sb.seal();
        bytes[1024..2048].* = sb.raw;
        try mend(bytes);
        try expectReplayed(name, bytes);
    }
}

test "journal features this library does not know: nothing is thrown away" {
    const bytes = try journal("journal_plain");
    defer gpa.free(bytes);
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
    defer fs.deinit();
    var raw: [256]u8 = undefined;
    const at: usize = @intCast((try fs.map(try fs.readInode(8, &raw), 0)).pblk.? * 1024);
    bytes[at + 0x28] = 0x80; // an incompatible feature, big-endian
    try testing.expectError(error.Unsupported, mend(bytes));
}

test "a file kept in its inode reads as zeros where its size goes past that" {
    // Linux's ext4_read_inline_page: what is there, then zeros. e2fsck finds nothing wrong.
    const bytes = try hostile.image(gpa, "ext4_plain");
    defer gpa.free(bytes);
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
    defer fs.deinit();
    var raw: [1024]u8 = undefined;
    const n = try fs.readInode(43, &raw);
    try testing.expect(n.has(f.InodeFlags.inline_data));
    n.set(u32, I.size_lo, 1066);
    @memcpy(raw[I.block..][0..5], "hello");
    var buf: [2000]u8 = @splat(0xEE);
    try testing.expectEqual(1066, try fs.read(n, 0, &buf));
    try testing.expectEqualStrings("hello", buf[0..5]);
    try testing.expect(std.mem.allEqual(u8, buf[5..1066], 0));
    try testing.expectEqual(66, try fs.read(n, 1000, &buf));
}

/// What `change` does to inode `ino` of a sound image has to be named `kind`, as e2fsck names
/// it, and put right without costing the feature the inode is for.
fn reserved(ino: u32, change: *const fn (f.Inode) void, kind: zfsck.problem.Kind) !void {
    const bytes = try hostile.image(gpa, "ext4");
    defer gpa.free(bytes);
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    var before: [1024]u8 = undefined;
    var after: [1024]u8 = undefined;
    {
        var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
        defer fs.deinit();
        _ = try fs.readInode(ino, &before);
        const n = try fs.readInode(ino, &after);
        change(n);
        try fs.writeInode(n);
    }
    var log: zfsck.problem.Log = .{ .gpa = gpa };
    defer log.deinit();
    var overlay: zfsck.Overlay = .init(gpa, mem.device());
    defer overlay.deinit();
    const res = try zfsck.fsck.run(gpa, &overlay, .{ .until_clean = true }, &log);
    try testing.expect(res.clean and log.has(kind) and log.damage == 1);
    var fs: zfsck.Fs = try .open(gpa, overlay.device(), .{});
    defer fs.deinit();
    const n = try fs.readInode(ino, &after);
    try testing.expectEqualSlices(u8, before[0..n.raw.len], n.raw);
}

test "reserved inodes: what e2fsck finds wrong with them, and what is left of them" {
    const change = struct {
        fn acl(n: f.Inode) void {
            n.setFileAcl(1);
        }
        fn size(n: f.Inode) void {
            n.setSize(0x7fffffffff);
        }
        fn inlined(n: f.Inode) void {
            n.set(u32, I.flags, f.InodeFlags.inline_data);
        }
        fn tree(n: f.Inode) void {
            n.set(u32, I.flags, f.InodeFlags.extents);
        }
    };
    try reserved(7, change.acl, .xattr_block);
    try reserved(7, change.inlined, .inode_flag_inline);
    try reserved(7, change.tree, .inode_flag_extents);
    for ([_]u32{ 5, 6, 9, 10 }) |ino| try reserved(ino, change.size, .inode_size);
}

test "a journal that points at something else's block does not write there" {
    // The first block of /file, the superblock, group 0's inode table, a directory.
    for ([_]enum { data, super, table, zero_table, dir }{ .data, .super, .table, .zero_table, .dir }) |what| for ([_]bool{ false, true }) |replay| {
        const bytes = try hostile.image(gpa, "ext3");
        defer gpa.free(bytes);
        var mem: zfsck.device.Mem = .{ .bytes = bytes };
        const at: u64 = blk: {
            var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
            defer fs.deinit();
            var raw: [1024]u8 = undefined;
            const at = switch (what) {
                .data => (try fs.map(try fs.readInode(try fs.resolve("/frag"), &raw), 0)).pblk.?,
                .super => 1,
                .table => fs.desc(0).inodeTable(),
                .zero_table => fs.desc(fs.geo.groups - 1).inodeTable() + fs.geo.itable_blocks - 2,
                .dir => (try fs.map(try fs.readInode(2, &raw), 0)).pblk.?,
            };
            const n = try fs.readInode(8, &raw);
            std.mem.writeInt(u32, n.blockArea()[0..4], @intCast(at), .little);
            // Two empty blocks in a row look like a journal that was never written.
            if (what == .zero_table) std.mem.writeInt(u32, n.blockArea()[4..8], @intCast(at + 1), .little);
            try fs.writeInode(n);
            // Without the superblock's copy, only the inode says where the journal is.
            fs.sb.raw[S.jnl_backup_type] = 0;
            fs.sb.seal();
            try mem.device().write(1024, &fs.sb.raw);
            break :blk at;
        };
        const before = try gpa.dupe(u8, bytes[@intCast(at * 1024)..][0..1024]);
        defer gpa.free(before);
        var overlay: zfsck.Overlay = .init(gpa, mem.device());
        defer overlay.deinit();
        var log: zfsck.problem.Log = .{ .gpa = gpa };
        defer log.deinit();
        const res = try zfsck.fsck.run(gpa, &overlay, .{ .until_clean = true, .replay = replay }, &log);
        try testing.expect(res.clean and log.damage != 0);
        var after: [1024]u8 = undefined;
        try overlay.device().read(at * 1024, &after);
        // The inode table holds the journal's inode, and the superblock the repair.
        switch (what) {
            .data, .dir, .zero_table => try testing.expectEqualSlices(u8, before, &after),
            .super, .table => try testing.expect(std.mem.readInt(u32, after[0..4], .big) != 0xC03B3998),
        }
    };
}

test "a file with a shared block keeps its preallocated extents, however long" {
    const bytes = try twoFilesOn(180 << 20, .ext4, 1024, 4);
    defer gpa.free(bytes);
    var raw: [256]u8 = undefined;
    // An unwritten extent is at most one block shorter than a written one.
    const far = 32767;
    {
        var mem: zfsck.device.Mem = .{ .bytes = bytes };
        var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
        defer fs.deinit();
        const shared = (try fs.map(try fs.readInode(try fs.resolve("/a"), &raw), 0)).pblk.?;
        const b = try fs.readInode(try fs.resolve("/b"), &raw);
        const area = b.blockArea();
        const from = fs.geo.groupFirst(10);
        for ([_]f.Extent{
            .{ .lblk = 0, .len = 4, .pblk = shared },
            .{ .lblk = 100, .len = far, .pblk = from, .unwritten = true },
            .{ .lblk = 100 + far, .len = 100, .pblk = from + far, .unwritten = true },
        }, 1..) |e, i| e.encode(area[12 * i ..][0..12]);
        std.mem.writeInt(u16, area[2..4], 3, .little);
        b.setSize(4 << 20);
        try fs.writeInode(b);
    }
    try mend(bytes);
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
    defer fs.deinit();
    const b = try fs.readInode(try fs.resolve("/b"), &raw);
    var at: u32 = 100;
    while (at < 100 + far + 100) {
        const m = try fs.map(b, at);
        try testing.expect(m.unwritten);
        at += @intCast(m.len);
    }
    try testing.expectEqual(100 + far + 100, at);
}

test "revision 0: a field it does not have must be empty where e2fsprogs reads it" {
    const clean = try hostile.image(gpa, "rev0");
    defer gpa.free(clean);
    const bytes = try gpa.dupe(u8, clean);
    defer gpa.free(bytes);
    var mem: zfsck.device.Mem = .{ .bytes = bytes, .read_only = true };
    for ([_]u16{ 0, 129 }) |value| {
        std.mem.writeInt(u16, bytes[1024 + S.reserved_gdt_blocks ..][0..2], value, .little);
        var log: zfsck.problem.Log = .{ .gpa = gpa };
        defer log.deinit();
        var overlay: zfsck.Overlay = .init(gpa, mem.device());
        defer overlay.deinit();
        const res = try zfsck.fsck.run(gpa, &overlay, .{ .until_clean = true }, &log);
        try testing.expect(res.clean);
        try testing.expectEqual(value != 0, log.has(.super_reserved_gdt));
        try testing.expectEqual(@intFromBool(value != 0), log.damage);
        var field: [2]u8 = undefined;
        try overlay.device().read(1024 + S.reserved_gdt_blocks, &field);
        try testing.expectEqualSlices(u8, &.{ 0, 0 }, &field);
    }
}

test "in use by another machine, whatever the first superblock says" {
    const bytes = try twoFiles(.ext4, 1024, 4);
    defer gpa.free(bytes);
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    {
        var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
        defer fs.deinit();
        fs.sb.set(u32, S.incompat, fs.sb.get(u32, S.incompat) | f.Incompat.mmp);
        fs.sb.set(u64, S.mmp_block, 7000);
        try zfsck.check.writeSupers(&fs, true);
        var raw: [1024]u8 = undefined;
        zfsck.mmp.reset(&fs.geo, &fs.sb, 1_800_000_000, &raw);
        std.mem.writeInt(u32, raw[4..8], 77, .little); // counting
        std.mem.writeInt(u32, raw[1020..], zfsck.crc.crc32c(fs.sb.csumSeed(), raw[0..1020]), .little);
        try mem.device().write(7000 * 1024, &raw);
    }
    for ([_]bool{ false, true }) |damaged| {
        // Without a first superblock there is only the backup in group 1 to go by.
        if (damaged) std.mem.writeInt(u32, bytes[1024 + S.first_data_block ..][0..4], 4000, .little);
        try testing.expectEqual(damaged, try zfsck.mmp.state(mem.device()) == .free);
        const before = try gpa.dupe(u8, bytes);
        defer gpa.free(before);
        var log: zfsck.problem.Log = .{ .gpa = gpa };
        defer log.deinit();
        const r = try zfsck.boot.run(gpa, mem.device(), .{ .now = 1_800_000_000, .everything = true }, &log);
        try testing.expectEqual(.in_use, r.outcome);
        try testing.expectEqualSlices(u8, before, bytes);
    }
}

/// Two blocks in a row that one file has, from logical block `from` on.
fn pairOf(fs: *const zfsck.Fs, from: u32, ino_out: *u32) !u64 {
    var raw: [1024]u8 = undefined;
    for (fs.geo.first_ino..fs.geo.inodes_count + 1) |ino| {
        const n = try fs.readInode(@intCast(ino), &raw);
        if (!n.isReg() or n.links() == 0 or n.has(f.InodeFlags.inline_data)) continue;
        for (from..@intCast(n.size() >> fs.geo.log_block_size)) |lblk| {
            const a = (try fs.map(n, @intCast(lblk))).pblk orelse continue;
            const b = (try fs.map(n, @intCast(lblk + 1))).pblk orelse continue;
            ino_out.* = @intCast(ino);
            if (b == a + 1) return a;
        }
    }
    return error.TestUnexpectedResult;
}

test "zeros in another file are not a journal that was never written" {
    // The last of these leaves the pair to nobody: only then is it the journal's.
    for ([_]enum { direct, indirect, attributes, nobody }{ .direct, .indirect, .attributes, .nobody }) |what| for ([_]bool{ false, true }) |signs| {
        const bytes = try twoFiles(.ext3, 1024, 20);
        defer gpa.free(bytes);
        var mem: zfsck.device.Mem = .{ .bytes = bytes };
        const at: u64 = blk: {
            var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
            defer fs.deinit();
            var raw: [1024]u8 = undefined;
            var ino: u32 = undefined;
            const at = try pairOf(&fs, if (what == .indirect) 12 else 0, &ino);
            const zero: [1024]u8 = @splat(0);
            for (0..2) |i| try fs.writeBlock(at + i, &zero);
            if (signs) {
                // A superblock with two of its fields damaged, which could also be the journal's own.
                var like: [1024]u8 = @splat(0);
                for ([_][2]u32{ .{ 0, 0xC03B3998 }, .{ 4, 4 }, .{ 0x0C, 1024 } }) |x| std.mem.writeInt(u32, like[x[0]..][0..4], x[1], .big);
                try fs.writeBlock(at, &like);
            }
            if (what == .attributes or what == .nobody) {
                const n = try fs.readInode(ino, &raw);
                n.setSize(0);
                @memset(n.blockArea(), 0);
                if (what == .attributes) n.setFileAcl(at);
                try fs.writeInode(n);
            }
            const n = try fs.readInode(8, &raw);
            for (0..2) |i| std.mem.writeInt(u32, n.blockArea()[4 * i ..][0..4], @intCast(at + i), .little);
            try fs.writeInode(n);
            fs.sb.raw[S.jnl_backup_type] = 0;
            fs.sb.seal();
            try mem.device().write(1024, &fs.sb.raw);
            break :blk at;
        };
        const before = try gpa.dupe(u8, bytes[@intCast(at * 1024)..][0..1024]);
        defer gpa.free(before);
        try mend(bytes);
        const after = bytes[@intCast(at * 1024)..][0..1024];
        errdefer std.debug.print("{t} {}\n", .{ what, signs });
        // The block of attributes that are none is free after that, and stays as it is.
        if (what != .nobody) try testing.expectEqualSlices(u8, before, after) else try testing.expect(!std.mem.eql(u8, before, after));
        const compat = std.mem.readInt(u32, bytes[1024 + S.compat ..][0..4], .little);
        try testing.expectEqual(what == .nobody, compat & f.Compat.has_journal != 0);
    };
}

test "a protection block that is a file's is not written" {
    const clean = try twoFiles(.ext4, 1024, 4);
    defer gpa.free(clean);
    for ([_]u32{ 0, 3 }) |lblk| {
        const bytes = try gpa.dupe(u8, clean);
        defer gpa.free(bytes);
        var mem: zfsck.device.Mem = .{ .bytes = bytes };
        {
            var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
            defer fs.deinit();
            var raw: [256]u8 = undefined;
            const at = (try fs.map(try fs.readInode(try fs.resolve("/b"), &raw), lblk)).pblk.?;
            fs.sb.set(u32, S.incompat, fs.sb.get(u32, S.incompat) | f.Incompat.mmp);
            fs.sb.set(u64, S.mmp_block, at);
            fs.sb.seal();
            try mem.device().write(1024, &fs.sb.raw);
        }
        try mend(bytes);
        try expectSame(clean, bytes);
        try testing.expectEqual(0, std.mem.readInt(u32, bytes[1024 + S.incompat ..][0..4], .little) & f.Incompat.mmp);
    }
}

test "an orphan file without checksums that has another file's block does not write there" {
    for ([_]bool{ false, true }) |shared| {
        const bytes = try twoFiles(.ext3, 1024, 20);
        defer gpa.free(bytes);
        var mem: zfsck.device.Mem = .{ .bytes = bytes };
        const at: u64 = blk: {
            var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
            defer fs.deinit();
            var ino: u32 = undefined;
            const at = try pairOf(&fs, 0, &ino);
            var raw: [1024]u8 = undefined;
            const n = try fs.readInode(ino, &raw);
            // An inode number, and the magic at the end.
            var like: [1024]u8 = @splat(0);
            std.mem.writeInt(u32, like[0..4], 1, .little);
            std.mem.writeInt(u32, like[1016..1020], 0x0b10ca04, .little);
            try fs.writeBlock(at, &like);
            n.setSize(1024);
            @memset(n.blockArea(), 0);
            std.mem.writeInt(u32, n.blockArea()[0..4], @intCast(at), .little);
            n.setSectors(&fs.geo, 2);
            try fs.writeInode(n);
            if (shared) {
                // The same block in the inode after it.
                const m = try fs.readInode(ino + 1, &raw);
                try testing.expect(m.isReg());
                std.mem.writeInt(u32, m.blockArea()[0..4], @intCast(at), .little);
                try fs.writeInode(m);
            }
            fs.sb.set(u32, S.compat, fs.sb.get(u32, S.compat) | f.Compat.orphan_file);
            fs.sb.set(u32, S.orphan_file_inum, ino);
            fs.sb.seal();
            try mem.device().write(1024, &fs.sb.raw);
            break :blk at;
        };
        const before = try gpa.dupe(u8, bytes[@intCast(at * 1024)..][0..1024]);
        defer gpa.free(before);
        try mend(bytes);
        try testing.expectEqual(shared, std.mem.eql(u8, before, bytes[@intCast(at * 1024)..][0..1024]));
    }
}

test "a size that no file kept in its inode could have" {
    for ([_]u64{ 160528697655306, 9367487224930631680, 0, 1 }) |x| {
        const bytes = try hostile.image(gpa, "ext4_plain");
        defer gpa.free(bytes);
        var mem: zfsck.device.Mem = .{ .bytes = bytes };
        var raw: [1024]u8 = undefined;
        var was: [60]u8 = undefined;
        var ino: u32 = undefined;
        var size: u64 = undefined;
        {
            var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
            defer fs.deinit();
            ino = for (fs.geo.first_ino..fs.geo.inodes_count + 1) |i| {
                const n = try fs.readInode(@intCast(i), &raw);
                if (n.isReg() and n.links() != 0 and n.has(f.InodeFlags.inline_data) and n.size() != 0) break @intCast(i);
            } else return error.TestUnexpectedResult;
            const n = try fs.readInode(ino, &raw);
            was = n.blockArea()[0..60].*;
            // 0 and 1: the largest one, and one byte more.
            size = if (x < 2) (fs.geo.maxIndirect() << fs.geo.log_block_size) + x else x;
            n.setSize(size);
            try fs.writeInode(n);
        }
        try mend(bytes);
        var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
        defer fs.deinit();
        const n = try fs.readInode(ino, &raw);
        // All that is there, and no more.
        if (x == 0) try testing.expectEqual(size, n.size()) else try testing.expect(n.size() >= 60 and n.size() < 200);
        var buf: [60]u8 = undefined;
        try testing.expectEqual(60, try fs.read(n, 0, &buf));
        try testing.expectEqualSlices(u8, &was, &buf);
    }
}

test "a journal on another device is not judged here" {
    // Journal number, a device, a UUID, transactions to replay.
    const Case = struct { inum: u32, device: u32 = 0, uuid: u8 = 0, recover: bool = false, want: enum { refused, no_journal, kept } };
    for ([_]Case{
        .{ .inum = 0, .uuid = 1, .want = .refused },
        .{ .inum = 0, .uuid = 1, .device = 0x801, .want = .refused },
        .{ .inum = 0, .device = 0x801, .recover = true, .want = .refused },
        .{ .inum = 0, .device = 0x801, .want = .no_journal },
        // It is here, whatever the UUID says.
        .{ .inum = 8, .uuid = 1, .want = .kept },
        .{ .inum = 9, .uuid = 1, .want = .refused },
    }) |x| {
        const bytes = try hostile.image(gpa, "ext3");
        defer gpa.free(bytes);
        var sb: f.Super = .{ .raw = bytes[1024..2048].* };
        sb.set(u32, S.journal_inum, x.inum);
        sb.set(u32, S.journal_dev, x.device);
        sb.raw[S.journal_uuid] = x.uuid;
        if (x.recover) sb.set(u32, S.incompat, sb.get(u32, S.incompat) | f.Incompat.recover);
        sb.seal();
        bytes[1024..2048].* = sb.raw;
        errdefer std.debug.print("{any}\n", .{x});
        if (x.want == .refused) {
            try testing.expectError(error.ExternalJournal, mend(bytes));
            continue;
        }
        try mend(bytes);
        sb.raw = bytes[1024..2048].*;
        try testing.expectEqual(x.want == .kept, sb.get(u32, S.compat) & f.Compat.has_journal != 0);
        try testing.expect(std.mem.allEqual(u8, sb.raw[S.journal_uuid..][0..16], 0));
    }
}

test "a deletion time is no inode number, with a clock and without" {
    for ([_]u32{ 0, 1_800_000_000 }) |now| for ([_]u32{ 1, 0 }) |was| {
        const bytes = try hostile.image(gpa, "ext2");
        defer gpa.free(bytes);
        var mem: zfsck.device.Mem = .{ .bytes = bytes };
        var raw: [1024]u8 = undefined;
        var ino: u32 = undefined;
        {
            var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
            defer fs.deinit();
            // An inode that nobody uses, as one that was deleted.
            ino = fs.geo.inodes_count;
            const n = try fs.readInode(ino, &raw);
            try testing.expectEqual(0, n.links());
            n.set(u16, I.mode, f.Mode.reg | 0o644);
            n.set(u32, I.dtime, was);
            try fs.writeInode(n);
        }
        var overlay: zfsck.Overlay = .init(gpa, mem.device());
        defer overlay.deinit();
        var log: zfsck.problem.Log = .{ .gpa = gpa };
        defer log.deinit();
        const res = try zfsck.fsck.run(gpa, &overlay, .{ .now = now, .until_clean = true }, &log);
        try testing.expect(res.clean and log.damage == 1);
        try testing.expect(log.has(if (was == 0) .inode_no_dtime else .inode_low_dtime));
        var fs: zfsck.Fs = try .open(gpa, overlay.device(), .{});
        defer fs.deinit();
        const n = try fs.readInode(ino, &raw);
        try testing.expectEqual(@max(now, fs.geo.inodes_count), n.get(u32, I.dtime));
    };
}
