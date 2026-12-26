//! Is a SquashFS image in order? Everything in it is unpacked once. What may be claimed many
//! times over is compared with what there is room for first, so the work grows with the image.

const std = @import("std");
const f = @import("squashfs_format.zig");
const sq = @import("squashfs.zig");
const rd = @import("bytes.zig").rd;
const Volume = sq.Volume;

pub const Kind = enum {
    /// An inode that makes no sense, or fewer or more of them than the superblock says.
    bad_inode,
    bad_number,
    bad_links,
    /// An inode that no directory leads to.
    lost_inode,
    bad_directory,
    unsorted_directory,
    /// A directory in two places, or in itself.
    shared_directory,
    bad_parent,
    bad_block,
    /// Blocks that overlap without being the same.
    shared_block,
    bad_fragment,
    bad_xattr,
    bad_export,

    /// An image is written once: nothing in it is left over from an interrupted change.
    pub fn isLeftover(_: Kind) bool {
        return false;
    }
};

pub const Report = @import("report.zig").Report(Kind);

const Inode = struct { ref: u64, kind: sq.Kind, number: u32, links: u32, seen: u32 = 0, parent: u32, dir: ?sq.Dir };

/// `want`: how long it is unpacked. A fragment has at least that much.
const Want = struct { number: u32, want: u32, exact: bool };
const Place = struct { at: u64, size: u32 };

const Check = struct {
    v: *Volume,
    r: Report,
    inodes: std.ArrayList(Inode) = .empty,
    blocks: std.AutoHashMapUnmanaged(Place, Want) = .empty,
    /// How much of each fragment files use, and which inode the most.
    fragments: std.ArrayList(struct { need: u32 = 0, number: u32 = 0 }) = .empty,

    fn deinit(c: *Check) void {
        const gpa = c.v.gpa;
        c.inodes.deinit(gpa);
        c.blocks.deinit(gpa);
        c.fragments.deinit(gpa);
    }

    fn found(c: *Check, kind: Kind, number: u32) !void {
        try c.r.add(.{ .kind = kind, .start = number });
    }

    /// False if the image has no room for it.
    fn block(c: *Check, number: u32, at: u64, size: u32, want: u32, exact: bool) !bool {
        const s = &c.v.super;
        const len = size & (f.plain_block - 1);
        if (len == 0 or len > s.block_size or size >= 2 * f.plain_block or at < f.Super.len or at > s.inode_table or len > s.inode_table - at) return false;
        const slot = try c.blocks.getOrPut(c.v.gpa, .{ .at = at, .size = size });
        if (slot.found_existing) {
            const w = slot.value_ptr;
            return w.exact and exact and w.want == want;
        }
        slot.value_ptr.* = .{ .number = number, .want = want, .exact = exact };
        return c.blocks.count() <= s.used;
    }

    /// Every inode, one after the other.
    fn scan(c: *Check) !void {
        const v = c.v;
        const s = &v.super;
        var at: sq.Cursor = .{ .at = s.inode_table, .off = 0, .end = s.dir_table };
        while (at.at != s.dir_table or at.off != 0) {
            const ref = (at.at - s.inode_table) << 16 | at.off;
            var n = try v.inode(ref);
            if (n.number == 0 or n.number > s.inodes) try c.found(.bad_number, n.number);
            if (c.inodes.items.len == s.inodes) return error.Corrupt;
            if (n.isDir()) c.r.dirs += 1 else c.r.files += 1;
            try c.inodes.append(v.gpa, .{ .ref = ref, .kind = n.kind, .number = n.number, .links = n.links, .parent = n.parent, .dir = if (n.isDir()) n.dir else null });
            if (n.xattr != f.no_xattr and n.xattr >= try v.xattrCount()) try c.found(.bad_xattr, n.number);
            if (n.kind == .file) try c.file(&n);
            at = try v.behind(&n);
        }
        if (c.inodes.items.len != s.inodes) try c.found(.bad_inode, 0);
    }

    fn file(c: *Check, n: *sq.Node) !void {
        const bs = c.v.super.block_size;
        const tail: u32 = if (n.fragment == f.no_fragment) 0 else @intCast(n.size % bs);
        if (tail != 0) {
            if (n.fragment >= c.fragments.items.len) {
                try c.found(.bad_fragment, n.number);
            } else {
                const x = &c.fragments.items[n.fragment];
                const need = std.math.add(u32, n.fragment_off, tail) catch std.math.maxInt(u32);
                if (need > x.need) x.* = .{ .need = need, .number = n.number };
            }
        }
        var left = n.size - tail;
        var at = n.start;
        var list = n.tail;
        var ok = true;
        while (left != 0) {
            var four: [4]u8 = undefined;
            try c.v.take(&list, &four);
            const size = std.mem.readInt(u32, &four, .little);
            const want: u32 = @intCast(@min(left, bs));
            left -= want;
            // A hole.
            if (size == 0) continue;
            if (!try c.block(n.number, at, size, want, true)) ok = false;
            at = std.math.add(u64, at, size & (f.plain_block - 1)) catch return error.Corrupt;
        }
        if (!ok) try c.found(.bad_block, n.number);
    }

    fn index(c: *Check, ref: u64) ?usize {
        return std.sort.binarySearch(Inode, c.inodes.items, ref, struct {
            fn order(want: u64, x: Inode) std.math.Order {
                return std.math.order(want, x.ref);
            }
        }.order);
    }

    /// Everything that the root leads to.
    fn tree(c: *Check) !void {
        const gpa = c.v.gpa;
        const s = &c.v.super;
        var todo: std.ArrayList(usize) = .empty;
        defer todo.deinit(gpa);
        const top = c.index(s.root) orelse return c.found(.bad_directory, 0);
        c.inodes.items[top].seen = 1;
        try todo.append(gpa, top);
        // Listings that share bytes could be read again and again.
        var room = try c.v.dirBytes();
        while (todo.pop()) |i| {
            const d = c.inodes.items[i];
            if (d.dir.?.len > room) return c.found(.shared_directory, d.number);
            room -= d.dir.?.len;
            c.listing(d, &todo) catch |e| switch (e) {
                error.Corrupt => try c.found(.bad_directory, d.number),
                else => return e,
            };
        }
        for (c.inodes.items) |*n| {
            if (n.seen == 0) {
                try c.found(.lost_inode, n.number);
            } else if (n.dir == null and n.links != n.seen) try c.found(.bad_links, n.number);
        }
    }

    fn listing(c: *Check, d: Inode, todo: *std.ArrayList(usize)) !void {
        var it = c.v.iterate(d.dir.?);
        var last: [f.max_name]u8 = undefined;
        var last_len: usize = 0;
        while (try it.entry()) |e| {
            // The kernel stops looking for a name at the first one behind it.
            if (std.mem.order(u8, last[0..last_len], e.name()) != .lt) try c.found(.unsorted_directory, d.number);
            last_len = e.name().len;
            @memcpy(last[0..last_len], e.name());
            const i = c.index(e.ref) orelse return error.Corrupt;
            const n = &c.inodes.items[i];
            if (n.number != e.number or n.kind != e.kind) return error.Corrupt;
            n.seen +|= 1;
            if (n.dir == null) continue;
            if (n.seen > 1) {
                try c.found(.shared_directory, n.number);
                continue;
            }
            if (n.parent != d.number) try c.found(.bad_parent, n.number);
            try todo.append(c.v.gpa, i);
        }
    }

    fn fragmentTable(c: *Check) !void {
        const s = &c.v.super;
        // Each is a block of its own.
        if (s.fragments > s.used) return error.Corrupt;
        for (0..s.fragments) |i| {
            var e: [16]u8 = undefined;
            try c.v.entry(s.fragment_table, i, &e);
            try c.fragments.append(c.v.gpa, .{});
            if (!try c.block(0, rd(u64, &e, 0), rd(u32, &e, 8), 0, false)) try c.found(.bad_fragment, 0);
        }
    }

    fn contents(c: *Check) !void {
        const gpa = c.v.gpa;
        const s = &c.v.super;
        for (c.fragments.items, 0..) |x, i| {
            var e: [16]u8 = undefined;
            try c.v.entry(s.fragment_table, i, &e);
            if (c.blocks.getPtr(.{ .at = rd(u64, &e, 0), .size = rd(u32, &e, 8) })) |w| {
                if (!w.exact) w.* = .{ .number = x.number, .want = @max(w.want, x.need), .exact = false };
            }
        }
        const Row = struct { p: Place, w: Want };
        var rows: std.ArrayList(Row) = .empty;
        defer rows.deinit(gpa);
        try rows.ensureTotalCapacityPrecise(gpa, c.blocks.count());
        var it = c.blocks.iterator();
        while (it.next()) |x| try rows.append(gpa, .{ .p = x.key_ptr.*, .w = x.value_ptr.* });
        std.sort.pdq(Row, rows.items, {}, struct {
            fn less(_: void, a: Row, b: Row) bool {
                return if (a.p.at != b.p.at) a.p.at < b.p.at else a.p.size < b.p.size;
            }
        }.less);
        var end: u64 = 0;
        for (rows.items) |x| {
            if (x.p.at < end) {
                try c.found(.shared_block, x.w.number);
                continue;
            }
            end = x.p.at + (x.p.size & (f.plain_block - 1));
            const len = c.v.unpacked(x.p.at, x.p.size) catch |e| switch (e) {
                error.Corrupt => 0,
                else => return e,
            };
            if (if (x.w.exact) len != x.w.want else len < x.w.want or len == 0)
                try c.found(if (x.w.exact) .bad_block else .bad_fragment, x.w.number);
        }
    }

    fn xattrTable(c: *Check) !void {
        var arena: std.heap.ArenaAllocator = .init(c.v.gpa);
        defer arena.deinit();
        var end: u64 = 0;
        var off: u32 = 0;
        for (0..try c.v.xattrCount()) |i| {
            var it = try c.v.xattrsAt(@intCast(i));
            // Lists that share bytes could be read again and again.
            if (it.c.at < end or (it.c.at == end and it.c.off < off)) return error.Corrupt;
            while (try it.next(arena.allocator())) |_| _ = arena.reset(.retain_capacity);
            end = it.c.at;
            off = it.c.off;
        }
    }

    fn exports(c: *Check) !void {
        const s = &c.v.super;
        if (s.export_table == f.none) return;
        for (c.inodes.items) |n| {
            if (n.number == 0 or n.number > s.inodes) continue;
            var ref: [8]u8 = undefined;
            try c.v.entry(s.export_table, n.number - 1, &ref);
            // Two inodes with one number cannot both be there.
            if (std.mem.readInt(u64, &ref, .little) != n.ref) try c.found(.bad_export, n.number);
        }
    }

    fn numbers(c: *Check) !void {
        var seen: std.DynamicBitSetUnmanaged = try .initEmpty(c.v.gpa, c.inodes.items.len + 1);
        defer seen.deinit(c.v.gpa);
        for (c.inodes.items) |n| {
            if (n.number > c.inodes.items.len) continue;
            if (seen.isSet(n.number)) try c.found(.bad_number, n.number);
            seen.set(n.number);
        }
    }
};

/// The report is the caller's to `deinit`.
pub fn check(v: *Volume) sq.Error!Report {
    var c: Check = .{ .v = v, .r = .{ .gpa = v.gpa } };
    defer c.deinit();
    errdefer c.r.deinit();
    const steps = [_]struct { *const fn (*Check) sq.Error!void, Kind }{
        .{ Check.fragmentTable, .bad_fragment },
        .{ Check.scan, .bad_inode },
        .{ Check.numbers, .bad_number },
        .{ Check.tree, .bad_directory },
        .{ Check.contents, .bad_block },
        .{ Check.xattrTable, .bad_xattr },
        .{ Check.exports, .bad_export },
    };
    for (steps) |step| step[0](&c) catch |e| switch (e) {
        error.Corrupt => {
            try c.found(step[1], 0);
            // Without all inodes the rest would only find what follows from that.
            if (step[1] == .bad_inode) break;
        },
        else => return e,
    };
    return c.r;
}
