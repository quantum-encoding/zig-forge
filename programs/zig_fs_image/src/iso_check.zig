//! Is an ISO 9660 image in order? The tree of each descriptor is compared with its path tables,
//! and then everything that a reader would see is looked at.

const std = @import("std");
const f = @import("iso_format.zig");
const iso = @import("iso.zig");
const Volume = iso.Volume;
const Walker = @import("walk.zig").Walker(iso);

pub const Kind = enum {
    /// The two forms of a number differ.
    bad_number,
    /// The volume is larger than the image.
    cut_short,
    bad_directory,
    /// Records are not in the order of their names.
    unsorted_directory,
    /// A directory in two places, or in itself.
    shared_directory,
    /// "." or ".." lead somewhere else.
    bad_parent,
    bad_path_table,
    bad_file,
    /// Two files in one directory have the same name.
    same_name,
    bad_boot,

    pub fn isLeftover(_: Kind) bool {
        return false;
    }
};

pub const Report = @import("report.zig").Report(Kind);

const Raw = struct { start: u64, len: u32, parent: u32, name: []const u8 };

const Check = struct {
    v: *Volume,
    r: Report,
    arena: std.heap.ArenaAllocator,

    fn found(c: *Check, kind: Kind, at: u64) !void {
        try c.r.add(.{ .kind = kind, .start = std.math.lossyCast(u32, at) });
    }

    fn descriptor(c: *Check, d: *const f.Descriptor) !void {
        if (!d.agree) try c.found(.bad_number, 0);
        if (@as(u64, d.blocks) * c.v.block > c.v.dev.size) try c.found(.cut_short, 0);
        _ = c.arena.reset(.free_all);
        const a = c.arena.allocator();
        const top = try c.v.rootOf(d);
        // In the order of the path table: level by level, by name within a directory.
        var dirs: std.ArrayList(Raw) = .empty;
        var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
        try dirs.append(a, .{ .start = top.start, .len = top.len, .parent = 0, .name = "\x00" });
        try seen.put(a, top.start, {});
        var room = c.v.dev.size;
        var i: usize = 0;
        while (i < dirs.items.len) : (i += 1) {
            const x = dirs.items[i];
            if (x.len > room) return c.found(.shared_directory, x.start);
            room -= x.len;
            var at = x.start * c.v.block;
            const end = at + x.len;
            var n: usize = 0;
            var last: []const u8 = "";
            while (try c.v.record(&at, end)) |r| : (n += 1) {
                at += r.len;
                if (!r.agree) try c.found(.bad_number, x.start);
                if (n < 2) {
                    const want = if (n == 0) x else dirs.items[x.parent];
                    if (r.name.len != 1 or r.name[0] != n or !r.isDir()) return error.Corrupt;
                    // What libisofs makes for Joliet has ".." lead to the directory itself.
                    const odd = d.joliet and n == 1 and r.start() == x.start and r.size == x.len;
                    if (!odd and (r.start() != want.start or r.size != want.len)) try c.found(.bad_parent, x.start);
                    continue;
                }
                if (r.isDot()) return error.Corrupt;
                if (order(last, r.name, if (d.joliet) 0 else ' ') == .gt) try c.found(.unsorted_directory, x.start);
                last = try a.dupe(u8, r.name);
                if (!r.isDir()) continue;
                if ((try seen.getOrPut(a, r.start())).found_existing) {
                    try c.found(.shared_directory, r.start());
                    continue;
                }
                const place = r.start() * c.v.block;
                if (r.size == 0 or place > c.v.dev.size or r.size > c.v.dev.size - place) return error.Corrupt;
                try dirs.append(a, .{ .start = r.start(), .len = r.size, .parent = @intCast(i), .name = last });
            }
            if (n < 2) return error.Corrupt;
        }
        try c.pathTable(d, dirs.items, d.path_le, .little);
        try c.pathTable(d, dirs.items, d.path_be, .big);
    }

    /// The shorter one is filled up.
    fn order(a: []const u8, b: []const u8, filler: u8) std.math.Order {
        for (0..@max(a.len, b.len)) |i| {
            const x = if (i < a.len) a[i] else filler;
            const y = if (i < b.len) b[i] else filler;
            if (x != y) {
                // A dot or a semicolon ends a part of the name, which is compared by itself.
                const ends = ".;";
                const p = if (std.mem.indexOfScalar(u8, ends, x) != null) ' ' else x;
                const q = if (std.mem.indexOfScalar(u8, ends, y) != null) ' ' else y;
                if (p != q) return std.math.order(p, q);
                return .eq;
            }
        }
        return .eq;
    }

    fn pathTable(c: *Check, d: *const f.Descriptor, dirs: []const Raw, block: u32, endian: std.builtin.Endian) !void {
        const at = @as(u64, block) * c.v.block;
        // It can say anything up to 4 GiB.
        var size: u64 = 0;
        for (dirs) |x| size += 8 + x.name.len + x.name.len % 2;
        if (size != d.path_size) return c.found(.bad_path_table, block);
        if (block == 0 or at > c.v.dev.size or d.path_size > c.v.dev.size - at) return c.found(.bad_path_table, block);
        const a = c.arena.allocator();
        const bytes = try a.alloc(u8, d.path_size);
        try c.v.dev.read(at, bytes);
        // Which directory each row is, to know what the later ones mean.
        var rows: std.AutoHashMapUnmanaged(u64, u32) = .empty;
        for (dirs, 0..) |x, i| try rows.put(a, x.start, @intCast(i));
        const which = try a.alloc(u32, dirs.len);
        var p: usize = 0;
        for (which, 0..) |*w, i| {
            if (bytes.len - p < 8) return c.found(.bad_path_table, block);
            const len = bytes[p];
            const start = @as(u64, std.mem.readInt(u32, bytes[p + 2 ..][0..4], endian)) + bytes[p + 1];
            const parent = std.mem.readInt(u16, bytes[p + 6 ..][0..2], endian);
            const whole = 8 + @as(usize, len) + len % 2;
            if (len == 0 or whole > bytes.len - p) return c.found(.bad_path_table, block);
            w.* = rows.get(start) orelse return c.found(.bad_path_table, block);
            const x = dirs[w.*];
            if (!std.mem.eql(u8, x.name, bytes[p + 8 ..][0..len])) return c.found(.bad_path_table, block);
            // The number of the parent has 16 bits, and is wrong beyond that.
            if (i <= std.math.maxInt(u16)) {
                if (parent == 0 or parent > @max(i, 1)) return c.found(.bad_path_table, block);
                if (which[parent - 1] != x.parent) return c.found(.bad_path_table, block);
            }
            _ = rows.remove(start);
            p += whole;
        }
        if (p != bytes.len) try c.found(.bad_path_table, block);
    }

    fn tree(c: *Check) !void {
        const v = c.v;
        const gpa = v.gpa;
        var w: Walker = try .init(v, v.root());
        defer w.deinit();
        var paths: std.AutoHashMapUnmanaged([32]u8, void) = .empty;
        defer paths.deinit(gpa);
        while (try w.next()) |found_| {
            var n = found_;
            if (n.isDir()) c.r.dirs += 1 else c.r.files += 1;
            // Paths can be long, and hashes are not.
            var h: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(w.path.items, &h, .{});
            const slot = try paths.getOrPut(gpa, h);
            // "A." and "A" are two names, but not as Linux shows them.
            if (slot.found_existing and v.tree != .plain) try c.found(.same_name, n.record / v.block);
            switch (n.kind) {
                .file => if (n.unsupported) try c.found(.bad_file, n.record / v.block) else {
                    // Each part has to be in the image. One byte shows it.
                    var at = n.record;
                    var more = true;
                    while (more) {
                        const r = try v.record(&at, n.end) orelse return error.Corrupt;
                        at += r.len;
                        more = r.flags & f.Flags.more != 0;
                        const start = r.start() * v.block;
                        if (r.size != 0 and (start > v.dev.size or r.size > v.dev.size - start)) try c.found(.bad_file, n.record / v.block);
                    }
                },
                else => {},
            }
        }
    }

    fn boot(c: *Check) !void {
        var it = c.v.boots();
        while (try it.next()) |b| {
            const at = @as(u64, b.at) * f.sector;
            if (b.at == 0 or at >= c.v.dev.size) try c.found(.bad_boot, b.at);
        }
    }
};

/// The report is the caller's to `deinit`.
pub fn check(v: *Volume) iso.Error!Report {
    var c: Check = .{ .v = v, .r = .{ .gpa = v.gpa }, .arena = .init(v.gpa) };
    defer c.arena.deinit();
    errdefer c.r.deinit();
    // The root, which the walk does not count.
    c.r.dirs = 1;
    c.descriptor(&v.primary) catch |e| switch (e) {
        error.Corrupt => try c.found(.bad_directory, 0),
        else => return e,
    };
    if (v.joliet) |*j| c.descriptor(j) catch |e| switch (e) {
        error.Corrupt => try c.found(.bad_directory, 0),
        else => return e,
    };
    c.tree() catch |e| switch (e) {
        error.Corrupt => try c.found(.bad_directory, 0),
        else => return e,
    };
    c.boot() catch |e| switch (e) {
        error.Corrupt => try c.found(.bad_boot, v.catalog),
        else => return e,
    };
    return c.r;
}
