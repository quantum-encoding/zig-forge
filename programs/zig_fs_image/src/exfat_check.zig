//! Checks an exFAT filesystem, and cleans up after a power cut.

const std = @import("std");
const exfat = @import("exfat.zig");
const f = @import("exfat_format.zig");
const rd = @import("bytes.zig").rd;
const Volume = exfat.Volume;

pub const Kind = enum {
    // What an interrupted change leaves. `repair` puts these in order; no file is touched.
    /// Not cleanly unmounted.
    dirty,
    /// The second copy of the boot region is not like the first.
    backup_boot,
    /// Clusters that are allocated and belong to nothing.
    lost_clusters,
    /// A file has more clusters than its size needs.
    chain_too_long,
    /// The same, and those clusters are free: another file could get them too.
    chain_into_free,
    /// Parts of a set of entries whose first one is gone.
    stray_entry,

    // Damage.
    /// The first two entries of the FAT.
    fat_start,
    /// An entry that begins a file, and the rest does not fit it.
    broken_set,
    /// An entry that this checker does not know, so that it cannot tell what belongs to it.
    unknown_entry,
    /// A chain or a row of clusters that leads out of the volume, or ends too early.
    bad_link,
    /// A cluster that two files have, or one file twice.
    shared_cluster,
    /// Clusters in use that the allocation bitmap calls free.
    free_cluster_used,
    /// Sizes and first cluster do not go together.
    bad_size,
    bad_directory,
    bad_name,
    /// Name lookup by hash would miss it.
    name_hash,
    duplicate_name,
    /// Directories nested deeper than `exfat.max_depth`.
    too_deep,

    pub fn isLeftover(k: Kind) bool {
        return @intFromEnum(k) <= @intFromEnum(Kind.stray_entry);
    }
};

pub const Report = @import("report.zig").Report(Kind);

const Work = struct {
    v: *Volume,
    r: *Report,
    /// Clusters that belong to something.
    owned: std.DynamicBitSetUnmanaged,
    mend: bool,
    pending: std.ArrayList(struct { dir: exfat.Dir, depth: u32 }) = .empty,

    /// False if the cluster cannot be this one's.
    fn claim(w: *Work, n: u32, start: u32) exfat.Error!bool {
        if (!w.v.geo.valid(n)) {
            try w.r.add(.{ .kind = .bad_link, .start = start });
            return false;
        }
        if (w.owned.isSet(n)) {
            try w.r.add(.{ .kind = .shared_cluster, .start = start });
            return false;
        }
        w.owned.set(n);
        return true;
    }

    /// Claims what an entry says it has. False if that is not sound.
    fn extent(w: *Work, x: exfat.Extent) exfat.Error!bool {
        const v = w.v;
        const want = v.clustersFor(x.size);
        if (want == 0) {
            if (x.start == 0 and x.valid == 0) return true;
            try w.r.add(.{ .kind = .bad_size, .start = x.start });
            return false;
        }
        if (x.valid > x.size or want > v.geo.clusters) {
            try w.r.add(.{ .kind = .bad_size, .start = x.start });
            return false;
        }
        var unmarked: u32 = 0;
        var n = x.start;
        const good = for (0..want) |i| {
            if (!try w.claim(n, x.start)) break false;
            unmarked += @intFromBool(!try v.isUsed(n));
            if (x.contiguous) {
                n += 1;
                continue;
            }
            const to = try v.link(n);
            if (i + 1 < want) {
                n = to;
                continue;
            }
            if (to == f.eoc) continue;
            if (!v.geo.valid(to)) {
                try w.r.add(.{ .kind = .bad_link, .start = x.start });
                break false;
            }
            try w.r.add(.{ .kind = if (try v.isUsed(to)) .chain_too_long else .chain_into_free, .start = x.start });
            if (w.mend) {
                try v.setLink(n, f.eoc);
                try v.barrier();
            }
        } else true;
        if (unmarked != 0) try w.r.add(.{ .kind = .free_cluster_used, .start = x.start, .count = unmarked });
        return good;
    }

    fn root(w: *Work) exfat.Error!void {
        const v = w.v;
        const start = v.root().start;
        var unmarked: u32 = 0;
        for (try v.clustersOf(v.root())) |n| {
            if (!try w.claim(n, start)) return;
            unmarked += @intFromBool(!try v.isUsed(n));
        }
        if (unmarked != 0) try w.r.add(.{ .kind = .free_cluster_used, .start = start, .count = unmarked });
        try w.dir(v.root(), 0);
    }

    fn dir(w: *Work, d: exfat.Dir, depth: u32) exfat.Error!void {
        const v = w.v;
        const r = w.r;
        r.dirs += 1;
        var arena: std.heap.ArenaAllocator = .init(r.gpa);
        defer arena.deinit();
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var strays: u32 = 0;
        var at: u32 = 0;
        while (true) switch (f.next(try v.slotsOf(d), at)) {
            .end => break,
            .broken => |i| {
                try r.add(.{ .kind = .broken_set, .start = d.start, .slot = i });
                at = i + 1;
            },
            .stray => |i| {
                strays += 1;
                if (w.mend) try v.eraseSlot(d, i);
                at = i + 1;
            },
            .other => |i| {
                try w.special(d, i);
                at = i + 1;
            },
            .file => |found| {
                at = found.first + found.count;
                const slots = try v.slotsOf(d);
                const stream = slots[found.first + 1];
                const extra = try arena.allocator().dupe(f.Slot, slots[found.first + f.slotsFor(found.units.len) .. at]);
                const hash = f.nameHash(v.upcase, found.units.slice());
                if (found.renamed) {
                    try r.add(.{ .kind = .bad_name, .start = d.start, .slot = found.first });
                } else if (hash != rd(u16, &stream, 4)) try r.add(.{ .kind = .name_hash, .start = d.start, .slot = found.first });

                const key = try arena.allocator().dupe(u16, found.units.slice());
                for (key) |*c| c.* = v.upcase[c.*];
                if ((try seen.getOrPut(arena.allocator(), std.mem.sliceAsBytes(key))).found_existing)
                    try r.add(.{ .kind = .duplicate_name, .start = d.start, .slot = found.first });

                for (extra) |*s| if (s[1] & f.can_allocate != 0) {
                    _ = try w.extent(.{ .start = rd(u32, s, 20), .contiguous = s[1] & f.contiguous != 0, .size = rd(u64, s, 24), .valid = 0 });
                };
                const n = try v.nodeAt(d, found.first);
                const x = n.extent();
                const good = try w.extent(x);
                if (!n.isDir()) {
                    r.files += 1;
                    continue;
                }
                if (!good) continue;
                if (x.valid != x.size or x.size % v.geo.cluster_size != 0 or x.size > @max(f.max_dir_bytes, v.geo.cluster_size)) {
                    try r.add(.{ .kind = .bad_directory, .start = x.start });
                } else if (n.place.count == 0) {
                    try r.add(.{ .kind = .unknown_entry, .start = d.start, .slot = found.first });
                } else if (depth == exfat.max_depth) {
                    try r.add(.{ .kind = .too_deep, .start = x.start });
                } else try w.pending.append(r.gpa, .{ .dir = try n.asDir(), .depth = depth + 1 });
            },
        };
        if (strays != 0) try r.add(.{ .kind = .stray_entry, .start = d.start, .count = strays });
    }

    /// Entries that are not files.
    fn special(w: *Work, d: exfat.Dir, i: u32) exfat.Error!void {
        const s = (try w.v.slotsOf(d))[i];
        const x: exfat.Extent = .{ .start = rd(u32, &s, 20), .size = rd(u64, &s, 24) };
        switch (s[0]) {
            f.Type.label, f.Type.guid => {},
            f.Type.bitmap, f.Type.upcase => if (d.is_root) {
                _ = try w.extent(x);
            } else try w.r.add(.{ .kind = .unknown_entry, .start = d.start, .slot = i }),
            else => try w.r.add(.{ .kind = .unknown_entry, .start = d.start, .slot = i }),
        }
    }
};

/// Read the whole structure. The volume should have nothing left to write.
pub fn check(v: *Volume) exfat.Error!Report {
    return run(v, false);
}

fn run(v: *Volume, mend: bool) exfat.Error!Report {
    const gpa = v.gpa;
    var r: Report = .{ .gpa = gpa };
    errdefer r.deinit();
    const g = &v.geo;
    if (v.was_dirty) try r.add(.{ .kind = .dirty });
    if (try backupDiffers(v, mend)) try r.add(.{ .kind = .backup_boot });
    if (try v.link(0) | 0xff != 0xffff_ffff or try v.link(1) != 0xffff_ffff) try r.add(.{ .kind = .fat_start });

    var w: Work = .{ .v = v, .r = &r, .owned = try .initEmpty(gpa, g.entries()), .mend = mend };
    defer w.owned.deinit(gpa);
    defer w.pending.deinit(gpa);
    try w.root();
    while (w.pending.pop()) |d| try w.dir(d.dir, d.depth);

    var lost: u32 = 0;
    for (2..g.entries()) |i| {
        const n: u32 = @intCast(i);
        if (w.owned.isSet(i)) {
            r.used += 1;
        } else if (!try v.isUsed(n)) {
            r.free += 1;
        } else if (try v.link(n) == f.bad) {
            r.bad += 1;
        } else {
            lost += 1;
            if (mend) try v.setUsed(n, false);
        }
    }
    if (lost != 0) try r.add(.{ .kind = .lost_clusters, .count = lost });
    return r;
}

/// Twelve sectors each. The fields that change while the volume is in use may differ.
fn backupDiffers(v: *Volume, mend: bool) exfat.Error!bool {
    const ss = v.geo.sector_size;
    var a: [4096]u8 = undefined;
    var b: [4096]u8 = undefined;
    var differ = false;
    for (0..12) |i| {
        try v.dev.read(i * ss, a[0..ss]);
        try v.dev.read((i + 12) * ss, b[0..ss]);
        if (i == 0) for ([_]usize{ 106, 107, 112 }) |k| {
            b[k] = a[k];
        };
        if (std.mem.eql(u8, a[0..ss], b[0..ss])) continue;
        differ = true;
        if (!mend) continue;
        if (i == 0) {
            a[106] &= ~@as(u8, 2);
            a[112] = 0xff;
        }
        try v.put((i + 12) * ss, a[0..ss]);
    }
    return differ;
}

/// Put in order what an interrupted change left. Nothing is written if there is any other
/// damage. Returns what was found before.
pub fn repair(v: *Volume) exfat.Error!Report {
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
