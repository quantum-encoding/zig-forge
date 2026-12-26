const std = @import("std");
const fat = @import("fat.zig");
const fat_check = @import("fat_check.zig");
const fat_mkfs = @import("fat_mkfs.zig");
const Mem = @import("device.zig").Mem;
const model = @import("model.zig").Model(fat);
const hostile = @import("hostile.zig").Hostile(fat);
const crash = @import("crash.zig");
const testing = std.testing;
const gpa = testing.allocator;

test "random changes, and every power cut in them" {
    var stats: model.Stats = .{};
    for (model.setups, 0..) |s, i| for (0..4) |seed|
        try model.run(gpa, .{ .size = s.size, .options = s.options, .seed = 1000 + i * 100 + seed, .steps = 25 }, &stats);
    try testing.expect(stats.cuts > 10000 and stats.refused < stats.steps / 10);
}

test "many random changes without power cuts" {
    var stats: model.Stats = .{};
    for (model.setups, 0..) |s, i| try model.run(gpa, .{ .size = s.size, .options = s.options, .seed = 2000 + i, .steps = 600, .cuts = false }, &stats);
}

test "damaged images" {
    var stats: hostile.Stats = .{};
    for (0..hostile.kinds.len) |k| {
        const clean = try hostile.image(gpa, k);
        defer gpa.free(clean);
        for (0..1500) |seed| try hostile.case(gpa, clean, seed, &stats);
    }
    try testing.expect(stats.sound > 100 and stats.damaged > 1000 and stats.mended > 20);
}

fn small(v: *fat.Volume, mem: *Mem) !void {
    @memset(mem.bytes, 0xaa);
    _ = try fat_mkfs.make(mem.device(), .{ .id = 1, .kind = .fat16, .cluster_size = 2048 });
    v.* = try .open(gpa, mem.device(), .{ .write = true, .now = 1_700_000_000 });
}

fn text(s: []const u8) std.Io.Reader {
    return .fixed(s);
}

test "nothing of what was on the disk before gets into a file or a directory" {
    const bytes = try gpa.alloc(u8, 10 << 20);
    defer gpa.free(bytes);
    var mem: Mem = .{ .bytes = bytes };
    var v: fat.Volume = undefined;
    try small(&v, &mem);
    defer v.deinit();
    var src = text("ten bytes.");
    var n = try v.writeFile(v.root(), "file", &src);
    const at: usize = @intCast(v.geo.clusterAt(n.start));
    try testing.expect(std.mem.allEqual(u8, bytes[at + 10 .. at + 2048], 0));
    try v.write(&n, 5000, "x");
    var buf: [6000]u8 = undefined;
    try testing.expectEqual(@as(usize, 5001), try v.read(&n, 0, &buf));
    try testing.expect(std.mem.allEqual(u8, buf[10..5000], 0));
    const d = try v.makeDir(v.root(), "dir");
    const da: usize = @intCast(v.geo.clusterAt(d.start));
    try testing.expect(std.mem.allEqual(u8, bytes[da + 64 .. da + 2048], 0));
}

test "names from the image are one step of a path, and nothing else" {
    const bytes = try gpa.alloc(u8, 10 << 20);
    defer gpa.free(bytes);
    var mem: Mem = .{ .bytes = bytes };
    var v: fat.Volume = undefined;
    try small(&v, &mem);
    for ([_][]const u8{ "", ".", "..", "a/b", "a\\b", "a:b", "nul\x00", "tab\t", "dot.", "space ", "\xff", "?" }) |bad| {
        var src = text("");
        try testing.expectError(error.BadName, v.writeFile(v.root(), bad, &src));
    }
    var src = text("1");
    _ = try v.writeFile(v.root(), "up and away.txt", &src);
    src = text("2");
    _ = try v.writeFile(v.root(), "SHORT.TXT", &src);
    try v.close();
    v = try .open(gpa, mem.device(), .{});
    const root: usize = @intCast(v.geo.root_start);
    v.deinit();
    // "../and away.txt" as a long name, "../RT" as a short one.
    const long = bytes[root..][0..96];
    long[32 + 1] = '.';
    long[32 + 3] = '.';
    long[32 + 5] = '/';
    bytes[root + 96 ..][0..11].* = "../RT   TXT".*;
    v = try .open(gpa, mem.device(), .{});
    defer v.deinit();
    var it = v.iterate(v.root());
    try testing.expectEqualStrings("UPANDA~1.TXT", (try it.next()).?.name());
    try testing.expectEqualStrings(".._RT.TXT", (try it.next()).?.name());
    try testing.expectEqual(@as(?fat.Node, null), try it.next());
}

test "a directory in itself has an end, and a chain in a circle is damage" {
    const bytes = try gpa.alloc(u8, 10 << 20);
    defer gpa.free(bytes);
    var mem: Mem = .{ .bytes = bytes };
    var v: fat.Volume = undefined;
    try small(&v, &mem);
    defer v.deinit();
    const a = try v.makeDir(v.root(), "a");
    var b = try v.makeDir(try a.asDir(), "b");
    var raw = b.raw;
    std.mem.writeInt(u16, raw[26..28], @intCast(a.start), .little);
    try testing.expectError(error.BadName, v.rename(&a, try b.asDir(), "c", .{ .unordered = true }));
    const at: usize = @intCast(v.geo.clusterAt(a.start));
    bytes[at + 64 ..][0..32].* = raw;
    var c: fat.Volume = try .open(gpa, mem.device(), .{});
    defer c.deinit();
    var w: @import("walk.zig").Walker(fat) = try .init(&c, c.root());
    defer w.deinit();
    _ = try w.next();
    try testing.expectError(error.Corrupt, w.next());
    var r = try fat_check.check(&c);
    defer r.deinit();
    try testing.expect(r.has(.shared_cluster));

    // Two clusters that follow each other in turn, and a size that wants more than there are.
    var src = text(&@as([3000]u8, @splat('x')));
    var n = try v.writeFile(v.root(), "round", &src);
    const second = (try v.follow(n.start)).?;
    try v.setLink(second, n.start);
    n.size = 0xffff_ffff;
    var one: [1]u8 = undefined;
    try testing.expectError(error.Corrupt, v.read(&n, 0xffff_fff0, &one));
}

test "a volume larger than its device is refused" {
    const bytes = try gpa.alloc(u8, 10 << 20);
    defer gpa.free(bytes);
    var mem: Mem = .{ .bytes = bytes };
    var v: fat.Volume = undefined;
    try small(&v, &mem);
    try v.close();
    var cut: Mem = .{ .bytes = bytes[0 .. bytes.len - 512] };
    try testing.expectError(error.NotFat, fat.Volume.open(gpa, cut.device(), .{}));
}

test "many names with the same beginning get short names that differ" {
    const bytes = try gpa.alloc(u8, 10 << 20);
    defer gpa.free(bytes);
    var mem: Mem = .{ .bytes = bytes };
    var v: fat.Volume = undefined;
    try small(&v, &mem);
    const d = try (try v.makeDir(v.root(), "d")).asDir();
    for (0..700) |i| {
        var name: [40]u8 = undefined;
        var src = text("");
        const n = try v.writeFile(d, try std.fmt.bufPrint(&name, "same beginning {d}", .{i}), &src);
        if (i == 0) try testing.expectEqualStrings("SAMEBE~1   ", n.raw[0..11]);
        // Its short name finds it too.
        const u = @import("fat_format.zig").showShort(&n.raw);
        var buf: [765]u8 = undefined;
        try testing.expectEqual(n.slot, (try v.find(d, @import("names.zig").toUtf8(&buf, u.slice()))).?.slot);
    }
    var r = try fat_check.check(&v);
    defer r.deinit();
    try testing.expectEqual(@as(u64, 0), r.damage);
    try v.close();
}

test "no memory: an error, and the volume is as sound as after a power cut" {
    const bytes = try gpa.alloc(u8, 10 << 20);
    defer gpa.free(bytes);
    const clean = try gpa.alloc(u8, 10 << 20);
    defer gpa.free(clean);
    var mem: Mem = .{ .bytes = clean };
    var v: fat.Volume = undefined;
    try small(&v, &mem);
    try v.close();
    var fail_at: usize = 0;
    while (true) : (fail_at += 1) {
        @memcpy(bytes, clean);
        var m: Mem = .{ .bytes = bytes };
        var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = fail_at });
        const done = steps(failing.allocator(), &m);
        var c: fat.Volume = try .open(gpa, m.device(), .{ .write = true });
        defer c.deinit();
        var r = try fat_check.repair(&c);
        defer r.deinit();
        try testing.expectEqual(@as(u64, 0), r.damage);
        done catch |e| {
            try testing.expectEqual(error.OutOfMemory, e);
            continue;
        };
        break;
    }
    try testing.expect(fail_at > 5);
}

fn steps(a: std.mem.Allocator, m: *Mem) !void {
    var v: fat.Volume = try .open(a, m.device(), .{ .write = true });
    defer v.deinit();
    const d = try (try v.makeDir(v.root(), "a directory")).asDir();
    for (0..40) |i| {
        var name: [60]u8 = undefined;
        var src = text("some text");
        _ = try v.writeFile(d, try std.fmt.bufPrint(&name, "a file with a long name, to fill it {d}", .{i}), &src);
    }
    const n = (try v.find(d, "a file with a long name, to fill it 7")).?;
    var x = try v.rename(&n, v.root(), "elsewhere", .{});
    try v.write(&x, 9000, "more");
    try v.remove(&x);
}

test "a volume is marked while it is changed, in both places" {
    const bytes = try gpa.alloc(u8, 10 << 20);
    defer gpa.free(bytes);
    var mem: Mem = .{ .bytes = bytes };
    var v: fat.Volume = undefined;
    try small(&v, &mem);
    defer v.deinit();
    const fat_at: usize = @intCast(v.geo.fat_start);
    try testing.expectEqual([2]u8{ 0, 0xff }, [2]u8{ bytes[37], bytes[fat_at + 3] });
    var src = text("x");
    _ = try v.writeFile(v.root(), "x", &src);
    try testing.expectEqual([2]u8{ 1, 0x7f }, [2]u8{ bytes[37], bytes[fat_at + 3] });
    var other: fat.Volume = try .open(gpa, mem.device(), .{});
    try testing.expect(other.was_dirty);
    other.deinit();
    try v.sync();
    try testing.expectEqual([2]u8{ 0, 0xff }, [2]u8{ bytes[37], bytes[fat_at + 3] });
}

test "an entry that has changed since it was looked up is refused" {
    const bytes = try gpa.alloc(u8, 10 << 20);
    defer gpa.free(bytes);
    var mem: Mem = .{ .bytes = bytes };
    var v: fat.Volume = undefined;
    try small(&v, &mem);
    defer v.deinit();
    var src = text("one");
    var n = try v.writeFile(v.root(), "file", &src);
    const old = n;
    try v.write(&n, 0, "two and more");
    var stale = old;
    try testing.expectError(error.Stale, v.write(&stale, 0, "x"));
    try testing.expectError(error.Stale, v.remove(&old));
    try testing.expectError(error.Stale, v.rename(&old, v.root(), "new", .{}));
    try v.remove(&n);
    try testing.expectError(error.Stale, v.remove(&n));
}

test "names in other letters, and long names with their parts in the wrong order" {
    const bytes = try gpa.alloc(u8, 10 << 20);
    defer gpa.free(bytes);
    var mem: Mem = .{ .bytes = bytes };
    var v: fat.Volume = undefined;
    try small(&v, &mem);
    var src = text("");
    _ = try v.writeFile(v.root(), "école ж and more", &src);
    try testing.expect(try v.find(v.root(), "ÉCOLE Ж AND MORE") != null);
    const root: usize = @intCast(v.geo.root_start);
    try v.close();
    const a = bytes[root..][0..32];
    const b = bytes[root + 32 ..][0..32];
    std.mem.swap([32]u8, a, b);
    // The mark of the last part stays with the first slot.
    a[0] |= 0x40;
    b[0] &= 0xbf;
    // Both parts full, so that nothing but the numbers tells.
    for ([_]usize{ 1, 3, 5, 7, 9, 14, 16, 18, 20, 22, 24, 28, 30 }) |i| for ([_]*[32]u8{ a, b }) |s| std.mem.writeInt(u16, s[i..][0..2], 'x', .little);
    v = try .open(gpa, mem.device(), .{});
    defer v.deinit();
    var it = v.iterate(v.root());
    try testing.expectEqualStrings("_COLE_~1", (try it.next()).?.name());
}

test "clusters without an entry in the FAT do not exist" {
    const bytes = try gpa.alloc(u8, 10 << 20);
    defer gpa.free(bytes);
    var mem: Mem = .{ .bytes = bytes };
    var v: fat.Volume = undefined;
    try small(&v, &mem);
    const g = v.geo;
    v.deinit();
    std.mem.writeInt(u16, bytes[19..21], 0, .little);
    std.mem.writeInt(u32, bytes[32..36], 60000 * 4, .little);
    const more: fat.Geometry = try .parse(bytes[0..512], 1 << 40);
    try testing.expect(more.clusters > g.clusters);
    try testing.expectEqual(g.fat_len / 2, more.entries());
}

test "a long name whose file was renamed by a driver without long names is dropped" {
    const bytes = try gpa.alloc(u8, 10 << 20);
    defer gpa.free(bytes);
    var mem: Mem = .{ .bytes = bytes };
    var v: fat.Volume = undefined;
    try small(&v, &mem);
    var src = text("");
    const n = try v.writeFile(v.root(), "some long name", &src);
    try testing.expectEqual(n.first + 2, n.slot);
    const at = @as(usize, @intCast(v.geo.root_start)) + n.slot * 32;
    try v.close();
    bytes[at..][0..11].* = "OTHER   TXT".*;
    v = try .open(gpa, mem.device(), .{});
    defer v.deinit();
    try testing.expect(try v.find(v.root(), "some long name") == null);
    try testing.expectEqual(n.slot, (try v.find(v.root(), "OTHER.TXT")).?.first);
}

test "a FAT12 directory whose link lies in two sectors grows, and every power cut in that" {
    // Of clusters 341 and 682 the one has the low bits in the first sector, the other the high ones.
    for ([_]u32{ 341, 682 }) |start| for ([_]u32{ 0x20, 0x31, 0x100, 0x155 }) |hint| {
        var disk: crash.Recorder = try .init(gpa, 720 * 1024);
        defer disk.deinit();
        _ = try fat_mkfs.make(disk.device(), .{ .id = 1, .kind = .fat12, .cluster_size = 512 });
        var v: fat.Volume = try .open(gpa, disk.device(), .{ .write = true });
        defer v.deinit();
        v.tidy = false;
        v.hint = start;
        const d = try (try v.makeDir(v.root(), "d")).asDir();
        try testing.expect(d.start == start and v.straddles(start));
        for (0..14) |i| {
            var src = text("");
            _ = try v.writeFile(d, &.{'A' + @as(u8, @intCast(i))}, &src);
        }
        try v.barrier();
        disk.forget();
        const durable = try gpa.dupe(u8, disk.bytes);
        defer gpa.free(durable);
        const scratch = try gpa.alloc(u8, disk.bytes.len);
        defer gpa.free(scratch);
        v.hint = hint;
        var src = text("");
        _ = try v.writeFile(d, "Z", &src);
        try v.barrier();
        try testing.expect(try v.follow(start) != null);

        var prng: std.Random.DefaultPrng = .init(start + hint);
        var cuts: crash.Cuts = .{ .log = disk.log.items, .durable = durable };
        for (0..disk.log.items.len + 1) |n| for (0..12) |_| {
            cuts.at(n, .some, prng.random(), scratch);
            var mem: Mem = .{ .bytes = scratch };
            var c: fat.Volume = try .open(gpa, mem.device(), .{});
            defer c.deinit();
            var r = try fat_check.check(&c);
            defer r.deinit();
            try testing.expectEqual(@as(u64, 0), r.damage);
        };
    };
}

test "a directory's own entry that calls itself a long name is damage, not a leftover" {
    const bytes = try gpa.alloc(u8, 10 << 20);
    defer gpa.free(bytes);
    var mem: Mem = .{ .bytes = bytes };
    var v: fat.Volume = undefined;
    try small(&v, &mem);
    const d = try v.makeDir(v.root(), "d");
    const at: usize = @intCast(v.geo.clusterAt(d.start));
    try v.close();
    bytes[at + 11] = 0x0f;
    v = try .open(gpa, mem.device(), .{ .write = true });
    defer v.deinit();
    var r = try fat_check.repair(&v);
    defer r.deinit();
    try testing.expect(r.has(.dot_entries));
    try testing.expectEqual(@as(u8, '.'), bytes[at]);
}

test "a chain in a circle on a stick that forgets what is written" {
    try hostile.forgetful(gpa);
}

test "a short name that is no step of a path is no file" {
    for ([_]*const [11]u8{ "           ", ".          ", "..         ", ". .        " }) |name| {
        const bytes = try gpa.alloc(u8, 200 * 1024);
        defer gpa.free(bytes);
        @memset(bytes, 0);
        var mem: Mem = .{ .bytes = bytes };
        _ = try fat.mkfs.make(mem.device(), .{ .id = 1, .kind = .fat12 });
        var v: fat.Volume = try .open(gpa, mem.device(), .{ .write = true });
        for ([_][]const u8{ "FIRST", "SECOND", "THIRD" }) |n| {
            var src: std.Io.Reader = .fixed("x");
            _ = try v.writeFile(v.root(), n, &src);
        }
        try v.close();
        const at = std.mem.indexOf(u8, bytes, "SECOND     ").?;
        @memcpy(bytes[at..][0..11], name);
        v = try .open(gpa, mem.device(), .{});
        defer v.deinit();
        var it = v.iterate(v.root());
        try std.testing.expectEqualStrings("FIRST", (try it.next()).?.name());
        const second = (try it.next()).?;
        // ". .        " is a name of its own: a dot, a space and a dot.
        if (name[1] == ' ' and name[2] == '.') {
            try std.testing.expectEqualStrings(". .", second.name());
            continue;
        }
        try std.testing.expectEqualStrings("THIRD", second.name());
        try std.testing.expectEqual(null, try it.next());
        // Its cluster is not free, and mending does not make it so.
        var writer: fat.Volume = try .open(gpa, mem.device(), .{ .write = true });
        defer writer.deinit();
        const before = std.hash.Wyhash.hash(0, bytes);
        var rep = try fat.repair(&writer);
        defer rep.deinit();
        try testing.expect(rep.damage != 0);
        try testing.expectEqual(before, std.hash.Wyhash.hash(0, bytes));
    }
}

test "the attributes of a directory change, and it stays one" {
    const bytes = try gpa.alloc(u8, 8 << 20);
    defer gpa.free(bytes);
    @memset(bytes, 0);
    var mem: Mem = .{ .bytes = bytes };
    _ = try fat.mkfs.make(mem.device(), .{ .id = 1 });
    var v: fat.Volume = try .open(gpa, mem.device(), .{ .write = true });
    defer v.deinit();
    var d = try v.makeDir(v.root(), "a directory");
    var src: std.Io.Reader = .fixed("inside");
    _ = try v.writeFile(try d.asDir(), "file", &src);
    const A = fat.Attr;
    for ([_]u8{ A.hidden, 0, A.read_only | A.system, 0xff, A.archive }) |a| {
        try v.setMeta(&d, a, null);
        try testing.expectEqual(a & A.settable | A.directory, d.attributes());
        d = (try v.find(v.root(), "a directory")).?;
        try testing.expectEqual(a & A.settable | A.directory, d.attributes());
        try testing.expect(try v.find(try d.asDir(), "file") != null);
    }
    var rep = try fat.check(&v);
    defer rep.deinit();
    try testing.expectEqual(0, rep.damage);
}

test "the upper four bits of an entry in the FAT of FAT32 stay" {
    const bytes = try gpa.alloc(u8, 8 << 20);
    defer gpa.free(bytes);
    @memset(bytes, 0);
    var mem: Mem = .{ .bytes = bytes };
    _ = try fat.mkfs.make(mem.device(), .{ .id = 1, .kind = .fat32, .cluster_size = 512 });
    var v: fat.Volume = try .open(gpa, mem.device(), .{ .write = true });
    const at: usize = @intCast(v.geo.fat_start);
    v.deinit();
    // Of every cluster that is free.
    for (3..200) |n| bytes[at + n * 4 + 3] |= 0xa0;
    v = try .open(gpa, mem.device(), .{ .write = true });
    var src: std.Io.Reader = .fixed(&@as([5000]u8, @splat(1)));
    const n = try v.writeFile(v.root(), "a", &src);
    try v.barrier();
    try testing.expect(std.mem.readInt(u32, bytes[at + n.start * 4 ..][0..4], .little) & 0x0fff_ffff != 0);
    for (3..200) |k| try testing.expectEqual(0xa0, bytes[at + k * 4 + 3] & 0xf0);
    try v.remove(&n);
    try v.close();
    for (3..200) |k| try testing.expectEqual([4]u8{ 0, 0, 0, 0xa0 }, bytes[at + k * 4 ..][0..4].*);
}
