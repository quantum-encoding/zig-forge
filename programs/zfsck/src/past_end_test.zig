//! A file that grew when the power went: blocks past the end, which its size does not know yet.
//! `boot` frees them and leaves the size alone, unless the size may be what is damaged.

const std = @import("std");
const zfsck = @import("zfsck");
const power_model = @import("power.zig");
const boot = zfsck.boot;
const f = zfsck.format;
const IF = f.InodeFlags;
const testing = std.testing;
const gpa = testing.allocator;

const now = 1_800_000_000;
const block = 1024;
const whole = 300; // blocks of each file: with 1 KiB blocks, through both levels of an indirect map

const Kind = enum { lists, extents, summed };

fn made(kind: Kind) ![]u8 {
    return madeWith(kind, .{});
}

const More = struct {
    attrs: []const zfsck.mkfs.Attr = &.{},
    journal: bool = false,
    /// A directory /d of several blocks: empty files with long names.
    names: bool = false,
};

fn madeWith(kind: Kind, more: More) ![]u8 {
    const Fill = struct {
        fn read(ptr: *anyopaque, off: u64, buf: []u8) zfsck.device.Error!void {
            const c = @as(*const u8, @ptrCast(ptr)).*;
            for (buf, off..) |*b, i| b.* = c +% @as(u8, @intCast(i / 7 % 200)) | 1;
        }
        var bytes: [2]u8 = "ab".*;
    };
    const out = try gpa.alloc(u8, 4 << 20);
    errdefer gpa.free(out);
    @memset(out, 0);
    var mem: zfsck.device.Mem = .{ .bytes = out };
    var files: [3]zfsck.mkfs.Node = undefined;
    var empty: [60]zfsck.mkfs.Node = undefined;
    var long: [60][100]u8 = @splat(@splat('x'));
    for (&empty, &long, 0..) |*n, *name, i| {
        name[1] = @intCast('0' + i / 10);
        name[2] = @intCast('0' + i % 10);
        n.* = .{ .name = name, .mode = f.Mode.reg | 0o644, .mtime = .{ .sec = 1_600_000_000 } };
    }
    for (files[0..2], &Fill.bytes, 0..) |*n, *b, i| n.* = .{
        .name = "ab"[i..][0..1],
        .mode = f.Mode.reg | 0o644,
        .mtime = .{ .sec = 1_600_000_000 },
        .size = whole * block,
        .content = .{ .ptr = b, .readFn = Fill.read },
        .attrs = more.attrs,
    };
    files[2] = .{ .name = "d", .mode = f.Mode.dir | 0o755, .mtime = .{ .sec = 1_600_000_000 }, .children = &empty };
    var root: zfsck.mkfs.Node = .{ .mode = f.Mode.dir | 0o755, .mtime = .{ .sec = 1_600_000_000 }, .children = files[0..if (more.names) 3 else 2] };
    _ = try zfsck.mkfs.make(gpa, mem.device(), .{
        .version = if (kind == .lists) .ext2 else .ext4,
        .block_size = block,
        .journal = more.journal,
        .journal_blocks = if (more.journal) 2048 else 0,
        .uuid = @splat(7),
        .hash_seed = @splat(9),
        .time = 1_700_000_000,
        .zeroed = true,
    }, &root);
    if (kind == .extents) {
        // The same without checksums, and without the group flags that need them.
        var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
        defer fs.deinit();
        fs.sb.set(u32, f.S.ro_compat, fs.sb.get(u32, f.S.ro_compat) & ~f.RoCompat.metadata_csum);
        fs.geo = try .parse(&fs.sb.raw);
        try zfsck.check.writeSupers(&fs, false);
        try expectRun(.repaired, out, true);
    }
    return out;
}

/// Change the inode of `path`; `seal` makes its checksum right again.
fn change(bytes: []u8, path: []const u8, seal: bool, ctx: anytype, how: *const fn (@TypeOf(ctx), *zfsck.Fs, f.Inode) anyerror!void) !void {
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
    defer fs.deinit();
    var raw: [256]u8 = undefined;
    const n = try fs.readInode(try fs.resolve(path), &raw);
    try how(ctx, &fs, n);
    if (seal) try fs.writeInode(n) else try fs.dev.write(try fs.inodeOffset(n.ino), n.raw);
}

/// The blocks of a file of `size` bytes, with those of its map.
fn blocksFor(kind: Kind, size: u64) u64 {
    const n = std.math.divCeil(u64, size, block) catch unreachable;
    if (kind != .lists) return n;
    return n + @as(u64, if (n <= 12) 0 else if (n <= 12 + 256) 1 else 3);
}

const Cut = struct { size: u64, blocks: u64 };

fn unfinished(cut: Cut, fs: *zfsck.Fs, n: f.Inode) !void {
    n.setSize(cut.size);
    n.setSectors(&fs.geo, cut.blocks * (block / 512));
}

fn contents(bytes: []u8, path: []const u8) ![]u8 {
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

fn expectContents(want: []const u8, bytes: []u8, path: []const u8) !void {
    const have = try contents(bytes, path);
    defer gpa.free(have);
    try testing.expectEqualSlices(u8, want, have);
}

fn freeBlocks(bytes: []const u8) u64 {
    const sb: f.Super = .{ .raw = bytes[1024..2048].* };
    return sb.freeBlocks();
}

fn expectRun(want: boot.Outcome, bytes: []u8, everything: bool) !void {
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    var log: zfsck.problem.Log = .{ .gpa = gpa };
    defer log.deinit();
    const r = try boot.run(gpa, mem.device(), .{ .now = now, .always = true, .everything = everything }, &log);
    if (r.outcome != want) for (log.items.items) |p| std.debug.print("  {f}\n", .{p});
    try testing.expectEqual(want, r.outcome);
}

fn expectRefused(bytes: []u8) !void {
    const before = try gpa.dupe(u8, bytes);
    defer gpa.free(before);
    try expectRun(.ask, bytes, false);
    try testing.expectEqualSlices(u8, before, bytes);
}

const sizes = [_]u64{ 0, 1, 5 * block, 11 * block + 1, 12 * block, 12 * block + 1, 200 * block - 3, 268 * block, 268 * block + 1, 299 * block };

test "blocks past the end are freed, and the size stays" {
    for (std.enums.values(Kind)) |kind| for (sizes) |size| {
        const bytes = try made(kind);
        defer gpa.free(bytes);
        const a = try contents(bytes, "/a");
        defer gpa.free(a);
        const b = try contents(bytes, "/b");
        defer gpa.free(b);
        const free = freeBlocks(bytes);
        errdefer std.debug.print("{t} {d}\n", .{ kind, size });
        try change(bytes, "/a", true, Cut{ .size = size, .blocks = blocksFor(kind, size) }, unfinished);
        try expectRun(.repaired, bytes, false);
        try expectContents(a[0..@intCast(size)], bytes, "/a");
        try expectContents(b, bytes, "/b");
        try testing.expectEqual(free + blocksFor(kind, whole * block) - blocksFor(kind, size), freeBlocks(bytes));
        try expectRun(.clean, bytes, false);
        // Whoever makes the file longer reads zeros there.
        try change(bytes, "/a", true, {}, struct {
            fn how(_: void, _: *zfsck.Fs, n: f.Inode) !void {
                n.setSize(whole * block);
            }
        }.how);
        const longer = try contents(bytes, "/a");
        defer gpa.free(longer);
        try testing.expect(std.mem.allEqual(u8, longer[@intCast(size)..], 0));
    };
}

test "a size that may be the damage is left to somebody who can say" {
    for (std.enums.values(Kind)) |kind| for (sizes[0 .. sizes.len - 1]) |size| {
        const bytes = try made(kind);
        defer gpa.free(bytes);
        const a = try contents(bytes, "/a");
        defer gpa.free(a);
        errdefer std.debug.print("{t} {d}\n", .{ kind, size });
        // Without a checksum the block count speaks for the blocks. With one that is wrong,
        // even the right count does not help.
        const count: u64 = if (kind == .summed) size else whole * block;
        try change(bytes, "/a", kind != .summed, Cut{ .size = size, .blocks = blocksFor(kind, count) }, unfinished);
        try expectRefused(bytes);
        // With a yes nothing goes: the file gets the size that its blocks ask for.
        try expectRun(.repaired, bytes, true);
        try expectContents(a, bytes, "/a");
    };
}

test "one block more in the count than the size leaves is one too many" {
    for ([_]Kind{ .lists, .extents }) |kind| for ([_]u64{ 5, 100, 270 }) |n| {
        const bytes = try made(kind);
        defer gpa.free(bytes);
        try change(bytes, "/a", true, Cut{ .size = n * block, .blocks = blocksFor(kind, n * block) + 1 }, unfinished);
        try expectRefused(bytes);
    };
}

test "a count that misses blocks inside the file is put right, with blocks past the end and without" {
    for (std.enums.values(Kind)) |kind| for ([_]u64{ 280 * block + 3, whole * block }) |size| {
        const bytes = try made(kind);
        defer gpa.free(bytes);
        const a = try contents(bytes, "/a");
        defer gpa.free(a);
        // As when holes were being filled.
        try change(bytes, "/a", true, Cut{ .size = size, .blocks = blocksFor(kind, size) - 94 }, unfinished);
        try expectRun(.repaired, bytes, false);
        try expectContents(a[0..@intCast(size)], bytes, "/a");
        try change(bytes, "/a", true, blocksFor(kind, size) * (block / 512), struct {
            fn how(want: u64, fs: *zfsck.Fs, n: f.Inode) !void {
                try testing.expectEqual(want, n.sectors(&fs.geo));
            }
        }.how);
        try expectRun(.clean, bytes, false);
    };
}

test "a directory that is larger than it says is not a file that grew" {
    for (std.enums.values(Kind)) |kind| {
        const bytes = try madeWith(kind, .{ .names = true });
        defer gpa.free(bytes);
        // An index would notice. With checksums its first block cannot do without.
        if (kind != .summed) try change(bytes, "/d", true, {}, struct {
            fn how(_: void, _: *zfsck.Fs, n: f.Inode) !void {
                n.set(u32, f.I.flags, n.flags() & ~IF.index);
            }
        }.how);
        try expectRun(.clean, bytes, false);
        try change(bytes, "/d", true, Cut{ .size = block, .blocks = 1 }, unfinished);
        try expectRefused(bytes);
    }
}

test "the journal is not a file that grew" {
    const bytes = try madeWith(.summed, .{ .journal = true });
    defer gpa.free(bytes);
    var mem: zfsck.device.Mem = .{ .bytes = bytes };
    var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
    defer fs.deinit();
    var raw: [256]u8 = undefined;
    const n = try fs.readInode(f.Ino.journal, &raw);
    const half = n.size() / 2;
    // Its superblock has a smaller journal, too, so that is sound.
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(half / block), .big);
    try mem.device().write((try fs.map(n, 0)).pblk.? * block + 0x10, &len);
    n.setSize(half);
    try fs.writeInode(n);
    try expectRefused(bytes);
}

test "a block past the end that another file has too is not freed" {
    for (std.enums.values(Kind)) |kind| {
        const bytes = try made(kind);
        defer gpa.free(bytes);
        const a = try contents(bytes, "/a");
        defer gpa.free(a);
        // The first block of /b is one that /a has past its end.
        const at = blk: {
            var mem: zfsck.device.Mem = .{ .bytes = bytes };
            var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
            defer fs.deinit();
            var raw: [256]u8 = undefined;
            break :blk (try fs.map(try fs.readInode(try fs.resolve("/a"), &raw), 9)).pblk.?;
        };
        try change(bytes, "/b", true, at, struct {
            fn how(to: u64, fs: *zfsck.Fs, n: f.Inode) !void {
                n.setSize(block);
                n.setSectors(&fs.geo, block / 512);
                const area = n.blockArea();
                if (n.has(IF.extents)) {
                    f.ExtentHeader.write(.{ .entries = 1, .max = 4, .depth = 0 }, area);
                    (f.Extent{ .lblk = 0, .len = 1, .pblk = to }).encode(area[12..24]);
                    @memset(area[24..], 0);
                } else {
                    @memset(area, 0);
                    std.mem.writeInt(u32, area[0..4], @intCast(to), .little);
                }
            }
        }.how);
        const size = 3 * block + 5;
        try change(bytes, "/a", true, Cut{ .size = size, .blocks = blocksFor(kind, size) }, unfinished);
        try expectRefused(bytes);
        try expectRun(.repaired, bytes, true);
        try expectContents(a[0..size], bytes, "/a");
        try expectContents(a[9 * block ..][0..block], bytes, "/b");
        try expectRun(.clean, bytes, false);
    }
}

/// Make the blocks of /a from 20 on unwritten, and those from 40 on written again.
fn preallocate(_: void, _: *zfsck.Fs, n: f.Inode) !void {
    const area = n.blockArea();
    const e: f.Extent = .decode(area[12..24]);
    std.mem.writeInt(u16, area[2..4], 3, .little);
    (f.Extent{ .lblk = 0, .len = 20, .pblk = e.pblk }).encode(area[12..24]);
    (f.Extent{ .lblk = 20, .len = 20, .pblk = e.pblk + 20, .unwritten = true }).encode(area[24..36]);
    (f.Extent{ .lblk = 40, .len = e.len - 40, .pblk = e.pblk + 40 }).encode(area[36..48]);
}

test "what was allocated ahead stays, in front of blocks that go and without them" {
    for ([_]Kind{ .extents, .summed }) |kind| for ([_]u64{ 20 * block, 9 * block + 7 }) |size| for ([_]bool{ false, true }) |only| {
        const bytes = try made(kind);
        defer gpa.free(bytes);
        const a = try contents(bytes, "/a");
        defer gpa.free(a);
        errdefer std.debug.print("{t} {d} {}\n", .{ kind, size, only });
        const kept = blocksFor(kind, size) + 20;
        try change(bytes, "/a", true, {}, preallocate);
        if (only) try change(bytes, "/a", true, {}, struct {
            fn how(_: void, _: *zfsck.Fs, n: f.Inode) !void {
                std.mem.writeInt(u16, n.blockArea()[2..4], 2, .little);
                @memset(n.blockArea()[36..48], 0);
            }
        }.how);
        try change(bytes, "/a", true, Cut{ .size = size, .blocks = kept }, unfinished);
        // The first run gives back what the extent taken out above leaves unused.
        try expectRun(.repaired, bytes, false);
        try expectContents(a[0..@intCast(size)], bytes, "/a");
        var mem: zfsck.device.Mem = .{ .bytes = bytes };
        var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
        defer fs.deinit();
        var raw: [256]u8 = undefined;
        const n = try fs.readInode(try fs.resolve("/a"), &raw);
        const m = try fs.map(n, 20);
        try testing.expect(m.unwritten and m.len == 20);
        try testing.expectEqual(@as(?u64, null), (try fs.map(n, 40)).pblk);
        try testing.expectEqual(size == 20 * block, (try fs.map(n, 19)).pblk != null);
        try testing.expectEqual(kept * (block / 512), n.sectors(&fs.geo));
        try expectRun(.clean, bytes, false);
    };
}

test "a verity file's tree is past its end on purpose" {
    const bytes = try made(.summed);
    defer gpa.free(bytes);
    {
        var mem: zfsck.device.Mem = .{ .bytes = bytes };
        var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
        defer fs.deinit();
        fs.sb.set(u32, f.S.ro_compat, fs.sb.get(u32, f.S.ro_compat) | f.RoCompat.verity);
        try zfsck.check.writeSupers(&fs, false);
    }
    try change(bytes, "/a", true, {}, struct {
        fn how(_: void, _: *zfsck.Fs, n: f.Inode) !void {
            n.setSize(3 * block);
            n.set(u32, f.I.flags, n.flags() | IF.verity);
        }
    }.how);
    const before = try gpa.dupe(u8, bytes);
    defer gpa.free(before);
    try expectRun(.clean, bytes, false);
    try testing.expectEqualSlices(u8, before, bytes);
}

test "the last block of an encrypted file is not touched" {
    const bytes = try madeWith(.summed, .{ .attrs = &.{.{ .index = 9, .name = "c", .value = &([1]u8{1} ++ @as([27]u8, @splat(3))) }} });
    defer gpa.free(bytes);
    {
        var mem: zfsck.device.Mem = .{ .bytes = bytes };
        var fs: zfsck.Fs = try .open(gpa, mem.device(), .{});
        defer fs.deinit();
        fs.sb.set(u32, f.S.incompat, fs.sb.get(u32, f.S.incompat) | f.Incompat.encrypt);
        try zfsck.check.writeSupers(&fs, false);
    }
    const a = try contents(bytes, "/a");
    defer gpa.free(a);
    try change(bytes, "/a", true, {}, struct {
        fn how(_: void, _: *zfsck.Fs, n: f.Inode) !void {
            n.setSize(3 * block + 100);
            n.set(u32, f.I.flags, n.flags() | IF.encrypt);
        }
    }.how);
    try expectRun(.repaired, bytes, false);
    try change(bytes, "/a", true, {}, struct {
        fn how(_: void, _: *zfsck.Fs, n: f.Inode) !void {
            n.setSize(4 * block);
        }
    }.how);
    try expectContents(a[0 .. 4 * block], bytes, "/a");
}

test "the power fails at every write of this repair" {
    var prng: std.Random.DefaultPrng = .init(31);
    for (std.enums.values(Kind)) |kind| {
        const start = try made(kind);
        defer gpa.free(start);
        const a = try contents(start, "/a");
        defer gpa.free(a);
        const b = try contents(start, "/b");
        defer gpa.free(b);
        const size = 14 * block + 9;
        try change(start, "/a", true, Cut{ .size = size, .blocks = blocksFor(kind, size) }, unfinished);
        var at: u64 = 0;
        while (true) : (at += 1) {
            const bytes = try gpa.dupe(u8, start);
            defer gpa.free(bytes);
            const through = blk: {
                var power: power_model.Power = .{ .random = prng.random(), .left = at };
                var disk: power_model.Disk = try .init(&power, bytes);
                defer disk.deinit();
                power.disks = .{ &disk, &disk };
                var log: zfsck.problem.Log = .{ .gpa = gpa };
                defer log.deinit();
                const r = boot.run(gpa, disk.device(), .{ .now = now, .always = true }, &log);
                @memcpy(bytes, disk.durable);
                if (r) |x| try testing.expectEqual(.repaired, x.outcome) else |e| if (e != error.InputOutput) return e;
                break :blk power.left != 0;
            };
            var mem: zfsck.device.Mem = .{ .bytes = bytes };
            var log: zfsck.problem.Log = .{ .gpa = gpa };
            defer log.deinit();
            const next = try boot.run(gpa, mem.device(), .{ .now = now, .always = true }, &log);
            try testing.expect(next.outcome.sound());
            try expectContents(a[0..size], bytes, "/a");
            try expectContents(b, bytes, "/b");
            try expectRun(.clean, bytes, false);
            if (through) break;
        }
        try testing.expect(at > 10);
    }
}
