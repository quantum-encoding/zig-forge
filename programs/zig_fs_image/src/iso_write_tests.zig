//! What the builder makes, read back and compared with what went in. That others read the same is
//! for tools/anchors_iso.py to show.

const std = @import("std");
const testing = std.testing;
const iso = @import("iso.zig");
const f = @import("iso_format.zig");
const crash = @import("crash.zig");
const device = @import("device.zig");
const Mem = device.Mem;
const Walker = @import("walk.zig").Walker(iso);
const gpa = testing.allocator;
const Builder = iso.Builder;
const Meta = iso.write.Meta;

fn sound(bytes: []u8, tree: ?iso.Tree) !void {
    var mem: Mem = .{ .bytes = bytes, .read_only = true };
    var v: iso.Volume = try .open(gpa, mem.device(), .{ .tree = tree });
    defer v.deinit();
    var r = try iso.check(&v);
    defer r.deinit();
    for (r.problems.items) |p| std.debug.print("{any}\n", .{p});
    try testing.expectEqual(@as(u64, 0), r.damage);
}

/// `s`, `n` times.
fn repeat(comptime s: []const u8, comptime n: usize) [s.len * n]u8 {
    @setEvalBranchQuota(20000);
    var out: [s.len * n]u8 = undefined;
    for (&out, 0..) |*c, i| c.* = s[i % s.len];
    return out;
}

const wide = repeat("w", 255) ++ "/".* ++ repeat("v", 255) ++ "/y".*;
const many = repeat("/" ++ repeat("x", 100), 40);
const short_n = repeat("n", 29) ++ "1".*;

const Want = struct { kind: iso.Kind, meta: Meta, data: []const u8 = "", rdev: u32 = 0, links: *u32 };

const Content = struct {
    arena: std.heap.ArenaAllocator = .init(gpa),
    files: std.StringArrayHashMapUnmanaged(Want) = .empty,

    fn deinit(t: *Content) void {
        t.arena.deinit();
    }

    /// Fill `b` with random things, and remember them.
    fn fill(t: *Content, b: *Builder, r: std.Random, count: usize) !void {
        const a = t.arena.allocator();
        const Place = struct { id: iso.write.Id, path: []const u8 };
        var dirs: std.ArrayList(Place) = .empty;
        try dirs.append(a, .{ .id = .root, .path = "" });
        var files: std.ArrayList(Place) = .empty;
        const long: [255]u8 = @splat('x');
        for (0..count) |i| {
            const d = dirs.items[r.uintLessThan(usize, dirs.items.len)];
            const name = switch (r.uintLessThan(u32, 4)) {
                0 => try std.fmt.allocPrint(a, "{d}{s}", .{ i, long[0..r.uintLessThan(usize, 250)] }),
                1 => try std.fmt.allocPrint(a, "{s}{d}.TeXt", .{ long[0..r.uintLessThan(usize, 60)], i }),
                2 => try std.fmt.allocPrint(a, "\xff é😀{d}.", .{i}),
                else => try std.fmt.allocPrint(a, ".{d} a;b", .{i}),
            };
            const path = if (d.path.len == 0) name else try std.mem.concat(a, u8, &.{ d.path, "/", name });
            const m: Meta = .{ .mode = r.int(u12), .uid = r.int(u32), .gid = r.int(u32), .mtime = r.int(u32) };
            const links = try a.create(u32);
            links.* = 1;
            var want: Want = .{ .kind = .directory, .meta = m, .links = links };
            switch (r.uintLessThan(u32, 12)) {
                0, 1 => try dirs.append(a, .{ .id = try b.addDir(d.id, name, m), .path = path }),
                2 => {
                    const all = [_][]const u8{ "/", "a", "../../b", "/a//b/./c/", "//x", ".", long[0..251], &wide, &many };
                    want.kind = .symlink;
                    want.data = all[r.uintLessThan(usize, all.len)];
                    _ = try b.addSymlink(d.id, name, m, want.data);
                },
                3 => {
                    const kinds = [_]iso.Kind{ .fifo, .socket, .block_device, .char_device };
                    want.kind = kinds[r.uintLessThan(usize, 4)];
                    // The major number 0 is nobody's.
                    if (want.kind == .block_device or want.kind == .char_device) want.rdev = r.int(u32) | 0x100;
                    _ = try b.addSpecial(d.id, name, m, want.kind, want.rdev);
                },
                4 => if (files.items.len != 0) {
                    const to = files.items[r.uintLessThan(usize, files.items.len)];
                    try b.addLink(d.id, name, to.id);
                    want = t.files.get(to.path).?;
                    want.links.* += 1;
                } else continue,
                else => {
                    const sizes = [_]usize{ 0, 1, 2047, 2048, 2049, r.uintLessThan(usize, 20000), r.uintLessThan(usize, 300) };
                    const data = try a.alloc(u8, sizes[r.uintLessThan(usize, sizes.len)]);
                    if (r.boolean()) r.bytes(data) else @memset(data, 'c');
                    want.kind = .file;
                    want.data = data;
                    var src: std.Io.Reader = .fixed(data);
                    try files.append(a, .{ .id = if (b.dry) try b.addSized(d.id, name, m, data.len) else try b.addFile(d.id, name, m, &src), .path = path });
                },
            }
            try t.files.put(a, path, want);
        }
    }

    fn compare(t: *Content, bytes: []u8) !void {
        var mem: Mem = .{ .bytes = bytes, .read_only = true };
        var v: iso.Volume = try .open(gpa, mem.device(), .{});
        defer v.deinit();
        try testing.expectEqual(.rock_ridge, v.tree);
        var w: Walker = try .init(&v, v.root());
        defer w.deinit();
        const buf = try gpa.alloc(u8, 70000);
        defer gpa.free(buf);
        var seen: usize = 0;
        while (try w.next()) |found| {
            var n = found;
            seen += 1;
            errdefer std.debug.print("at {s}\n", .{w.path.items});
            const want = t.files.get(w.path.items) orelse return error.TestUnexpectedResult;
            try testing.expectEqual(want.kind, n.kind);
            try testing.expectEqual(want.meta, Meta{ .mode = n.mode, .uid = n.uid, .gid = n.gid, .mtime = @intCast(n.modified().toUnix().?) });
            try testing.expectEqual(want.rdev, n.rdev);
            if (n.kind != .directory) try testing.expectEqual(want.links.*, n.links);
            switch (n.kind) {
                .file => try testing.expectEqualSlices(u8, want.data, buf[0..try v.read(&n, 0, buf)]),
                .symlink => try testing.expectEqualStrings(want.data, try v.target(&n, buf)),
                else => {},
            }
        }
        try testing.expectEqual(t.files.count(), seen);
    }

    /// Files and directories have other names there, but are as many and hold the same.
    fn others(t: *Content, bytes: []u8, tree: iso.Tree) !void {
        var want: std.ArrayList([32]u8) = .empty;
        defer want.deinit(gpa);
        var dirs: usize = 0;
        for (t.files.values()) |x| {
            if (x.kind == .directory) dirs += 1;
            if (x.kind == .file) try want.append(gpa, sum(x.data));
        }
        var got: std.ArrayList([32]u8) = .empty;
        defer got.deinit(gpa);
        var mem: Mem = .{ .bytes = bytes, .read_only = true };
        var v: iso.Volume = try .open(gpa, mem.device(), .{ .tree = tree });
        defer v.deinit();
        var w: Walker = try .init(&v, v.root());
        defer w.deinit();
        var buf: [20000]u8 = undefined;
        var names: std.StringHashMapUnmanaged(void) = .empty;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        while (try w.next()) |found| {
            var n = found;
            // Not even with other letters are two the same.
            const low = try std.ascii.allocLowerString(arena.allocator(), w.path.items);
            try testing.expect(!(try names.getOrPut(arena.allocator(), low)).found_existing);
            if (n.isDir()) dirs -= 1;
            // Links and devices are empty files without Rock Ridge.
            if (!n.isDir() and (tree == .joliet or n.size != 0)) try got.append(gpa, sum(buf[0..try v.read(&n, 0, &buf)]));
        }
        try testing.expectEqual(0, dirs);
        if (tree == .plain) {
            var i: usize = 0;
            while (i < want.items.len) if (std.mem.eql(u8, &want.items[i], &sum(""))) {
                _ = want.swapRemove(i);
            } else {
                i += 1;
            };
        }
        for ([_][][32]u8{ want.items, got.items }) |x| std.mem.sort([32]u8, x, {}, struct {
            fn less(_: void, p: [32]u8, q: [32]u8) bool {
                return std.mem.lessThan(u8, &p, &q);
            }
        }.less);
        try testing.expectEqualSlices([32]u8, want.items, got.items);
    }

    fn sum(bytes: []const u8) [32]u8 {
        var h: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &h, .{});
        return h;
    }
};

test "ISO 9660: random trees are in the image as they went in" {
    const disk = try gpa.alloc(u8, 24 << 20);
    defer gpa.free(disk);
    for (0..16) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        var prng: std.Random.DefaultPrng = .init(seed);
        @memset(disk, 0xaa);
        var mem: Mem = .{ .bytes = disk };
        const count = ([_]usize{ 0, 5, 100, 600 })[seed % 4];
        var options: iso.write.Options = .{ .joliet = seed % 3 != 0 };
        const reserve: enum { none, right, little, much } = @enumFromInt(seed / 4 % 4);
        if (reserve != .none) {
            var dry: Builder = try .initDry(gpa, options);
            defer dry.deinit();
            var t: Content = .{};
            defer t.deinit();
            var same: std.Random.DefaultPrng = .init(seed);
            try t.fill(&dry, same.random(), count);
            const n = try dry.measure();
            options.reserve = switch (reserve) {
                .little => n / 2,
                .much => n + 30_000,
                else => n,
            };
        }
        var b: Builder = try .init(gpa, mem.device(), .{ .mode = 0o755 }, options);
        defer b.deinit();
        var t: Content = .{};
        defer t.deinit();
        try t.fill(&b, prng.random(), count);
        const end = std.mem.alignForward(u64, b.out.pos(), 4096);
        const whole = disk[0..@intCast(try b.finish())];
        // Nothing had to be moved.
        if (reserve == .right or reserve == .much) try testing.expectEqual(end, whole.len);
        try testing.expect(std.mem.indexOf(u8, whole, &repeat("\xaa", 64)) == null);
        try sound(whole, null);
        try t.compare(whole);
        try sound(whole, .plain);
        try t.others(whole, .plain);
        if (seed % 3 != 0) {
            try sound(whole, .joliet);
            try t.others(whole, .joliet);
        }
    }
}

test "ISO 9660: many names that become the same" {
    const disk = try gpa.alloc(u8, 8 << 20);
    defer gpa.free(disk);
    var mem: Mem = .{ .bytes = disk };
    var b: Builder = try .init(gpa, mem.device(), .{ .mode = 0o755 }, .{});
    defer b.deinit();
    var buf: [200]u8 = undefined;
    // They differ behind what both kinds of names have room for, and one is there already.
    const long: [120]u8 = @splat('n');
    var src: std.Io.Reader = .fixed("");
    _ = try b.addFile(.root, &short_n, .{ .mode = 0 }, &src);
    for (0..5000) |i| _ = try b.addFile(.root, try std.fmt.bufPrint(&buf, "{s}{d}", .{ long, i }), .{ .mode = 0 }, &src);
    const whole = disk[0..@intCast(try b.finish())];
    for ([_]iso.Tree{ .rock_ridge, .joliet, .plain }) |tree| {
        try sound(whole, tree);
        var v: iso.Volume = try .open(gpa, mem.device(), .{ .tree = tree });
        defer v.deinit();
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var it = v.iterate(v.root());
        while (try it.next()) |n| try testing.expect(!(try seen.getOrPut(arena.allocator(), try arena.allocator().dupe(u8, n.name()))).found_existing);
        try testing.expectEqual(5001, seen.count());
    }
}

test "ISO 9660: names for Joliet and for ISO 9660 itself" {
    var disk: [1 << 18]u8 = undefined;
    var mem: Mem = .{ .bytes = &disk };
    var b: Builder = try .init(gpa, mem.device(), .{ .mode = 0o755 }, .{ .label = "My Disk é" });
    defer b.deinit();
    const all = [_][3][]const u8{
        // 103 units would end in the middle of one.
        .{ &repeat("😀", 60), &repeat("😀", 51), &repeat("_", 30) },
        .{ "README", "README", "readme" },
        .{ "readme", "readme1", "readme1" },
        .{ "archive.tar.gz", "archive.tar.gz", "archive_tar.gz" },
        .{ ".profile", ".profile", "_profile" },
        .{ "what?.txt", "what_.txt", "what_.txt" },
        .{ "dots..", "dots._", "dots._" },
        .{ "über", "über", "_ber" },
        .{ "a file with a name of some length.markdown", "a file with a name of some length.markdown", "a_file_with_a_name_of.markdown" },
    };
    for (all) |x| {
        var src: std.Io.Reader = .fixed(x[0]);
        _ = try b.addFile(.root, x[0], .{ .mode = 0o644 }, &src);
    }
    _ = try b.finish();
    for ([_]iso.Tree{ .rock_ridge, .joliet, .plain }, 0..) |tree, i| {
        try sound(&disk, tree);
        var v: iso.Volume = try .open(gpa, mem.device(), .{ .tree = tree });
        defer v.deinit();
        try testing.expectEqualStrings("MY_DISK___", std.mem.trimEnd(u8, &v.primary.label, " "));
        for (all) |x| {
            errdefer std.debug.print("{s} as {s}\n", .{ x[0], x[i] });
            var n = try v.lookup(x[i]);
            var buf: [300]u8 = undefined;
            try testing.expectEqualStrings(x[0], buf[0..try v.read(&n, 0, &buf)]);
        }
    }
}

test "ISO 9660: what a machine starts from is written" {
    const disk = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(disk);
    var mem: Mem = .{ .bytes = disk };
    var b: Builder = try .init(gpa, mem.device(), .{ .mode = 0o755 }, .{});
    defer b.deinit();
    var loader: [150_001]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(1);
    prng.random().bytes(&loader);
    var src: std.Io.Reader = .fixed(&loader);
    const bios = try b.addFile(.root, "bios", .{ .mode = 0o644 }, &src);
    src = .fixed(&loader);
    _ = try b.addFile(.root, "same", .{ .mode = 0o644 }, &src);
    src = .fixed(loader[0..3000]);
    const efi = try b.addFile(.root, "efi", .{ .mode = 0o644 }, &src);
    src = .fixed("short");
    const short = try b.addFile(.root, "short", .{ .mode = 0o644 }, &src);
    try testing.expectError(error.BadOption, b.addBoot(short, .{ .info_table = true }));
    try testing.expectError(error.BadOption, b.addBoot(.root, .{}));
    try b.addBoot(bios, .{ .info_table = true });
    try b.addBoot(efi, .{ .platform = .efi });
    try b.addBoot(short, .{ .sectors = 1 });
    _ = try b.finish();
    try sound(disk, null);
    var v: iso.Volume = try .open(gpa, mem.device(), .{});
    defer v.deinit();
    var it = v.boots();
    var sum: u32 = 0;
    var i: usize = 64;
    while (i < loader.len) : (i += 4) {
        for (loader[i..@min(i + 4, loader.len)], 0..) |c, k| sum +%= @as(u32, c) << @intCast(k * 8);
    }
    for ([_]struct { u8, []const u8, u16 }{ .{ 0, "bios", 4 }, .{ 0xef, "efi", 6 }, .{ 0, "short", 1 } }, 0..) |want, k| {
        const boot = (try it.next()).?;
        try testing.expectEqual(want[0], boot.platform);
        try testing.expectEqual(want[2], boot.sectors);
        try testing.expect(boot.bootable);
        var n = try v.lookup(want[1]);
        var got: [150_002]u8 = undefined;
        const len = try v.read(&n, 0, &got);
        try testing.expectEqualSlices(u8, got[0..len], disk[@as(usize, boot.at) * 2048 ..][0..len]);
        if (k != 0) continue;
        // Where the descriptor is, where the file is, its size, and the sum of what follows.
        for ([_]u32{ 16, boot.at, loader.len, sum }, 0..) |x, j| try testing.expectEqual(x, std.mem.readInt(u32, got[8 + j * 4 ..][0..4], .little));
        try testing.expect(std.mem.allEqual(u8, got[24..64], 0));
        try testing.expectEqualSlices(u8, loader[0..8], got[0..8]);
        try testing.expectEqualSlices(u8, loader[64..], got[64..len]);
        // The other file with these contents still has them.
        var same = try v.lookup("same");
        try testing.expectEqual(loader.len, try v.read(&same, 0, &got));
        try testing.expectEqualSlices(u8, &loader, got[0..loader.len]);
    }
    try testing.expectEqual(null, try it.next());
}

test "ISO 9660: equal files are not hard links, and devices are written as libarchive reads them" {
    const disk = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(disk);
    var mem: Mem = .{ .bytes = disk };
    var b: Builder = try .init(gpa, mem.device(), .{ .mode = 0o755 }, .{});
    defer b.deinit();
    for ([_][]const u8{ "a", "b" }) |name| {
        var src: std.Io.Reader = .fixed("the same");
        _ = try b.addFile(.root, name, .{ .mode = 0o644 }, &src);
    }
    // 8:1, 0:5, and 259:300, which has no place in 16 bits.
    const devices = [_]struct { []const u8, u32, [2]u32 }{ .{ "d1", 0x801, .{ 0, 0x801 } }, .{ "d2", 5, .{ 0, 5 } }, .{ "d3", 259 << 8 | 44 | 1 << 20, .{ 259, 300 } } };
    for (devices) |d| _ = try b.addSpecial(.root, d[0], .{ .mode = 0o600 }, .block_device, d[1]);
    _ = try b.finish();
    try sound(disk, null);
    var v: iso.Volume = try .open(gpa, mem.device(), .{});
    defer v.deinit();
    // It takes files that begin in the same place for one.
    const first = std.mem.indexOf(u8, disk, "the same").?;
    try testing.expect(std.mem.indexOfPos(u8, disk, first + 1, "the same") != null);
    var at: usize = 0;
    for (devices) |d| {
        try testing.expectEqual(d[1], (try v.lookup(d[0])).rdev);
        at = std.mem.indexOfPos(u8, disk, at, "PN\x14\x01").? + 4;
        try testing.expectEqual(d[2][0], std.mem.readInt(u32, disk[at..][0..4], .little));
        try testing.expectEqual(d[2][1], std.mem.readInt(u32, disk[at + 8 ..][0..4], .little));
    }
}

/// A device that keeps only what is not zero, for files that are larger than memory.
const Sparse = struct {
    pages: std.AutoHashMapUnmanaged(u64, *[4096]u8) = .empty,
    arena: std.heap.ArenaAllocator = .init(gpa),

    fn dev(s: *Sparse) device.Device {
        return .{ .ptr = s, .vtable = &.{ .read = read, .write = write, .flush = flush }, .size = 1 << 40 };
    }
    fn read(ptr: *anyopaque, off: u64, buf: []u8) device.Error!void {
        const s: *Sparse = @ptrCast(@alignCast(ptr));
        var at: usize = 0;
        while (at < buf.len) {
            const in: usize = @intCast((off + at) % 4096);
            const n = @min(4096 - in, buf.len - at);
            if (s.pages.get((off + at) / 4096)) |p| @memcpy(buf[at..][0..n], p[in..][0..n]) else @memset(buf[at..][0..n], 0);
            at += n;
        }
    }
    fn write(ptr: *anyopaque, off: u64, buf: []const u8) device.Error!void {
        const s: *Sparse = @ptrCast(@alignCast(ptr));
        const a = s.arena.allocator();
        var at: usize = 0;
        while (at < buf.len) {
            const in: usize = @intCast((off + at) % 4096);
            const n = @min(4096 - in, buf.len - at);
            const page = (off + at) / 4096;
            if (s.pages.get(page) != null or !std.mem.allEqual(u8, buf[at..][0..n], 0)) {
                const slot = s.pages.getOrPut(a, page) catch return error.InputOutput;
                if (!slot.found_existing) {
                    slot.value_ptr.* = a.create([4096]u8) catch return error.InputOutput;
                    @memset(slot.value_ptr.*, 0);
                }
                @memcpy(slot.value_ptr.*[in..][0..n], buf[at..][0..n]);
            }
            at += n;
        }
    }
    fn flush(_: *anyopaque) device.Error!void {}
};

/// Zeros, with the number of each MiB at its beginning.
const Marks = struct {
    left: u64,
    at: u64 = 0,
    r: std.Io.Reader,

    fn init(size: u64, buf: []u8) Marks {
        return .{ .left = size, .r = .{ .vtable = &.{ .stream = stream }, .buffer = buf, .seek = 0, .end = 0 } };
    }
    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const m: *Marks = @fieldParentPtr("r", r);
        if (m.left == 0) return error.EndOfStream;
        const out = limit.slice(try w.writableSliceGreedy(1));
        const n: usize = @intCast(@min(out.len, m.left));
        for (out[0..n], m.at..) |*c, i| c.* = mark(i);
        w.advance(n);
        m.at += n;
        m.left -= n;
        return n;
    }
    fn mark(i: u64) u8 {
        return if (i % (1 << 20) < 2) @truncate((i >> 20) + 1 >> @intCast(i % 2 * 8)) else 0;
    }
};

test "ISO 9660: a path table says whose directory each one is, and numbers are there twice" {
    const disk = try gpa.alloc(u8, 1 << 18);
    defer gpa.free(disk);
    var mem: Mem = .{ .bytes = disk };
    var b: Builder = try .init(gpa, mem.device(), .{ .mode = 0o755 }, .{ .joliet = false });
    defer b.deinit();
    const a = try b.addDir(.root, "a", .{ .mode = 0o755 });
    _ = try b.addDir(.root, "b", .{ .mode = 0o755 });
    _ = try b.addDir(a, "c", .{ .mode = 0o755 });
    _ = try b.finish();
    try sound(disk, null);
    var v: iso.Volume = try .open(gpa, mem.device(), .{});
    defer v.deinit();
    // Four rows of 10 bytes. The last one is in the first directory, and then in the second.
    const parent = disk[v.primary.path_le * 2048 + 36 ..][0..2];
    try testing.expectEqual([2]u8{ 2, 0 }, parent.*);
    parent[0] = 3;
    var r = try iso.check(&v);
    defer r.deinit();
    try testing.expect(r.has(.bad_path_table));
    parent[0] = 2;

    // Block, size and volume of the third record of the root, each in its second form.
    var at: usize = @intCast(v.primary.path_le * 2048);
    at = std.mem.readInt(u32, disk[at + 2 ..][0..4], .little) * 2048;
    for (0..2) |_| at += disk[at];
    for ([_]usize{ 9, 17, 31 }) |i| {
        disk[at + i] ^= 1;
        defer disk[at + i] ^= 1;
        var fresh: iso.Volume = try .open(gpa, mem.device(), .{});
        defer fresh.deinit();
        var bad = try iso.check(&fresh);
        defer bad.deinit();
        try testing.expect(bad.has(.bad_number));
    }
    try sound(disk, null);
}

test "ISO 9660: a file with more bytes than a record can count" {
    var disk: Sparse = .{};
    defer disk.arena.deinit();
    var b: Builder = try .init(gpa, disk.dev(), .{ .mode = 0o755 }, .{});
    defer b.deinit();
    var buf: [1 << 16]u8 = undefined;
    const size = 0xfffff800 + 5000;
    var m: Marks = .init(size, &buf);
    _ = try b.addFile(.root, "large", .{ .mode = 0o644 }, &m.r);
    var src: std.Io.Reader = .fixed("behind it");
    _ = try b.addFile(.root, "small", .{ .mode = 0o644 }, &src);
    _ = try b.finish();
    var v: iso.Volume = try .open(gpa, disk.dev(), .{});
    defer v.deinit();
    var n = try v.lookup("large");
    try testing.expectEqual(size, n.size);
    for ([_]u64{ 0xfffff800 - 3000, size - 5000, 0, 77 << 20, size - 1 }) |off| {
        const got = try v.read(&n, off, buf[0..6000]);
        try testing.expectEqual(@min(6000, size - off), got);
        for (buf[0..got], off..) |c, i| try testing.expectEqual(Marks.mark(i), c);
    }
    n = try v.lookup("small");
    try testing.expectEqualStrings("behind it", buf[0..try v.read(&n, 0, &buf)]);
}

fn simple(dev: device.Device, c: u8, size: usize) !void {
    var b: Builder = try .init(gpa, dev, .{ .mode = 0o755 }, .{ .label = &.{c} });
    defer b.deinit();
    const bytes = try gpa.alloc(u8, size);
    defer gpa.free(bytes);
    @memset(bytes, c);
    var src: std.Io.Reader = .fixed(bytes);
    _ = try b.addFile(.root, "one", .{ .mode = 0o644 }, &src);
    _ = try b.finish();
}

test "ISO 9660: a power cut leaves the old image, the new one or none" {
    var disk: crash.Recorder = try .init(gpa, 1 << 19);
    defer disk.deinit();
    try simple(disk.device(), 'a', 100_000);
    disk.forget();
    const durable = try gpa.dupe(u8, disk.bytes);
    defer gpa.free(durable);
    const scratch = try gpa.alloc(u8, disk.bytes.len);
    defer gpa.free(scratch);
    const contents = try gpa.alloc(u8, 200_000);
    defer gpa.free(contents);
    try simple(disk.device(), 'b', 150_000);
    var prng: std.Random.DefaultPrng = .init(1);
    var cuts: crash.Cuts = .{ .log = disk.log.items, .durable = durable };
    var seen: [3]u32 = @splat(0);
    for (0..disk.log.items.len + 1) |n| for ([_]crash.Cuts.Lost{ .some, .some, .some, .some, .some, .all, .none }) |lost| {
        cuts.at(n, lost, prng.random(), scratch);
        var mem: Mem = .{ .bytes = scratch, .read_only = true };
        var v = iso.Volume.open(gpa, mem.device(), .{}) catch |e| {
            try testing.expectEqual(error.NotIso, e);
            seen[2] += 1;
            continue;
        };
        defer v.deinit();
        const old = v.primary.label[0] == 'A';
        seen[if (old) 0 else 1] += 1;
        var file = try v.lookup("one");
        const got = try v.read(&file, 0, contents);
        try testing.expectEqual(@as(usize, if (old) 100_000 else 150_000), got);
        try testing.expect(std.mem.allEqual(u8, contents[0..got], if (old) 'a' else 'b'));
        try sound(scratch, null);
        try sound(scratch, .joliet);
    };
    for (seen) |x| try testing.expect(x != 0);
}

test "ISO 9660: what cannot be in an image" {
    var disk: [1 << 17]u8 = undefined;
    var mem: Mem = .{ .bytes = &disk };
    const m: Meta = .{ .mode = 0o644 };
    const long: [4096]u8 = @splat('y');
    try testing.expectError(error.BadOption, Builder.init(gpa, mem.device(), m, .{ .label = long[0..33] }));
    var tiny: Mem = .{ .bytes = disk[0..2048] };
    try testing.expectError(error.TooBig, Builder.init(gpa, tiny.device(), m, .{}));
    var b: Builder = try .init(gpa, mem.device(), m, .{});
    defer b.deinit();
    var src: std.Io.Reader = .fixed("text");
    for ([_][]const u8{ "", ".", "..", "a/b", "a\x00" }) |name| try testing.expectError(error.BadName, b.addFile(.root, name, m, &src));
    try testing.expectError(error.NameTooLong, b.addDir(.root, long[0..256], m));
    const file = try b.addFile(.root, "file", m, &src);
    const dir = try b.addDir(.root, "dir", m);
    try testing.expectError(error.NotDirectory, b.addDir(file, "x", m));
    try testing.expectError(error.IsDirectory, b.addLink(.root, "x", dir));
    try testing.expectError(error.BadOption, b.addSpecial(.root, "x", m, .file, 0));
    try testing.expectError(error.BadName, b.addSymlink(.root, "x", m, ""));
    try testing.expectError(error.NameTooLong, b.addSymlink(.root, "x", m, &long));
    var i: u8 = 0;
    // The device is full before long.
    while (i < 100) : (i += 1) {
        const bytes: [4096]u8 = @splat(i + 1);
        src = .fixed(&bytes);
        _ = b.addFile(.root, &.{ 'f', i + 100 }, m, &src) catch |e| {
            try testing.expectEqual(error.TooBig, e);
            break;
        };
    }
    try testing.expectError(error.TooBig, b.finish());

    var c: Builder = try .init(gpa, mem.device(), m, .{});
    defer c.deinit();
    _ = try c.addDir(.root, "same", m);
    _ = try c.addDir(.root, "same", m);
    try testing.expectError(error.AlreadyExists, c.finish());
}

test "ISO 9660: no memory for an image" {
    const S = struct {
        fn all(a: std.mem.Allocator, disk: []u8) !void {
            var mem: Mem = .{ .bytes = disk };
            var b: Builder = try .init(a, mem.device(), .{ .mode = 0o755 }, .{});
            defer b.deinit();
            const d = try b.addDir(.root, "dir", .{ .mode = 0o755, .uid = 5 });
            var src: std.Io.Reader = .fixed(&repeat("small", 20));
            const n = try b.addFile(d, "file", .{ .mode = 0o644 }, &src);
            try b.addLink(.root, "File", n);
            try b.addLink(.root, "file", n);
            _ = try b.addSymlink(.root, "symlink", .{ .mode = 0o777 }, &repeat("dir/file/", 60));
            try b.addBoot(n, .{ .info_table = true });
            _ = try b.finish();
        }
    };
    const disk = try gpa.alloc(u8, 1 << 17);
    defer gpa.free(disk);
    try testing.checkAllAllocationFailures(gpa, S.all, .{disk});
}
