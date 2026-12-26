//! Quota files: what each user, group and project uses, and may use. The format is the
//! kernel's "vfsv1" (Documentation/filesystems/quota.rst; fs/quota/quota_tree.c): 1 KiB
//! blocks in little-endian, block 0 a header, block 1 the root of a tree of four levels with
//! 256 references each. The path to a reference spells the id in base 256, and the block it
//! names holds the entry of that id among up to 14.
//!
//! The check counts what every inode uses and compares it with the files. Where one is wrong
//! it is written anew: limits and grace times are kept wherever they can be read.

const std = @import("std");
const f = @import("format.zig");
const bytes = @import("bytes.zig");
const reader = @import("fs.zig");
const check = @import("check.zig");
const dirs = @import("check_dirs.zig");
const inodes = @import("check_inodes.zig");
const Bitmap = @import("bitmap.zig").Bitmap;
const rd = bytes.rd;
const wr = bytes.wr;
const S = f.S;
const I = f.I;
const IF = f.InodeFlags;
const Allocator = std.mem.Allocator;
const Checker = check.Checker;
const Error = check.Error;

pub const Kind = enum {
    user,
    group,
    project,

    pub fn magic(k: Kind) u32 {
        return switch (k) {
            .user => 0xd9c01f11,
            .group => 0xd9c01927,
            .project => 0xd9c03f14,
        };
    }

    pub fn field(k: Kind) usize {
        return switch (k) {
            .user => S.usr_quota_inum,
            .group => S.grp_quota_inum,
            .project => S.prj_quota_inum,
        };
    }

    /// The inode reserved for it; the project quota file has an ordinary number.
    pub fn home(k: Kind) u32 {
        return switch (k) {
            .user => f.Ino.usr_quota,
            .group => f.Ino.grp_quota,
            .project => 0,
        };
    }
};

/// One entry. Space is in bytes, its limits in KiB; the times are ends of grace periods.
pub const Dquot = struct {
    space: u64 = 0,
    inodes: u64 = 0,
    space_hard: u64 = 0,
    space_soft: u64 = 0,
    inodes_hard: u64 = 0,
    inodes_soft: u64 = 0,
    space_time: u64 = 0,
    inodes_time: u64 = 0,

    fn limited(d: Dquot) bool {
        return d.space_hard | d.space_soft | d.inodes_hard | d.inodes_soft != 0;
    }

    fn blank(d: Dquot) bool {
        return d.space | d.inodes == 0 and !d.limited();
    }

    /// A grace period runs while a soft limit is exceeded, and only then.
    fn settleTimes(d: *Dquot, info: Info, now: u32) void {
        const kib = d.space / 1024 + @intFromBool(d.space % 1024 != 0);
        if (d.space_soft == 0 or kib <= d.space_soft) {
            d.space_time = 0;
        } else if (d.space_time == 0 and now != 0) d.space_time = @as(u64, now) + info.space_grace;
        if (d.inodes_soft == 0 or d.inodes <= d.inodes_soft) {
            d.inodes_time = 0;
        } else if (d.inodes_time == 0 and now != 0) d.inodes_time = @as(u64, now) + info.inodes_grace;
    }
};

pub const Info = struct {
    const week = 7 * 24 * 60 * 60;
    space_grace: u32 = week,
    inodes_grace: u32 = week,
    flags: u32 = 0,
};

const unit = 1024;
const refs = unit / 4;
const depth_of_tree = 4;
const leaf_head = 16;
const max_size = 1 << 31;
const entry_r0 = 48;
const entry_r1 = 72;

const Held = struct {
    d: Dquot,
    /// The block that holds it.
    block: u32,
    /// The tree leads to it.
    found: bool = false,
};

pub const File = struct {
    info: Info = .{},
    entries: std.AutoHashMapUnmanaged(u32, Held) = .empty,
    /// Nothing about its structure is wrong.
    sound: bool = true,

    pub fn deinit(q: *File, gpa: Allocator) void {
        q.entries.deinit(gpa);
    }
};

const Parser = struct {
    gpa: Allocator,
    fs: *const reader.Fs,
    n: f.Inode,
    q: *File,
    blocks: u32,
    entry: usize,
    seen: Bitmap,
    leaves: Bitmap,
    /// Blocks of the tree that lead to an entry.
    branches: Bitmap,

    fn get(p: *Parser, b: u32, out: *[unit]u8) Error!void {
        const got = p.fs.read(p.n, @as(u64, b) * unit, out) catch |e| switch (e) {
            error.Corrupt, error.OutOfBounds => 0,
            else => return e,
        };
        if (got < unit) p.q.sound = false;
        @memset(out[got..], 0);
    }

    /// Whether anything was found below `b`.
    fn tree(p: *Parser, b: u32, depth: u32, prefix: u32) Error!bool {
        var any = false;
        var buf: [unit]u8 = undefined;
        try p.get(b, &buf);
        for (0..refs) |i| {
            const to = rd(u32, &buf, 4 * i);
            if (to == 0) continue;
            const id = prefix << 8 | @as(u32, @intCast(i));
            if (to < 2 or to >= p.blocks) {
                p.q.sound = false;
                continue;
            }
            const first = !try p.seen.set(to);
            if (depth + 1 < depth_of_tree) {
                if (first) any = try p.tree(to, depth + 1, id) or any else p.q.sound = false;
                continue;
            }
            if (first) {
                _ = try p.leaves.set(to);
                try p.leaf(to, false);
            }
            const e = p.q.entries.getPtr(id) orelse {
                p.q.sound = false;
                continue;
            };
            if (e.block != to) {
                p.q.sound = false;
            } else {
                e.found = true;
                any = true;
            }
        }
        if (any) _ = try p.branches.set(b);
        return any;
    }

    fn perLeaf(p: *const Parser) usize {
        return (unit - leaf_head) / p.entry;
    }

    fn leaf(p: *Parser, b: u32, stray: bool) Error!void {
        var buf: [unit]u8 = undefined;
        try p.get(b, &buf);
        var count: usize = 0;
        for (0..p.perLeaf()) |i| {
            const s = p.slot(&buf, i);
            count += @intFromBool(!bytes.isZero(s));
            // Padding is not always zero, but a stray block that has any is not taken for a leaf.
            if (stray and p.entry == entry_r1 and rd(u32, s, 4) != 0) return;
        }
        // What does not even count itself right is no source of limits.
        if (count != rd(u16, &buf, 8)) {
            p.q.sound = false;
            return;
        }
        for (0..p.perLeaf()) |i| {
            const s = p.slot(&buf, i);
            if (bytes.isZero(s)) continue;
            const at = try p.q.entries.getOrPut(p.gpa, rd(u32, s, 0));
            if (at.found_existing) {
                p.q.sound = false;
                if (at.value_ptr.found) continue;
            }
            at.value_ptr.* = .{ .block = b, .d = if (p.entry == entry_r1) .{
                .inodes_hard = rd(u64, s, 8),
                .inodes_soft = rd(u64, s, 16),
                .inodes = rd(u64, s, 24),
                .space_hard = rd(u64, s, 32),
                .space_soft = rd(u64, s, 40),
                .space = rd(u64, s, 48),
                .space_time = rd(u64, s, 56),
                .inodes_time = rd(u64, s, 64),
            } else .{
                .inodes_hard = rd(u32, s, 4),
                .inodes_soft = rd(u32, s, 8),
                .inodes = rd(u32, s, 12),
                .space_hard = rd(u32, s, 16),
                .space_soft = rd(u32, s, 20),
                .space = rd(u64, s, 24),
                .space_time = rd(u64, s, 32),
                .inodes_time = rd(u64, s, 40),
            } };
        }
    }

    fn slot(p: *const Parser, buf: *const [unit]u8, i: usize) []const u8 {
        return buf[leaf_head + i * p.entry ..][0..p.entry];
    }

    /// The two lists new entries are placed from: unused blocks, and leaves with room.
    fn lists(p: *Parser, free_block: u32, free_entry: u32) Error!void {
        var buf: [unit]u8 = undefined;
        var b = free_block;
        while (b != 0) {
            if (b < 2 or b >= p.blocks or try p.seen.set(b)) {
                p.q.sound = false;
                break;
            }
            try p.get(b, &buf);
            b = rd(u32, &buf, 0);
        }
        b = free_entry;
        while (b != 0) {
            // Each leaf once: taking it off the set ends a circle.
            if (b >= p.blocks or !p.leaves.get(b)) {
                p.q.sound = false;
                break;
            }
            p.leaves.clear(b);
            try p.get(b, &buf);
            if (rd(u16, &buf, 8) >= p.perLeaf()) p.q.sound = false;
            b = rd(u32, &buf, 0);
        }
    }
};

/// Read a quota file. Whatever is wrong with it, what can be believed of it comes back.
pub fn read(gpa: Allocator, fs: *const reader.Fs, n: f.Inode, kind: Kind) Error!File {
    var q: File = .{};
    errdefer q.deinit(gpa);
    const size = n.size();
    if (!n.isReg() or size < 2 * unit or size > max_size) {
        q.sound = false;
        return q;
    }
    var p: Parser = .{
        .gpa = gpa,
        .fs = fs,
        .n = n,
        .q = &q,
        .blocks = 0,
        .entry = entry_r1,
        .seen = undefined,
        .leaves = undefined,
        .branches = undefined,
    };
    var head: [unit]u8 = undefined;
    try p.get(0, &head);
    const whole: u32 = @intCast(size / unit);
    if (rd(u32, &head, 0) == kind.magic() and rd(u32, &head, 4) <= 1) {
        if (rd(u32, &head, 4) == 0) p.entry = entry_r0;
        q.info = .{ .space_grace = rd(u32, &head, 8), .inodes_grace = rd(u32, &head, 12), .flags = rd(u32, &head, 16) };
    } else q.sound = false;
    p.blocks = rd(u32, &head, 20);
    if (p.blocks < 2 or p.blocks > whole) {
        q.sound = false;
        p.blocks = whole;
    }
    p.seen = try .init(gpa, p.blocks);
    defer p.seen.deinit();
    p.leaves = try .init(gpa, p.blocks);
    defer p.leaves.deinit();
    p.branches = try .init(gpa, p.blocks);
    defer p.branches.deinit();
    _ = try p.seen.set(0);
    _ = try p.seen.set(1);
    _ = try p.tree(1, 0, 0);
    if (q.sound) try p.lists(rd(u32, &head, 24), rd(u32, &head, 28));
    if (!q.sound) {
        // Entries whose way through the tree is lost.
        for (2..p.blocks) |b| if (!p.leaves.get(b) and !p.branches.get(b)) try p.leaf(@intCast(b), true);
    }
    var it = q.entries.valueIterator();
    while (it.next()) |e| if (!e.found) {
        q.sound = false;
    };
    return q;
}

const Row = struct {
    id: u32,
    d: Dquot,

    fn before(_: void, a: Row, b: Row) bool {
        return a.id < b.id;
    }
};

/// A new quota file with these entries, laid out as e2fsprogs does. `rows` is in order of id.
fn build(gpa: Allocator, kind: Kind, info: Info, rows: []const Row) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendNTimes(gpa, 0, 2 * unit);
    var path: [depth_of_tree]u32 = .{ 1, 0, 0, 0 };
    var last: ?u32 = null;
    var room: u32 = 0;
    var count: u16 = 0;
    for (rows) |r| {
        if (out.items.len > max_size - 8 * unit) return error.NoSpace;
        for (1..depth_of_tree) |depth| {
            const shift: u5 = @intCast(8 * (depth_of_tree - depth));
            if (last) |x| if (x >> shift == r.id >> shift) continue;
            path[depth] = try append(gpa, &out);
            wr(u32, out.items, path[depth - 1] * unit + 4 * @as(usize, r.id >> shift & 0xFF), path[depth]);
        }
        last = r.id;
        if (room == 0) {
            room = try append(gpa, &out);
            count = 0;
        }
        wr(u32, out.items, path[depth_of_tree - 1] * unit + 4 * @as(usize, r.id & 0xFF), room);
        const s = out.items[room * unit + leaf_head + @as(usize, count) * entry_r1 ..][0..entry_r1];
        wr(u32, s, 0, r.id);
        wr(u64, s, 8, r.d.inodes_hard);
        wr(u64, s, 16, r.d.inodes_soft);
        wr(u64, s, 24, r.d.inodes);
        wr(u64, s, 32, r.d.space_hard);
        wr(u64, s, 40, r.d.space_soft);
        wr(u64, s, 48, r.d.space);
        wr(u64, s, 56, r.d.space_time);
        wr(u64, s, 64, r.d.inodes_time);
        count += 1;
        wr(u16, out.items, room * unit + 8, count);
        if (count == (unit - leaf_head) / entry_r1) room = 0;
    }
    const head = out.items[0..32];
    wr(u32, head, 0, kind.magic());
    wr(u32, head, 4, 1);
    wr(u32, head, 8, info.space_grace);
    wr(u32, head, 12, info.inodes_grace);
    wr(u32, head, 16, info.flags);
    wr(u32, head, 20, @intCast(out.items.len / unit));
    wr(u32, head, 28, room);
    return out.toOwnedSlice(gpa);
}

fn append(gpa: Allocator, out: *std.ArrayList(u8)) error{OutOfMemory}!u32 {
    const b: u32 = @intCast(out.items.len / unit);
    try out.appendNTimes(gpa, 0, unit);
    return b;
}

fn looksLike(c: *Checker, ino: u32, kind: Kind, raw: []u8) Error!bool {
    if (c.bad_itable.contains(c.fs.geo.inodeGroup(ino))) return false;
    const n = try c.fs.readInode(ino, raw);
    if (!n.isReg() or n.links() == 0) return false;
    var head: [32]u8 = undefined;
    const got = c.fs.read(n, 0, &head) catch |e| switch (e) {
        error.Corrupt, error.OutOfBounds => return false,
        else => return e,
    };
    if (got < head.len) return false;
    if (rd(u32, &head, 0) == kind.magic()) return true;
    const private = n.has(IF.immutable) and n.uid() == 0 and n.mode() == f.Mode.reg | 0o600;
    if (private and rd(u32, &head, 20) == n.size() / unit) return true;
    // Or by its contents: a tree whose paths lead to the entries they spell, or some entries in
    // a file set up the way quota files are.
    var q = try read(c.gpa, c.fs, n, kind);
    defer q.deinit(c.gpa);
    var it = q.entries.valueIterator();
    while (it.next()) |e| if (e.found or private) return true;
    return false;
}

/// Before any inode is judged: the superblock must name inodes that can be quota files. A
/// file that is something else keeps its contents.
pub fn numbers(c: *Checker) Error!void {
    const geo = &c.fs.geo;
    if (!geo.hasRo(f.RoCompat.quota)) {
        // Nobody uses them, but e2fsck minds most numbers.
        for (std.enums.values(Kind)) |k| {
            const v = c.fs.sb.get(u32, k.field());
            if (v == 0 or v == 3 or v == 4) continue;
            try c.report(.{ .kind = .super_quota_ino, .found = v, .expected = 0 });
            c.fs.sb.set(u32, k.field(), 0);
            c.sb_dirty = true;
        }
        return;
    }
    const raw = try c.gpa.alloc(u8, geo.inode_size);
    defer c.gpa.free(raw);
    for (std.enums.values(Kind)) |k| {
        const v = c.fs.sb.get(u32, k.field());
        if (v == 0 or v == k.home()) continue;
        if (v >= geo.first_ino and v <= geo.inodes_count and try looksLike(c, v, k, raw)) continue;
        const to: u32 = if (k.home() != 0 and try looksLike(c, k.home(), k, raw)) k.home() else 0;
        try c.report(.{ .kind = .super_quota_ino, .found = v, .expected = to });
        c.fs.sb.set(u32, k.field(), to);
        c.sb_dirty = true;
    }
}

const Usage = std.AutoHashMapUnmanaged(u32, Dquot);

/// The inodes kept for attribute values that this one is charged for.
fn valueInodes(c: *Checker, n: f.Inode, block: []u8) Error!u64 {
    var count: u64 = 0;
    if (reader.inodeAttrs(n)) |attrs| {
        var it = attrs;
        while (it.next() catch null) |a| count += @intFromBool(a.value_ino != 0);
    }
    const acl = n.fileAcl(&c.fs.geo);
    if (acl != 0 and c.inRange(acl)) {
        try c.fs.readBlock(acl, block);
        var it = reader.blockAttrs(block) catch return count;
        while (it.next() catch null) |a| count += @intFromBool(a.value_ino != 0);
    }
    return count;
}

fn tally(c: *Checker, usage: *[3]Usage) Error!void {
    const geo = &c.fs.geo;
    const block = try c.fs.allocBlock();
    defer c.gpa.free(block);
    const attrs = try c.fs.allocBlock();
    defer c.gpa.free(attrs);
    const project = c.fs.sb.get(u32, S.prj_quota_inum);
    const orphans = if (geo.hasCompat(f.Compat.orphan_file)) c.fs.sb.get(u32, S.orphan_file_inum) else 0;
    const per_block = geo.block_size / geo.inode_size;
    for (0..geo.groups) |gi| {
        const g: u32 = @intCast(gi);
        if (c.bad_itable.contains(g)) continue;
        const table = c.fs.desc(g).inodeTable();
        const first = g * geo.inodes_per_group + 1;
        const limit = c.scanLimit(g);
        var have: ?u32 = null;
        for (0..limit) |i| {
            const ino: u32 = first + @as(u32, @intCast(i));
            if (!c.inode_used.get(ino) or ino == project or ino == orphans) continue;
            if (ino < geo.first_ino and ino != f.Ino.root) continue;
            const at: u32 = @intCast(i / per_block);
            if (have != at) try c.fs.readBlock(table + at, block);
            have = at;
            const n: f.Inode = .{ .ino = ino, .raw = block[(i % per_block) * geo.inode_size ..][0..geo.inode_size] };
            if (n.links() == 0 or n.has(IF.ea_inode)) continue;
            const extra = if (geo.hasIncompat(f.Incompat.ea_inode)) try valueInodes(c, n, attrs) else 0;
            const proj = if (geo.inode_size >= I.projid + 4 and 128 + @as(usize, n.get(u16, I.extra_isize)) >= I.projid + 4)
                n.get(u32, I.projid)
            else
                0;
            for (std.enums.values(Kind), [_]u32{ n.uid(), n.gid(), proj }, usage) |k, id, *map| {
                if (c.fs.sb.get(u32, k.field()) == 0) continue;
                const e = try map.getOrPutValue(c.gpa, id, .{});
                e.value_ptr.space +|= n.sectors(geo) *| 512;
                e.value_ptr.inodes += 1 + extra;
            }
        }
    }
}

/// Compare the files with what the inodes say, once those are settled.
pub fn run(c: *Checker) Error!void {
    if (!c.fs.geo.hasRo(f.RoCompat.quota)) return;
    var usage: [3]Usage = @splat(.empty);
    defer for (&usage) |*u| u.deinit(c.gpa);
    try tally(c, &usage);
    for (std.enums.values(Kind), &usage) |k, *u| {
        const ino = c.fs.sb.get(u32, k.field());
        if (ino != 0) try compare(c, k, ino, u);
    }
}

fn compare(c: *Checker, kind: Kind, ino: u32, usage: *Usage) Error!void {
    const gpa = c.gpa;
    const raw = try gpa.alloc(u8, c.fs.geo.inode_size);
    defer gpa.free(raw);
    const n = try c.fs.readInode(ino, raw);
    var q = try read(gpa, c.fs, n, kind);
    defer q.deinit(gpa);
    var good = q.sound;
    if (!good) try c.report(.{ .kind = .quota_file, .ino = ino });

    var rows: std.ArrayList(Row) = .empty;
    defer rows.deinit(gpa);
    var it = q.entries.iterator();
    while (it.next()) |e| {
        var d = e.value_ptr.d;
        const now: Dquot = usage.get(e.key_ptr.*) orelse .{};
        d.space = now.space;
        d.inodes = now.inodes;
        try rows.append(gpa, .{ .id = e.key_ptr.*, .d = d });
    }
    var used = usage.iterator();
    while (used.next()) |e| {
        if (!q.entries.contains(e.key_ptr.*)) try rows.append(gpa, .{ .id = e.key_ptr.*, .d = e.value_ptr.* });
    }
    std.mem.sortUnstable(Row, rows.items, {}, Row.before);
    for (rows.items) |r| {
        const e = q.entries.get(r.id);
        const had: Dquot = if (e) |x| x.d else .{};
        if (e != null and had.space == r.d.space and had.inodes == r.d.inodes) continue;
        good = false;
        // Orphans that were pending are still in the file, as they are in the free counts.
        if (c.quiet_counts or !q.sound) continue;
        if (had.space != r.d.space)
            try c.report(.{ .kind = .quota_space, .ino = ino, .id = r.id, .found = had.space, .expected = r.d.space });
        if (had.inodes != r.d.inodes or e == null)
            try c.report(.{ .kind = .quota_inodes, .ino = ino, .id = r.id, .found = had.inodes, .expected = r.d.inodes });
    }
    const home = if (kind.home() != 0) kind.home() else ino;
    if (good and ino == home) return;

    var keep: usize = 0;
    for (rows.items) |*r| {
        r.d.settleTimes(q.info, c.opt.now);
        if (r.d.blank()) continue;
        rows.items[keep] = r.*;
        keep += 1;
    }
    const data = try build(gpa, kind, q.info, rows.items[0..keep]);
    defer gpa.free(data);
    if (ino != home) return move(c, kind, n, data);
    if (n.links() == 0 or !n.isReg()) fresh(c, n);
    try store(c, n, data);
}

fn fresh(c: *Checker, n: f.Inode) void {
    @memset(n.raw, 0);
    n.set(u16, I.mode, f.Mode.reg | 0o600);
    n.set(u16, I.links, 1);
    if (n.raw.len > 128) n.set(u16, I.extra_isize, 32);
    for ([_]usize{ I.atime, I.ctime, I.mtime }) |off| n.set(u32, off, c.opt.now);
    n.set(u32, I.flags, IF.immutable | if (c.fs.geo.hasIncompat(f.Incompat.extents)) IF.extents else 0);
}

fn store(c: *Checker, n: f.Inode, data: []const u8) Error!void {
    var m: inodes.Mapping = try .read(c, n);
    defer m.deinit(c.gpa);
    if (!try dirs.replaceContents(c, n, &m, data)) {
        // Written half, the file would be worse than before.
        c.gave_up = true;
        return;
    }
    n.setSize(data.len);
    try c.fs.writeInode(n);
}

/// A quota file from before they had inodes of their own is an ordinary file with a name. It
/// goes to its reserved inode; the name, left without a file, goes in the next run.
fn move(c: *Checker, kind: Kind, old: f.Inode, data: []const u8) Error!void {
    try c.report(.{ .kind = .quota_visible, .ino = old.ino });
    const raw = try c.gpa.alloc(u8, c.fs.geo.inode_size);
    defer c.gpa.free(raw);
    const n = try c.fs.readInode(kind.home(), raw);
    fresh(c, n);
    try store(c, n, data);
    if (c.gave_up) return;
    c.fs.sb.set(u32, kind.field(), kind.home());
    c.sb_dirty = true;
    old.set(u16, I.links, 0);
    old.set(u32, I.dtime, c.deletionTime());
    try c.fs.writeInode(old);
}
