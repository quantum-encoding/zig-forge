//! Checks a FAT filesystem, and cleans up after a power cut.

const std = @import("std");
const fat = @import("fat.zig");
const f = @import("fat_format.zig");
const names = @import("names.zig");
const rd = @import("bytes.zig").rd;
const Volume = fat.Volume;

pub const Kind = enum {
    // What an interrupted change leaves. `repair` puts these in order; no file is touched.
    /// Not cleanly unmounted.
    dirty,
    /// The copies of the FAT are not the same.
    copies_differ,
    /// The count of free clusters is wrong.
    free_count,
    /// Clusters that belong to nothing.
    lost_clusters,
    /// A file has more clusters than its size needs.
    chain_too_long,
    /// Parts of a long name that belong to no file.
    stray_long_name,

    // Damage.
    /// The first two entries of the FAT.
    fat_start,
    /// A chain that leads out of the volume, to a free or bad cluster.
    bad_link,
    /// A cluster that two files have, or one file twice.
    shared_cluster,
    /// A file has fewer clusters than its size needs.
    chain_too_short,
    /// A directory's "." and ".." are missing or wrong.
    dot_entries,
    /// A directory with a size, or without a cluster.
    bad_directory,
    duplicate_name,
    /// Directories nested deeper than `fat.max_depth`.
    too_deep,

    pub fn isLeftover(k: Kind) bool {
        return @intFromEnum(k) <= @intFromEnum(Kind.stray_long_name);
    }
};

pub const Problem = struct {
    kind: Kind,
    /// The first cluster of the file or directory at fault; 0 for the volume or its root.
    start: u32 = 0,
    slot: u32 = 0,
    count: u32 = 1,
};

pub const Report = struct {
    gpa: std.mem.Allocator,
    /// The first `max_kept` of them.
    problems: std.ArrayList(Problem) = .empty,
    leftovers: u64 = 0,
    damage: u64 = 0,
    files: u64 = 0,
    dirs: u64 = 0,
    used: u32 = 0,
    free: u32 = 0,
    bad: u32 = 0,

    pub const max_kept = 1000;

    pub fn deinit(r: *Report) void {
        r.problems.deinit(r.gpa);
    }
    fn add(r: *Report, p: Problem) fat.Error!void {
        if (p.kind.isLeftover()) r.leftovers += 1 else r.damage += 1;
        if (r.problems.items.len < max_kept) try r.problems.append(r.gpa, p);
    }
    pub fn has(r: *const Report, k: Kind) bool {
        return for (r.problems.items) |p| {
            if (p.kind == k) break true;
        } else false;
    }
};

const Work = struct {
    v: *Volume,
    r: *Report,
    /// Clusters that belong to something.
    owned: std.DynamicBitSetUnmanaged,
    mend: bool,
    pending: std.ArrayList(struct { start: u32, parent: u32, depth: u32 }) = .empty,

    const Walked = struct { count: u32 = 0, last: u32 = 0, beyond: u32 = 0, sound: bool = true };

    /// Claims at most `limit` clusters of a chain, and says where it goes on.
    fn walk(w: *Work, start: u32, limit: u32) fat.Error!Walked {
        const g = &w.v.geo;
        var x: Walked = .{};
        var n = start;
        while (true) {
            if (!g.valid(n) or try w.v.link(n) == 0 or try w.v.link(n) == g.bad()) {
                try w.r.add(.{ .kind = .bad_link, .start = start });
                x.sound = false;
                return x;
            }
            if (x.count == limit) {
                x.beyond = n;
                return x;
            }
            if (w.owned.isSet(n)) {
                try w.r.add(.{ .kind = .shared_cluster, .start = start });
                x.sound = false;
                return x;
            }
            w.owned.set(n);
            x.count += 1;
            x.last = n;
            const to = try w.v.link(n);
            if (to > g.bad()) return x;
            n = to;
        }
    }

    fn file(w: *Work, n: *const fat.Node) fat.Error!void {
        w.r.files += 1;
        const want = w.v.clustersFor(n.size);
        if (n.start == 0) {
            if (want != 0) try w.r.add(.{ .kind = .chain_too_short, .slot = n.slot });
            return;
        }
        const x = try w.walk(n.start, want);
        if (!x.sound) return;
        if (x.count < want) return w.r.add(.{ .kind = .chain_too_short, .start = n.start, .slot = n.slot });
        if (x.beyond == 0) return;
        try w.r.add(.{ .kind = .chain_too_long, .start = n.start, .slot = n.slot });
        if (!w.mend) return;
        if (want != 0 and w.v.straddles(x.last)) {
            // A power cut could now do harm where there is none: they stay the file's.
            _ = try w.walk(x.beyond, w.v.geo.clusters);
        } else if (want == 0) {
            var node = n.*;
            try w.v.dropStart(&node);
        } else try w.v.setLink(x.last, w.v.geo.eoc());
        try w.v.barrier();
    }

    fn dir(w: *Work, start: u32, parent: ?u32, depth: u32) fat.Error!void {
        const v = w.v;
        const r = w.r;
        r.dirs += 1;
        if (start != 0) {
            const x = try w.walk(start, v.geo.clusters);
            if (!x.sound) return;
        }
        const d: fat.Dir = .{ .start = start };
        const slots = v.slotsOf(d) catch |e| switch (e) {
            error.Corrupt => return r.add(.{ .kind = .bad_directory, .start = start }),
            else => |x| return x,
        };
        if (parent) |up| {
            const good = slots.len >= 2 and slots[0][11] & 0x18 == f.Attr.directory and slots[1][11] & 0x18 == f.Attr.directory and std.mem.eql(u8, slots[0][0..11], ".          ") and std.mem.eql(u8, slots[1][0..11], "..         ") and
                f.startOf(&v.geo, &slots[0]) == start and f.startOf(&v.geo, &slots[1]) == up;
            if (!good) try r.add(.{ .kind = .dot_entries, .start = start });
        }
        try w.strays(d, parent != null);
        try w.twins(d);
        var it = v.iterate(d);
        while (try it.next()) |n| {
            if (!n.isDir()) {
                try w.file(&n);
                continue;
            }
            if (n.size != 0 or n.start == 0) {
                try r.add(.{ .kind = .bad_directory, .start = n.start, .slot = n.slot });
                if (n.start == 0) continue;
            }
            if (depth == fat.max_depth) {
                try r.add(.{ .kind = .too_deep, .start = n.start });
                continue;
            }
            try w.pending.append(r.gpa, .{ .start = n.start, .parent = v.parentNumber(d), .depth = depth + 1 });
        }
    }

    fn strays(w: *Work, d: fat.Dir, subdir: bool) fat.Error!void {
        const slots = try w.v.slotsOf(d);
        var found: u32 = 0;
        var i: u32 = 0;
        while (i < slots.len) {
            const x = f.next(slots, i, subdir);
            const stop = if (x) |y| y.first else @as(u32, @intCast(slots.len));
            for (i..stop) |k| if (slots[k][0] != 0xe5 and f.isLong(&slots[k])) {
                found += 1;
                if (w.mend) try w.v.eraseSlot(d, @intCast(k));
            };
            i = if (x) |y| y.slot + 1 else stop;
        }
        if (found != 0) try w.r.add(.{ .kind = .stray_long_name, .start = d.start, .count = found });
    }

    fn twins(w: *Work, d: fat.Dir) fat.Error!void {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var arena: std.heap.ArenaAllocator = .init(w.r.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var it = w.v.iterate(d);
        while (try it.next()) |n| {
            const u = names.Units.from(n.name()) catch continue;
            const key = try a.dupe(u16, u.slice());
            for (key) |*c| c.* = names.up(c.*);
            const text = std.mem.sliceAsBytes(key);
            const short = try std.mem.concat(a, u8, &.{ "short name:", n.raw[0..11] });
            const twin = (try seen.getOrPut(a, text)).found_existing;
            const same = (try seen.getOrPut(a, short)).found_existing;
            if (twin or same) try w.r.add(.{ .kind = .duplicate_name, .start = n.start, .slot = n.slot });
        }
    }
};

/// Read the whole structure. The volume should have nothing left to write.
pub fn check(v: *Volume) fat.Error!Report {
    return run(v, false);
}

fn run(v: *Volume, mend: bool) fat.Error!Report {
    const gpa = v.gpa;
    var r: Report = .{ .gpa = gpa };
    errdefer r.deinit();
    const g = &v.geo;
    if (v.was_dirty) try r.add(.{ .kind = .dirty });
    if (try copiesDiffer(v, mend)) try r.add(.{ .kind = .copies_differ });
    if (try v.link(0) & 0xff != g.media or (try v.link(1) | (g.cleanBit() orelse 0) | (g.cleanBit() orelse 0) >> 1) <= g.bad())
        try r.add(.{ .kind = .fat_start });

    var w: Work = .{ .v = v, .r = &r, .owned = try .initEmpty(gpa, g.entries()), .mend = mend };
    defer w.owned.deinit(gpa);
    defer w.pending.deinit(gpa);
    try w.dir(v.root().start, null, 0);
    while (w.pending.pop()) |d| try w.dir(d.start, d.parent, d.depth);

    var lost: u32 = 0;
    for (2..g.entries()) |i| {
        const n: u32 = @intCast(i);
        const x = try v.link(n);
        if (x == 0) {
            r.free += 1;
        } else if (w.owned.isSet(i)) {
            r.used += 1;
        } else if (x == g.bad()) {
            r.bad += 1;
        } else {
            lost += 1;
            if (mend) try v.setLink(n, 0);
        }
    }
    if (lost != 0) try r.add(.{ .kind = .lost_clusters, .count = lost });
    if (mend) {
        v.free = r.free + lost;
    } else if (v.free) |n| if (n != r.free) try r.add(.{ .kind = .free_count, .count = n });
    return r;
}

fn copiesDiffer(v: *Volume, mend: bool) fat.Error!bool {
    const g = &v.geo;
    if (g.active != null or g.fats < 2) return false;
    var a: [4096]u8 = undefined;
    var b: [4096]u8 = undefined;
    var differ = false;
    var at: u64 = 0;
    // The rest of the FAT has no clusters.
    const used = std.mem.alignForward(u64, switch (g.kind) {
        .fat12 => (@as(u64, g.entries()) * 3 + 1) / 2,
        .fat16 => @as(u64, g.entries()) * 2,
        .fat32 => @as(u64, g.entries()) * 4,
    }, g.sector_size);
    while (at < used) : (at += a.len) {
        const n: usize = @intCast(@min(a.len, used - at));
        try v.dev.read(g.fat_start + at, a[0..n]);
        for (1..g.fats) |copy| {
            const there = g.fat_start + copy * g.fat_len + at;
            try v.dev.read(there, b[0..n]);
            if (std.mem.eql(u8, a[0..n], b[0..n])) continue;
            differ = true;
            if (mend) try v.put(there, a[0..n]);
        }
    }
    return differ;
}

/// Put in order what an interrupted change left. Nothing is written if there is any other
/// damage. Returns what was found before.
pub fn repair(v: *Volume) fat.Error!Report {
    var before = try check(v);
    errdefer before.deinit();
    if (before.damage != 0 or before.leftovers == 0) return before;
    try v.begin();
    var during = try run(v, true);
    during.deinit();
    try v.barrier();
    // It is in order now, so that the mark can go.
    v.was_dirty = false;
    try v.sync();
    return before;
}
