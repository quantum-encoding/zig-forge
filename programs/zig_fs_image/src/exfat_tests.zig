const std = @import("std");
const exfat = @import("exfat.zig");
const f = @import("exfat_format.zig");
const Mem = @import("device.zig").Mem;
const crash = @import("crash.zig");
const Walker = @import("walk.zig").Walker(exfat);
const wr = @import("bytes.zig").wr;
const model = @import("model.zig").Model(exfat);
const hostile = @import("hostile.zig").Hostile(exfat);
const testing = std.testing;
const gpa = testing.allocator;

test "exFAT: random changes, and every power cut in them" {
    var stats: model.Stats = .{};
    for (model.setups, 0..) |s, i| for (0..4) |seed|
        try model.run(gpa, .{ .size = s.size, .options = s.options, .seed = 1000 + i * 100 + seed, .steps = 25 }, &stats);
    try testing.expect(stats.cuts > 10000 and stats.refused < stats.steps / 10);
}

test "exFAT: many random changes without power cuts" {
    var stats: model.Stats = .{};
    for (model.setups, 0..) |s, i| for (0..2) |seed|
        try model.run(gpa, .{ .size = s.size, .options = s.options, .seed = 2000 + i * 2 + seed * 101, .steps = 400, .cuts = false }, &stats);
}

test "exFAT: damaged images" {
    var stats: hostile.Stats = .{};
    for (0..hostile.kinds.len) |k| {
        const clean = try hostile.image(gpa, k);
        defer gpa.free(clean);
        for (0..1500) |seed| try hostile.case(gpa, clean, seed, &stats);
    }
    try testing.expect(stats.sound > 100 and stats.damaged > 1000 and stats.mended > 20);
}

fn small(v: *exfat.Volume, mem: *Mem) !void {
    @memset(mem.bytes, 0xaa);
    _ = try exfat.mkfs.make(mem.device(), .{ .id = 1, .cluster_size = 512 });
    v.* = try .open(gpa, mem.device(), .{ .write = true, .now = 1_700_000_000 });
}

test "exFAT: directories with many clusters, in a row and not" {
    const bytes = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(bytes);
    var mem: Mem = .{ .bytes = bytes };
    var v: exfat.Volume = undefined;
    try small(&v, &mem);
    defer v.deinit();
    const dirs = [_]exfat.Dir{ try (try v.makeDir(v.root(), "a")).asDir(), try (try v.makeDir(v.root(), "b")).asDir(), v.root() };
    for (0..200) |i| for (dirs, 0..) |d, k| {
        // One grows alone first.
        if (k != 0 and i < 100) continue;
        var src: std.Io.Reader = .fixed(if (i % 7 == 0) "contents" else "");
        var name: [40]u8 = undefined;
        _ = try v.writeFile(d, try std.fmt.bufPrint(&name, "a file with number {d}", .{i}), &src);
    };
    try v.sync();
    var r = try exfat.check(&v);
    defer r.deinit();
    try testing.expectEqual(@as(usize, 0), r.problems.items.len);
    try testing.expectEqual(@as(u64, 400), r.files);
}

fn text(s: []const u8) std.Io.Reader {
    return .fixed(s);
}

const Pair = struct {
    bytes: []u8,
    mem: Mem,
    v: exfat.Volume,

    /// Fills in place: the volume points at the device.
    fn init(p: *Pair) !void {
        p.bytes = try gpa.alloc(u8, 1 << 20);
        p.mem = .{ .bytes = p.bytes };
        try small(&p.v, &p.mem);
    }
    fn deinit(p: *Pair) void {
        p.v.deinit();
        gpa.free(p.bytes);
    }
    /// The entries of a file in the root, on the disk. All roots here have one cluster.
    fn set(p: *Pair, n: *const exfat.Node) []f.Slot {
        const root: usize = @intCast(p.v.geo.clusterAt(p.v.geo.root_cluster));
        std.debug.assert(n.dir.is_root and n.first + n.count <= 16);
        return @ptrCast(p.bytes[root + n.first * 32 ..][0 .. n.count * 32]);
    }
    fn reopen(p: *Pair, write: bool) !void {
        const v: exfat.Volume = try .open(gpa, p.mem.device(), .{ .write = write });
        p.v.deinit();
        p.v = v;
    }
};

test "exFAT: nothing of what was on the disk before gets into a file or a directory" {
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    const v = &p.v;
    var src = text("ten bytes.");
    var n = try v.writeFile(v.root(), "file", &src);
    const at: usize = @intCast(v.geo.clusterAt(n.start));
    try testing.expect(std.mem.allEqual(u8, p.bytes[at + 10 .. at + 512], 0));
    try v.write(&n, 5000, "x");
    try v.resize(&n, 9000);
    var buf: [9001]u8 = undefined;
    try testing.expectEqual(@as(usize, 9000), try v.read(&n, 0, &buf));
    try testing.expect(std.mem.allEqual(u8, buf[10..5000], 0) and buf[5000] == 'x' and std.mem.allEqual(u8, buf[5001..9000], 0));
    try testing.expectEqual(n.size, n.valid);
    const d = try v.makeDir(v.root(), "dir");
    const da: usize = @intCast(v.geo.clusterAt(d.start));
    try testing.expect(std.mem.allEqual(u8, p.bytes[da .. da + 512], 0));
}

test "exFAT: what lies after the valid length is zeros, whatever the disk says" {
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    var src = text(&@as([2000]u8, @splat('a')));
    var n = try p.v.writeFile(p.v.root(), "file", &src);
    const set = p.set(&n);
    wr(u64, &set[1], 8, 700);
    f.seal(set);
    try p.reopen(true);
    n = try p.v.lookup("file");
    var buf: [3000]u8 = undefined;
    try testing.expectEqual(@as(usize, 2000), try p.v.read(&n, 0, &buf));
    try testing.expect(std.mem.allEqual(u8, buf[0..700], 'a') and std.mem.allEqual(u8, buf[700..2000], 0));
    try p.v.write(&n, 1500, "b");
    try testing.expectEqual(@as(usize, 2000), try p.v.read(&n, 0, &buf));
    try testing.expect(std.mem.allEqual(u8, buf[0..700], 'a') and std.mem.allEqual(u8, buf[700..1500], 0));
    try testing.expect(buf[1500] == 'b' and std.mem.allEqual(u8, buf[1501..2000], 0));
}

test "exFAT: names from the image are one step of a path, and nothing else" {
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    for ([_][]const u8{ "", ".", "..", "a/b", "a\\b", "a:b", "nul\x00", "tab\t", "dot.", "space ", "\xff", "?" }) |bad| {
        var src = text("");
        try testing.expectError(error.BadName, p.v.writeFile(p.v.root(), bad, &src));
    }
    var src = text("1");
    const n = try p.v.writeFile(p.v.root(), "ab", &src);
    const set = p.set(&n);
    for ([_][2]u8{ "..".*, "/x".*, "a/".*, "a\x1b".*, "\x00b".* }, [_][]const u8{ "_.", "_x", "a_", "a_", "_b" }) |bad, shown| {
        wr(u16, &set[2], 2, bad[0]);
        wr(u16, &set[2], 4, bad[1]);
        f.seal(set);
        try p.reopen(false);
        var it = p.v.iterate(p.v.root());
        try testing.expectEqualStrings(shown, (try it.next()).?.name());
        var r = try exfat.check(&p.v);
        defer r.deinit();
        try testing.expect(r.has(.bad_name));
    }
}

test "exFAT: names are compared in all letters that the volume's table knows" {
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    var src = text("");
    _ = try p.v.writeFile(p.v.root(), "\u{e9}cole \u{436}", &src);
    try testing.expect(try p.v.find(p.v.root(), "\u{c9}COLE \u{416}") != null);
    try testing.expectError(error.AlreadyExists, p.v.makeDir(p.v.root(), "\u{c9}cole \u{416}"));
}

test "exFAT: a directory in itself has an end, and a chain in a circle is damage" {
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    const v = &p.v;
    const a = try v.makeDir(v.root(), "a");
    const b = try v.makeDir(try a.asDir(), "b");
    try testing.expectError(error.BadName, v.rename(&a, try b.asDir(), "c", .{ .unordered = true }));
    try testing.expectError(error.BadName, v.rename(&a, try a.asDir(), "c", .{ .unordered = true }));

    // Three clusters that do not lie in a row, and the last leads back to the first.
    var src = text(&@as([1000]u8, @splat('x')));
    var n = try v.writeFile(v.root(), "round", &src);
    var other = text("y");
    _ = try v.writeFile(v.root(), "between", &other);
    try v.write(&n, 1000, &@as([500]u8, @splat('z')));
    try testing.expect(!n.contiguous);
    try v.setLink(n.start + 1, n.start);
    try v.sync();
    n = try v.lookup("round");
    n.size = 1 << 60;
    n.valid = 1 << 60;
    var one: [1]u8 = undefined;
    try testing.expectError(error.Corrupt, v.read(&n, 1 << 59, &one));
    {
        var r = try exfat.check(v);
        defer r.deinit();
        try testing.expect(r.has(.shared_cluster));
    }
    // "b", in "a", is "a".
    const at: usize = @intCast(v.geo.clusterAt(a.start));
    const set: []f.Slot = @ptrCast(p.bytes[at..][0..96]);
    wr(u32, &set[1], 20, a.start);
    f.seal(set);
    try p.reopen(false);
    var w: Walker = try .init(&p.v, p.v.root());
    defer w.deinit();
    while (w.next() catch |e| {
        try testing.expectEqual(error.Corrupt, e);
        return;
    }) |_| {}
    return error.TestUnexpectedResult;
}

test "exFAT: what the checker finds" {
    const Case = struct { kind: @FieldType(exfat.Report.Problem, "kind"), hurt: *const fn (*Pair, []f.Slot, *const exfat.Node) anyerror!void };
    const cases = [_]Case{
        .{ .kind = .free_cluster_used, .hurt = struct {
            fn h(p: *Pair, _: []f.Slot, n: *const exfat.Node) !void {
                try p.v.setUsed(n.start, false);
            }
        }.h },
        .{ .kind = .lost_clusters, .hurt = struct {
            fn h(p: *Pair, _: []f.Slot, _: *const exfat.Node) !void {
                try p.v.setUsed(900, true);
            }
        }.h },
        .{ .kind = .bad_link, .hurt = struct {
            fn h(_: *Pair, s: []f.Slot, _: *const exfat.Node) !void {
                s[1][1] &= ~@as(u8, f.contiguous);
            }
        }.h },
        .{ .kind = .bad_size, .hurt = struct {
            fn h(_: *Pair, s: []f.Slot, _: *const exfat.Node) !void {
                wr(u64, &s[1], 8, 1001);
            }
        }.h },
        .{ .kind = .name_hash, .hurt = struct {
            fn h(_: *Pair, s: []f.Slot, _: *const exfat.Node) !void {
                s[1][4] ^= 1;
            }
        }.h },
        .{ .kind = .duplicate_name, .hurt = struct {
            fn h(p: *Pair, s: []f.Slot, _: *const exfat.Node) !void {
                const n = try p.v.lookup("twin");
                const twin = p.set(&n);
                twin[1][3..6].* = s[1][3..6].*;
                twin[2] = s[2];
                f.seal(twin);
            }
        }.h },
        .{ .kind = .bad_directory, .hurt = struct {
            fn h(_: *Pair, s: []f.Slot, _: *const exfat.Node) !void {
                s[0][4] |= f.Attr.directory;
            }
        }.h },
        .{ .kind = .unknown_entry, .hurt = struct {
            fn h(p: *Pair, s: []f.Slot, _: *const exfat.Node) !void {
                const n = try p.v.lookup("twin");
                p.set(&n)[0..3].* = @splat(@splat(0));
                p.set(&n)[0][0] = 0x8a;
                _ = s;
            }
        }.h },
        .{ .kind = .broken_set, .hurt = struct {
            fn h(p: *Pair, _: []f.Slot, _: *const exfat.Node) !void {
                const n = try p.v.lookup("twin");
                p.set(&n)[2][2] ^= 1;
            }
        }.h },
        .{ .kind = .backup_boot, .hurt = struct {
            fn h(p: *Pair, _: []f.Slot, _: *const exfat.Node) !void {
                p.bytes[12 * 512 + 200] ^= 1;
            }
        }.h },
        .{ .kind = .fat_start, .hurt = struct {
            fn h(p: *Pair, _: []f.Slot, _: *const exfat.Node) !void {
                try p.v.setLink(1, 0);
            }
        }.h },
    };
    for (cases) |c| {
        errdefer std.debug.print("{s}\n", .{@tagName(c.kind)});
        var p: Pair = undefined;
        try p.init();
        defer p.deinit();
        var src = text(&@as([1000]u8, @splat('x')));
        const n = try p.v.writeFile(p.v.root(), "file", &src);
        src = text("");
        _ = try p.v.writeFile(p.v.root(), "twin", &src);
        const set = p.set(&n);
        try c.hurt(&p, set, &n);
        f.seal(set);
        try p.v.sync();
        try p.reopen(true);
        const before = try gpa.dupe(u8, p.bytes);
        defer gpa.free(before);
        var r = try exfat.repair(&p.v);
        defer r.deinit();
        try testing.expect(r.has(c.kind));
        // Damage can also make clusters belong to nothing.
        if (c.kind.isLeftover()) try testing.expectEqual(@as(usize, 1), r.problems.items.len);
        // Damage is left alone, and the rest is in order after this.
        if (!c.kind.isLeftover()) try testing.expectEqualSlices(u8, before, p.bytes);
        var again = try exfat.check(&p.v);
        defer again.deinit();
        try testing.expectEqual(c.kind.isLeftover(), again.problems.items.len == 0);
    }
}

test "exFAT: a volume is marked while it is changed" {
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    try testing.expectEqual(@as(u8, 0), p.bytes[106]);
    var src = text("x");
    _ = try p.v.writeFile(p.v.root(), "x", &src);
    try testing.expectEqual([2]u8{ 2, 0xff }, [2]u8{ p.bytes[106], p.bytes[112] });
    var other: exfat.Volume = try .open(gpa, p.mem.device(), .{});
    try testing.expect(other.was_dirty);
    other.deinit();
    try p.v.sync();
    try testing.expectEqual(@as(u8, 0), p.bytes[106]);
    try testing.expect(p.bytes[112] <= 100);
}

test "exFAT: an entry that has changed since it was looked up is refused" {
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    const v = &p.v;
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
    // A directory that is gone, and whose place another has taken.
    const d = try v.makeDir(v.root(), "d");
    const gone = try d.asDir();
    try v.remove(&d);
    src = text("");
    try testing.expectError(error.Stale, v.writeFile(gone, "x", &src));
}

test "exFAT: a set in two sectors changes in one step, or not at all" {
    var refused: u32 = 0;
    for (0..60) |i| {
        var p: Pair = undefined;
        try p.init();
        defer p.deinit();
        const v = &p.v;
        v.tidy = false;
        const d = try (try v.makeDir(v.root(), "d")).asDir();
        for (0..6) |k| {
            var src = text("contents");
            _ = try v.writeFile(d, &.{'a' + @as(u8, @intCast(k))}, &src);
        }
        // Slots 15 to 17: the first two entries are in two sectors.
        var n = (try v.find(d, "f")).?;
        try testing.expect(n.first == 15 and n.place.slotAt(0) / 512 != n.place.slotAt(1) / 512);
        try v.sync();
        const before = try gpa.dupe(u8, p.bytes);
        defer gpa.free(before);
        const free = try v.freeClusters();
        v.write(&n, 600 + i * 37, "more") catch |e| {
            try testing.expectEqual(error.NotAtomic, e);
            refused += 1;
            try v.sync();
            try testing.expectEqual(free, try v.freeClusters());
            var r = try exfat.check(v);
            defer r.deinit();
            try testing.expectEqual(@as(usize, 0), r.problems.items.len);
            // The entry is as it was.
            const at: usize = @intCast(n.place.slotAt(0));
            try testing.expectEqualSlices(u8, before[at..][0..32], p.bytes[at..][0..32]);
            v.unordered = true;
            try v.write(&n, 600 + i * 37, "more");
        };
        try testing.expectEqual(604 + i * 37, (try v.find(d, "f")).?.size);
    }
    try testing.expect(refused > 5 and refused < 25);
}

test "exFAT: volumes that are not what they say are refused" {
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    var short: Mem = .{ .bytes = p.bytes[0 .. p.bytes.len - 512] };
    try testing.expectError(error.NotExfat, exfat.Volume.open(gpa, short.device(), .{}));
    p.bytes[3 * 512] ^= 1;
    try testing.expectError(error.NotExfat, exfat.Volume.open(gpa, p.mem.device(), .{}));
    p.bytes[3 * 512] ^= 1;
    // A wrong up-case table would make two files of one name.
    const g = p.v.geo;
    const table: usize = @intCast(g.clusterAt(p.v.upcase_clusters.items[0]));
    p.bytes[table + 300] ^= 1;
    try testing.expectError(error.Corrupt, exfat.Volume.open(gpa, p.mem.device(), .{}));
    p.bytes[table + 300] ^= 1;
    var v: exfat.Volume = try .open(gpa, p.mem.device(), .{});
    v.deinit();
}

fn steps(a: std.mem.Allocator, mem: *Mem) !void {
    var v: exfat.Volume = try .open(a, mem.device(), .{ .write = true });
    defer v.deinit();
    const d = try (try v.makeDir(v.root(), "a directory")).asDir();
    for (0..12) |i| {
        var src = text("some contents");
        _ = try v.writeFile(d, &.{ 'f', 'a' + @as(u8, @intCast(i)) }, &src);
    }
    var n = try v.lookup("a directory/fa");
    n = try v.rename(&n, v.root(), "a name that is a good deal longer", .{});
    try v.write(&n, 3000, "more");
    try v.resize(&n, 10);
    try v.remove(&n);
    try v.sync();
}

test "exFAT: no memory: an error, and the volume is as sound as after a power cut" {
    var p: Pair = undefined;
    try p.init();
    defer p.deinit();
    const bytes = try gpa.alloc(u8, p.bytes.len);
    defer gpa.free(bytes);
    var fail_at: usize = 0;
    while (true) : (fail_at += 1) {
        @memcpy(bytes, p.bytes);
        var m: Mem = .{ .bytes = bytes };
        var failing: testing.FailingAllocator = .init(gpa, .{ .fail_index = fail_at });
        const done = steps(failing.allocator(), &m);
        var c: exfat.Volume = try .open(gpa, m.device(), .{ .write = true });
        defer c.deinit();
        var r = try exfat.repair(&c);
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

/// Every power cut in `act` leaves a sound volume.
fn everyCut(setup: *const fn (*exfat.Volume) anyerror!void, act: *const fn (*exfat.Volume) anyerror!void) !void {
    var disk: crash.Recorder = try .init(gpa, 1 << 20);
    defer disk.deinit();
    _ = try exfat.mkfs.make(disk.device(), .{ .id = 1, .cluster_size = 512 });
    var v: exfat.Volume = try .open(gpa, disk.device(), .{ .write = true });
    defer v.deinit();
    try setup(&v);
    try v.barrier();
    disk.forget();
    const durable = try gpa.dupe(u8, disk.bytes);
    defer gpa.free(durable);
    const scratch = try gpa.alloc(u8, disk.bytes.len);
    defer gpa.free(scratch);
    try act(&v);
    try v.barrier();
    var prng: std.Random.DefaultPrng = .init(1);
    var cuts: crash.Cuts = .{ .log = disk.log.items, .durable = durable };
    for (0..disk.log.items.len + 1) |n| for (0..12) |_| {
        cuts.at(n, .some, prng.random(), scratch);
        var mem: Mem = .{ .bytes = scratch };
        var c: exfat.Volume = try .open(gpa, mem.device(), .{});
        defer c.deinit();
        var r = try exfat.check(&c);
        defer r.deinit();
        if (r.damage == 0 and !r.has(.chain_into_free)) continue;
        for (r.problems.items) |p| std.debug.print("after {d} of {d}: {any}\n", .{ n, disk.log.items.len, p });
        return error.TestUnexpectedResult;
    };
}

const Broken = struct {
    /// "f" has five clusters that do not lie in a row, and "d" two.
    fn setup(v: *exfat.Volume) !void {
        v.fill = false;
        var src = text(&@as([500]u8, @splat('x')));
        var n = try v.writeFile(v.root(), "f", &src);
        const d = try (try v.makeDir(v.root(), "d")).asDir();
        src = text("between");
        _ = try v.writeFile(v.root(), "b", &src);
        try v.write(&n, 500, &@as([2000]u8, @splat('y')));
        try testing.expect(!n.contiguous and n.size == 2500);
        // Three slots for each: five in a cluster.
        for (0..10) |i| {
            src = text("");
            _ = try v.writeFile(d, &.{'a' + @as(u8, @intCast(i))}, &src);
        }
        const e = try v.lookup("d");
        try testing.expect(!e.contiguous and e.size == 1024);
        // The next cluster is far away.
        v.hint = 700;
    }
    fn longer(v: *exfat.Volume) !void {
        var n = try v.lookup("f");
        try v.resize(&n, 5000);
    }
    fn shorter(v: *exfat.Volume) !void {
        var n = try v.lookup("f");
        try v.resize(&n, 600);
    }
    /// The first two entries of "f" lie in two sectors.
    fn split(v: *exfat.Volume) !void {
        v.tidy = false;
        const d = try (try v.makeDir(v.root(), "d")).asDir();
        for (0..6) |i| {
            var src = text("contents");
            _ = try v.writeFile(d, &.{'a' + @as(u8, @intCast(i))}, &src);
        }
        try testing.expectEqual(@as(u32, 15), (try v.find(d, "f")).?.first);
    }
    fn changes(v: *exfat.Volume) !void {
        var done: u32 = 0;
        // The old first entry with the new second one is wrong only where the checksum drops a
        // carry, which takes many changes to meet.
        for (0..80) |i| {
            v.now = 1_700_000_000 + @as(i64, @intCast(i)) * 1_000_003;
            var n = try v.lookup("d/f");
            v.write(&n, 100 + i * 90, "more") catch |e| {
                try testing.expectEqual(error.NotAtomic, e);
                continue;
            };
            done += 1;
        }
        try testing.expect(done > 40);
    }
    fn more(v: *exfat.Volume) !void {
        var src = text("");
        _ = try v.writeFile(try v.openDir("d"), "z", &src);
        try testing.expectEqual(@as(u64, 1536), (try v.lookup("d")).size);
    }
};

test "exFAT: every power cut while a chain gets longer or shorter" {
    try everyCut(Broken.setup, Broken.longer);
    try everyCut(Broken.setup, Broken.shorter);
    try everyCut(Broken.setup, Broken.more);
}

test "exFAT: every power cut while a set in two sectors changes" {
    try everyCut(Broken.split, Broken.changes);
}

test "exFAT: a chain in a circle on a stick that forgets what is written" {
    try hostile.forgetful(std.testing.allocator);
}

test "exFAT: the attributes of a directory change, and it stays one" {
    const bytes = try gpa.alloc(u8, 8 << 20);
    defer gpa.free(bytes);
    @memset(bytes, 0);
    var mem: Mem = .{ .bytes = bytes };
    _ = try exfat.mkfs.make(mem.device(), .{ .id = 1 });
    var v: exfat.Volume = try .open(gpa, mem.device(), .{ .write = true });
    defer v.deinit();
    var d = try v.makeDir(v.root(), "a directory");
    var src: std.Io.Reader = .fixed("inside");
    _ = try v.writeFile(try d.asDir(), "file", &src);
    const A = exfat.Attr;
    for ([_]u8{ A.hidden, 0, A.read_only | A.system, 0xff, A.archive }) |a| {
        try v.setMeta(&d, a, null);
        try testing.expectEqual(a & A.settable | A.directory, d.attributes());
        d = (try v.find(v.root(), "a directory")).?;
        try testing.expectEqual(a & A.settable | A.directory, d.attributes());
        try testing.expect(try v.find(try d.asDir(), "file") != null);
    }
    var rep = try exfat.check(&v);
    defer rep.deinit();
    try testing.expectEqual(0, rep.damage);
}
