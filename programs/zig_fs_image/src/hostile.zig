//! Damaged images: whatever is in one, every function comes back, with an answer or an
//! error, and the checker agrees with itself.

const std = @import("std");
const fat = @import("fat.zig");
const exfat = @import("exfat.zig");
const f = @import("fat_format.zig");
const x = @import("exfat_format.zig");
const Mem = @import("device.zig").Mem;
const Device = @import("device.zig").Device;
const Error = @import("device.zig").Error;
const Walker = @import("walk.zig").Walker;
const wr = @import("bytes.zig").wr;

fn kindsOf(comptime Fs: type) []const struct { size: usize, options: Fs.mkfs.Options } {
    if (Fs == exfat) return &.{
        .{ .size = 1024 * 1024, .options = .{ .id = 1, .cluster_size = 1024 } },
        .{ .size = 1024 * 1024, .options = .{ .id = 1, .cluster_size = 4096, .sector_size = 4096 } },
    };
    return &.{
        .{ .size = 200 * 1024, .options = .{ .id = 1, .kind = .fat12 } },
        .{ .size = 2200 * 1024, .options = .{ .id = 1, .kind = .fat16 } },
        .{ .size = 200 * 1024, .options = .{ .id = 1, .kind = .fat32 } },
    };
}

fn damageFat(r: std.Random, bytes: []u8) void {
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
                        const low: u16 = @intCast(to & 0xfff);
                        std.mem.writeInt(u16, e, if (n & 1 != 0) old & 0xf | low << 4 else old & 0xf000 | low, .little);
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

/// Most changes get right checksums, as whoever makes an image on purpose would give them.
fn damageExfat(r: std.Random, bytes: []u8) void {
    var mem: Mem = .{ .bytes = bytes };
    const g = x.Geometry.read(mem.device()) catch return;
    const ss: usize = g.sector_size;
    const heap: usize = @intCast(g.heap_start);
    const near = @min(g.entries(), 200);
    for (0..r.uintAtMost(u32, 5) + 1) |_| switch (r.uintLessThan(u32, 10)) {
        0 => bytes[r.uintLessThan(usize, bytes.len)] = r.int(u8),
        1 => {
            // The numbers in the boot sector.
            const at = 64 + r.uintLessThan(usize, 50);
            bytes[at] = if (r.boolean()) r.int(u8) else bytes[at] ^ @as(u8, 1) << r.int(u3);
            if (r.uintLessThan(u32, 8) == 0) continue;
            var sum: u32 = 0;
            for (0..11) |i| sum = x.bootSum(sum, bytes[i * ss ..][0..ss], i == 0);
            for (0..ss / 4) |i| wr(u32, bytes, 11 * ss + i * 4, sum);
        },
        2, 3 => {
            const to: u32 = switch (r.uintLessThan(u32, 6)) {
                0 => 0,
                1 => x.eoc,
                2 => x.bad,
                3 => g.entries(),
                else => r.uintLessThan(u32, near),
            };
            wr(u32, bytes, @as(usize, @intCast(g.fat_start)) + r.uintLessThan(u32, near) * 4, to);
        },
        4 => bytes[heap + r.uintLessThan(usize, 40)] ^= @as(u8, 1) << r.int(u3),
        else => {
            const slots = @min((bytes.len - heap) / 32, 12000);
            for (0..400) |_| {
                const i = r.uintLessThan(usize, slots);
                const s = bytes[heap + i * 32 ..][0..32];
                if (s[0] != x.Type.file and s[0] != x.Type.bitmap and s[0] != x.Type.upcase and s[0] != x.Type.label) continue;
                const count = if (s[0] == x.Type.file) @as(usize, s[1]) + 1 else 1;
                if (count > @min(19, slots - i)) continue;
                const set = std.mem.bytesAsSlice(x.Slot, bytes[heap + i * 32 ..][0 .. count * 32]);
                const stream = &set[if (count > 1) 1 else 0];
                switch (r.uintLessThan(u32, 9)) {
                    0 => set[r.uintLessThan(usize, count)][r.uintLessThan(usize, 32)] = r.int(u8),
                    1 => wr(u32, stream, 20, r.uintLessThan(u32, near)),
                    2 => wr(u64, stream, 24, if (r.boolean()) r.int(u64) else r.uintLessThan(u64, 40000)),
                    3 => wr(u64, stream, 8, if (r.boolean()) r.int(u64) else r.uintLessThan(u64, 40000)),
                    4 => stream[1] ^= if (r.boolean()) 2 else 1,
                    5 => set[0][4] ^= 0x10,
                    6 => stream[3] = r.int(u8),
                    7 => set[0][1] = r.uintLessThan(u8, 20),
                    else => {
                        const to = r.uintLessThan(usize, slots - count);
                        std.mem.copyForwards(u8, bytes[heap + to * 32 ..][0 .. count * 32], bytes[heap + i * 32 ..][0 .. count * 32]);
                    },
                }
                if (count > 1 and r.uintLessThan(u32, 8) != 0) x.seal(set);
                break;
            }
        },
    };
}

/// `Fs` is fat.zig or exfat.zig.
pub fn Hostile(comptime Fs: type) type {
    return struct {
        pub const kinds = kindsOf(Fs);
        pub const Stats = struct { cases: u64 = 0, opened: u64 = 0, sound: u64 = 0, damaged: u64 = 0, mended: u64 = 0 };

        /// A sound image with files, directories and long names. Caller frees.
        pub fn image(gpa: std.mem.Allocator, kind: usize) ![]u8 {
            const k = kinds[kind];
            const bytes = try gpa.alloc(u8, k.size);
            errdefer gpa.free(bytes);
            @memset(bytes, 0);
            var mem: Mem = .{ .bytes = bytes };
            _ = try Fs.mkfs.make(mem.device(), k.options);
            var v: Fs.Volume = try .open(gpa, mem.device(), .{ .write = true, .now = 1_700_000_000 });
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

        /// A chain in a circle through two parts of the FAT, on a stick that takes writes and
        /// keeps none, as worn-out ones do: what is let go is found in use again.
        pub fn forgetful(gpa: std.mem.Allocator) !void {
            const Stick = struct {
                mem: Mem,
                forgets: bool = false,
                writes_left: u32 = 200_000,

                fn read(ptr: *anyopaque, off: u64, buf: []u8) Error!void {
                    const s: *@This() = @ptrCast(@alignCast(ptr));
                    return s.mem.device().read(off, buf);
                }
                fn write(ptr: *anyopaque, off: u64, buf: []const u8) Error!void {
                    const s: *@This() = @ptrCast(@alignCast(ptr));
                    if (!s.forgets) return s.mem.device().write(off, buf);
                    if (s.writes_left == 0) return error.InputOutput;
                    s.writes_left -= 1;
                }
                fn flush(_: *anyopaque) Error!void {}
            };
            const bytes = try gpa.alloc(u8, 8 << 20);
            defer gpa.free(bytes);
            @memset(bytes, 0);
            var s: Stick = .{ .mem = .{ .bytes = bytes } };
            const dev: Device = .{ .ptr = &s, .vtable = &.{ .read = Stick.read, .write = Stick.write, .flush = Stick.flush }, .size = bytes.len };
            _ = try Fs.mkfs.make(dev, if (Fs == exfat) .{ .id = 1, .cluster_size = 512 } else .{ .id = 1, .kind = .fat32, .cluster_size = 512 });
            var v: Fs.Volume = try .open(gpa, dev, .{ .write = true });
            defer v.deinit();
            const data: [500]u8 = @splat(1);
            var from: [2]std.Io.Reader = .{ .fixed(&data), .fixed(&data) };
            var a = try v.writeFile(v.root(), "a", &from[0]);
            // So that the chain of "a" is not in a row.
            _ = try v.writeFile(v.root(), "b", &from[1]);
            try v.resize(&a, 1000);
            const far = 9000;
            try v.setLink((try v.follow(a.start)).?, far);
            try v.setLink(far, a.start);
            if (Fs == exfat) try v.setUsed(far, true);
            try v.sync();
            s.forgets = true;
            try std.testing.expectError(error.Corrupt, v.remove(&a));
            try std.testing.expect(s.writes_left != 0);
            // What the disk holds is not known any more.
            try std.testing.expectError(error.Broken, v.makeDir(v.root(), "c"));
        }

        /// One seed. `clean` is an image; it is not changed.
        pub fn case(gpa: std.mem.Allocator, clean: []const u8, seed: u64, stats: *Stats) !void {
            errdefer std.debug.print("hostile seed {d}, {d} bytes\n", .{ seed, clean.len });
            stats.cases += 1;
            var prng: std.Random.DefaultPrng = .init(seed);
            const r = prng.random();
            const bytes = try gpa.dupe(u8, clean);
            defer gpa.free(bytes);
            if (Fs == exfat) damageExfat(r, bytes) else damageFat(r, bytes);
            var mem: Mem = .{ .bytes = bytes };
            {
                const before = std.hash.Wyhash.hash(0, bytes);
                var v = Fs.Volume.open(gpa, mem.device(), .{}) catch |e| return refused(e);
                defer v.deinit();
                stats.opened += 1;
                var rep = try Fs.check(&v);
                defer rep.deinit();
                if (rep.damage == 0) stats.sound += 1 else stats.damaged += 1;
                const whole = readAll(&v);
                // What the checker finds nothing wrong with can be read.
                if (rep.damage == 0) try whole else whole catch |e| try refused(e);
                if (std.hash.Wyhash.hash(0, bytes) != before) return error.TestUnexpectedResult;
            }
            if (r.boolean()) {
                var v: Fs.Volume = try .open(gpa, mem.device(), .{ .write = true });
                var rep = Fs.repair(&v) catch |e| {
                    v.deinit();
                    return e;
                };
                defer rep.deinit();
                v.deinit();
                if (rep.damage != 0 or rep.leftovers == 0) return;
                stats.mended += 1;
                v = try .open(gpa, mem.device(), .{});
                defer v.deinit();
                var again = try Fs.check(&v);
                defer again.deinit();
                errdefer {
                    for (rep.problems.items) |p| std.debug.print("  before: {any}\n", .{p});
                    for (again.problems.items) |p| std.debug.print("  after: {any}\n", .{p});
                }
                if (again.damage != 0) return error.TestUnexpectedResult;
                for (again.problems.items) |p| if (Fs == exfat or p.kind != .chain_too_long) return error.TestUnexpectedResult;
                return;
            }
            // Changing a damaged volume may make it worse, but must come to an end.
            var v: Fs.Volume = try .open(gpa, mem.device(), .{ .write = true });
            defer v.deinit();
            for (0..12) |_| change(&v, r) catch |e| try refused(e);
        }

        fn refused(e: anyerror) !void {
            switch (e) {
                error.NotFat, error.NotExfat, error.Unsupported, error.Corrupt, error.NoSpaceLeft, error.DirectoryFull, error.AlreadyExists, error.NotFound => {},
                error.IsDirectory, error.NotDirectory, error.DirectoryNotEmpty, error.AccessDenied, error.NotAtomic, error.BadName => {},
                error.Stale, error.NameTooLong, error.FileTooBig => {},
                else => return e,
            }
        }

        fn readAll(v: *Fs.Volume) !void {
            var w: Walker(Fs) = try .init(v, v.root());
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

        fn change(v: *Fs.Volume, r: std.Random) !void {
            var w: Walker(Fs) = try .init(v, v.root());
            defer w.deinit();
            var n = try w.next() orelse return;
            for (0..r.uintLessThan(u32, 40)) |_| n = try w.next() orelse break;
            const d: Fs.Dir = if (n.isDir() and r.boolean()) try n.asDir() else n.dir;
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
    };
}
