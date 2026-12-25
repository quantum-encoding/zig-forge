//! Random changes to a volume, next to a model in memory that says what must be in it, and
//! every power cut in between.

const std = @import("std");
const fat = @import("fat.zig");
const exfat = @import("exfat.zig");
const crash = @import("crash.zig");
const Mem = @import("device.zig").Mem;
const Allocator = std.mem.Allocator;

/// Paths and contents; a directory has null.
const Tree = std.StringArrayHashMapUnmanaged(?[]const u8);

/// A file that a step does not touch.
pub const File = struct { path: []const u8, data: []const u8 };

const stems = [_][]const u8{ "a", "README.TXT", "readme.md", "ReadMe.md", "a long NAME with spaces.text", "A long name with spaces.text", "A long name with spaces.tex", "Straße", "日本語のファイル名.txt", &@as([255]u8, @splat('x')), "Mixed.Case", ".hidden", "a+b", "file number one.dat", "file number two.dat", "file number three.dat", "NOEXT", "🙂.png", "A long name that takes up quite a few of the slots in a directory sector, because it goes on for so long that nobody would type it.html" };

fn setupsOf(comptime Fs: type) []const struct { size: usize, options: Fs.mkfs.Options } {
    if (Fs == exfat) return &.{
        .{ .size = 1024 * 1024, .options = .{ .id = 1, .cluster_size = 512 } },
        .{ .size = 1024 * 1024, .options = .{ .id = 1, .cluster_size = 1024, .label = "a label" } },
        .{ .size = 1024 * 1024, .options = .{ .id = 1, .cluster_size = 4096 } },
        .{ .size = 1024 * 1024, .options = .{ .id = 1, .cluster_size = 4096, .sector_size = 4096 } },
        .{ .size = 1100 * 1024, .options = .{ .id = 1, .cluster_size = 2048, .sector_size = 1024 } },
    };
    return &.{
        // Clusters whose FAT12 entries lie in two sectors come up all the time in the first two.
        .{ .size = 720 * 1024, .options = .{ .id = 1, .kind = .fat12, .root_slots = 112 } },
        .{ .size = 300 * 1024, .options = .{ .id = 1, .kind = .fat12, .cluster_size = 512, .fats = 1, .root_slots = 48 } },
        .{ .size = 2200 * 1024, .options = .{ .id = 1, .kind = .fat16, .cluster_size = 512 } },
        .{ .size = 400 * 1024, .options = .{ .id = 1, .kind = .fat32, .cluster_size = 512 } },
        .{ .size = 1024 * 1024, .options = .{ .id = 1, .kind = .fat32, .cluster_size = 4096, .sector_size = 4096 } },
        .{ .size = 512 * 1024, .options = .{ .id = 1, .kind = .fat32, .cluster_size = 2048, .sector_size = 1024 } },
    };
}

/// `Fs` is fat.zig or exfat.zig.
pub fn Model(comptime Fs: type) type {
    return struct {
        pub const setups = setupsOf(Fs);

        pub const Setup = struct {
            size: usize,
            options: Fs.mkfs.Options,
            seed: u64,
            steps: u32,
            /// Look at the disk after every power cut that is possible, or at none.
            cuts: bool = true,
            /// Gets some of the disks as the power cuts leave them.
            keep: ?*const fn (ctx: *anyopaque, image: []const u8, whole: []const File) anyerror!void = null,
            ctx: *anyopaque = undefined,
        };

        pub const Stats = struct { cuts: u64 = 0, steps: u64 = 0, refused: u64 = 0 };

        const Run = struct {
            gpa: Allocator,
            arena: Allocator,
            r: std.Random,
            v: *Fs.Volume,
            tree: Tree = .empty,
            /// The file that a step overwrites in place, if any.
            mixed: ?[]const u8 = null,
            unordered: bool,
            /// The file that a step gives another name. It may be there under both for a moment.
            moved: ?[]const u8 = null,

            fn name(w: *Run) ![]const u8 {
                const s = stems[w.r.uintLessThan(usize, stems.len)];
                return if (w.r.boolean() or s.len > 250) s else std.fmt.allocPrint(w.arena, "{d}{s}", .{ w.r.uintLessThan(u32, 30), s });
            }

            fn pick(w: *Run, dirs: bool) ?[]const u8 {
                const n = w.tree.count();
                if (n == 0) return null;
                for (0..20) |_| {
                    const i = w.r.uintLessThan(usize, n);
                    if ((w.tree.values()[i] == null) == dirs) return w.tree.keys()[i];
                }
                return null;
            }

            fn anyDir(w: *Run) []const u8 {
                if (w.r.uintLessThan(u32, 3) == 0) return "";
                return w.pick(true) orelse "";
            }

            fn join(w: *Run, dir: []const u8, leaf: []const u8) ![]const u8 {
                return if (dir.len == 0) leaf else std.mem.concat(w.arena, u8, &.{ dir, "/", leaf });
            }

            /// The model's own name for a path, if it has it in other letters.
            fn known(w: *Run, path: []const u8) ?[]const u8 {
                const a = wide(path);
                for (w.tree.keys()) |k| if (@import("names.zig").eql(a.slice(), wide(k).slice())) return k;
                return null;
            }

            const Wide = struct {
                buf: [2048]u16 = undefined,
                len: usize,
                fn slice(x: *const Wide) []const u16 {
                    return x.buf[0..x.len];
                }
            };
            fn wide(s: []const u8) Wide {
                var x: Wide = .{ .len = 0 };
                x.len = std.unicode.wtf8ToWtf16Le(&x.buf, s) catch 0;
                return x;
            }

            fn bytes(w: *Run, most: usize) ![]u8 {
                const b = try w.arena.alloc(u8, w.r.uintAtMost(usize, most));
                w.r.bytes(b);
                return b;
            }

            /// One random change, in the volume and in the model.
            fn step(w: *Run) !void {
                const v = w.v;
                const cs = v.geo.cluster_size;
                const most = @min(cs * 6, 40000);
                v.now += 7;
                // Chains whose links lie in two sectors of the FAT, or whose one link does.
                if (w.r.boolean()) {
                    const per: u32 = if (Fs == exfat) 128 else switch (v.geo.kind) {
                        .fat12 => 341,
                        .fat16 => 256,
                        .fat32 => 128,
                    };
                    v.hint = @max(2, per * w.r.intRangeAtMost(u32, 1, 3) - w.r.uintLessThan(u32, 5));
                }
                switch (w.r.uintLessThan(u32, 20)) {
                    0...6 => {
                        const dir = w.anyDir();
                        const leaf = try w.name();
                        const path = try w.join(dir, leaf);
                        if (path.len > 1500) return;
                        const data = try w.bytes(most);
                        var src: std.Io.Reader = .fixed(data);
                        const old = w.known(path);
                        if (old) |o| if (w.tree.get(o).? == null) {
                            try std.testing.expectError(error.IsDirectory, v.writeFile(try v.openDir(dir), leaf, &src));
                            return;
                        };
                        _ = try v.writeFile(try v.openDir(dir), leaf, &src);
                        try w.tree.put(w.arena, old orelse path, data);
                    },
                    7, 8 => {
                        const dir = w.anyDir();
                        const leaf = try w.name();
                        const path = try w.join(dir, leaf);
                        if (path.len > 1000) return;
                        if (w.known(path) != null) {
                            try std.testing.expectError(error.AlreadyExists, v.makeDir(try v.openDir(dir), leaf));
                            return;
                        }
                        _ = try v.makeDir(try v.openDir(dir), leaf);
                        try w.tree.put(w.arena, path, null);
                    },
                    9, 10 => {
                        const path = w.pick(w.r.boolean()) orelse return;
                        const n = try v.lookup(path);
                        for (w.tree.keys()) |k| if (k.len > path.len and std.mem.startsWith(u8, k, path) and k[path.len] == '/') {
                            try std.testing.expectError(error.DirectoryNotEmpty, v.remove(&n));
                            return;
                        };
                        try v.remove(&n);
                        _ = w.tree.swapRemove(path);
                    },
                    11...13 => {
                        const path = w.pick(false) orelse return;
                        const old = w.tree.get(path).?.?;
                        var n = try v.lookup(path);
                        const off = w.r.uintAtMost(usize, old.len + if (w.r.boolean()) cs * 2 else 0);
                        const data = try w.bytes(cs * 2);
                        if (data.len == 0) return;
                        w.mixed = path;
                        try v.write(&n, off, data);
                        const new = try w.arena.alloc(u8, @max(old.len, off + data.len));
                        @memset(new, 0);
                        @memcpy(new[0..old.len], old);
                        @memcpy(new[off..][0..data.len], data);
                        try w.tree.put(w.arena, path, new);
                    },
                    14, 15 => {
                        const path = w.pick(false) orelse return;
                        const old = w.tree.get(path).?.?;
                        var n = try v.lookup(path);
                        const size = if (w.r.uintLessThan(u32, 5) == 0) 0 else w.r.uintAtMost(usize, old.len + cs);
                        w.mixed = path;
                        try v.resize(&n, size);
                        const new = try w.arena.alloc(u8, size);
                        @memset(new, 0);
                        @memcpy(new[0..@min(size, old.len)], old[0..@min(size, old.len)]);
                        try w.tree.put(w.arena, path, new);
                    },
                    else => {
                        const path = w.pick(w.r.uintLessThan(u32, 3) == 0) orelse return;
                        const n = try v.lookup(path);
                        const stay = w.r.boolean();
                        const dir = if (stay) std.fs.path.dirnamePosix(path) orelse "" else w.anyDir();
                        const leaf = try w.name();
                        const to = try w.join(dir, leaf);
                        if (to.len > 1000) return;
                        const replace = w.r.boolean();
                        const there = w.known(to);
                        const itself = there != null and std.mem.eql(u8, there.?, path);
                        const inside = std.mem.eql(u8, dir, path) or (std.mem.startsWith(u8, dir, path) and dir[path.len] == '/');
                        if (!n.isDir()) w.moved = path;
                        const got = v.rename(&n, try v.openDir(dir), leaf, .{ .replace = replace, .unordered = w.unordered });
                        if (there != null and !itself and (!replace or n.isDir())) return std.testing.expectError(error.AlreadyExists, got);
                        if (there != null and !itself and w.tree.get(there.?).? == null) return std.testing.expectError(error.IsDirectory, got);
                        if (n.isDir() and inside) return std.testing.expectError(error.BadName, got);
                        const new = got catch |e| {
                            if (e == error.NotAtomic and (n.isDir() or itself)) return error.Refused;
                            return e;
                        };
                        // Taking the place of another file keeps that one's name.
                        const kept = if (there != null and !itself and std.mem.eql(u8, new.name(), std.fs.path.basenamePosix(there.?))) there.? else to;
                        const data = w.tree.get(path).?;
                        if (there) |t| if (!itself) {
                            _ = w.tree.swapRemove(t);
                        };
                        _ = w.tree.swapRemove(path);
                        try w.tree.put(w.arena, kept, data);
                        if (data == null and !std.mem.eql(u8, kept, path)) {
                            // Everything below goes along.
                            var i: usize = 0;
                            while (i < w.tree.count()) {
                                const k = w.tree.keys()[i];
                                if (std.mem.startsWith(u8, k, path) and k.len > path.len and k[path.len] == '/') {
                                    const d = w.tree.values()[i];
                                    w.tree.swapRemoveAt(i);
                                    try w.tree.put(w.arena, try std.mem.concat(w.arena, u8, &.{ kept, k[path.len..] }), d);
                                    i = 0;
                                } else i += 1;
                            }
                        }
                    },
                }
            }
        };

        fn list(a: Allocator, v: *Fs.Volume, out: *Tree, dir: Fs.Dir, path: []const u8) !void {
            var it = v.iterate(dir);
            while (try it.next()) |found| {
                var n = found;
                const p = if (path.len == 0) try a.dupe(u8, n.name()) else try std.mem.concat(a, u8, &.{ path, "/", n.name() });
                if (n.isDir()) {
                    try out.put(a, p, null);
                    try list(a, v, out, try n.asDir(), p);
                } else {
                    const data = try a.alloc(u8, @intCast(n.size));
                    if (try v.read(&n, 0, data) != data.len) return error.TestUnexpectedResult;
                    try out.put(a, p, data);
                }
            }
        }

        /// Every byte is an old one, a new one or zero: nothing that was on the disk before.
        fn mixture(old: []const u8, new: []const u8, seen: []const u8) bool {
            var others: usize = 0;
            for (seen, 0..) |c, i| {
                const was = i < old.len and old[i] == c;
                const is = i < new.len and new[i] == c;
                others += @intFromBool(c != 0 and !was and !is);
            }
            return others == 0;
        }

        /// `but`: a file whose contents may be anything between two states.
        fn same(a: *const Tree, b: *const Tree, but: ?[]const u8) bool {
            if (a.count() != b.count()) return false;
            for (a.keys(), a.values()) |k, x| {
                const y = b.get(k) orelse return false;
                if ((x == null) != (y == null)) return false;
                if (x == null) continue;
                if (but) |m| if (std.mem.eql(u8, m, k)) continue;
                if (!std.mem.eql(u8, x.?, y.?)) return false;
            }
            return true;
        }

        fn sound(v: *Fs.Volume) !void {
            var r = try Fs.check(v);
            defer r.deinit();
            if (r.damage == 0 and r.leftovers == 0) return;
            for (r.problems.items) |p| std.debug.print("  {any}\n", .{p});
            return error.TestUnexpectedResult;
        }

        pub fn run(gpa: Allocator, s: Setup, stats: *Stats) !void {
            var disk: crash.Recorder = try .init(gpa, s.size);
            defer disk.deinit();
            // What was on the disk before must not matter.
            var prng: std.Random.DefaultPrng = .init(s.seed);
            const r = prng.random();
            r.bytes(disk.bytes);
            const g = try Fs.mkfs.make(disk.device(), s.options);
            // After the end of a directory anything may lie, even what looks like files.
            if (s.seed % 2 == 0) {
                const from: usize, const slots: usize = if (Fs == exfat)
                    .{ @intCast(g.clusterAt(g.root_cluster)), g.cluster_size / 32 }
                else if (g.kind == .fat32)
                    .{ @intCast(g.data_start), g.cluster_size / 32 }
                else
                    .{ @intCast(g.root_start), g.root_slots };
                // An empty exFAT root has three entries, an empty FAT root none; one that ends it follows.
                for (if (Fs == exfat) 4 else 1..@min(48, slots)) |i| {
                    const slot = disk.bytes[from + i * 32 ..][0..32];
                    @memset(slot, 0);
                    if (Fs == exfat) {
                        slot[0..2].* = .{ 0x85, 2 };
                        continue;
                    }
                    slot[0..11].* = "JUNK    BIN".*;
                    slot[11] = 0x20;
                    slot[26] = 9;
                    slot[28] = 100;
                }
            }
            disk.forget();
            var v: Fs.Volume = try .open(gpa, disk.device(), .{ .write = true, .now = s.options.now });
            defer v.deinit();
            v.tidy = s.seed % 4 < 2;
            if (Fs == exfat) v.fill = s.keep != null or s.seed % 2 == 0;

            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            var w: Run = .{ .gpa = gpa, .arena = arena.allocator(), .r = r, .v = &v, .unordered = !s.cuts };
            // And one that is full of deleted entries.
            if (s.seed % 2 == 1) for (0..2) |round| for (0..40) |i| {
                var buf: [16]u8 = undefined;
                const n = try std.fmt.bufPrint(&buf, "FILE{d}", .{i});
                var src: std.Io.Reader = .fixed("");
                if (round == 0) _ = try v.writeFile(v.root(), n, &src) else try v.remove(&(try v.lookup(n)));
            };
            try v.sync();
            disk.forget();
            const durable = try gpa.dupe(u8, disk.bytes);
            defer gpa.free(durable);
            const scratch = try gpa.alloc(u8, disk.bytes.len);
            defer gpa.free(scratch);

            for (0..s.steps) |i| {
                errdefer std.debug.print("seed {d}, step {d}\n", .{ s.seed, i });
                const before = try w.tree.clone(w.arena);
                @memcpy(durable, disk.bytes);
                w.mixed = null;
                w.moved = null;
                w.step() catch |e| switch (e) {
                    error.NoSpaceLeft, error.DirectoryFull, error.Refused, error.NotAtomic => {
                        // FAT, and exFAT with every set in one sector, have a way for everything else.
                        if (e == error.NotAtomic and (Fs != exfat or v.tidy)) return e;
                        stats.refused += 1;
                        w.moved = null;
                    },
                    else => return e,
                };
                stats.steps += 1;
                // Now and then all is put away, and the next step starts from the disk.
                if (r.uintLessThan(u32, 8) == 0) {
                    try v.sync();
                    const now = v.now;
                    v.deinit();
                    v = try .open(gpa, disk.device(), .{ .write = true, .now = now });
                    v.tidy = s.seed % 4 < 2;
                    if (Fs == exfat) v.fill = s.keep != null or s.seed % 2 == 0;
                    if (v.was_dirty) return error.TestUnexpectedResult;
                    try sound(&v);
                    var a: std.heap.ArenaAllocator = .init(gpa);
                    defer a.deinit();
                    var seen: Tree = .empty;
                    try list(a.allocator(), &v, &seen, v.root(), "");
                    try std.testing.expect(same(&w.tree, &seen, null));
                } else try v.barrier();
                var both = try w.tree.clone(w.arena);
                if (w.moved) |p| try both.put(w.arena, p, before.get(p).?);
                if (!s.cuts) {
                    disk.forget();
                    continue;
                }
                var cuts: crash.Cuts = .{ .log = disk.log.items, .durable = durable };
                for (0..disk.log.items.len + 1) |n| for ([_]crash.Cuts.Lost{ .all, .none, .some, .some }) |lost| {
                    cuts.at(n, lost, r, scratch);
                    stats.cuts += 1;
                    errdefer std.debug.print("power cut after write {d} of {d}, unflushed lost: {s}\n", .{ n, disk.log.items.len, @tagName(lost) });
                    var a: std.heap.ArenaAllocator = .init(gpa);
                    defer a.deinit();
                    var mem: Mem = .{ .bytes = scratch };
                    if (s.keep) |keep| if (r.uintLessThan(u32, 50) == 0) {
                        var whole: std.ArrayList(File) = .empty;
                        for (before.keys(), before.values()) |k, d| if (d) |x| if (w.tree.get(k)) |now| if (now) |y| {
                            if (std.mem.eql(u8, x, y) and (w.mixed == null or !std.mem.eql(u8, w.mixed.?, k))) try whole.append(a.allocator(), .{ .path = k, .data = x });
                        };
                        try keep(s.ctx, scratch, whole.items);
                    };
                    {
                        var c: Fs.Volume = try .open(gpa, mem.device(), .{ .write = true, .now = v.now });
                        defer c.deinit();
                        var rep = try Fs.repair(&c);
                        defer rep.deinit();
                        // No order of writes here lets go of clusters that a chain still leads to.
                        const loose = Fs == exfat and rep.has(.chain_into_free);
                        if (rep.damage != 0 or loose) {
                            for (rep.problems.items) |p| std.debug.print("  {any}\n", .{p});
                            return error.TestUnexpectedResult;
                        }
                    }
                    var c: Fs.Volume = try .open(gpa, mem.device(), .{});
                    defer c.deinit();
                    try sound(&c);
                    var seen: Tree = .empty;
                    try list(a.allocator(), &c, &seen, c.root(), "");
                    if (w.mixed) |p| if (seen.get(p)) |now| if (!mixture(before.get(p).?.?, (w.tree.get(p) orelse before.get(p).?).?, now.?)) {
                        std.debug.print("{s} has contents that nobody wrote\n", .{p});
                        return error.TestUnexpectedResult;
                    };
                    if (!same(&before, &seen, w.mixed) and !same(&w.tree, &seen, w.mixed) and !same(&both, &seen, null)) {
                        for ([_]*const Tree{ &before, &w.tree, &seen }, [_][]const u8{ "before", "after", "seen" }) |x, what| {
                            for (x.keys(), x.values()) |k, d| std.debug.print("{s} {s} {?d} {x}\n", .{ what, k, if (d) |y| y.len else null, std.hash.Crc32.hash(d orelse "") });
                        }
                        return error.TestUnexpectedResult;
                    }
                };
                disk.forget();
            }
            try v.sync();
        }
    };
}
