const std = @import("std");
const testing = std.testing;
const iso = @import("iso.zig");
const wr = @import("bytes.zig").wr;
const Mem = @import("device.zig").Mem;
const Listing = @import("listing.zig").Listing(iso);
const Walker = @import("walk.zig").Walker(iso);
const hostile = @import("iso_hostile.zig");
const gpa = testing.allocator;

/// Made by tools/anchors_iso.py with genisoimage 1.1.11, xorriso 1.5.4 and bsdtar 3.6.2.
pub const images = [_]hostile.Image{
    .{ "gen", @embedFile("vectors/iso/gen.iso") },
    .{ "xorriso", @embedFile("vectors/iso/xorriso.iso") },
    .{ "bsdtar", @embedFile("vectors/iso/bsdtar.iso") },
};
/// What Linux 6.1 says is in each of them, by the names of Rock Ridge, Joliet and ISO 9660.
const listings = [3][3][]const u8{
    .{ @embedFile("vectors/iso/gen-rock.txt"), @embedFile("vectors/iso/gen-joliet.txt"), @embedFile("vectors/iso/gen-iso.txt") },
    .{ @embedFile("vectors/iso/xorriso-rock.txt"), @embedFile("vectors/iso/xorriso-joliet.txt"), @embedFile("vectors/iso/xorriso-iso.txt") },
    .{ @embedFile("vectors/iso/bsdtar-rock.txt"), @embedFile("vectors/iso/bsdtar-joliet.txt"), @embedFile("vectors/iso/bsdtar-iso.txt") },
};

fn sorted(a: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    while (it.next()) |x| try out.append(a, x);
    std.mem.sort([]const u8, out.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    return out.items;
}

test "ISO 9660: images of three programs hold what Linux finds in them" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (images, listings) |x, texts| for ([_]iso.Tree{ .rock_ridge, .joliet, .plain }, texts) |tree, text| {
        errdefer std.debug.print("in {s}, {any}\n", .{ x[0], tree });
        const want = try sorted(arena.allocator(), text);
        try testing.expect(want.len >= 55);
        var mem: Mem = .{ .bytes = @constCast(x[1]), .read_only = true };
        var v: iso.Volume = try .open(gpa, mem.device(), .{ .tree = tree });
        defer v.deinit();
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try Listing.all(&v, "", .{ .sums = true, .long = true }, &out.writer);
        const got = try sorted(arena.allocator(), out.written());
        for (want, 0..) |line, i| try testing.expectEqualStrings(line, if (i < got.len) got[i] else "");
        try testing.expectEqual(want.len, got.len);
        var r = try iso.check(&v);
        defer r.deinit();
        for (r.problems.items) |p| std.debug.print("{any}\n", .{p});
        try testing.expectEqual(@as(u64, 0), r.damage);
    };
}

test "ISO 9660: what a machine starts from" {
    var mem: Mem = .{ .bytes = @constCast(images[1][1]), .read_only = true };
    var v: iso.Volume = try .open(gpa, mem.device(), .{});
    defer v.deinit();
    var it = v.boots();
    var exact = try v.lookup("exact.bin");
    var text = try v.lookup("text");
    for ([_]struct { u8, *iso.Node, u16 }{ .{ 0, &exact, 4 }, .{ 0xef, &text, 8 } }) |want| {
        const b = (try it.next()).?;
        try testing.expectEqual(want[0], b.platform);
        try testing.expect(b.bootable and b.media == 0);
        try testing.expectEqual(want[2], b.sectors);
        // The contents are where it says.
        var buf: [2048]u8 = undefined;
        const got = try v.read(want[1], 0, &buf);
        try testing.expectEqualSlices(u8, buf[0..got], images[1][1][@as(usize, b.at) * 2048 ..][0..got]);
    }
    try testing.expectEqual(null, try it.next());
}

/// An image made by hand: the root is in sector 20, and what records say is up to the test.
const Craft = struct {
    bytes: [64 * 2048]u8 = @splat(0),
    mem: Mem = undefined,
    block: u16 = 2048,

    fn both(b: []u8, at: usize, x: u32) void {
        wr(u32, b, at, x);
        std.mem.writeInt(u32, b[at + 4 ..][0..4], x, .big);
    }

    /// Returns where the next record goes.
    fn record(c: *Craft, at: usize, name: []const u8, block: u32, size: u32, flags: u8, system: []const u8) usize {
        const len = 33 + name.len + @intFromBool(name.len % 2 == 0) + system.len;
        const whole = len + len % 2;
        const b = c.bytes[at..][0..whole];
        b[0] = @intCast(whole);
        both(b, 2, block);
        both(b, 10, size);
        b[25] = flags;
        b[28] = 1;
        b[31] = 1;
        b[32] = @intCast(name.len);
        @memcpy(b[33..][0..name.len], name);
        @memcpy(b[whole - system.len - len % 2 ..][0..system.len], system);
        return at + whole;
    }

    fn dir(c: *Craft, sector: u32, up: u32, system: []const u8) usize {
        const n = 2048 / @as(u32, c.block);
        const at = c.record(sector * 2048, "\x00", sector * n, 2048, 2, system);
        return c.record(at, "\x01", up * n, 2048, 2, "");
    }

    /// Returns where the first record in the root goes.
    fn start(c: *Craft, system: []const u8) usize {
        const d = c.bytes[16 * 2048 ..];
        @memcpy(d[0..7], "\x01CD001\x01");
        both(d, 80, 64 * 2048 / @as(u32, c.block));
        wr(u16, d, 128, c.block);
        std.mem.writeInt(u16, d[130..132], c.block, .big);
        @memcpy(c.bytes[17 * 2048 ..][0..7], "\xffCD001\x01");
        const at = c.dir(20, 20, system);
        @memcpy(d[156..190], c.bytes[20 * 2048 ..][0..34]);
        d[156] = 34;
        return at;
    }

    fn open(c: *Craft) !iso.Volume {
        c.mem = .{ .bytes = &c.bytes, .read_only = true };
        return .open(gpa, c.mem.device(), .{});
    }
};

const sp = "SP\x07\x01\xbe\xef\x00";
const er = "ER\x12\x01\x0a\x00\x00\x01RRIP_1991A";

test "ISO 9660: a boot catalog has the right sum" {
    const bytes = try gpa.dupe(u8, images[1][1]);
    defer gpa.free(bytes);
    var mem: Mem = .{ .bytes = bytes, .read_only = true };
    var v: iso.Volume = try .open(gpa, mem.device(), .{});
    defer v.deinit();
    for (0..32) |i| {
        const x = &bytes[@as(usize, v.catalog) * 2048 + i];
        const before = x.*;
        defer x.* = before;
        x.* +%= 1;
        var it = v.boots();
        try testing.expectError(error.Corrupt, it.next());
    }
    var it = v.boots();
    try testing.expect(try it.next() != null);
}

test "ISO 9660: a file in several parts, read in any order" {
    for ([_]u16{ 512, 1024, 2048 }) |block| {
        var c: Craft = .{ .block = block };
        const n = 2048 / @as(u32, block);
        var at = c.start("");
        // Not where they would be one after the other, and one is empty.
        at = c.record(at, "A.;1", 40 * n, 5000, 0x80, "");
        at = c.record(at, "A.;1", 30 * n, 0, 0x80, "");
        at = c.record(at, "A.;1", 30 * n, 3000, 0x80, "");
        at = c.record(at, "A.;1", 50 * n, 1, 0, "");
        at = c.record(at, "HIDDEN.;1", 50 * n, 1, 4, "");
        _ = c.record(at, "Z.;2", 50 * n, 1, 1, "");
        var prng: std.Random.DefaultPrng = .init(block);
        const r = prng.random();
        r.bytes(c.bytes[30 * 2048 ..]);
        var want: [8001]u8 = undefined;
        @memcpy(want[0..5000], c.bytes[40 * 2048 ..][0..5000]);
        @memcpy(want[5000..8000], c.bytes[30 * 2048 ..][0..3000]);
        want[8000] = c.bytes[50 * 2048];
        var v = try c.open();
        defer v.deinit();
        var it = v.iterate(v.root());
        var a = (try it.next()).?;
        try testing.expectEqualStrings("a", a.name());
        try testing.expectEqual(8001, a.size);
        try testing.expectEqualStrings("z..2", (try it.next()).?.name());
        try testing.expectEqual(null, try it.next());
        for (0..500) |_| {
            var buf: [8100]u8 = undefined;
            const off = r.uintAtMost(usize, 8010);
            const got = try v.read(&a, off, buf[0..r.uintAtMost(usize, buf.len)]);
            const from = @min(off, want.len);
            try testing.expectEqualSlices(u8, want[from..][0..got], buf[0..got]);
        }
        var all: [9000]u8 = undefined;
        try testing.expectEqual(8001, try v.read(&a, 0, &all));
    }
}

test "ISO 9660: a file whose last part is missing" {
    var c: Craft = .{};
    _ = c.record(c.start(""), "A.;1", 40, 5000, 0x80, "");
    var v = try c.open();
    defer v.deinit();
    try testing.expectError(error.Corrupt, v.lookup("a"));
}

test "ISO 9660: contents that cannot be where they are said to be" {
    for ([_][2]u32{ .{ 64, 1 }, .{ 63, 2049 }, .{ 0xffffffff, 0xffffffff } }) |x| {
        var c: Craft = .{};
        _ = c.record(c.start(""), "A.;1", x[0], x[1], 0, "");
        var v = try c.open();
        defer v.deinit();
        var n = try v.lookup("a");
        var buf: [4096]u8 = undefined;
        try testing.expectError(error.Corrupt, v.read(&n, 0, &buf));
        var r = try iso.check(&v);
        defer r.deinit();
        try testing.expect(r.has(.bad_file));
    }
    var c: Craft = .{};
    const at = c.start("");
    _ = c.record(at, "A.;1", 40, 100, 0, "");
    // The two halves of a file that is not in one piece.
    c.bytes[at + 26] = 1;
    c.bytes[at + 27] = 1;
    var v = try c.open();
    defer v.deinit();
    var n = try v.lookup("a");
    var buf: [100]u8 = undefined;
    try testing.expectError(error.UnsupportedLayout, v.read(&n, 0, &buf));
}

fn walk(c: *Craft) !usize {
    var v = try c.open();
    defer v.deinit();
    var w: Walker = try .init(&v, v.root());
    defer w.deinit();
    var n: usize = 0;
    while (try w.next()) |_| n += 1;
    return n;
}

test "ISO 9660: directories that go in circles, or share what they hold" {
    var c: Craft = .{};
    _ = c.record(c.start(""), "A", 20, 2048, 2, "");
    try testing.expectError(error.Corrupt, walk(&c));

    c = .{};
    _ = c.record(c.start(""), "A", 21, 2048, 2, "");
    _ = c.record(c.dir(21, 20, ""), "B", 22, 2048, 2, "");
    _ = c.record(c.dir(22, 21, ""), "C", 21, 2048, 2, "");
    try testing.expectError(error.Corrupt, walk(&c));

    // Each begins one sector later than the one before, and has all that comes after it.
    c = .{};
    var at = c.start("");
    for (0..20) |i| at = c.record(at, &.{'A' + @as(u8, @intCast(i))}, 21 + @as(u32, @intCast(i)), (43 - @as(u32, @intCast(i))) * 2048, 2, "");
    try testing.expectError(error.Corrupt, walk(&c));
    var v = try c.open();
    defer v.deinit();
    var r = try iso.check(&v);
    defer r.deinit();
    try testing.expect(r.damage != 0);
}

/// The one file in the root, with these system use entries.
fn rock(c: *Craft, root: []const u8, flags: u8, system: []const u8) !iso.Node {
    _ = c.record(c.start(root), "A.;1", 40, 0, flags, system);
    var v = try c.open();
    defer v.deinit();
    var it = v.iterate(v.root());
    return (try it.next()).?;
}

fn px(comptime mode: u32) *const [36]u8 {
    return comptime numbers("PX", &.{ mode, 3, 1000, 100 });
}

fn numbers(comptime sig: []const u8, comptime list: []const u32) *const [4 + list.len * 8]u8 {
    return comptime blk: {
        var b: [4 + list.len * 8]u8 = undefined;
        @memcpy(b[0..2], sig);
        b[2] = b.len;
        b[3] = 1;
        for (list, 0..) |x, i| {
            std.mem.writeInt(u32, b[4 + i * 8 ..][0..4], x, .little);
            std.mem.writeInt(u32, b[8 + i * 8 ..][0..4], x, .big);
        }
        const out = b;
        break :blk &out;
    };
}

test "Rock Ridge: names, attributes and device numbers" {
    var c: Craft = .{};
    var n = try rock(&c, sp ++ er, 0, px(0o100640) ++ "NM\x08\x01\x01one" ++ "NM\x09\x01\x00 two");
    try testing.expectEqualStrings("one two", n.name());
    try testing.expectEqual(0o640, n.mode);
    try testing.expectEqual(3, n.links);
    try testing.expectEqual(1000, n.uid);
    try testing.expectEqual(100, n.gid);

    // Bytes that something else uses before it, in every area but the first.
    c = .{};
    n = try rock(&c, "SP\x07\x01\xbe\xef\x05" ++ er, 0, "other" ++ "NM\x06\x01\x00x");
    try testing.expectEqualStrings("x", n.name());
    // Behind what CD-ROM XA has there.
    c = .{};
    n = try rock(&c, "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++ sp ++ er, 0, "NM\x06\x01\x00y");
    try testing.expectEqualStrings("y", n.name());
    // Nothing is read behind the end.
    c = .{};
    n = try rock(&c, sp ++ er, 0, "ST\x04\x01" ++ "NM\x06\x01\x00z");
    try testing.expectEqualStrings("a", n.name());

    // Two numbers, and one of 64 bits in two halves as glibc makes it: 5:1, 4095:300.
    for ([_]struct { []const u8, u32 }{
        .{ comptime numbers("PN", &.{ 5, 1 }), 0x501 },
        .{ comptime numbers("PN", &.{ 0, 0x501 }), 0x501 },
        .{ comptime numbers("PN", &.{ 0, 0x1fff2c }), 0x1fff2c },
        .{ comptime numbers("PN", &.{ 4095, 300 }), 0x1fff2c },
        .{ comptime numbers("PN", &.{ 0, 7 }), 7 },
    }) |x| {
        c = .{};
        var buf: [200]u8 = undefined;
        const all = px(0o020600);
        @memcpy(buf[0..all.len], all);
        @memcpy(buf[all.len..][0..x[0].len], x[0]);
        n = try rock(&c, sp ++ er, 0, buf[0 .. all.len + x[0].len]);
        try testing.expectEqual(x[1], n.rdev);
        try testing.expectEqual(.char_device, n.kind);
    }

    // Modified, behind created; and with digits.
    c = .{};
    n = try rock(&c, sp ++ er, 0, "TF\x13\x01\x03" ++ "\x7e\x01\x01\x00\x00\x00\x00" ++ "\x7e\x07\x01\x0c\x04\x05\x00");
    try testing.expectEqual(1782907445, n.modified().toUnix());
    c = .{};
    n = try rock(&c, sp ++ er, 0, "TF\x16\x01\x82" ++ "2026070112040500\x00");
    try testing.expectEqual(1782907445, n.modified().toUnix());
}

test "Rock Ridge: what it cannot say" {
    for ([_][]const u8{
        "NM\x06\x01\x00/", // a name that leads elsewhere
        "NM\x07\x01\x00..",
        "NM\x06\x01\x00\x00",
        "NM\x20\x01\x00x", // longer than its area
        "PX\x10\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00",
        px(0o040755), // a directory that is a file
        px(0o000644),
        "SL\x09\x01\x00\x00\x09xx", // a step longer than the entry
        "SL\x07\x01\x00\x10\x00",
        "TF\x06\x01\x02\x7e",
        comptime numbers("CE", &.{ 20, 0, 4000 }),
        comptime numbers("CE", &.{ 20, 2040, 20 }),
        comptime numbers("CE", &.{ 64, 0, 100 }),
        comptime numbers("CE", &.{ 0xffffffff, 0, 100 }),
        // Zeros, which would do, but the place counts from another block.
        comptime numbers("CE", &.{ 29, 2048, 28 }),
        comptime numbers("CL", &.{0}),
        comptime numbers("CL", &.{40}),
        comptime numbers("CL", &.{0xffffffff}),
    }) |x| {
        errdefer std.debug.print("{x}\n", .{x});
        var c: Craft = .{};
        try testing.expectError(error.Corrupt, rock(&c, sp ++ er, 0, x));
    }
    // An area that goes on in itself.
    var c: Craft = .{};
    const loop = comptime numbers("CE", &.{ 30, 0, 28 });
    @memcpy(c.bytes[30 * 2048 ..][0..28], loop);
    try testing.expectError(error.Corrupt, rock(&c, sp ++ er, 0, loop));
    // A directory that was moved to a block where something else is: a file, a directory that does
    // not begin there, or one that says it is elsewhere.
    for ([_]struct { []const u8, u32, u8, bool }{ .{ "\x00", 40, 2, true }, .{ "\x00", 40, 0, false }, .{ "X", 40, 2, false }, .{ "\x00", 41, 2, false } }) |x| {
        c = .{};
        _ = c.record(c.record(40 * 2048, x[0], x[1], 2048, x[2], ""), "\x01", 20, 2048, 2, "");
        const moved = rock(&c, sp ++ er, 0, comptime numbers("CL", &.{40}));
        if (x[3]) try testing.expect((try moved).isDir()) else try testing.expectError(error.Corrupt, moved);
    }
    // Compressed, which would be read as something else.
    c = .{};
    const n = try rock(&c, sp ++ er, 0, "ZF\x10\x01pz\x04\x0f\x00\x00\x00\x00\x00\x00\x00\x00");
    try testing.expect(n.unsupported);
}

test "Rock Ridge: symbolic links" {
    for ([_][2][]const u8{
        .{ "SL\x0c\x01\x00\x08\x00\x00\x03etc", "/etc" },
        .{ "SL\x0e\x01\x00\x04\x00\x02\x00\x00\x03etc", ".././etc" },
        // One step in two parts, in two entries.
        .{ "SL\x0a\x01\x01\x01\x03abc" ++ "SL\x0c\x01\x00\x00\x01d\x00\x02ef", "abcd/ef" },
        // Two steps in two entries.
        .{ "SL\x08\x01\x01\x00\x01a" ++ "SL\x08\x01\x00\x00\x01b", "a/b" },
        .{ "SL\x0a\x01\x00\x00\x01a\x00\x00", "a/" },
    }) |x| {
        var c: Craft = .{};
        var buf: [100]u8 = undefined;
        const mode = px(0o120777);
        @memcpy(buf[0..mode.len], mode);
        @memcpy(buf[mode.len..][0..x[0].len], x[0]);
        _ = c.record(c.start(sp ++ er), "A.;1", 40, 0, 0, buf[0 .. mode.len + x[0].len]);
        var v = try c.open();
        defer v.deinit();
        const n = try v.lookup("a");
        try testing.expectEqual(x[1].len, n.size);
        var out: [100]u8 = undefined;
        try testing.expectEqualStrings(x[1], try v.target(&n, &out));
    }
}

test "Rock Ridge: Joliet is taken if nothing says which Rock Ridge it is" {
    for ([_]struct { []const u8, iso.Tree }{ .{ "", .joliet }, .{ sp, .joliet }, .{ sp ++ er, .rock_ridge } }) |x| {
        var c: Craft = .{};
        _ = c.start(x[0]);
        const d = c.bytes[17 * 2048 ..][0..2048];
        @memcpy(d, c.bytes[16 * 2048 ..][0..2048]);
        d[0] = 2;
        d[88..91].* = "%/E".*;
        @memcpy(c.bytes[18 * 2048 ..][0..7], "\xffCD001\x01");
        var v = try c.open();
        defer v.deinit();
        try testing.expectEqual(x[1], v.tree);
    }
    var c: Craft = .{};
    _ = c.start(sp);
    var v = try c.open();
    defer v.deinit();
    try testing.expectEqual(.rock_ridge, v.tree);
    try testing.expectError(error.NoSuchTree, iso.Volume.open(gpa, c.mem.device(), .{ .tree = .joliet }));
}

test "ISO 9660: a path table that says it is large" {
    const bytes = try gpa.alloc(u8, 4 << 20);
    defer gpa.free(bytes);
    @memset(bytes, 0);
    @memcpy(bytes[0..images[0][1].len], images[0][1]);
    Craft.both(bytes, 16 * 2048 + 132, 3 << 20);
    var mem: Mem = .{ .bytes = bytes, .read_only = true };
    // No room for that.
    const room = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(room);
    var fba: std.heap.FixedBufferAllocator = .init(room);
    var v: iso.Volume = try .open(fba.allocator(), mem.device(), .{});
    const r = try iso.check(&v);
    try testing.expect(r.has(.bad_path_table));
}

test "ISO 9660: damaged images" {
    for (0..3000) |seed| hostile.one(gpa, &images, seed) catch |e| {
        std.debug.print("seed {d}\n", .{seed});
        return e;
    };
}

test "ISO 9660: every place where an image can be cut short" {
    const bytes = try gpa.dupe(u8, images[0][1]);
    defer gpa.free(bytes);
    var len: usize = 0;
    while (len < bytes.len) : (len += 509) try hostile.look(gpa, bytes[0..len]);
}

test "ISO 9660: no memory" {
    const S = struct {
        fn all(a: std.mem.Allocator, image: []const u8) !void {
            var mem: Mem = .{ .bytes = @constCast(image), .read_only = true };
            var v: iso.Volume = try .open(a, mem.device(), .{});
            defer v.deinit();
            var out: std.Io.Writer.Discarding = .init(&.{});
            try Listing.all(&v, "1", .{ .long = true }, &out.writer);
            var r = try iso.check(&v);
            r.deinit();
        }
    };
    try testing.checkAllAllocationFailures(gpa, S.all, .{images[0][1]});
}
