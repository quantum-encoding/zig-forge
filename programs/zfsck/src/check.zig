//! The checker. One engine both checks and repairs: it walks the filesystem in e2fsck's
//! order (superblock and descriptors, inodes and blocks, directories, connectivity, link
//! counts, quotas, bitmaps), and wherever it finds damage it logs it and writes the fix. The device
//! it writes to is always an `Overlay`; a read-only check simply throws the overlay away, so
//! checking cannot modify an image, and what a check reports is exactly what a repair does.
//!
//! Work is bounded by the size of the image. Structures that refer to the same block over
//! and over draw on `dup_budget`: a file that takes too much of it loses that part of its
//! mapping, and when it runs out all the same nothing is repaired.

const std = @import("std");
const f = @import("format.zig");
const bytes = @import("bytes.zig");
const crc = @import("crc.zig");
const dev = @import("device.zig");
const edit = @import("edit.zig");
const jnl = @import("journal.zig");
const problem = @import("problem.zig");
const reader = @import("fs.zig");
const mmp = @import("mmp.zig");
const quota = @import("quota.zig");
const inodes = @import("check_inodes.zig");
const dirs = @import("check_dirs.zig");
const locate = @import("locate.zig");
const Bitmap = @import("bitmap.zig").Bitmap;
const rd = bytes.rd;
const wr = bytes.wr;
const S = f.S;
const I = f.I;
const G = f.G;
const Allocator = std.mem.Allocator;

pub const Error = edit.Error || error{
    /// A fix changed something an earlier pass depends on; run again.
    Restart,
    /// The journal has features this library does not know.
    Unsupported,
};

pub const Options = struct {
    /// Seconds since 1970, for deletion times and to notice stamps in the future. 0: unknown.
    now: u32 = 0,
    /// Create /lost+found when it is missing even if nothing needs it. A repair does, as
    /// e2fsck does; a check must not call its absence damage.
    want_lost_found: bool = false,
    /// Bitmaps and counts are known to be behind: correct them without calling it damage.
    quiet_counts: bool = false,
    /// Files whose blocks past the end are to be freed. A run adds those it finds, the next
    /// one frees them. Null: their size grows instead.
    cut: ?*std.AutoHashMapUnmanaged(u32, void) = null,
};

/// What pass 1 learned about an inode in use.
pub const Info = struct {
    links: u16,
    /// Directory entries found, "." and ".." included.
    refs: u32 = 0,
    file_type: u8,
    /// Not reachable by name and not expected to be.
    special: bool = false,
    ea_inode: bool = false,
    encrypted: bool = false,
    /// Digest of the encryption policy: its context without the file's own nonce.
    policy: u32 = 0,
};

pub const DirInfo = struct {
    /// Kept inside its inode.
    inlined: bool = false,
    ino: u32,
    /// The directory whose entry names this one; 0 until found.
    parent: u32 = 0,
    /// What ".." says.
    dotdot: u32 = 0,
    first_block: usize = 0,
    block_count: usize = 0,
    rebuild: bool = false,
    connected: bool = false,
};

pub const DirBlock = struct { lblk: u32, pblk: u64 };

pub const EaBlock = struct {
    stored: u32,
    seen: u32,
    /// What each user is charged: the block and any values kept in other inodes.
    clusters: u64,
};

/// An entry to be removed: `ino`, in the directory at `dir` of `dir_list`.
pub const Evicted = struct { dir: u32, ino: u32 };

/// A file whose mapping blocks pass 1 changed in place.
pub const Edit = struct {
    ino: u32,
    /// The mapping in the inode as it was.
    area: [I.block_len]u8,
    /// Every block of the mapping.
    tree: []u64,
};

pub const Checker = struct {
    gpa: Allocator,
    fs: *reader.Fs,
    opt: Options,
    log: *problem.Log,

    /// Clusters in use, by anything.
    used: Bitmap,
    /// Clusters claimed twice.
    dup: Bitmap,
    /// Clusters holding filesystem metadata.
    meta: Bitmap,
    any_dup: bool = false,
    dup_budget: u64,

    inode_used: Bitmap,
    info: std.AutoHashMapUnmanaged(u32, Info) = .empty,
    dir_list: std.ArrayList(DirInfo) = .empty,
    dir_index: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    dir_blocks: std.ArrayList(DirBlock) = .empty,
    ea_blocks: std.AutoHashMapUnmanaged(u64, EaBlock) = .empty,
    ea_refs: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    /// What pass 1 corrects in a block it does while it cannot know yet whether a later file
    /// claims the block too, perhaps as its data. So it keeps what was there.
    originals: std.AutoHashMapUnmanaged(u64, []u8) = .empty,
    edits: std.ArrayList(Edit) = .empty,
    evicted: std.ArrayList(Evicted) = .empty,
    /// The sizes of files that pass 1 made larger, as they were.
    grown: std.AutoHashMapUnmanaged(u32, u64) = .empty,
    /// Orphans with links left: their blocks past the end are to be freed.
    truncate: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// Files with blocks past their end, and their size.
    past_end: std.AutoHashMapUnmanaged(u32, u64) = .empty,
    /// Groups whose bitmaps or inode table must move once free space is known.
    relocate: std.ArrayList(u32) = .empty,
    bad_itable: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// Groups that hold a bitmap or table of another group.
    hosts: Bitmap,
    large_files: bool = false,
    /// Inodes that looked unused turned out not to be: finish looking, then start over.
    restart: bool = false,
    /// Shared blocks were left unexamined: what this run wrote is no repair.
    gave_up: bool = false,
    /// There was no room to give every file its own copy of a shared block.
    unresolved: bool = false,

    sb_dirty: bool = false,
    /// A change the backup copies need too.
    backups_dirty: bool = false,
    /// Freeing orphans changes bitmaps and counts as a matter of course; do not report that.
    quiet_counts: bool = false,
    low_dtime_check: bool = true,
    alloc_hint: u64 = 0,

    pub fn init(gpa: Allocator, fs: *reader.Fs, opt: Options, log: *problem.Log) error{OutOfMemory}!Checker {
        const clusters = fs.geo.clusterOf(fs.geo.blocks_count - 1) + 1;
        var used: Bitmap = try .init(gpa, clusters);
        errdefer used.deinit();
        var dup: Bitmap = try .init(gpa, clusters);
        errdefer dup.deinit();
        var meta: Bitmap = try .init(gpa, clusters);
        errdefer meta.deinit();
        var hosts: Bitmap = try .init(gpa, fs.geo.groups);
        errdefer hosts.deinit();
        return .{
            .gpa = gpa,
            .fs = fs,
            .opt = opt,
            .log = log,
            .used = used,
            .dup = dup,
            .meta = meta,
            .hosts = hosts,
            .quiet_counts = opt.quiet_counts,
            .dup_budget = 2 * fs.geo.blocks_count + 65536,
            .inode_used = try .init(gpa, @as(u64, fs.geo.inodes_count) + 1),
        };
    }

    pub fn deinit(c: *Checker) void {
        c.used.deinit();
        c.dup.deinit();
        c.meta.deinit();
        c.hosts.deinit();
        c.inode_used.deinit();
        c.info.deinit(c.gpa);
        c.dir_list.deinit(c.gpa);
        c.dir_index.deinit(c.gpa);
        c.dir_blocks.deinit(c.gpa);
        c.ea_blocks.deinit(c.gpa);
        c.ea_refs.deinit(c.gpa);
        var it = c.originals.valueIterator();
        while (it.next()) |b| c.gpa.free(b.*);
        c.originals.deinit(c.gpa);
        for (c.edits.items) |e| c.gpa.free(e.tree);
        c.edits.deinit(c.gpa);
        c.evicted.deinit(c.gpa);
        c.grown.deinit(c.gpa);
        c.truncate.deinit(c.gpa);
        c.past_end.deinit(c.gpa);
        c.relocate.deinit(c.gpa);
        c.bad_itable.deinit(c.gpa);
        c.* = undefined;
    }

    /// For inodes that go. A number that could be an inode's would look like the orphan list's,
    /// which uses the same field; without a clock it is the first that is none.
    pub fn deletionTime(c: *const Checker) u32 {
        return @max(c.opt.now, c.fs.geo.inodes_count);
    }

    pub fn report(c: *Checker, p: problem.Problem) error{OutOfMemory}!void {
        try c.log.add(p);
    }

    /// One full run. `error.Restart` means a fix needs another run to see its effect; what
    /// was fixed so far is already in the overlay.
    pub fn run(c: *Checker) Error!void {
        c.passes() catch |e| {
            if (e == error.Restart) try c.flush();
            return e;
        };
    }

    fn passes(c: *Checker) Error!void {
        try c.superblock();
        try c.descriptors();
        try c.metadataBlocks();
        try quota.numbers(c);
        try c.orphans();
        try inodes.scan(c);
        if (c.restart) return error.Restart;
        try inodes.fixRefcounts(c);
        if (c.relocate.items.len != 0) {
            try c.relocateTables();
            return error.Restart;
        }
        if (c.any_dup and !c.fs.geo.hasRo(f.RoCompat.shared_blocks)) {
            try c.restoreShared();
            if (try inodes.separateShared(c)) return error.Restart;
            // Going on would write into blocks that others still use.
            if (c.unresolved) c.gave_up = true;
        }
        // Not before shared blocks are settled: one of these may be another file's, too.
        if (c.past_end.count() != 0 and !c.gave_up) {
            var it = c.past_end.iterator();
            while (it.next()) |e| {
                try c.report(.{ .kind = .inode_past_end, .ino = e.key_ptr.*, .found = e.value_ptr.* });
                try c.opt.cut.?.put(c.gpa, e.key_ptr.*, {});
            }
            return error.Restart;
        }
        try dirs.run(c);
        if (!c.gave_up) try quota.run(c);
        try c.bitmaps();
        try c.flush();
    }

    // ---- block accounting ----

    pub fn inRange(c: *const Checker, blk: u64) bool {
        return blk >= c.fs.geo.first_data_block and blk < c.fs.geo.blocks_count;
    }

    /// Claim the cluster holding `blk`. Returns false if it was already claimed.
    pub fn claim(c: *Checker, blk: u64) error{OutOfMemory}!bool {
        const k = c.fs.geo.clusterOf(blk);
        if (!try c.used.set(k)) return true;
        _ = try c.dup.set(k);
        c.any_dup = true;
        c.dup_budget -|= 1;
        return false;
    }

    pub fn isMeta(c: *const Checker, blk: u64) bool {
        return c.meta.get(c.fs.geo.clusterOf(blk));
    }

    /// Give back a block this run stopped using, unless something else claims it as well.
    pub fn release(c: *Checker, blk: u64) void {
        const k = c.fs.geo.clusterOf(blk);
        if (!c.dup.get(k) and !c.meta.get(k)) c.used.clear(k);
    }

    /// Keep the contents of a block that pass 1 is about to change.
    pub fn keepOriginal(c: *Checker, blk: u64) Error!void {
        if (c.originals.contains(blk)) return;
        const b = try c.fs.allocBlock();
        errdefer c.gpa.free(b);
        try c.fs.readBlock(blk, b);
        try c.originals.put(c.gpa, blk, b);
    }

    /// Now that every claim is known, take back what was changed in shared blocks, and the
    /// whole correction of the files it belonged to. Each file then gets its own copy of the
    /// original, and the next run corrects that.
    fn restoreShared(c: *Checker) Error!void {
        var it = c.originals.iterator();
        while (it.next()) |e| {
            if (c.dup.get(c.fs.geo.clusterOf(e.key_ptr.*))) try c.fs.writeBlock(e.key_ptr.*, e.value_ptr.*);
        }
        const raw = try c.gpa.alloc(u8, c.fs.geo.inode_size);
        defer c.gpa.free(raw);
        for (c.edits.items) |e| {
            const shared = for (e.tree) |b| {
                if (c.dup.get(c.fs.geo.clusterOf(b))) break true;
            } else false;
            if (!shared) continue;
            for (e.tree) |b| {
                if (c.originals.get(b)) |old| try c.fs.writeBlock(b, old);
                _ = try c.used.set(c.fs.geo.clusterOf(b));
            }
            const n = try c.fs.readInode(e.ino, raw);
            if (n.links() == 0) continue;
            @memcpy(n.blockArea(), &e.area);
            try c.fs.writeInode(n);
        }
    }

    /// A free block (the first of a free cluster), marked used.
    pub fn allocate(c: *Checker) edit.Error!u64 {
        const ratio = c.fs.geo.cluster_ratio;
        // A last cluster that is only partly inside the filesystem is not handed out.
        const end = c.fs.geo.blocks_count / ratio;
        const start = c.fs.geo.clusterOf(c.fs.geo.first_data_block + ratio - 1);
        if (c.alloc_hint < start) c.alloc_hint = start;
        const k = c.used.firstClear(c.alloc_hint, end) orelse
            c.used.firstClear(start, @min(c.alloc_hint, end)) orelse return error.NoSpace;
        _ = try c.used.set(k);
        c.alloc_hint = k + 1;
        return k * ratio;
    }

    pub fn source(c: *Checker) edit.BlockSource {
        const T = struct {
            fn next(ptr: *anyopaque) edit.Error!u64 {
                const self: *Checker = @ptrCast(@alignCast(ptr));
                return self.allocate();
            }
        };
        return .{ .ptr = c, .nextFn = T.next };
    }

    pub fn freeClusters(c: *const Checker) u64 {
        const total = c.fs.geo.blocks_count / c.fs.geo.cluster_ratio;
        return total - c.used.count(0, total);
    }

    /// An unused inode number, claimed. Inodes past a group's initialised part are handed
    /// out strictly in order, so nothing in between is ever read.
    pub fn allocateInode(c: *Checker) edit.Error!u32 {
        const ipg = c.fs.geo.inodes_per_group;
        for (0..c.fs.geo.groups) |gi| {
            const g: u32 = @intCast(gi);
            const first = @as(u64, g) * ipg + 1;
            const lo = @max(first, c.fs.geo.first_ino);
            const ready = c.scanLimit(g);
            const found: u64 = c.inode_used.firstClear(lo, first + ready) orelse blk: {
                if (ready >= ipg or first + ready < lo) continue;
                const d = c.fs.desc(g);
                if (d.flags() & G.inode_uninit != 0) {
                    d.setFlags(d.flags() & ~G.inode_uninit);
                    d.setItableUnused(ipg);
                }
                d.setItableUnused(d.itableUnused() -| 1);
                break :blk first + ready;
            };
            _ = try c.inode_used.set(found);
            return @intCast(found);
        }
        return error.NoSpace;
    }

    /// How many of a group's inodes were ever used, as far as its descriptor can be trusted.
    pub fn scanLimit(c: *const Checker, group: u32) u32 {
        const ipg = c.fs.geo.inodes_per_group;
        if (!c.fs.geo.groupCsum()) return ipg;
        const d = c.fs.desc(group);
        if (d.flags() & G.inode_uninit != 0) return 0;
        return ipg - @min(ipg, d.itableUnused());
    }

    // ---- pass 0: superblock and descriptors ----

    fn superblock(c: *Checker) Error!void {
        const sb = &c.fs.sb;
        const geo = &c.fs.geo;
        if (!sb.checksumOk()) {
            try c.report(.{ .kind = .super_checksum });
            sb.raw[S.checksum_type] = 1; // crc32c, the only one there is
            c.sb_dirty = true;
        }
        if (sb.get(u32, S.inodes_count) != geo.inodes_count) {
            try c.report(.{ .kind = .super_inodes_count, .found = sb.get(u32, S.inodes_count), .expected = geo.inodes_count });
            sb.set(u32, S.inodes_count, geo.inodes_count);
            c.sb_dirty = true;
            c.backups_dirty = true;
        }
        if (geo.dynamic and sb.get(u32, S.rev_level) == 0) {
            try c.report(.{ .kind = .super_revision });
            sb.set(u32, S.rev_level, 1);
            if (sb.get(u32, S.first_ino) == 0) sb.set(u32, S.first_ino, geo.first_ino);
            if (sb.get(u16, S.inode_size) == 0) sb.set(u16, S.inode_size, 128);
            c.sb_dirty = true;
            c.backups_dirty = true;
        }
        if (sb.get(u32, S.rev_level) != 0 and sb.get(u32, S.first_ino) != geo.first_ino) {
            try c.report(.{ .kind = .super_first_ino, .found = sb.get(u32, S.first_ino), .expected = geo.first_ino });
            sb.set(u32, S.first_ino, geo.first_ino);
            c.sb_dirty = true;
            c.backups_dirty = true;
        }
        if (sb.freeBlocks() > geo.blocks_count) {
            try c.report(.{ .kind = .super_free_blocks, .found = sb.freeBlocks() });
            sb.setFreeBlocks(0);
        }
        if (!geo.hasIncompat(f.Incompat.@"64bit") and sb.get(u16, S.desc_size) != 0 and sb.get(u16, S.desc_size) != 32) {
            // Unused, but other programs refuse a strange value even so.
            try c.report(.{ .kind = .super_desc_size, .found = sb.get(u16, S.desc_size), .expected = 0 });
            sb.set(u16, S.desc_size, 0);
            c.sb_dirty = true;
            c.backups_dirty = true;
        }
        if (sb.raw[S.log_groups_per_flex] > 31) {
            // e2fsprogs does not open it; the kernel goes on without.
            try c.report(.{ .kind = .super_flex_size, .found = sb.raw[S.log_groups_per_flex], .expected = 0 });
            sb.raw[S.log_groups_per_flex] = 0;
            c.sb_dirty = true;
            c.backups_dirty = true;
        }
        const reserved = sb.wide(S.r_blocks_count_lo, S.r_blocks_count_hi);
        if (reserved > geo.blocks_count / 2) {
            try c.report(.{ .kind = .super_reserved_blocks, .found = reserved, .expected = geo.blocks_count / 20 });
            sb.setWide(S.r_blocks_count_lo, S.r_blocks_count_hi, geo.blocks_count / 20);
            c.sb_dirty = true;
        }
        if (geo.inode_size > 128) {
            const max = geo.inode_size - 128;
            for ([_]usize{ S.min_extra_isize, S.want_extra_isize }) |off| {
                const v = sb.get(u16, off);
                if (v != 0 and (v < 4 or v > max or v % 4 != 0)) {
                    try c.report(.{ .kind = .super_extra_isize, .found = v, .expected = 32 });
                    sb.set(u16, off, 32);
                    c.sb_dirty = true;
                }
            }
        }
        if (geo.metadataCsum() and geo.hasRo(f.RoCompat.gdt_csum)) {
            try c.report(.{ .kind = .super_both_csums });
            c.setFeature(S.ro_compat, f.RoCompat.gdt_csum, false);
        }
        if (!geo.metadataCsum() and geo.hasIncompat(f.Incompat.csum_seed)) {
            try c.report(.{ .kind = .super_csum_seed });
            c.setFeature(S.incompat, f.Incompat.csum_seed, false);
        }
        if (geo.hasIncompat(f.Incompat.@"64bit") and !geo.hasIncompat(f.Incompat.extents)) {
            try c.report(.{ .kind = .super_64bit_no_extents });
            c.setFeature(S.incompat, f.Incompat.extents, true);
        }
        if (geo.hasIncompat(f.Incompat.meta_bg) and geo.first_meta_bg > geo.desc_blocks) {
            try c.report(.{ .kind = .super_first_meta_bg, .found = geo.first_meta_bg, .expected = geo.desc_blocks });
            sb.set(u32, S.first_meta_bg, 0);
            c.setFeature(S.incompat, f.Incompat.meta_bg, false);
        }
        if (!geo.hasCompat(f.Compat.resize_inode) and sb.get(u16, S.reserved_gdt_blocks) != 0) {
            // Revision 0 has no such field, but e2fsprogs reads it all the same.
            try c.report(.{ .kind = .super_reserved_gdt, .found = sb.get(u16, S.reserved_gdt_blocks), .expected = 0 });
            sb.set(u16, S.reserved_gdt_blocks, 0);
            geo.reserved_gdt = 0;
            c.sb_dirty = true;
            c.backups_dirty = true;
        }
        if (c.opt.now != 0) for ([_]usize{ S.mtime, S.wtime }) |off| {
            const v = sb.get(u32, off);
            if (v > c.opt.now +| 86400) try c.report(.{ .kind = .super_future_time, .found = v });
        };
        // Zero in a stamp means "not recorded", and says nothing about the clock.
        for ([_]usize{ S.wtime, S.mtime, S.mkfs_time }) |off| {
            const v = sb.get(u32, off);
            if (v != 0 and v < geo.inodes_count) c.low_dtime_check = false;
        }
        try jnl.checkSuper(c);
    }

    pub fn setFeature(c: *Checker, off: usize, bit: u32, on: bool) void {
        if (on and c.fs.sb.get(u32, S.rev_level) == 0) {
            // Revision 0 has no feature fields; revision 1 with these values is the same thing.
            c.fs.sb.set(u32, S.rev_level, 1);
            c.fs.sb.set(u32, S.first_ino, 11);
            c.fs.sb.set(u16, S.inode_size, 128);
        }
        const v = c.fs.sb.get(u32, off);
        c.fs.sb.set(u32, off, if (on) v | bit else v & ~bit);
        const g = &c.fs.geo;
        const field = switch (off) {
            S.compat => &g.compat,
            S.incompat => &g.incompat,
            else => &g.ro_compat,
        };
        field.* = if (on) field.* | bit else field.* & ~bit;
        c.sb_dirty = true;
        c.backups_dirty = true;
    }

    /// What has to be right before the journal can be found, let alone written to.
    pub fn beforeJournal(c: *Checker) Error!void {
        if (try locate.rootFound(c.fs)) return;
        try c.descriptors();
        try c.flush();
    }

    /// Settle where every group's tables are, and what its descriptor may be believed about.
    fn descriptors(c: *Checker) Error!void {
        const geo = &c.fs.geo;
        try locate.settle(c);
        for (0..geo.groups) |gi| {
            const g: u32 = @intCast(gi);
            const d = c.fs.desc(g);
            if (!d.checksumOk(geo, &c.fs.sb, g)) {
                try c.report(.{ .kind = .desc_checksum, .group = g });
                c.distrust(g);
                d.seal(geo, &c.fs.sb, g);
                c.sb_dirty = true;
            }
            // The root lives there.
            if (g == 0 and geo.groupCsum() and d.flags() & G.inode_uninit != 0) {
                try c.report(.{ .kind = .desc_uninit_first, .group = g });
                c.distrust(g);
            }
            const uninit = d.flags() & (G.inode_uninit | G.block_uninit) != 0 or d.itableUnused() != 0;
            if (!geo.groupCsum() and uninit) {
                try c.report(.{ .kind = .desc_uninit_no_csum, .group = g });
                c.distrust(g);
            }
            if (g == geo.groups - 1 and d.flags() & G.block_uninit != 0) {
                try c.report(.{ .kind = .desc_uninit_last, .group = g });
                d.setFlags(d.flags() & ~G.block_uninit);
                c.sb_dirty = true;
            }
            if (geo.groupCsum() and d.itableUnused() > @min(d.freeInodes(), geo.inodes_per_group)) {
                try c.report(.{ .kind = .desc_itable_unused, .group = g, .found = d.itableUnused(), .expected = d.freeInodes() });
                d.setItableUnused(0);
                c.sb_dirty = true;
            }
            if (d.freeBlocks() > geo.clusters_per_group or d.freeInodes() > geo.inodes_per_group or d.usedDirs() > geo.inodes_per_group)
                try c.report(.{ .kind = .desc_counts_range, .group = g });
        }
    }

    /// Forget what a descriptor says was never initialised.
    pub fn distrust(c: *Checker, group: u32) void {
        const d = c.fs.desc(group);
        d.setFlags(d.flags() & ~(G.inode_uninit | G.block_uninit));
        d.setItableUnused(0);
        c.sb_dirty = true;
    }

    fn markMeta(c: *Checker, blk: u64) error{OutOfMemory}!bool {
        const k = c.fs.geo.clusterOf(blk);
        _ = try c.used.set(k);
        return !try c.meta.set(k);
    }

    /// Mark the superblocks, descriptors, bitmaps and inode tables, and find tables that are
    /// out of place or on top of each other.
    fn metadataBlocks(c: *Checker) Error!void {
        const geo = &c.fs.geo;
        if (geo.block_size == 1024 and geo.first_data_block == 0) _ = try c.markMeta(0);
        for (0..geo.groups) |gi| {
            const m = geo.groupMeta(@intCast(gi));
            if (m.super) |b| _ = try c.markMeta(b);
            for (0..m.desc_blocks + m.reserved_blocks) |i| {
                if (m.desc_start + i < geo.blocks_count) _ = try c.markMeta(m.desc_start + i);
            }
        }
        // Tables of different groups may share a cluster on bigalloc, so overlap is judged
        // on blocks, in a bitmap of their own.
        var tables: Bitmap = try .init(c.gpa, geo.blocks_count);
        defer tables.deinit();
        // The tables come first: where one collides with a bitmap, the bitmap can be rebuilt.
        const kinds = [_]problem.Kind{ .desc_inode_table, .desc_block_bitmap, .desc_inode_bitmap };
        for (kinds, 0..) |kind, which| for (0..geo.groups) |gi| {
            const g: u32 = @intCast(gi);
            const d = c.fs.desc(g);
            const r = locate.range(geo, g);
            const at = switch (which) {
                0 => d.inodeTable(),
                1 => d.blockBitmap(),
                else => d.inodeBitmap(),
            };
            const len: u64 = if (which == 0) geo.itable_blocks else 1;
            var good = at >= r.lo and at < r.hi and len <= r.hi - at;
            if (good) for (at..at + len) |b| {
                if (tables.get(b) or c.isFixed(b)) {
                    good = false;
                    break;
                }
            };
            if (!good) {
                try c.report(.{ .kind = kind, .group = g, .block = at });
                switch (which) {
                    0 => {
                        d.setInodeTable(0);
                        try c.bad_itable.put(c.gpa, g, {});
                    },
                    1 => d.setBlockBitmap(0),
                    else => d.setInodeBitmap(0),
                }
                const list = c.relocate.items;
                if (std.mem.indexOfScalar(u32, list, g) == null) try c.relocate.append(c.gpa, g);
                continue;
            }
            for (at..at + len) |b| {
                _ = try tables.set(b);
                _ = try c.markMeta(b);
                if (geo.groupOf(b) != g) _ = try c.hosts.set(geo.groupOf(b));
            }
        };
        if (geo.hasIncompat(f.Incompat.mmp)) {
            const b = c.fs.sb.get(u64, S.mmp_block);
            if (b <= geo.first_data_block or b >= geo.blocks_count) {
                try c.report(.{ .kind = .mmp_block, .block = b });
                c.setFeature(S.incompat, f.Incompat.mmp, false);
            } else {
                const twice = try c.used.set(geo.clusterOf(b));
                var raw: [f.super_size]u8 = undefined;
                const at = b << geo.log_block_size;
                try c.fs.dev.read(at, &raw);
                if (!mmp.sound(geo, c.fs.sb.csumSeed(), &raw)) {
                    try c.report(.{ .kind = .mmp_block, .block = b });
                    if (twice or try inodes.hasOwner(c, b, 0)) {
                        // Not its place: something of the filesystem's own or a file's is there.
                        c.setFeature(S.incompat, f.Incompat.mmp, false);
                    } else {
                        mmp.reset(geo, &c.fs.sb, c.opt.now, &raw);
                        try c.fs.dev.write(at, &raw);
                    }
                }
            }
        }
    }

    /// Whether a block belongs to a superblock copy or descriptor table of its group.
    fn isFixed(c: *const Checker, blk: u64) bool {
        const geo = &c.fs.geo;
        if (blk < geo.first_data_block) return true;
        const m = geo.groupMeta(geo.groupOf(blk));
        if (m.super == blk) return true;
        const n = m.desc_blocks + m.reserved_blocks;
        return n != 0 and blk >= m.desc_start and blk < m.desc_start + n;
    }

    /// Find new homes for tables marked bad. A lost inode table comes back empty.
    fn relocateTables(c: *Checker) Error!void {
        const geo = &c.fs.geo;
        const zero = try c.fs.allocBlock();
        defer c.gpa.free(zero);
        @memset(zero, 0);
        for (c.relocate.items) |g| {
            const d = c.fs.desc(g);
            const r = locate.range(geo, g);
            if (d.blockBitmap() == 0) {
                const b = try c.findRun(r, geo.groupFirst(g), 1);
                d.setBlockBitmap(b);
                try c.fs.writeBlock(b, zero);
            }
            if (d.inodeBitmap() == 0) {
                const b = try c.findRun(r, geo.groupFirst(g), 1);
                d.setInodeBitmap(b);
                try c.fs.writeBlock(b, zero);
            }
            if (d.inodeTable() == 0) {
                const b = try c.findRun(r, geo.groupFirst(g), geo.itable_blocks);
                d.setInodeTable(b);
                for (b..b + geo.itable_blocks) |x| try c.fs.writeBlock(x, zero);
            }
            c.distrust(g);
        }
        c.sb_dirty = true;
        c.backups_dirty = true;
    }

    /// `n` free blocks in a row inside `r`, preferably at or after `goal`, claimed.
    fn findRun(c: *Checker, r: locate.Range, goal: u64, n: u64) Error!u64 {
        const geo = &c.fs.geo;
        for ([_]u64{ @max(goal, r.lo), r.lo }) |from| {
            var start = from;
            var i = from;
            while (i < r.hi and i - start < n) : (i += 1) {
                if (c.used.get(geo.clusterOf(i))) start = i + 1;
            }
            if (i - start >= n) {
                for (start..start + n) |b| _ = try c.markMeta(b);
                return start;
            }
        }
        return error.NoSpace;
    }

    // ---- orphans ----

    /// Finish what the kernel had pending: delete unlinked inodes, truncate the rest.
    fn orphans(c: *Checker) Error!void {
        const sb = &c.fs.sb;
        const buf = try c.gpa.alloc(u8, c.fs.geo.inode_size);
        defer c.gpa.free(buf);
        var next = sb.get(u32, S.last_orphan);
        if (next != 0) {
            var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
            defer seen.deinit(c.gpa);
            while (next != 0) {
                const ino = next;
                const usable = ino >= c.fs.geo.first_ino and ino <= c.fs.geo.inodes_count and
                    !c.bad_itable.contains(c.fs.geo.inodeGroup(ino));
                if (!usable or (try seen.getOrPut(c.gpa, ino)).found_existing) {
                    try c.report(.{ .kind = if (seen.count() == 0) .super_orphan_head else .orphan_list, .ino = ino });
                    break;
                }
                next = try c.orphan(ino, buf);
            }
            sb.set(u32, S.last_orphan, 0);
            c.sb_dirty = true;
        }
        try c.orphanFile(buf);
    }

    /// Settle one orphan; returns the next on the list, which hides in its deletion time.
    fn orphan(c: *Checker, ino: u32, buf: []u8) Error!u32 {
        const n = c.fs.readInode(ino, buf) catch |e| switch (e) {
            error.Corrupt, error.OutOfBounds => return 0,
            else => return e,
        };
        const next = n.get(u32, I.dtime);
        try c.report(.{ .kind = .orphan_inode, .ino = ino });
        c.quiet_counts = true;
        if (n.links() == 0) {
            n.set(u32, I.dtime, c.deletionTime());
        } else {
            n.set(u32, I.dtime, 0);
            try c.truncate.put(c.gpa, ino, {});
        }
        try c.fs.writeInode(n);
        return next;
    }

    const orphan_magic: u32 = 0x0b10ca04;

    fn orphanFile(c: *Checker, buf: []u8) Error!void {
        const geo = &c.fs.geo;
        const present = geo.hasRo(f.RoCompat.orphan_present);
        if (!geo.hasCompat(f.Compat.orphan_file)) {
            if (present) {
                try c.report(.{ .kind = .orphan_file });
                c.setFeature(S.ro_compat, f.RoCompat.orphan_present, false);
            }
            try c.formerOrphanFile(buf);
            return;
        }
        const ino = c.fs.sb.get(u32, S.orphan_file_inum);
        // It is written under the journal's protection and means nothing without one.
        const bad = !geo.hasCompat(f.Compat.has_journal) or try c.orphanFileBlocks(ino, buf, present);
        if (bad) {
            // The file only matters between an unlink and the next mount: without it the
            // kernel falls back to the list in the superblock.
            try c.report(.{ .kind = .orphan_file, .ino = ino });
            if (ino >= geo.first_ino and ino <= geo.inodes_count) if (c.fs.readInode(ino, buf)) |n| {
                @memset(n.raw, 0);
                try c.fs.writeInode(n);
            } else |_| {};
            c.fs.sb.set(u32, S.orphan_file_inum, 0);
            c.setFeature(S.compat, f.Compat.orphan_file, false);
            c.quiet_counts = true;
        }
        if (present) c.setFeature(S.ro_compat, f.RoCompat.orphan_present, false);
    }

    /// Without the feature the superblock must not name an orphan file, and one that is still
    /// there has no name, so nothing would ever free it.
    fn formerOrphanFile(c: *Checker, buf: []u8) Error!void {
        const geo = &c.fs.geo;
        const ino = c.fs.sb.get(u32, S.orphan_file_inum);
        if (ino == 0) return;
        try c.report(.{ .kind = .orphan_file, .ino = ino });
        c.fs.sb.set(u32, S.orphan_file_inum, 0);
        c.sb_dirty = true;
        if (ino < geo.first_ino or ino > geo.inodes_count or c.bad_itable.contains(geo.inodeGroup(ino))) return;
        const n = c.fs.readInode(ino, buf) catch return;
        if (!n.isReg() or n.size() < geo.block_size) return;
        // The number may be the damaged part: only a file with the magic is one.
        var mark: [4]u8 = undefined;
        const got = c.fs.read(n, geo.block_size - 8, &mark) catch |e| switch (e) {
            error.InputOutput, error.OutOfMemory => return e,
            else => return,
        };
        if (got != 4 or rd(u32, &mark, 0) != orphan_magic) return;
        @memset(n.raw, 0);
        try c.fs.writeInode(n);
        c.quiet_counts = true;
    }

    /// Returns whether the orphan file is unusable.
    fn orphanFileBlocks(c: *Checker, ino: u32, buf: []u8, present: bool) Error!bool {
        const geo = &c.fs.geo;
        if (ino < geo.first_ino or ino > geo.inodes_count) return true;
        const file = c.fs.readInode(ino, buf) catch return true;
        if (!file.isReg() or file.links() == 0 or file.size() % geo.block_size != 0) return true;
        const seed = file.blockSeed(c.fs.seed);
        const block = try c.fs.allocBlock();
        defer c.gpa.free(block);
        const ibuf = try c.gpa.alloc(u8, geo.inode_size);
        defer c.gpa.free(ibuf);
        const blocks = file.size() >> geo.log_block_size;
        if (blocks > geo.blocks_count) return true;
        const end = geo.block_size - 8;
        for (0..@intCast(blocks)) |lblk| {
            const m = c.fs.map(file, @intCast(lblk)) catch return true;
            const pblk = m.pblk orelse return true;
            c.fs.readBlock(pblk, block) catch return true;
            if (rd(u32, block, end) != orphan_magic) return true;
            if (geo.metadataCsum() and rd(u32, block, end + 4) != crc.crc32c(crc.crc32cInt(seed, u64, pblk), block[0..end])) return true;
            // Without checksums the field is zero, and e2fsck compares even that.
            const stale = !geo.metadataCsum() and rd(u32, block, end + 4) != 0;
            if (bytes.isZero(block[0..end]) and !stale) continue;
            // A checksum covers the inode's and the block's number; the magic alone says less.
            if (!geo.metadataCsum() and try inodes.hasOwner(c, pblk, ino)) return true;
            if (!present) {
                try c.report(.{ .kind = .orphan_file, .ino = ino, .block = pblk });
            } else {
                var i: usize = 0;
                while (i < end) : (i += 4) {
                    const o = rd(u32, block, i);
                    if (o == 0) continue;
                    if (o < geo.first_ino or o > geo.inodes_count) {
                        try c.report(.{ .kind = .orphan_list, .ino = o });
                        continue;
                    }
                    _ = try c.orphan(o, ibuf);
                }
            }
            @memset(block[0..end], 0);
            wr(u32, block, end + 4, if (geo.metadataCsum()) crc.crc32c(crc.crc32cInt(seed, u64, pblk), block[0..end]) else 0);
            try c.fs.writeBlock(pblk, block);
        }
        return false;
    }

    // ---- pass 5: bitmaps and counts ----

    fn bitmaps(c: *Checker) Error!void {
        const geo = &c.fs.geo;
        const gpa = c.gpa;
        const want = try c.fs.allocBlock();
        defer gpa.free(want);
        const have = try c.fs.allocBlock();
        defer gpa.free(have);
        var free_blocks: u64 = 0;
        var free_inodes: u64 = 0;
        const dirs_in = try gpa.alloc(u32, geo.groups);
        defer gpa.free(dirs_in);
        @memset(dirs_in, 0);
        for (c.dir_list.items) |d| {
            if (c.inode_used.get(d.ino)) dirs_in[geo.inodeGroup(d.ino)] += 1;
        }
        for (0..geo.groups) |gi| {
            const g: u32 = @intCast(gi);
            const d = c.fs.desc(g);
            // Blocks, in clusters.
            const first = geo.clusterOf(geo.groupFirst(g));
            const n = geo.clusterOf(geo.groupEnd(g) - 1) + 1 - first;
            const in_use = c.used.count(first, first + n);
            c.used.exportBits(first, n, want);
            setTail(want, n);
            const free: u32 = @intCast(n - in_use);
            try c.compareBitmap(.block, g, d, want, have, n, geo.clusters_per_group);
            if (d.freeBlocks() != free) {
                try c.count(.group_free_blocks, g, d.freeBlocks(), free);
                d.setFreeBlocks(free);
                c.sb_dirty = true;
            }
            free_blocks += free;
            // Inodes.
            const ifirst = @as(u64, g) * geo.inodes_per_group + 1;
            const used_inodes = c.inode_used.count(ifirst, ifirst + geo.inodes_per_group);
            c.inode_used.exportBits(ifirst, geo.inodes_per_group, want);
            setTail(want, geo.inodes_per_group);
            const ifree: u32 = @intCast(geo.inodes_per_group - used_inodes);
            try c.compareBitmap(.inode, g, d, want, have, geo.inodes_per_group, geo.inodes_per_group);
            if (d.freeInodes() != ifree) {
                try c.count(.group_free_inodes, g, d.freeInodes(), ifree);
                d.setFreeInodes(ifree);
                c.sb_dirty = true;
            }
            if (d.usedDirs() != dirs_in[gi]) {
                try c.count(.group_used_dirs, g, d.usedDirs(), dirs_in[gi]);
                d.setUsedDirs(dirs_in[gi]);
                c.sb_dirty = true;
            }
            free_inodes += ifree;
        }
        const total = free_blocks * geo.cluster_ratio;
        if (c.fs.sb.freeBlocks() != total) {
            if (!c.quiet_counts) try c.report(.{ .kind = .super_free_blocks, .found = c.fs.sb.freeBlocks(), .expected = total });
            c.fs.sb.setFreeBlocks(total);
            c.sb_dirty = true;
        }
        if (c.fs.sb.get(u32, S.free_inodes) != free_inodes) {
            if (!c.quiet_counts) try c.report(.{ .kind = .super_free_inodes, .found = c.fs.sb.get(u32, S.free_inodes), .expected = free_inodes });
            c.fs.sb.set(u32, S.free_inodes, @intCast(free_inodes));
            c.sb_dirty = true;
        }
    }

    fn count(c: *Checker, kind: problem.Kind, g: u32, found: u64, expected: u64) Error!void {
        if (!c.quiet_counts) try c.report(.{ .kind = kind, .group = g, .found = found, .expected = expected });
    }

    fn compareBitmap(c: *Checker, which: f.Desc.Which, g: u32, d: f.Desc, want: []const u8, have: []u8, n: u64, csum_bits: u32) Error!void {
        const geo = &c.fs.geo;
        const flag = if (which == .block) G.block_uninit else G.inode_uninit;
        const at = if (which == .block) d.blockBitmap() else d.inodeBitmap();
        const csum_len = csum_bits / 8;
        if (geo.groupCsum() and d.flags() & flag != 0) {
            // The bitmap was never written; its contents are implied.
            const implied = if (which == .block) try c.impliedUse(g) else 0;
            const actual = if (which == .block)
                c.used.count(geo.clusterOf(geo.groupFirst(g)), geo.clusterOf(geo.groupFirst(g)) + n)
            else
                c.inode_used.count(@as(u64, g) * geo.inodes_per_group + 1, @as(u64, g) * geo.inodes_per_group + 1 + n);
            // The kernel reconstructs such a bitmap from the group's own tables alone, so one
            // that holds another group's tables must have been written out.
            const own_only = which == .inode or !c.hosts.get(g);
            if (implied == actual and own_only) return;
            if (!c.quiet_counts) try c.report(.{ .kind = if (which == .block) .block_uninit else .inode_uninit, .group = g });
        } else {
            try c.fs.readBlock(at, have);
            const csum_ok = !geo.metadataCsum() or d.bitmapOk(which, c.fs.seed, have[0..csum_len]);
            const same_bits = sameBits(want, have, n);
            const same_tail = same_bits and std.mem.eql(u8, want, have);
            if (!same_bits and !c.quiet_counts) {
                const diff = firstDiff(want, have, n);
                const base = if (which == .block) geo.clusterOf(geo.groupFirst(g)) * geo.cluster_ratio else @as(u64, g) * geo.inodes_per_group + 1;
                const unit = if (which == .block) geo.cluster_ratio else 1;
                try c.report(.{ .kind = if (which == .block) .block_bitmap else .inode_bitmap, .group = g, .found = base + diff * unit });
            } else if (same_bits and !same_tail) try c.report(.{ .kind = .bitmap_padding, .group = g });
            if (!csum_ok and same_tail)
                try c.report(.{ .kind = if (which == .block) .block_bitmap_checksum else .inode_bitmap_checksum, .group = g });
            if (csum_ok and same_tail) return;
        }
        try c.fs.writeBlock(at, want);
        d.setFlags(d.flags() & ~flag);
        if (geo.metadataCsum()) d.setBitmapCsum(which, c.fs.seed, want[0..csum_len]);
        c.sb_dirty = true;
    }

    /// Clusters a group with an unwritten block bitmap is understood to use: metadata only.
    fn impliedUse(c: *Checker, g: u32) Error!u64 {
        const geo = &c.fs.geo;
        const first = geo.clusterOf(geo.groupFirst(g));
        const end = geo.clusterOf(geo.groupEnd(g) - 1) + 1;
        return c.meta.count(first, end);
    }

    // ---- writing back ----

    /// Put the superblock and descriptors into the overlay if they changed.
    pub fn flush(c: *Checker) Error!void {
        if (!c.sb_dirty) return;
        try writeSupers(c.fs, c.backups_dirty);
        c.sb_dirty = false;
    }
};

/// Seal and write the superblock and descriptor table, and with `backups` every copy.
pub fn writeSupers(fs: *reader.Fs, backups: bool) reader.Error!void {
    const geo = &fs.geo;
    for (0..geo.groups) |gi| fs.desc(@intCast(gi)).seal(geo, &fs.sb, @intCast(gi));
    fs.sb.set(u16, S.block_group_nr, 0);
    fs.sb.seal();
    try fs.dev.write(f.super_offset, &fs.sb.raw);
    const bs = geo.block_size;
    for (0..geo.desc_blocks) |i| {
        try fs.writeBlock(geo.descBlock(@intCast(i), 0), fs.descs[i * bs ..][0..bs]);
    }
    if (!backups) return;
    for (1..geo.groups) |gi| {
        const g: u32 = @intCast(gi);
        const m = geo.groupMeta(g);
        if (m.super) |b| {
            var copy = fs.sb;
            copy.set(u16, S.block_group_nr, @truncate(g));
            // Only the primary knows whether the journal is dirty.
            copy.set(u32, S.incompat, copy.get(u32, S.incompat) & ~f.Incompat.recover);
            copy.seal();
            try fs.dev.write(b << geo.log_block_size, &copy.raw);
        }
        if (m.desc_blocks == 0) continue;
        if (geo.hasIncompat(f.Incompat.meta_bg) and g / geo.desc_per_block >= geo.first_meta_bg) {
            const i = g / geo.desc_per_block;
            try fs.writeBlock(m.desc_start, fs.descs[@as(usize, i) * bs ..][0..bs]);
        } else for (0..m.desc_blocks) |i| try fs.writeBlock(m.desc_start + i, fs.descs[i * bs ..][0..bs]);
    }
}

/// Set every bit from `n` to the end of the block, as the format wants.
pub fn setTail(bits: []u8, n: u64) void {
    var i = n;
    while (i % 8 != 0 and i / 8 < bits.len) : (i += 1) bits[@intCast(i / 8)] |= @as(u8, 1) << @intCast(i % 8);
    if (i / 8 < bits.len) @memset(bits[@intCast(i / 8)..], 0xff);
}

fn sameBits(a: []const u8, b: []const u8, n: u64) bool {
    const whole: usize = @intCast(n / 8);
    if (!std.mem.eql(u8, a[0..whole], b[0..whole])) return false;
    if (n % 8 == 0) return true;
    const mask = (@as(u8, 1) << @intCast(n % 8)) - 1;
    return (a[whole] ^ b[whole]) & mask == 0;
}

fn firstDiff(a: []const u8, b: []const u8, n: u64) u64 {
    for (a, b, 0..) |x, y, i| if (x != y) return @min(n, i * 8 + @ctz(x ^ y));
    return n;
}
