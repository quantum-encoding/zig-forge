//! Where a group's bitmaps and inode table are, when its descriptor may be wrong.
//!
//! An inode table holds everything that is known about its files, and a wrong address for one
//! is the most expensive single word on the disk: taken at its word, the group comes back
//! empty. The right value is usually still there, in a backup of the descriptors, next to the
//! neighbouring group's table, or plain to see on the disk. So candidates are compared by
//! what they hold. A bitmap holds nothing that cannot be computed, and always yields to a table.

const std = @import("std");
const f = @import("format.zig");
const bytes = @import("bytes.zig");
const check = @import("check.zig");
const reader = @import("fs.zig");
const Checker = check.Checker;
const Error = check.Error;
const rd = bytes.rd;
const S = f.S;
const I = f.I;

/// Correct the descriptors in memory. What is still wrong afterwards has to be moved.
pub fn settle(c: *Checker) Error!void {
    const geo = &c.fs.geo;
    const backup = try readBackup(c);
    defer if (backup) |b| c.gpa.free(b);
    for (0..geo.groups) |gi| {
        const g: u32 = @intCast(gi);
        const d = c.fs.desc(g);
        const b: ?f.Desc = if (backup) |x| descOf(geo, x, g) else null;
        const trusted = d.checksumOk(geo, &c.fs.sb, g);
        const differs = b != null and (b.?.inodeTable() != d.inodeTable() or
            b.?.blockBitmap() != d.blockBitmap() or b.?.inodeBitmap() != d.inodeBitmap());
        const unsure = !trusted or differs or !fits(&c.fs.geo, g, d.inodeTable(), geo.itable_blocks) or
            (g == 0 and !try rootFound(c.fs));
        if (!unsure) continue;
        const was = d.inodeTable();
        const now = try table(c, g, d, b, trusted);
        if (now != was) {
            try c.report(.{ .kind = .desc_inode_table, .group = g, .block = was, .expected = now });
            d.setInodeTable(now);
            moved(c, g);
        }
        const old_b = d.blockBitmap();
        const old_i = d.inodeBitmap();
        const new_b = try bitmap(c, g, .block, d, b, trusted);
        const new_i = try bitmap(c, g, .inode, d, b, trusted);
        if (new_b != old_b) {
            try c.report(.{ .kind = .desc_block_bitmap, .group = g, .block = old_b, .expected = new_b });
            d.setBlockBitmap(new_b);
            moved(c, g);
        }
        if (new_i != old_i) {
            try c.report(.{ .kind = .desc_inode_bitmap, .group = g, .block = old_i, .expected = new_i });
            d.setInodeBitmap(new_i);
            moved(c, g);
        }
    }
}

/// Whether group 0's inode table is where its descriptor says, by the root's inode.
pub fn rootFound(fs: *const reader.Fs) reader.Error!bool {
    return rootIn(fs, fs.desc(0).inodeTable());
}

/// How much of a filesystem is found under this superblock: directories that name themselves,
/// anywhere in the inode tables, less what cannot be an inode there. What decides between
/// two superblocks that disagree about the layout.
pub fn evidence(fs: *const reader.Fs) reader.Error!i64 {
    const geo = &fs.geo;
    const block = try fs.allocBlock();
    defer fs.gpa.free(block);
    const per_block = geo.block_size / geo.inode_size;
    var total: i64 = 0;
    for (0..geo.groups) |gi| {
        const g: u32 = @intCast(gi);
        const at = fs.desc(g).inodeTable();
        if (!fits(geo, g, at, geo.itable_blocks)) continue;
        for (0..geo.inodes_per_group) |i| {
            if (i % per_block == 0) try fs.readBlock(at + i / per_block, block);
            const n: f.Inode = .{ .ino = @intCast(gi * geo.inodes_per_group + i + 1), .raw = block[(i % per_block) * geo.inode_size ..][0..geo.inode_size] };
            if (n.links() == 0 or (n.ino < f.first_ino and n.ino != f.Ino.root)) continue;
            if (f.Mode.dirType(n.mode()) == 0) total -= 1;
            if (n.isDir() and !n.has(f.InodeFlags.inline_data)) total += if (try ownDir(fs, n)) 1 else -1;
        }
    }
    return total;
}

/// Without a backup to compare with: fields whose damage shows in where the root is, and
/// whose value follows from where it is found. Returns whether one was corrected.
pub fn deduce(fs: *reader.Fs) reader.Error!bool {
    if (try rootFound(fs)) return false;
    const was = fs.geo;
    // The reserved descriptor blocks end where the first table begins.
    if (was.reserved_gdt != 0) {
        fs.geo.reserved_gdt = 0;
        if (try rootFound(fs)) {
            const d = fs.desc(0);
            const m = fs.geo.groupMeta(0);
            const first = @min(d.inodeTable(), @min(d.blockBitmap(), d.inodeBitmap()));
            const start = m.desc_start + m.desc_blocks;
            fs.geo.reserved_gdt = if (first > start) @intCast(@min(first - start, was.reserved_gdt)) else 0;
            fs.sb.set(u16, S.reserved_gdt_blocks, @intCast(fs.geo.reserved_gdt));
            return true;
        }
        fs.geo = was;
    }
    var size: u32 = 128;
    while (size <= @min(4096, was.block_size)) : (size *= 2) {
        if (size == was.inode_size) continue;
        var sb = fs.sb;
        sb.set(u16, S.inode_size, @intCast(size));
        fs.geo = f.Geometry.parse(&sb.raw) catch continue;
        if (fs.geo.desc_blocks == was.desc_blocks and try rootFound(fs)) {
            fs.sb = sb;
            return true;
        }
    }
    fs.geo = was;
    return false;
}

pub const Range = struct { lo: u64, hi: u64 };

/// Where a group's bitmaps and inode table may be: anywhere with flex_bg, else inside the
/// group itself.
pub fn range(geo: *const f.Geometry, group: u32) Range {
    if (geo.hasIncompat(f.Incompat.flex_bg)) return .{ .lo = @max(1, geo.first_data_block), .hi = geo.blocks_count };
    return .{ .lo = @max(1, geo.groupFirst(group)), .hi = geo.groupEnd(group) };
}

fn moved(c: *Checker, g: u32) void {
    // What the descriptor says was never used was said about another place.
    c.distrust(g);
    c.backups_dirty = true;
}

fn descOf(geo: *const f.Geometry, table_: []u8, g: u32) f.Desc {
    return .{ .raw = table_[@as(usize, g) * geo.desc_size ..][0..geo.desc_size] };
}

/// The most plausible backup of the descriptor table, of the first few; null without one that
/// belongs to this filesystem. Caller frees.
fn readBackup(c: *Checker) Error!?[]u8 {
    const geo = &c.fs.geo;
    var best: ?[]u8 = null;
    errdefer if (best) |b| c.gpa.free(b);
    var best_bad: u32 = 0;
    var tries: u32 = 0;
    for (1..geo.groups) |gi| {
        const g: u32 = @intCast(gi);
        if (!geo.hasSuper(g)) continue;
        if (tries == 4 or (best != null and best_bad == 0)) break;
        tries += 1;
        var sb: f.Super = undefined;
        c.fs.dev.read(geo.superBlock(g) << geo.log_block_size, &sb.raw) catch |e| {
            if (e == error.OutOfMemory) return e;
            continue;
        };
        const other = f.Geometry.parse(&sb.raw) catch continue;
        const own = std.mem.eql(u8, sb.raw[S.uuid..][0..16], c.fs.sb.raw[S.uuid..][0..16]) and
            other.block_size == geo.block_size and other.blocks_per_group == geo.blocks_per_group and
            other.inodes_per_group == geo.inodes_per_group and other.desc_size == geo.desc_size and
            other.groups == geo.groups;
        if (!own or !sb.checksumOk()) continue;
        const copy = try c.gpa.alloc(u8, c.fs.descs.len);
        var keep = false;
        defer if (!keep) c.gpa.free(copy);
        const complete = for (0..geo.desc_blocks) |i| {
            c.fs.readBlock(geo.descBlock(@intCast(i), g), copy[i * geo.block_size ..][0..geo.block_size]) catch |e| {
                if (e == error.OutOfMemory) return e;
                break false;
            };
        } else true;
        if (!complete) continue;
        const bad = badLocations(c, copy);
        if (best == null or bad < best_bad) {
            if (best) |b| c.gpa.free(b);
            best = copy;
            best_bad = bad;
            keep = true;
        }
    }
    return best;
}

fn badLocations(c: *const Checker, descs: []u8) u32 {
    var bad: u32 = 0;
    for (0..c.fs.geo.groups) |gi| {
        const g: u32 = @intCast(gi);
        const d = descOf(&c.fs.geo, descs, g);
        bad += @intFromBool(!fits(&c.fs.geo, g, d.blockBitmap(), 1));
        bad += @intFromBool(!fits(&c.fs.geo, g, d.inodeBitmap(), 1));
        bad += @intFromBool(!fits(&c.fs.geo, g, d.inodeTable(), c.fs.geo.itable_blocks));
    }
    return bad;
}

/// Whether `len` blocks at `at` are where group `g` may keep a table, clear of the superblock
/// and descriptor copies.
fn fits(geo: *const f.Geometry, g: u32, at: u64, len: u64) bool {
    const r = range(geo, g);
    if (at < r.lo or at >= r.hi or len > r.hi - at) return false;
    // Superblock copies start groups, so only the groups touched need a look.
    for (geo.groupOf(at)..geo.groupOf(at + len - 1) + 1) |x| {
        const m = geo.groupMeta(@intCast(x));
        if (m.super) |s| if (s >= at and s < at + len) return false;
        const n: u64 = m.desc_blocks + m.reserved_blocks;
        if (n != 0 and m.desc_start < at + len and at < m.desc_start + n) return false;
    }
    return true;
}

/// Whether a block is in no superblock copy, descriptor table, bitmap or inode table.
pub fn outsideTables(fs: *const reader.Fs, at: u64) bool {
    const geo = &fs.geo;
    if (at < geo.first_data_block or at >= geo.blocks_count or !fits(geo, geo.groupOf(at), at, 1)) return false;
    for (0..geo.groups) |g| {
        const d = fs.desc(@intCast(g));
        if (at == d.blockBitmap() or at == d.inodeBitmap()) return false;
        if (at >= d.inodeTable() and at - d.inodeTable() < geo.itable_blocks) return false;
    }
    return true;
}

// ---- inode tables ----

/// The address of group `g`'s inode table: of the candidates, the one that holds the most.
fn table(c: *Checker, g: u32, d: f.Desc, b: ?f.Desc, trusted: bool) Error!u64 {
    const geo = &c.fs.geo;
    const len = geo.itable_blocks;
    const own = d.inodeTable();
    var list: [5]u64 = undefined;
    var n: usize = 0;
    // Earlier ones win ties: an empty table says nothing either way.
    if (trusted) add(&list, &n, own);
    if (b) |x| add(&list, &n, x.inodeTable());
    if (!trusted) add(&list, &n, own);
    // With flex_bg the tables of neighbouring groups follow each other.
    if (g > 0) add(&list, &n, c.fs.desc(g - 1).inodeTable() +| len);
    if (g + 1 < geo.groups) add(&list, &n, c.fs.desc(g + 1).inodeTable() -| len);
    add(&list, &n, d.inodeBitmap() +| 1);
    var best: ?u64 = null;
    var best_score: i64 = 0;
    var settled = false;
    for (list[0..n]) |at| {
        if (!fits(&c.fs.geo, g, at, len)) continue;
        const s = try score(c, g, at);
        // The last ones are guesses: they need something to show.
        const guess = at != own and (b == null or at != b.?.inodeTable());
        if (guess and (s <= 0 or settled)) continue;
        if (best == null or s > best_score) {
            best = at;
            best_score = s;
        }
        // Two witnesses, and nothing there against them.
        if (at == own and b != null and at == b.?.inodeTable() and s >= 0) settled = true;
    }
    if (g == 0) if (best == null or !try rootIn(c.fs, best.?)) {
        // Copies of table blocks lie in the journal and among free blocks, so a root is not
        // enough: the place must hold more than the one it replaces.
        var hits: u32 = 0;
        var at = range(geo, 0).lo;
        const end = @min(range(geo, 0).hi, search_blocks);
        while (at < end and hits < 64) : (at += 1) {
            if (!try rootIn(c.fs, at)) continue;
            hits += 1;
            const s = try score(c, 0, at);
            if (s <= 0 or (best != null and s <= best_score)) continue;
            best = at;
            best_score = s;
        }
    };
    return best orelse own;
}

fn add(list: []u64, n: *usize, at: u64) void {
    if (std.mem.indexOfScalar(u64, list[0..n.*], at) != null) return;
    list[n.*] = at;
    n.* += 1;
}

/// How much group `g`'s inodes look like themselves at `at`. With checksums that is certain,
/// since they cover the inode's number; without, a directory names its own number.
fn score(c: *Checker, g: u32, at: u64) Error!i64 {
    const geo = &c.fs.geo;
    const block = try c.fs.allocBlock();
    defer c.gpa.free(block);
    const per_block = geo.block_size / geo.inode_size;
    var total: i64 = 0;
    for (0..geo.inodes_per_group) |i| {
        if (i % per_block == 0) try c.fs.readBlock(at + i / per_block, block);
        const raw = block[(i % per_block) * geo.inode_size ..][0..geo.inode_size];
        if (bytes.isZero(raw)) continue;
        const n: f.Inode = .{ .ino = @intCast(g * @as(u64, geo.inodes_per_group) + i + 1), .raw = raw };
        if (geo.metadataCsum()) {
            total += @intFromBool(n.checksumOk(geo, c.fs.seed));
            continue;
        }
        const typed = f.Mode.dirType(n.mode()) != 0;
        if (n.links() == 0) {
            total += @intFromBool(typed and n.get(u32, I.dtime) != 0);
            continue;
        }
        total += if (typed) 1 else -1;
        if (n.isDir() and !n.has(f.InodeFlags.inline_data)) total += if (try ownDir(c.fs, n)) 8 else -8;
    }
    // A table on top of a neighbour's is one of them misplaced.
    for ([_]?u32{ if (g > 0) g - 1 else null, if (g + 1 < geo.groups) g + 1 else null }) |x| {
        const o = c.fs.desc(x orelse continue).inodeTable();
        if (o < at + geo.itable_blocks and at < o +| geo.itable_blocks) total -= 1;
    }
    return total;
}

/// Whether the directory's first block starts with "." naming the directory itself.
fn ownDir(fs: *const reader.Fs, n: f.Inode) reader.Error!bool {
    const m = fs.map(n, 0) catch |e| switch (e) {
        error.OutOfMemory, error.InputOutput => return e,
        else => return false,
    };
    var head: [12]u8 = undefined;
    const at = m.pblk orelse return false;
    if (at >= fs.geo.blocks_count) return false;
    try fs.dev.read(at << fs.geo.log_block_size, &head);
    return rd(u32, &head, 0) == n.ino and head[6] == 1 and head[8] == '.';
}

/// Whether an inode table at `at` begins with the inodes of group 0: its second is the root,
/// a directory whose "." names itself.
fn rootIn(fs: *const reader.Fs, at: u64) reader.Error!bool {
    const geo = &fs.geo;
    if (!fits(geo, 0, at, geo.itable_blocks)) return false;
    const raw = try fs.gpa.alloc(u8, geo.inode_size);
    defer fs.gpa.free(raw);
    try fs.dev.read((at << geo.log_block_size) + geo.inode_size, raw);
    const n: f.Inode = .{ .ino = f.Ino.root, .raw = raw };
    if (!n.isDir() or n.links() == 0) return false;
    // An inline root has no "." to know it by.
    if (n.has(f.InodeFlags.inline_data)) return !geo.metadataCsum() or n.checksumOk(geo, fs.seed);
    return ownDir(fs, n);
}

/// How far to look for group 0's table. mkfs puts it among the first blocks, after the
/// bitmaps of its flexible group.
const search_blocks = 1 << 17;

// ---- bitmaps ----

fn bitmap(c: *Checker, g: u32, which: f.Desc.Which, d: f.Desc, b: ?f.Desc, trusted: bool) Error!u64 {
    const own = if (which == .block) d.blockBitmap() else d.inodeBitmap();
    const other = if (b) |x| (if (which == .block) x.blockBitmap() else x.inodeBitmap()) else return own;
    if (other == own or !free(c, g, d, other)) return own;
    if (!free(c, g, d, own)) return other;
    const x = try mismatch(c, which, d, own);
    const y = try mismatch(c, which, d, other);
    return if (y < x or (y == x and !trusted)) other else own;
}

/// Whether a bitmap can be at `at`: in range, and not inside the group's inode table.
fn free(c: *const Checker, g: u32, d: f.Desc, at: u64) bool {
    return fits(&c.fs.geo, g, at, 1) and (at < d.inodeTable() or at - d.inodeTable() >= c.fs.geo.itable_blocks);
}

/// How far the free count of a bitmap at `at` is from what the descriptor says.
fn mismatch(c: *Checker, which: f.Desc.Which, d: f.Desc, at: u64) Error!u64 {
    const geo = &c.fs.geo;
    const buf = try c.fs.allocBlock();
    defer c.gpa.free(buf);
    try c.fs.readBlock(at, buf);
    const n = if (which == .block) geo.clusters_per_group else geo.inodes_per_group;
    var used: u64 = 0;
    for (buf[0 .. n / 8]) |x| used += @popCount(x);
    const want: u64 = if (which == .block) d.freeBlocks() else d.freeInodes();
    const have = n - used;
    return if (have > want) have - want else want - have;
}
