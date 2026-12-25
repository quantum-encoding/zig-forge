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
    const Fill = struct {
        fn read(ptr: *anyopaque, _: u64, buf: []u8) zfsck.device.Error!void {
            @memset(buf, @as(*const u8, @ptrCast(ptr)).*);
        }
        var bytes: [2]u8 = "ab".*;
    };
    const out = try gpa.alloc(u8, 10 << 20);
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
        .journal = false,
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
