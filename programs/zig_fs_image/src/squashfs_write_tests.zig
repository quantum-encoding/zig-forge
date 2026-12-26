//! What the builder makes, read back and compared with what went in. That others read the same is
//! for tools/anchors_squashfs.py to show.

const std = @import("std");
const testing = std.testing;
const sq = @import("squashfs.zig");
const f = @import("squashfs_format.zig");
const crash = @import("crash.zig");
const Mem = @import("device.zig").Mem;
const Walker = @import("walk.zig").Walker(sq);
const gpa = testing.allocator;
const Builder = sq.Builder;
const Options = sq.write.Options;
const Meta = sq.write.Meta;

/// `s`, `n` times.
fn repeat(comptime s: []const u8, comptime n: usize) []const u8 {
    const all = comptime blk: {
        @setEvalBranchQuota(20000);
        var out: [s.len * n]u8 = undefined;
        for (&out, 0..) |*c, i| c.* = s[i % s.len];
        break :blk out;
    };
    return &all;
}

fn sound(bytes: []u8) !void {
    var mem: Mem = .{ .bytes = bytes, .read_only = true };
    var v: sq.Volume = try .open(gpa, mem.device(), .{});
    defer v.deinit();
    var r = try sq.check(&v);
    defer r.deinit();
    for (r.problems.items) |p| std.debug.print("{any}\n", .{p});
    try testing.expectEqual(@as(u64, 0), r.damage);
}

const Want = struct { kind: sq.Kind, meta: Meta, data: []const u8 = "", rdev: u32 = 0, links: u32 = 1 };

const attributes = [_][]const sq.write.Xattr{ &.{}, &.{}, &.{.{ .name = "user.a", .value = "value" }}, &.{ .{ .name = "security.capability", .value = "\x00\x01" }, .{ .name = "trusted.long", .value = repeat("z", 9000) } } };

const Tree = struct {
    arena: std.heap.ArenaAllocator = .init(gpa),
    files: std.StringArrayHashMapUnmanaged(Want) = .empty,

    fn deinit(t: *Tree) void {
        t.arena.deinit();
    }

    /// Fill `b` with random things, and remember them.
    fn fill(t: *Tree, b: *Builder, r: std.Random, count: usize, bs: usize) !void {
        const a = t.arena.allocator();
        var dirs: std.ArrayList(struct { id: sq.write.Id, path: []const u8 }) = .empty;
        try dirs.append(a, .{ .id = .root, .path = "" });
        var files: std.ArrayList(struct { id: sq.write.Id, path: []const u8 }) = .empty;
        for (0..count) |i| {
            const d = dirs.items[r.uintLessThan(usize, dirs.items.len)];
            const name = try std.fmt.allocPrint(a, "{d}{s}", .{ i, repeat("x", 240)[0 .. r.uintLessThan(usize, 12) * r.uintLessThan(usize, 20)] });
            const path = if (d.path.len == 0) name else try std.mem.concat(a, u8, &.{ d.path, "/", name });
            const ids = [_]u32{ 0, 1000, 65534, 4_000_000_000 };
            const m: Meta = .{ .mode = r.int(u12), .uid = ids[r.uintLessThan(usize, 4)], .gid = ids[r.uintLessThan(usize, 4)], .mtime = r.int(u32), .xattrs = attributes[r.uintLessThan(usize, 4)] };
            switch (r.uintLessThan(u32, 12)) {
                0, 1 => {
                    const id = try b.addDir(d.id, name, m);
                    try dirs.append(a, .{ .id = id, .path = path });
                    try t.files.put(a, path, .{ .kind = .directory, .meta = m });
                },
                2 => {
                    const to = repeat("../", 40)[0 .. 1 + r.uintLessThan(usize, 119)];
                    _ = try b.addSymlink(d.id, name, m, to);
                    try t.files.put(a, path, .{ .kind = .symlink, .meta = m, .data = to });
                },
                3 => {
                    const kinds = [_]sq.Kind{ .fifo, .socket, .block_device, .char_device };
                    const kind = kinds[r.uintLessThan(usize, 4)];
                    const rdev = if (kind == .fifo or kind == .socket) 0 else r.int(u32);
                    _ = try b.addSpecial(d.id, name, m, kind, rdev);
                    try t.files.put(a, path, .{ .kind = kind, .meta = m, .rdev = rdev });
                },
                4 => if (files.items.len != 0) {
                    const to = files.items[r.uintLessThan(usize, files.items.len)];
                    try b.addLink(d.id, name, to.id);
                    var w = t.files.get(to.path).?;
                    w.links += 1;
                    for (t.files.values()) |*x| if (x.data.ptr == w.data.ptr and x.links + 1 == w.links) {
                        x.links += 1;
                    };
                    try t.files.put(a, path, w);
                },
                else => {
                    const sizes = [_]usize{ 0, 1, bs - 1, bs, bs + 1, 3 * bs, r.uintLessThan(usize, 5 * bs), r.uintLessThan(usize, 300), r.uintLessThan(usize, 300) };
                    // Of its own, for the hard links to tell them apart.
                    const data = try a.alloc(u8, sizes[r.uintLessThan(usize, sizes.len)] + 1);
                    const bytes = data[0 .. data.len - 1];
                    switch (r.uintLessThan(u32, 4)) {
                        0 => r.bytes(bytes),
                        1 => @memset(bytes, 0),
                        2 => for (bytes, 0..) |*c, k| {
                            c.* = @truncate(k / 7);
                        },
                        else => {
                            @memset(bytes, 0);
                            if (bytes.len != 0) bytes[r.uintLessThan(usize, bytes.len)] = 1;
                        },
                    }
                    var src: std.Io.Reader = .fixed(bytes);
                    const id = try b.addFile(d.id, name, m, &src);
                    try files.append(a, .{ .id = id, .path = path });
                    try t.files.put(a, path, .{ .kind = .file, .meta = m, .data = bytes });
                },
            }
        }
    }

    fn compare(t: *Tree, bytes: []u8) !void {
        var mem: Mem = .{ .bytes = bytes, .read_only = true };
        var v: sq.Volume = try .open(gpa, mem.device(), .{});
        defer v.deinit();
        var w: Walker = try .init(&v, v.root());
        defer w.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var n_seen: usize = 0;
        while (try w.next()) |found| {
            var n = found;
            n_seen += 1;
            errdefer std.debug.print("at {s}\n", .{w.path.items});
            const want = t.files.get(w.path.items) orelse return error.TestUnexpectedResult;
            try testing.expectEqual(want.kind, n.kind);
            try testing.expectEqual(want.meta.mode, n.mode);
            try testing.expectEqual(want.meta.uid, n.uid);
            try testing.expectEqual(want.meta.gid, n.gid);
            try testing.expectEqual(want.meta.mtime, n.mtime);
            try testing.expectEqual(want.rdev, n.rdev);
            if (n.kind != .directory) try testing.expectEqual(want.links, n.links);
            _ = arena.reset(.retain_capacity);
            const buf = try arena.allocator().alloc(u8, @intCast(n.size));
            switch (n.kind) {
                .file => {
                    try testing.expectEqual(buf.len, try v.read(&n, 0, buf));
                    try testing.expectEqualSlices(u8, want.data, buf);
                },
                .symlink => try testing.expectEqualStrings(want.data, try v.target(&n, buf)),
                else => {},
            }
            var it = try v.xattrs(&n);
            for (want.meta.xattrs) |x| {
                const got = (try it.next(arena.allocator())).?;
                try testing.expectEqualStrings(x.name, got.name);
                try testing.expectEqualStrings(x.value, got.value);
            }
            try testing.expectEqual(null, try it.next(arena.allocator()));
        }
        try testing.expectEqual(t.files.count(), n_seen);
    }
};

const ways = [_]Options{
    .{ .block_size = 4096 },
    .{ .block_size = 4096, .compression = .gzip },
    .{ .block_size = 4096, .compression = null, .exports = false },
    .{ .block_size = 16384, .compression = .gzip, .level = 1 },
    .{ .block_size = 32768, .level = 1, .exports = false },
};

test "SquashFS: random trees are in the image as they went in" {
    const disk = try gpa.alloc(u8, 24 << 20);
    defer gpa.free(disk);
    for (0..15) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        var prng: std.Random.DefaultPrng = .init(seed);
        const o = ways[seed % ways.len];
        @memset(disk, 0xaa);
        var mem: Mem = .{ .bytes = disk };
        var b: Builder = try .init(gpa, mem.device(), .{ .mode = 0o755 }, o);
        defer b.deinit();
        var t: Tree = .{};
        defer t.deinit();
        try t.fill(&b, prng.random(), ([_]usize{ 0, 5, 100, 400 })[seed % 4], o.block_size);
        const used: usize = @intCast(try b.finish());
        const whole = disk[0..std.mem.alignForward(usize, used, 4096)];
        try sound(whole);
        try t.compare(whole);
    }
}

test "SquashFS: a large directory is found through its index" {
    const disk = try gpa.alloc(u8, 8 << 20);
    defer gpa.free(disk);
    var mem: Mem = .{ .bytes = disk };
    var b: Builder = try .init(gpa, mem.device(), .{ .mode = 0o755 }, .{ .compression = null });
    defer b.deinit();
    const d = try b.addDir(.root, "many", .{ .mode = 0o755 });
    var buf: [64]u8 = undefined;
    for (0..5000) |i| {
        var src: std.Io.Reader = .fixed("");
        // Not in the order that they have in the image.
        _ = try b.addFile(d, try std.fmt.bufPrint(&buf, "file number {d:0>5} of many", .{i * 2741 % 5000}), .{ .mode = 0o644 }, &src);
    }
    _ = try b.finish();
    try sound(disk);
    var v: sq.Volume = try .open(gpa, mem.device(), .{});
    defer v.deinit();
    const n = try v.lookup("many");
    // One for each block after the first: the listing starts at the beginning of a block.
    try testing.expectEqual(@as(u32, n.dir.len / f.meta_size), n.indexes);
    var c = n.tail;
    for (0..n.indexes) |_| {
        var h: [12]u8 = undefined;
        try v.take(&c, &h);
        const off = std.mem.readInt(u32, h[0..4], .little);
        const block = std.mem.readInt(u32, h[4..8], .little);
        const name = buf[0 .. std.mem.readInt(u32, h[8..12], .little) + 1];
        try v.take(&c, name);
        // As Linux does it: go on from there, and find that name first.
        var it = v.iterate(.{ .ref = 0, .block = block, .off = @intCast((n.dir.off + off) % f.meta_size), .len = n.dir.len - off });
        const e = (try it.entry()).?;
        try testing.expectEqualStrings(name, e.name());
    }
}

test "SquashFS: the same contents are stored once" {
    const disk = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(disk);
    var mem: Mem = .{ .bytes = disk };
    var b: Builder = try .init(gpa, mem.device(), .{ .mode = 0o755 }, .{ .block_size = 4096, .compression = null });
    defer b.deinit();
    const bytes = try gpa.alloc(u8, 300_000);
    defer gpa.free(bytes);
    const got = try gpa.alloc(u8, 300_000);
    defer gpa.free(got);
    var prng: std.Random.DefaultPrng = .init(1);
    prng.random().bytes(bytes);
    // More than the buffer for output has: the second begins in what the device has by then.
    var buf: [40]u8 = undefined;
    for ([_][]const u8{ "a", "b", "c" }) |name| {
        var src: std.Io.Reader = .fixed(bytes);
        _ = try b.addFile(.root, name, .{ .mode = 0o644 }, &src);
        src = .fixed(bytes[0..100]);
        _ = try b.addFile(.root, try std.fmt.bufPrint(&buf, "{s} small", .{name}), .{ .mode = 0o644 }, &src);
    }
    var src: std.Io.Reader = .fixed(bytes[0..9000]);
    _ = try b.addFile(.root, "last", .{ .mode = 0o644 }, &src);
    const used = try b.finish();
    try testing.expect(used < 300_000 + 9000 + 2000);
    try sound(disk);
    var v: sq.Volume = try .open(gpa, mem.device(), .{});
    defer v.deinit();
    for ([_]struct { []const u8, usize }{ .{ "a", 300_000 }, .{ "c", 300_000 }, .{ "last", 9000 }, .{ "b small", 100 } }) |x| {
        var n = try v.lookup(x[0]);
        try testing.expectEqual(x[1], try v.read(&n, 0, got));
        try testing.expectEqualSlices(u8, bytes[0..x[1]], got[0..x[1]]);
    }
}

/// What file `i` of `simple` has.
fn byte(c: u8, i: usize, at: usize) u8 {
    return c +% @as(u8, @truncate(at / 512 * i));
}

/// An image with two files of `size` bytes.
fn simple(dev: @import("device.zig").Device, c: u8, size: usize) !void {
    var b: Builder = try .init(gpa, dev, .{ .mode = 0o755 }, .{ .block_size = 4096, .compression = null, .time = c });
    defer b.deinit();
    for ([_][]const u8{ "one", "two" }, 0..) |name, i| {
        const bytes = try gpa.alloc(u8, size);
        defer gpa.free(bytes);
        for (bytes, 0..) |*x, k| x.* = byte(c, i, k);
        var src: std.Io.Reader = .fixed(bytes);
        _ = try b.addFile(.root, name, .{ .mode = 0o644 }, &src);
    }
    _ = try b.finish();
}

test "SquashFS: a power cut leaves the old image, the new one or none" {
    var disk: crash.Recorder = try .init(gpa, 1 << 19);
    defer disk.deinit();
    try simple(disk.device(), 'a', 100_000);
    disk.forget();
    const durable = try gpa.dupe(u8, disk.bytes);
    defer gpa.free(durable);
    const scratch = try gpa.alloc(u8, disk.bytes.len);
    defer gpa.free(scratch);
    try simple(disk.device(), 'b', 150_000);
    var prng: std.Random.DefaultPrng = .init(1);
    var cuts: crash.Cuts = .{ .log = disk.log.items, .durable = durable };
    const contents = try gpa.alloc(u8, 200_000);
    defer gpa.free(contents);
    var seen: [3]u32 = @splat(0);
    for (0..disk.log.items.len + 1) |n| for ([_]crash.Cuts.Lost{ .some, .some, .some, .all, .none }) |lost| {
        cuts.at(n, lost, prng.random(), scratch);
        var mem: Mem = .{ .bytes = scratch, .read_only = true };
        var v = sq.Volume.open(gpa, mem.device(), .{}) catch |e| {
            try testing.expectEqual(error.NotSquashfs, e);
            seen[2] += 1;
            continue;
        };
        defer v.deinit();
        const old = v.super.time == 'a';
        seen[if (old) 0 else 1] += 1;
        for ([_][]const u8{ "one", "two" }, 0..) |name, i| {
            var file = try v.lookup(name);
            const got = try v.read(&file, 0, contents);
            try testing.expectEqual(@as(usize, if (old) 100_000 else 150_000), got);
            for (contents[0..got], 0..) |x, k| try testing.expectEqual(byte(if (old) 'a' else 'b', i, k), x);
        }
        try sound(scratch);
    };
    for (seen) |x| try testing.expect(x != 0);
}

test "SquashFS: what cannot be in an image" {
    var disk: [1 << 16]u8 = undefined;
    var mem: Mem = .{ .bytes = &disk };
    const m: Meta = .{ .mode = 0o644 };
    try testing.expectError(error.BadOption, Builder.init(gpa, mem.device(), m, .{ .block_size = 5000 }));
    try testing.expectError(error.BadOption, Builder.init(gpa, mem.device(), m, .{ .block_size = 2 << 20 }));
    try testing.expectError(error.BadOption, Builder.init(gpa, mem.device(), m, .{ .level = 0 }));
    try testing.expectError(error.BadOption, Builder.init(gpa, mem.device(), m, .{ .compression = .gzip, .level = 10 }));
    try testing.expectError(error.UnsupportedCompression, Builder.init(gpa, mem.device(), m, .{ .compression = .xz }));
    var b: Builder = try .init(gpa, mem.device(), m, .{ .compression = null, .block_size = 4096 });
    defer b.deinit();
    var src: std.Io.Reader = .fixed("text");
    for ([_][]const u8{ "", ".", "..", "a/b", "a\x00" }) |name| try testing.expectError(error.BadName, b.addFile(.root, name, m, &src));
    try testing.expectError(error.NameTooLong, b.addDir(.root, repeat("x", 256), m));
    const file = try b.addFile(.root, "file", m, &src);
    const dir = try b.addDir(.root, "dir", m);
    try testing.expectError(error.NotDirectory, b.addDir(file, "x", m));
    try testing.expectError(error.IsDirectory, b.addLink(.root, "x", dir));
    try testing.expectError(error.BadOption, b.addSpecial(.root, "x", m, .file, 0));
    try testing.expectError(error.BadName, b.addSymlink(.root, "x", m, ""));
    try testing.expectError(error.NameTooLong, b.addSymlink(.root, "x", m, repeat("y", 4096)));
    try testing.expectError(error.BadName, b.addDir(.root, "x", .{ .mode = 0, .xattrs = &.{.{ .name = "system.x", .value = "" }} }));
    src = .fixed(&@as([4096]u8, @splat(1)));
    var i: u8 = 0;
    // The device is full before long.
    while (i < 100) : (i += 1) {
        var bytes: [4096]u8 = @splat(i + 1);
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

test "SquashFS: no more owners than there are numbers for" {
    const disk = try gpa.alloc(u8, 8 << 20);
    defer gpa.free(disk);
    var mem: Mem = .{ .bytes = disk };
    var b: Builder = try .init(gpa, mem.device(), .{ .mode = 0o755 }, .{ .level = 1 });
    defer b.deinit();
    var buf: [16]u8 = undefined;
    for (1..65535) |i| _ = try b.addSpecial(.root, try std.fmt.bufPrint(&buf, "{d}", .{i}), .{ .mode = 0o600, .uid = @intCast(i * 60000) }, .fifo, 0);
    try testing.expectError(error.TooBig, b.addDir(.root, "x", .{ .mode = 0, .uid = 1 }));
    _ = try b.addDir(.root, "x", .{ .mode = 0, .uid = 65534 * 60000 });
    _ = try b.finish();
    try sound(disk);
    var v: sq.Volume = try .open(gpa, mem.device(), .{});
    defer v.deinit();
    try testing.expectEqual(65534 * 60000, (try v.lookup("65534")).uid);
}

test "SquashFS: no memory for an image" {
    const S = struct {
        fn all(a: std.mem.Allocator, disk: []u8, o: Options) !void {
            var mem: Mem = .{ .bytes = disk };
            var b: Builder = try .init(a, mem.device(), .{ .mode = 0o755 }, o);
            defer b.deinit();
            const d = try b.addDir(.root, "dir", .{ .mode = 0o755, .uid = 5, .xattrs = &.{.{ .name = "user.x", .value = "y" }} });
            var bytes: [9000]u8 = @splat('t');
            var src: std.Io.Reader = .fixed(&bytes);
            const n = try b.addFile(d, "file", .{ .mode = 0o644 }, &src);
            src = .fixed("small");
            _ = try b.addFile(d, "small", .{ .mode = 0o644 }, &src);
            try b.addLink(.root, "link", n);
            _ = try b.addSymlink(.root, "symlink", .{ .mode = 0o777 }, "dir/file");
            _ = try b.finish();
        }
    };
    const disk = try gpa.alloc(u8, 1 << 16);
    defer gpa.free(disk);
    for ([_]Options{ .{ .block_size = 4096, .level = 1 }, .{ .block_size = 4096, .compression = .gzip } }) |o| try testing.checkAllAllocationFailures(gpa, S.all, .{ disk, o });
}
