//! Damaged FAT images: whatever is in one, every function comes back, with an answer or an
//! error, and the checker agrees with itself.

const std = @import("std");
const fat = @import("fat.zig");
const f = @import("fat_format.zig");
const fat_check = @import("fat_check.zig");
const fat_mkfs = @import("fat_mkfs.zig");
const Mem = @import("device.zig").Mem;
const Walker = @import("walk.zig").Walker;
const wr = @import("bytes.zig").wr;

pub const kinds = [_]struct { size: usize, options: fat_mkfs.Options }{
    .{ .size = 200 * 1024, .options = .{ .id = 1, .kind = .fat12 } },
    .{ .size = 2200 * 1024, .options = .{ .id = 1, .kind = .fat16 } },
    .{ .size = 200 * 1024, .options = .{ .id = 1, .kind = .fat32 } },
};

pub const Stats = struct { cases: u64 = 0, opened: u64 = 0, sound: u64 = 0, damaged: u64 = 0, mended: u64 = 0 };

/// A sound image with files, directories and long names. Caller frees.
pub fn image(gpa: std.mem.Allocator, kind: usize) ![]u8 {
    const k = kinds[kind];
    const bytes = try gpa.alloc(u8, k.size);
    errdefer gpa.free(bytes);
    @memset(bytes, 0);
    var mem: Mem = .{ .bytes = bytes };
    _ = try fat_mkfs.make(mem.device(), k.options);
    var v: fat.Volume = try .open(gpa, mem.device(), .{ .write = true, .now = 1_700_000_000 });
    errdefer v.deinit();
    var dir = v.root();
    for (0..4) |depth| {
        for (0..12) |i| {
            var name: [80]u8 = undefined;
            var data: [5000]u8 = undefined;
            @memset(&data, @intCast(i));
            var src: std.Io.Reader = .fixed(data[0 .. i * 400]);
            _ = try v.writeFile(dir, try std.fmt.bufPrint(&name, "{s} {d}{d}.txt", .{ if (i % 2 == 0) "F" else "a file with a name that takes a few slots", depth, i }), &src);
        }
        dir = try (try v.makeDir(dir, "a directory")).asDir();
    }
    try v.close();
    return bytes;
}

pub fn damage(r: std.Random, bytes: []u8) void {
    var mem: Mem = .{ .bytes = bytes };
    const g = f.Geometry.read(mem.device()) catch return;
    for (0..r.uintAtMost(u32, 5) + 1) |_| switch (r.uintLessThan(u32, 8)) {
        0 => bytes[r.uintLessThan(usize, 90)] = r.int(u8),
        1 => bytes[r.uintLessThan(usize, bytes.len)] = r.int(u8),
        // A link to somewhere, in one copy of the FAT or in all.
        2, 3, 4 => {
            const n = r.intRangeLessThan(u32, 0, @min(g.entries(), 200));
            const to: u32 = switch (r.uintLessThan(u32, 6)) {
                0 => 0,
                1 => g.eoc(),
                2 => g.bad(),
                3 => g.entries(),
                else => r.uintLessThan(u32, @min(g.entries(), 200)),
            };
            for (0..if (r.boolean()) g.fats else 1) |copy| {
                const at: usize = @intCast(g.fat_start + copy * g.fat_len);
                switch (g.kind) {
                    .fat12 => {
                        const e = bytes[at + n + n / 2 ..][0..2];
                        const old = std.mem.readInt(u16, e, .little);
                        const x: u16 = @intCast(to & 0xfff);
                        std.mem.writeInt(u16, e, if (n & 1 != 0) old & 0xf | x << 4 else old & 0xf000 | x, .little);
                    },
                    .fat16 => wr(u16, bytes, at + n * 2, @intCast(to & 0xffff)),
                    .fat32 => wr(u32, bytes, at + n * 4, to),
                }
            }
        },
        // A directory entry, which every cluster with "FAT" structure in it can be.
        else => {
            const from: usize = @intCast(if (g.kind == .fat32) g.data_start else g.root_start);
            const slots = @min((bytes.len - from) / 32, 3000);
            for (0..200) |_| {
                const s = bytes[from + r.uintLessThan(usize, slots) * 32 ..][0..32];
                if (s[11] != 0x0f and s[11] != 0x20 and s[11] != 0x10) continue;
                switch (r.uintLessThan(u32, 5)) {
                    0 => s[r.uintLessThan(usize, 32)] = r.int(u8),
                    1 => f.setStart(s, r.uintLessThan(u32, 200)),
                    2 => wr(u32, s, 28, r.int(u32)),
                    3 => s[11] = if (r.boolean()) 0x10 else r.int(u8),
                    else => s.* = bytes[from + r.uintLessThan(usize, slots) * 32 ..][0..32].*,
                }
                break;
            }
        },
    };
}

/// One seed. `clean` is an image; it is not changed.
pub fn case(gpa: std.mem.Allocator, clean: []const u8, seed: u64, stats: *Stats) !void {
    errdefer std.debug.print("hostile seed {d}, {d} bytes\n", .{ seed, clean.len });
    stats.cases += 1;
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    const bytes = try gpa.dupe(u8, clean);
    defer gpa.free(bytes);
    damage(r, bytes);
    var mem: Mem = .{ .bytes = bytes };
    {
        const before = std.hash.Wyhash.hash(0, bytes);
        var v = fat.Volume.open(gpa, mem.device(), .{}) catch |e| return refused(e);
        defer v.deinit();
        stats.opened += 1;
        var rep = try fat_check.check(&v);
        defer rep.deinit();
        if (rep.damage == 0) stats.sound += 1 else stats.damaged += 1;
        const whole = readAll(&v);
        // What the checker finds nothing wrong with can be read.
        if (rep.damage == 0) try whole else whole catch |e| try refused(e);
        if (std.hash.Wyhash.hash(0, bytes) != before) return error.TestUnexpectedResult;
    }
    if (r.boolean()) {
        var v: fat.Volume = try .open(gpa, mem.device(), .{ .write = true });
        var rep = fat_check.repair(&v) catch |e| {
            v.deinit();
            return e;
        };
        defer rep.deinit();
        v.deinit();
        if (rep.damage != 0 or rep.leftovers == 0) return;
        stats.mended += 1;
        v = try .open(gpa, mem.device(), .{});
        defer v.deinit();
        var again = try fat_check.check(&v);
        defer again.deinit();
        errdefer {
            for (rep.problems.items) |p| std.debug.print("  before: {any}\n", .{p});
            for (again.problems.items) |p| std.debug.print("  after: {any}\n", .{p});
        }
        if (again.damage != 0) return error.TestUnexpectedResult;
        for (again.problems.items) |p| if (p.kind != .chain_too_long) return error.TestUnexpectedResult;
        return;
    }
    // Changing a damaged volume may make it worse, but must come to an end.
    var v: fat.Volume = try .open(gpa, mem.device(), .{ .write = true });
    defer v.deinit();
    for (0..12) |_| change(&v, r) catch |e| try refused(e);
}

fn refused(e: anyerror) !void {
    switch (e) {
        error.NotFat, error.Corrupt, error.NoSpaceLeft, error.DirectoryFull, error.AlreadyExists, error.NotFound => {},
        error.IsDirectory, error.NotDirectory, error.DirectoryNotEmpty, error.AccessDenied, error.NotAtomic, error.BadName => {},
        error.Stale, error.NameTooLong, error.FileTooBig => {},
        else => return e,
    }
}

fn readAll(v: *fat.Volume) !void {
    var w: Walker(fat) = try .init(v, v.root());
    defer w.deinit();
    var buf: [8192]u8 = undefined;
    while (try w.next()) |found| {
        var n = found;
        if (n.isDir()) continue;
        // The ends of the file; the middle of a file of 4 GB takes too long here.
        _ = try v.read(&n, 0, &buf);
        _ = try v.read(&n, n.size -| 5000, &buf);
    }
}

fn change(v: *fat.Volume, r: std.Random) !void {
    var w: Walker(fat) = try .init(v, v.root());
    defer w.deinit();
    var n = try w.next() orelse return;
    for (0..r.uintLessThan(u32, 40)) |_| n = try w.next() orelse break;
    const d: fat.Dir = if (n.isDir() and r.boolean()) try n.asDir() else n.dir;
    var text: [3000]u8 = @splat(7);
    var name: [40]u8 = undefined;
    const new = try std.fmt.bufPrint(&name, "new name number {d}", .{r.uintLessThan(u32, 100)});
    switch (r.uintLessThan(u32, 6)) {
        0 => {
            var src: std.Io.Reader = .fixed(&text);
            _ = try v.writeFile(d, new, &src);
        },
        1 => _ = try v.makeDir(d, new),
        2 => try v.remove(&n),
        3 => _ = try v.rename(&n, d, new, .{ .replace = true, .unordered = r.boolean() }),
        4 => try v.write(&n, r.uintLessThan(u32, 20000), &text),
        else => try v.resize(&n, r.uintLessThan(u32, 20000)),
    }
}
