//! Writing structures: block maps, directories and their indexes. Shared by mkfs, which
//! writes them new, and repair, which rewrites damaged ones. Nothing here decides *whether*
//! to write, and blocks come from a caller-supplied source.

const std = @import("std");
const f = @import("format.zig");
const bytes = @import("bytes.zig");
const hash = @import("hash.zig");
const reader = @import("fs.zig");
const wr = bytes.wr;
const I = f.I;
const Allocator = std.mem.Allocator;

pub const Error = reader.Error || error{
    /// No free block, or no way to map that many.
    NoSpace,
};

/// Hands out free blocks, already marked as used.
pub const BlockSource = struct {
    ptr: *anyopaque,
    nextFn: *const fn (ptr: *anyopaque) Error!u64,

    pub fn next(s: BlockSource) Error!u64 {
        return s.nextFn(s.ptr);
    }
};

/// Map `extents` (ascending, not overlapping) into the inode, as an extent tree or as
/// indirect blocks depending on the filesystem. Returns how many mapping blocks were used.
/// The inode's flags and block area change; its size and block count do not.
pub fn writeMap(fs: *const reader.Fs, n: f.Inode, extents: []const f.Extent, src: BlockSource) Error!u64 {
    if (fs.geo.hasIncompat(f.Incompat.extents)) {
        n.set(u32, I.flags, n.flags() | f.InodeFlags.extents);
        return writeExtentTree(fs, n, extents, src);
    }
    n.set(u32, I.flags, n.flags() & ~f.InodeFlags.extents);
    return writeIndirect(fs, n, extents, src);
}

pub fn writeExtentTree(fs: *const reader.Fs, n: f.Inode, extents: []const f.Extent, src: BlockSource) Error!u64 {
    const gpa = fs.gpa;
    const root = n.blockArea();
    @memset(root, 0);
    const root_cap = f.ExtentHeader.capacity(I.block_len);
    if (extents.len <= root_cap) {
        f.ExtentHeader.write(.{ .entries = @intCast(extents.len), .max = @intCast(root_cap), .depth = 0 }, root);
        for (extents, 0..) |e, i| e.encode(root[12 + 12 * i ..][0..12]);
        return 0;
    }
    const cap = f.ExtentHeader.capacity(fs.geo.block_size);
    const seed = n.blockSeed(fs.seed);
    const buf = try fs.allocBlock();
    defer gpa.free(buf);
    var used: u64 = 0;
    // The level just written, as the index entries its parent needs.
    var level: std.ArrayList(f.ExtentIndex) = .empty;
    defer level.deinit(gpa);
    var depth: u16 = 0;
    while (true) : (depth += 1) {
        const count = if (depth == 0) extents.len else level.items.len;
        if (depth > 0 and count <= root_cap) {
            f.ExtentHeader.write(.{ .entries = @intCast(count), .max = @intCast(root_cap), .depth = depth }, root);
            for (level.items, 0..) |x, i| x.encode(root[12 + 12 * i ..][0..12]);
            return used;
        }
        if (depth >= f.max_extent_depth) return error.NoSpace;
        var out: usize = 0;
        var i: usize = 0;
        while (i < count) {
            const take = @min(cap, count - i);
            @memset(buf, 0);
            f.ExtentHeader.write(.{ .entries = @intCast(take), .max = @intCast(cap), .depth = depth }, buf);
            const first = if (depth == 0) extents[i].lblk else level.items[i].lblk;
            for (0..take) |k| {
                const slot = buf[12 + 12 * k ..][0..12];
                if (depth == 0) extents[i + k].encode(slot) else level.items[i + k].encode(slot);
            }
            if (fs.geo.metadataCsum()) wr(u32, buf, f.extentTail(buf), f.extentNodeCsum(seed, buf));
            const blk = try src.next();
            used += 1;
            try fs.writeBlock(blk, buf);
            // Parents never outrun children, so the list can be rewritten in place.
            const x: f.ExtentIndex = .{ .lblk = first, .child = blk };
            if (depth == 0) try level.append(gpa, x) else level.items[out] = x;
            out += 1;
            i += take;
        }
        level.shrinkRetainingCapacity(out);
    }
}

pub fn writeIndirect(fs: *const reader.Fs, n: f.Inode, extents: []const f.Extent, src: BlockSource) Error!u64 {
    const gpa = fs.gpa;
    const p: u64 = fs.geo.ptrsPerBlock();
    const root = n.blockArea();
    @memset(root, 0);
    var used: u64 = 0;
    // One open block per level below the root pointer: [0] holds data pointers.
    const Open = struct { blk: u64 = 0, index: u64 = 0, buf: []u8 };
    var open: [3]Open = undefined;
    for (&open, 0..) |*o, i| {
        errdefer for (open[0..i]) |q| gpa.free(q.buf);
        o.* = .{ .buf = try fs.allocBlock() };
    }
    defer for (open) |o| gpa.free(o.buf);
    for (extents) |e| for (0..e.len) |k| {
        const lblk = e.lblk + k;
        const pblk = std.math.cast(u32, e.pblk + k) orelse return error.NoSpace;
        if (lblk < 12) {
            wr(u32, root, 4 * @as(usize, @intCast(lblk)), pblk);
            continue;
        }
        var rel = lblk - 12;
        var levels: usize = 1;
        var span = p;
        while (rel >= span) {
            rel -= span;
            levels += 1;
            if (levels > 3) return error.NoSpace;
            span *= p;
        }
        // Walk down, opening a new block wherever the path leaves the one being filled.
        // `index` identifies a block by the first logical block it could map.
        var parent: []u8 = root;
        var slot: u64 = 11 + levels;
        var lv = levels;
        while (lv > 0) {
            lv -= 1;
            span /= p;
            const o = &open[lv];
            const id = lblk - rel % (span * p) + 1;
            if (o.blk == 0 or o.index != id) {
                if (o.blk != 0) try fs.writeBlock(o.blk, o.buf);
                o.blk = try src.next();
                o.index = id;
                used += 1;
                @memset(o.buf, 0);
                wr(u32, parent, 4 * @as(usize, @intCast(slot)), std.math.cast(u32, o.blk) orelse return error.NoSpace);
            }
            parent = o.buf;
            slot = rel / span % p;
        }
        wr(u32, parent, 4 * @as(usize, @intCast(slot)), pblk);
    };
    for (open) |o| if (o.blk != 0) try fs.writeBlock(o.blk, o.buf);
    return used;
}

pub const DirEntry = struct {
    ino: u32,
    file_type: u8,
    name: []const u8,
};

/// Append entries to consecutive records of one block, the last record taking the slack.
const BlockWriter = struct {
    buf: []u8,
    end: usize,
    pos: usize = 0,
    last: usize = 0,
    bs: u32,

    fn fits(w: *const BlockWriter, name_len: usize, slack: usize) bool {
        return w.pos + f.direntSize(name_len) + slack <= w.end;
    }

    fn put(w: *BlockWriter, e: DirEntry, with_type: bool) void {
        const len = f.direntSize(e.name.len);
        const b = w.buf[w.pos..][0..len];
        wr(u32, b, 0, e.ino);
        wr(u16, b, 4, f.encodeRecLen(len, w.bs));
        b[6] = @intCast(e.name.len);
        b[7] = if (with_type) e.file_type else 0;
        @memcpy(b[8..][0..e.name.len], e.name);
        w.last = w.pos;
        w.pos += len;
    }

    fn finish(w: *BlockWriter) void {
        // An empty block is one unused record that spans it.
        wr(u16, w.buf, w.last + 4, f.encodeRecLen(@intCast(w.end - w.last), w.bs));
    }
};

pub const DirSpec = struct {
    ino: u32,
    parent: u32,
    /// Start value for the block checksums (`Inode.blockSeed`).
    seed: u32,
    /// Hash version as stored in the index root (0..2), or null for a plain directory.
    index: ?u8 = null,
    /// At least this many blocks, padded with empty ones (for /lost+found).
    min_blocks: usize = 1,
};

pub const BuiltDir = struct {
    /// Whole blocks, in logical order.
    data: []u8,
    indexed: bool,
};

/// Lay out a directory's blocks: "." and "..", then `entries` in the given order, or in hash
/// order under an index when one is asked for and more than one block is needed. The caller
/// frees `data`.
pub fn buildDir(gpa: Allocator, sb: *const f.Super, geo: *const f.Geometry, spec: DirSpec, entries: []const DirEntry) Error!BuiltDir {
    if (spec.index) |stored| {
        if (try buildIndexed(gpa, sb, geo, spec, stored, entries)) |data| return .{ .data = data, .indexed = true };
    }
    const bs = geo.block_size;
    const with_type = geo.hasIncompat(f.Incompat.filetype);
    const tail: usize = if (geo.metadataCsum()) f.dir_tail_size else 0;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendNTimes(gpa, 0, bs);
    var w: BlockWriter = .{ .buf = out.items, .end = bs - tail, .bs = bs };
    w.put(.{ .ino = spec.ino, .file_type = 2, .name = "." }, with_type);
    w.put(.{ .ino = spec.parent, .file_type = 2, .name = ".." }, with_type);
    for (entries) |e| {
        if (!w.fits(e.name.len, 0)) {
            w.finish();
            const at = out.items.len;
            try out.appendNTimes(gpa, 0, bs);
            w = .{ .buf = out.items[at..], .end = bs - tail, .bs = bs };
        }
        w.put(e, with_type);
    }
    w.finish();
    while (out.items.len / bs < spec.min_blocks) {
        const at = out.items.len;
        try out.appendNTimes(gpa, 0, bs);
        w = .{ .buf = out.items[at..], .end = bs - tail, .bs = bs };
        w.finish();
    }
    if (tail != 0) for (0..out.items.len / bs) |i| f.sealDirBlock(spec.seed, out.items[i * bs ..][0..bs]);
    return .{ .data = try out.toOwnedSlice(gpa), .indexed = false };
}

const Hashed = struct {
    h: hash.Hash,
    e: DirEntry,

    fn less(_: void, a: Hashed, b: Hashed) bool {
        if (a.h.major != b.h.major) return a.h.major < b.h.major;
        if (a.h.minor != b.h.minor) return a.h.minor < b.h.minor;
        return std.mem.lessThan(u8, a.e.name, b.e.name);
    }
};

/// Null when one block is enough, the hash is unknown, or two index levels are too few.
fn buildIndexed(gpa: Allocator, sb: *const f.Super, geo: *const f.Geometry, spec: DirSpec, stored: u8, entries: []const DirEntry) Error!?[]u8 {
    const bs = geo.block_size;
    const with_type = geo.hasIncompat(f.Incompat.filetype);
    const tail: usize = if (geo.metadataCsum()) f.dir_tail_size else 0;
    const dx_tail: usize = if (geo.metadataCsum()) 8 else 0;
    var total: usize = 24;
    for (entries) |e| total += f.direntSize(e.name.len);
    if (total <= bs - tail and spec.min_blocks <= 1) return null;

    const list = try gpa.alloc(Hashed, entries.len);
    defer gpa.free(list);
    const version = sb.hashVersion(stored);
    const seed = sb.hashSeed();
    for (list, entries) |*l, e| l.* = .{ .h = hash.dirHash(version, e.name, seed) orelse return null, .e = e };
    std.mem.sortUnstable(Hashed, list, {}, Hashed.less);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendNTimes(gpa, 0, bs); // the root
    const Child = struct { hash: u32, lblk: u32 };
    var leaves: std.ArrayList(Child) = .empty;
    defer leaves.deinit(gpa);
    // Leave a fifth of each leaf free so the first few additions do not split it.
    const slack = (bs - tail) / 5;
    var w: ?BlockWriter = null;
    var prev: u32 = 0;
    for (list) |l| {
        if (w == null or !w.?.fits(l.e.name.len, slack)) {
            if (w) |*v| v.finish();
            const at = out.items.len;
            try out.appendNTimes(gpa, 0, bs);
            w = .{ .buf = out.items[at..], .end = bs - tail, .bs = bs };
            // The low bit says the previous leaf ends with this same hash.
            const cont = leaves.items.len > 0 and prev == l.h.major;
            try leaves.append(gpa, .{ .hash = l.h.major | @intFromBool(cont), .lblk = @intCast(at / bs) });
        }
        w.?.put(l.e, with_type);
        prev = l.h.major;
    }
    if (w) |*v| v.finish() else return null;

    const root_off = 0x20;
    const node_off = 8;
    const root_limit = (bs - root_off - dx_tail) / 8;
    const node_limit = (bs - node_off - dx_tail) / 8;
    var levels: u8 = 0;
    var top: std.ArrayList(Child) = .empty;
    defer top.deinit(gpa);
    if (leaves.items.len <= root_limit) {
        try top.appendSlice(gpa, leaves.items);
    } else {
        levels = 1;
        var i: usize = 0;
        while (i < leaves.items.len) {
            const take = @min(node_limit, leaves.items.len - i);
            const at = out.items.len;
            try out.appendNTimes(gpa, 0, bs);
            const b = out.items[at..];
            wr(u16, b, 4, f.encodeRecLen(bs, bs));
            wr(u16, b, node_off, @intCast(node_limit));
            wr(u16, b, node_off + 2, @intCast(take));
            for (leaves.items[i..][0..take], 0..) |c, k| {
                if (k > 0) wr(u32, b, node_off + 8 * k, c.hash);
                wr(u32, b, node_off + 8 * k + 4, c.lblk);
            }
            try top.append(gpa, .{ .hash = leaves.items[i].hash, .lblk = @intCast(at / bs) });
            i += take;
        }
        if (top.items.len > root_limit) {
            out.deinit(gpa);
            return null;
        }
    }
    const root = out.items[0..bs];
    var rw: BlockWriter = .{ .buf = root, .end = bs, .bs = bs };
    rw.put(.{ .ino = spec.ino, .file_type = 2, .name = "." }, with_type);
    rw.put(.{ .ino = spec.parent, .file_type = 2, .name = ".." }, with_type);
    rw.finish();
    root[0x1C] = stored;
    root[0x1D] = 8;
    root[0x1E] = levels;
    wr(u16, root, root_off, @intCast(root_limit));
    wr(u16, root, root_off + 2, @intCast(top.items.len));
    for (top.items, 0..) |c, k| {
        if (k > 0) wr(u32, root, root_off + 8 * k, c.hash);
        wr(u32, root, root_off + 8 * k + 4, c.lblk);
    }
    if (tail != 0) {
        f.sealDx(spec.seed, root, root_off);
        for (1..out.items.len / bs) |i| {
            const b = out.items[i * bs ..][0..bs];
            if (i > leaves.items.len) f.sealDx(spec.seed, b, node_off) else f.sealDirBlock(spec.seed, b);
        }
    }
    return try out.toOwnedSlice(gpa);
}
