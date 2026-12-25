//! ext4 fast commits: a record of operations behind the journal's log, for a system that
//! stopped before the next ordinary commit. Little-endian, unlike the log. `Scan` finds the
//! commits that are whole; `replay` carries them out after the log has been replayed.
//!
//! What they name is collected in memory first and written once at the end, so a file that is
//! renamed or grown over and over costs one write. Bitmaps and counts are left to the check
//! that follows.

const std = @import("std");
const f = @import("format.zig");
const bytes = @import("bytes.zig");
const crc = @import("crc.zig");
const dev = @import("device.zig");
const edit = @import("edit.zig");
const reader = @import("fs.zig");
const check = @import("check.zig");
const problem = @import("problem.zig");
const Bitmap = @import("bitmap.zig").Bitmap;
const Allocator = std.mem.Allocator;
const rd = bytes.rd;
const wr = bytes.wr;
const I = f.I;
const IF = f.InodeFlags;
const Ino = f.Ino;
const G = f.G;

const Tag = struct {
    const add_range = 1;
    const del_range = 2;
    const creat = 3;
    const link = 4;
    const unlink = 5;
    const inode = 6;
    const pad = 7;
    const tail = 8;
    const head = 9;
};

pub const Scan = struct {
    gpa: Allocator,
    /// The transaction these commits would have been part of.
    tid: u32,
    crc: u32 = 0,
    started: bool = false,
    /// The operations, tag and all; those past `whole` belong to a commit without its end.
    ops: std.ArrayList(u8) = .empty,
    whole: usize = 0,
    commits: u32 = 0,

    pub fn deinit(s: *Scan) void {
        s.ops.deinit(s.gpa);
    }

    /// Take in the next block; returns whether another may follow.
    pub fn block(s: *Scan, b: []const u8) error{ OutOfMemory, Unsupported }!bool {
        if (!s.started and rd(u16, b, 0) != Tag.head) return false;
        s.started = true;
        var at: usize = 0;
        while (at + 4 <= b.len) {
            const tag = rd(u16, b, at);
            const len: usize = rd(u16, b, at + 2);
            if (len > b.len - at - 4) return false;
            const val = b[at + 4 ..][0..len];
            const all = b[at..][0 .. 4 + len];
            at += all.len;
            switch (tag) {
                Tag.head => {
                    if (len < 8 or rd(u32, val, 4) != s.tid) return false;
                    if (rd(u32, val, 0) != 0) return error.Unsupported;
                    s.crc = crc.crc32c(s.crc, all);
                },
                Tag.tail => {
                    if (len < 8 or rd(u32, val, 0) != s.tid) return false;
                    if (rd(u32, val, 4) != crc.crc32c(s.crc, all[0..8])) return false;
                    s.crc = 0;
                    s.whole = s.ops.items.len;
                    s.commits += 1;
                },
                Tag.pad => s.crc = crc.crc32c(s.crc, all),
                Tag.add_range, Tag.del_range, Tag.creat, Tag.link, Tag.unlink, Tag.inode => {
                    s.crc = crc.crc32c(s.crc, all);
                    try s.ops.appendSlice(s.gpa, all);
                },
                else => return false,
            }
        }
        return true;
    }
};

pub const Error = check.Error;

const File = struct {
    ino: u32,
    /// As on the disk, for reading what is there.
    old: []u8,
    /// As it will be.
    new: []u8,
    /// Nothing on the disk belongs to it yet.
    fresh: bool,
    /// What is there cannot be relied on, so it is left to the check.
    bad: bool = false,
    touched: bool = false,
    /// The blocks, once something needs them.
    map: ?std.ArrayList(f.Extent) = null,
    remap: bool = false,
    /// The tree's own blocks, to be used again.
    nodes: std.ArrayList(u64) = .empty,
    dir: ?*Dir = null,
    /// Names gained less names lost since the inode was last recorded.
    names: i64 = 0,

    fn inode(x: *const File) f.Inode {
        return .{ .ino = x.ino, .raw = x.new };
    }
};

const Dir = struct {
    parent: u32,
    entries: std.ArrayList(edit.DirEntry) = .empty, // inode 0: removed
    index: std.StringHashMapUnmanaged(usize) = .empty,
    count: usize = 0,
    changed: bool = false,

    fn add(d: *Dir, a: Allocator, e: edit.DirEntry) error{OutOfMemory}!bool {
        const slot = try d.index.getOrPut(a, e.name);
        if (slot.found_existing) return false;
        slot.value_ptr.* = d.entries.items.len;
        try d.entries.append(a, e);
        d.count += 1;
        return true;
    }

    /// Remove a name; returns the inode it had.
    fn remove(d: *Dir, name: []const u8) ?u32 {
        const kv = d.index.fetchRemove(name) orelse return null;
        const e = &d.entries.items[kv.value];
        defer e.ino = 0;
        d.count -= 1;
        d.changed = true;
        return e.ino;
    }
};

/// Carry out `ops`. Returns false if some of it could not be, for damage in what it changes.
pub fn replay(fs: *reader.Fs, now: u32, ops: []const u8) Error!bool {
    var arena: std.heap.ArenaAllocator = .init(fs.gpa);
    defer arena.deinit();
    var r: Run = .{ .fs = fs, .a = arena.allocator(), .now = now, .ops = ops, .budget = 4 * fs.geo.blocks_count + (1 << 20) };
    defer if (r.used) |*u| u.deinit();
    var at: usize = 0;
    while (at < ops.len) {
        const len: usize = rd(u16, ops, at + 2);
        if (!try r.one(rd(u16, ops, at), ops[at + 4 ..][0..len])) r.whole = false;
        at += 4 + len;
    }
    for (r.files.items) |x| if (!try r.finish(x)) {
        r.whole = false;
    };
    return r.whole;
}

const Run = struct {
    fs: *reader.Fs,
    a: Allocator,
    now: u32,
    ops: []const u8,
    files: std.ArrayList(*File) = .empty,
    by_ino: std.AutoHashMapUnmanaged(u32, *File) = .empty,
    /// Clusters that may not be handed out; made when the first block is needed.
    used: ?Bitmap = null,
    hint: u64 = 0,
    /// Steps left for reading mappings, so that no set of them takes longer than reading the
    /// disk a few times.
    budget: u64,
    whole: bool = true,

    fn one(r: *Run, tag: u16, v: []const u8) Error!bool {
        if (v.len < 4) return false;
        switch (tag) {
            Tag.inode => return r.inode(rd(u32, v, 0), v[4..]),
            Tag.add_range => {
                if (v.len < 16) return false;
                const e: f.Extent = .decode(v[4..16]);
                const geo = &r.fs.geo;
                if (e.len == 0 or e.end() > 1 << 32 or e.pblk < geo.first_data_block or
                    e.pblk >= geo.blocks_count or e.len > geo.blocks_count - e.pblk) return false;
                return r.range(rd(u32, v, 0), e.lblk, e.end(), e);
            },
            Tag.del_range => {
                if (v.len < 12) return false;
                const from: u64 = rd(u32, v, 4);
                return r.range(rd(u32, v, 0), from, @min(from + rd(u32, v, 8), 1 << 32), null);
            },
            Tag.creat, Tag.link, Tag.unlink => {
                if (v.len < 9 or v.len > 8 + f.max_name) return false;
                const name = v[8..];
                if (std.mem.indexOfAny(u8, name, "/\x00") != null or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
                return if (tag == Tag.unlink) r.unlink(rd(u32, v, 0), rd(u32, v, 4), name) else r.link(rd(u32, v, 0), rd(u32, v, 4), name, tag == Tag.creat);
            },
            else => return false,
        }
    }

    // ---- the operations ----

    fn inode(r: *Run, ino: u32, raw: []const u8) Error!bool {
        const x = try r.file(ino) orelse return false;
        const size = r.fs.geo.inode_size;
        var len: usize = 128;
        if (size > 128) {
            if (raw.len < 130) return false;
            const extra = rd(u16, raw, I.extra_isize);
            if (extra < 4 or extra > size - 128) return false;
            len += extra;
        }
        if (raw.len < len) return false;
        if (x.bad) {
            // The record replaces all but the mapping. Without that it is not the file.
            return false;
        }
        // Checksums in the mapping and in a directory's blocks depend on the generation.
        const reseeded = rd(u32, raw, I.generation) != rd(u32, x.new, I.generation);
        if (reseeded and x.names < 0 and (x.inode().isDir() or x.inode().links() + x.names <= 0)) {
            // The file that had this number is gone, and this is another one.
            x.* = .{ .ino = ino, .old = x.old, .new = x.new, .fresh = true };
            @memset(x.old, 0);
            @memset(x.new, 0);
        }
        if (!try r.mapped(x)) return false;
        if (reseeded) {
            x.remap = true;
            if (x.inode().isDir() and !x.fresh) (try r.dir(x) orelse return false).changed = true;
        }
        @memcpy(x.new[0..I.block], raw[0..I.block]);
        @memcpy(x.new[I.generation..len], raw[I.generation..len]);
        const n = x.inode();
        // The mapping has its own records. These hold something else there.
        if (n.has(IF.inline_data) or !n.has(IF.extents) and !n.isReg() and !n.isDir())
            @memcpy(n.blockArea(), raw[I.block..][0..I.block_len]);
        x.touched = true;
        x.names = 0;
        return true;
    }

    fn range(r: *Run, ino: u32, from: u64, to: u64, put_: ?f.Extent) Error!bool {
        const x = try r.file(ino) orelse return false;
        if (x.bad or !try r.mapped(x)) return false;
        // What is in a directory's blocks is not recorded, only its names are.
        if (x.inode().isDir() and !x.fresh) (try r.dir(x) orelse return false).changed = true;
        // Pointers cannot say that a block has never been written.
        if (put_) |e| if (e.unwritten and !x.inode().has(IF.extents)) return false;
        const list = &x.map.?;
        r.budget -|= list.items.len / 64;
        if (r.budget == 0) return false;
        // The first extent that ends behind `from`; they are sorted and do not overlap.
        var lo: usize = 0;
        var hi = list.items.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (list.items[mid].end() <= from) lo = mid + 1 else hi = mid;
        }
        var end = lo;
        while (end < list.items.len and list.items[end].lblk < to) end += 1;
        var parts: [3]f.Extent = undefined;
        var k: usize = 0;
        if (end > lo) {
            const e = list.items[lo];
            if (e.lblk < from) {
                parts[k] = e;
                parts[k].len = @intCast(from - e.lblk);
                k += 1;
            }
        }
        if (put_) |e| {
            parts[k] = e;
            k += 1;
        }
        if (end > lo) {
            const e = list.items[end - 1];
            if (e.end() > to) {
                const cut: u32 = @intCast(to - e.lblk);
                parts[k] = .{ .lblk = @intCast(to), .len = e.len - cut, .pblk = e.pblk + cut, .unwritten = e.unwritten };
                k += 1;
            }
        }
        try list.replaceRange(r.a, lo, end - lo, parts[0..k]);
        x.remap = true;
        x.touched = true;
        return true;
    }

    fn unlink(r: *Run, parent: u32, ino: u32, name: []const u8) Error!bool {
        const p = try r.file(parent) orelse return false;
        const d = try r.dir(p) orelse return false;
        const at = d.index.get(name) orelse return true;
        if (d.entries.items[at].ino != ino) return true;
        return r.lose(d, name);
    }

    /// Remove an existing name, and count it against its inode.
    fn lose(r: *Run, d: *Dir, name: []const u8) Error!bool {
        const x = try r.file(d.remove(name).?) orelse return false;
        x.names -= 1;
        x.touched = true;
        return !x.bad;
    }

    fn link(r: *Run, parent: u32, ino: u32, name: []const u8, new: bool) Error!bool {
        const p = try r.file(parent) orelse return false;
        const d = try r.dir(p) orelse return false;
        const x = try r.file(ino) orelse return false;
        const kind = x.inode().kind();
        if (x.bad or ino == Ino.root) return false;
        // A file made and removed again before the commit leaves names, but no inode. Those
        // that are not removed in turn are left out at the end.
        if (kind == f.Mode.dir) {
            // A directory gets one name, when it is made, and its first block is not recorded.
            if (!new) return false;
            const own = try r.a.create(Dir);
            own.* = .{ .parent = parent, .changed = true };
            x.dir = own;
        }
        const whole = if (d.index.contains(name)) try r.lose(d, name) else true;
        _ = try d.add(r.a, .{ .ino = ino, .file_type = 0, .name = name });
        d.changed = true;
        p.touched = true;
        x.touched = true;
        x.names += 1;
        // Its record, which comes first, counts this name.
        if (new) x.names = 0;
        return whole;
    }

    // ---- reading what is there ----

    fn file(r: *Run, ino: u32) Error!?*File {
        const fs = r.fs;
        const geo = &fs.geo;
        if (ino > geo.inodes_count or ino < geo.first_ino and ino != Ino.root) return null;
        const slot = try r.by_ino.getOrPut(r.a, ino);
        if (slot.found_existing) return slot.value_ptr.*;
        errdefer _ = r.by_ino.remove(ino);
        const x = try r.a.create(File);
        x.* = .{ .ino = ino, .old = try r.a.alloc(u8, geo.inode_size), .new = undefined, .fresh = true };
        const g = geo.inodeGroup(ino);
        const d = fs.desc(g);
        if (geo.groupCsum() and !d.checksumOk(geo, &fs.sb, g)) x.bad = true;
        const n = try fs.readInode(ino, x.old);
        if ((ino - 1) % geo.inodes_per_group < ready(fs, g) and !bytes.isZero(x.old)) {
            // A deletion time marks one that is free. A small one is a link of the orphan list.
            const dtime = n.get(u32, I.dtime);
            x.fresh = n.links() == 0 and (n.mode() == 0 or dtime > geo.inodes_count);
            if (!x.fresh and !n.checksumOk(geo, fs.seed)) x.bad = true;
        }
        if (x.fresh) @memset(x.old, 0);
        x.new = try r.a.dupe(u8, x.old);
        try r.files.append(r.a, x);
        slot.value_ptr.* = x;
        return x;
    }

    /// Read the blocks of a file from the disk. Returns false if they make no sense.
    fn mapped(r: *Run, x: *File) Error!bool {
        if (x.map != null) return true;
        var list: std.ArrayList(f.Extent) = .empty;
        const n: f.Inode = .{ .ino = x.ino, .raw = x.old };
        const holds = n.isReg() or n.isDir() or n.isLnk() and !reader.isFastLink(&r.fs.geo, n);
        if (!x.fresh and holds and !n.has(IF.inline_data)) {
            if (!try r.walk(x, n, &list)) {
                x.bad = true;
                return false;
            }
        }
        x.map = list;
        return true;
    }

    fn walk(r: *Run, x: *File, n: f.Inode, list: *std.ArrayList(f.Extent)) Error!bool {
        const geo = &r.fs.geo;
        if (n.has(IF.extents)) return r.tree(x, n.blockSeed(r.fs.seed), n.blockArea(), null, list);
        const end = @min(geo.maxIndirect(), 1 << 32);
        var at: u64 = 0;
        while (at < end) {
            if (r.budget == 0) return false;
            r.budget -= 1;
            const m = r.fs.map(n, @intCast(at)) catch |e| switch (e) {
                error.OutOfMemory, error.InputOutput => return e,
                else => return false,
            };
            if (m.pblk) |b| try put(r.a, list, .{ .lblk = @intCast(at), .len = 1, .pblk = b });
            at += m.len;
        }
        return true;
    }

    fn tree(r: *Run, x: *File, seed: u32, raw: []const u8, depth: ?u16, list: *std.ArrayList(f.Extent)) Error!bool {
        const geo = &r.fs.geo;
        const h = f.ExtentHeader.parse(raw) catch return false;
        if (depth) |want| if (h.depth != want) return false;
        if (h.depth > f.max_extent_depth) return false;
        for (0..h.entries) |i| {
            if (r.budget == 0) return false;
            r.budget -= 1;
            const at = raw[12 + 12 * i ..][0..12];
            if (h.depth == 0) {
                const e: f.Extent = .decode(at);
                const items = list.items;
                if (e.len == 0 or e.end() > 1 << 32 or items.len != 0 and items[items.len - 1].end() > e.lblk or
                    e.pblk >= geo.blocks_count or e.len > geo.blocks_count - e.pblk) return false;
                try list.append(r.a, e);
                continue;
            }
            const child = f.ExtentIndex.decode(at).child;
            if (child < geo.first_data_block or child >= geo.blocks_count) return false;
            const buf = try r.fs.allocBlock();
            defer r.fs.gpa.free(buf);
            try r.fs.readBlock(child, buf);
            _ = f.ExtentHeader.parse(buf) catch return false;
            if (geo.metadataCsum() and rd(u32, buf, f.extentTail(buf)) != f.extentNodeCsum(seed, buf)) return false;
            try x.nodes.append(r.a, child);
            if (!try r.tree(x, seed, buf, h.depth - 1, list)) return false;
        }
        return true;
    }

    /// The names in a directory as they are on the disk, or null if they cannot be read.
    fn dir(r: *Run, x: *File) Error!?*Dir {
        if (x.dir) |d| return d;
        if (x.bad) return null;
        const n: f.Inode = .{ .ino = x.ino, .raw = x.old };
        const d = try r.a.create(Dir);
        d.* = .{ .parent = 0 };
        const good = x.inode().isDir() and n.isDir() and r.names(d, n) catch |e| switch (e) {
            error.OutOfMemory, error.InputOutput, error.Unsupported => return e,
            else => false,
        };
        if (!good) {
            x.bad = true;
            return null;
        }
        x.dir = d;
        return d;
    }

    fn names(r: *Run, d: *Dir, n: f.Inode) Error!bool {
        const fs = r.fs;
        // Neither can be laid out anew here.
        if (n.has(IF.inline_data) or n.has(IF.encrypt)) return error.Unsupported;
        var it = try fs.iterate(n);
        defer it.deinit();
        var last: u32 = 0;
        while (try it.next()) |e| {
            if (it.lblk != last) {
                last = it.lblk;
                if (r.budget == 0) return false;
                r.budget -= 1;
                // A block that became part of the index can still end like a leaf.
                const node = n.has(IF.index) and (last == 1 or rd(u32, it.data, 0) == 0 and f.decodeRecLen(rd(u16, it.data, 4), fs.geo.block_size) == fs.geo.block_size);
                if (!node and fs.geo.metadataCsum() and f.hasDirTail(it.data) and !f.dirTailOk(n.blockSeed(fs.seed), it.data)) return false;
            }
            if (std.mem.eql(u8, e.name, ".")) continue;
            if (std.mem.eql(u8, e.name, "..")) {
                d.parent = e.ino;
                continue;
            }
            if (!try d.add(r.a, .{ .ino = e.ino, .file_type = e.file_type, .name = try r.a.dupe(u8, e.name) })) return false;
        }
        return d.parent != 0;
    }

    // ---- writing the outcome ----

    fn finish(r: *Run, x: *File) Error!bool {
        if (x.bad) return false;
        if (!x.touched and !(x.dir != null and x.dir.?.changed)) return true;
        if (!try r.mapped(x)) return false;
        const fs = r.fs;
        const n = x.inode();
        // An inode without a record is one that was never written, or no longer is one.
        if (n.mode() == 0) return x.names <= 0;
        if (n.isDir() and x.names < 0 and try r.dir(x) == null) return false;
        const links = @as(i64, n.links()) + x.names;
        const empty = if (x.dir) |d| d.count == 0 else true;
        const gone = if (n.isDir()) x.names < 0 and empty else links <= 0;
        if (gone and x.ino != Ino.root) {
            n.set(u16, I.links, 0);
            n.set(u32, I.dtime, if (r.now != 0) r.now else 0xffffffff);
            n.setSize(0);
            n.setFileAcl(0);
            n.setSectors(&fs.geo, 0);
            if (n.isReg() or n.isDir() or n.isLnk()) {
                n.set(u32, I.flags, n.flags() & ~(IF.extents | IF.inline_data | IF.index));
                @memset(n.blockArea(), 0);
            }
        } else {
            if (!n.isDir()) n.set(u16, I.links, @intCast(@min(links, 65000)));
            n.set(u32, I.dtime, 0);
            if (n.isDir()) if (x.dir) |d| if (d.changed) try r.layOut(x, d);
            if (!n.has(IF.inline_data) and (n.isReg() or n.isDir() or n.isLnk() and !reader.isFastLink(&fs.geo, n))) try r.writeMap(x);
        }
        try r.makeReady(x.ino);
        try fs.writeInode(n);
        return true;
    }

    /// Write a directory's blocks anew, into the ones it has as far as they go.
    fn layOut(r: *Run, x: *File, d: *Dir) Error!void {
        const fs = r.fs;
        const geo = &fs.geo;
        const n = x.inode();
        var live: std.ArrayList(edit.DirEntry) = .empty;
        for (d.entries.items) |e| {
            if (e.ino == 0) continue;
            var to = e;
            if (r.by_ino.get(e.ino)) |y| if (!y.bad) {
                to.file_type = f.Mode.dirType(y.inode().kind());
                if (to.file_type == 0) continue;
            };
            try live.append(r.a, to);
        }
        const def = fs.sb.raw[f.S.def_hash_version];
        const indexed = geo.hasCompat(f.Compat.dir_index) and !n.has(IF.casefold);
        const built = try edit.buildDir(r.a, &fs.sb, geo, .{
            .ino = x.ino,
            .parent = d.parent,
            .seed = n.blockSeed(fs.seed),
            .index = if (indexed) (if (def <= 2) def else 1) else null,
        }, live.items);
        const ratio = geo.cluster_ratio;
        var own: std.ArrayList(u64) = .empty;
        for (x.map.?.items) |e| for (0..e.len) |i| {
            const c = geo.clusterOf(e.pblk + i);
            if (own.items.len == 0 or own.items[own.items.len - 1] != c) try own.append(r.a, c);
        };
        std.mem.reverse(u64, own.items);
        var list: std.ArrayList(f.Extent) = .empty;
        const bs = geo.block_size;
        var base: u64 = 0;
        for (0..built.data.len / bs) |i| {
            if (i % ratio == 0) base = if (own.pop()) |c| c * ratio else try r.allocate();
            const b = base + i % ratio;
            try fs.writeBlock(b, built.data[i * bs ..][0..bs]);
            try put(r.a, &list, .{ .lblk = @intCast(i), .len = 1, .pblk = b });
        }
        x.map = list;
        x.remap = true;
        n.setSize(built.data.len);
        n.set(u32, I.flags, n.flags() & ~IF.index | if (built.indexed) IF.index else 0);
    }

    fn writeMap(r: *Run, x: *File) Error!void {
        const fs = r.fs;
        const geo = &fs.geo;
        const n = x.inode();
        var nodes: u64 = x.nodes.items.len;
        if (x.remap or x.fresh) {
            var list: std.ArrayList(f.Extent) = .empty;
            for (x.map.?.items) |e| try put(r.a, &list, e);
            const T = struct {
                r: *Run,
                x: *File,
                fn next(ptr: *anyopaque) edit.Error!u64 {
                    const s: *@This() = @ptrCast(@alignCast(ptr));
                    return s.x.nodes.pop() orelse s.r.allocate();
                }
            };
            var t: T = .{ .r = r, .x = x };
            const src: edit.BlockSource = .{ .ptr = &t, .nextFn = T.next };
            nodes = if (n.has(IF.extents)) try edit.writeExtentTree(fs, n, list.items, src) else try edit.writeIndirect(fs, n, list.items, src);
            x.map = list;
        } else if (!n.has(IF.extents)) return; // unchanged, count and all
        const ratio = geo.cluster_ratio;
        var clusters: u64 = nodes + @intFromBool(n.fileAcl(geo) != 0);
        var last: ?u64 = null;
        for (x.map.?.items) |e| {
            const a = geo.clusterOf(e.pblk);
            const b = geo.clusterOf(e.pblk + e.len - 1);
            clusters += b - a + 1 - @intFromBool(last == a);
            last = b;
        }
        n.setSectors(geo, clusters * ratio * (geo.block_size / 512));
    }

    /// See that the group's descriptor covers this inode. The unused part of an inode table
    /// may never have been written, so what lies before the inode is cleared.
    fn makeReady(r: *Run, ino: u32) Error!void {
        const fs = r.fs;
        const geo = &fs.geo;
        if (!geo.groupCsum()) return;
        const g = geo.inodeGroup(ino);
        const at = (ino - 1) % geo.inodes_per_group;
        const from = ready(fs, g);
        if (at < from) return;
        const zero = try r.a.alloc(u8, geo.inode_size);
        @memset(zero, 0);
        for (from..at) |i| try fs.dev.write(try fs.inodeOffset(ino - at + @as(u32, @intCast(i))), zero);
        const d = fs.desc(g);
        d.setFlags(d.flags() & ~G.inode_uninit);
        d.setItableUnused(geo.inodes_per_group - at - 1);
        d.seal(geo, &fs.sb, g);
        const i = g / geo.desc_per_block;
        try fs.writeBlock(geo.descBlock(i, 0), fs.descs[@as(usize, i) * geo.block_size ..][0..geo.block_size]);
    }

    // ---- free blocks ----

    fn allocate(r: *Run) edit.Error!u64 {
        const geo = &r.fs.geo;
        const ratio = geo.cluster_ratio;
        if (r.used == null) r.used = r.inUse() catch |e| switch (e) {
            error.Restart, error.Unsupported => return error.Corrupt,
            else => |x| return x,
        };
        const k = r.used.?.firstClear(@max(r.hint, geo.clusterOf(geo.first_data_block + ratio - 1)), geo.blocks_count / ratio) orelse return error.NoSpace;
        _ = try r.used.?.set(k);
        r.hint = k + 1;
        return k * ratio;
    }

    /// Every cluster that anything uses, before the operations or after. The bitmaps do not
    /// say, so the inodes are asked: a check of a copy, whose corrections are thrown away.
    fn inUse(r: *Run) Error!Bitmap {
        const gpa = r.fs.gpa;
        const geo = &r.fs.geo;
        var used: Bitmap = try .init(gpa, geo.clusterOf(geo.blocks_count - 1) + 1);
        errdefer used.deinit();
        var shadow: dev.Overlay = .init(gpa, r.fs.dev);
        defer shadow.deinit();
        var quiet: problem.Log = .{ .gpa = gpa, .keep = 0 };
        defer quiet.deinit();
        for (0..8) |_| {
            var fs = reader.Fs.open(gpa, shadow.device(), .{ .ignore_super_csum = true }) catch |e| switch (e) {
                error.OutOfMemory, error.InputOutput => |x| return x,
                else => return error.Corrupt,
            };
            defer fs.deinit();
            var c: check.Checker = try .init(gpa, &fs, .{ .now = r.now }, &quiet);
            defer c.deinit();
            const done = if (c.run()) |_| true else |e| if (e == error.Restart) false else return e;
            try used.merge(&c.used);
            if (done) break;
        } else return error.Corrupt;
        var at: usize = 0;
        while (at < r.ops.len) : (at += 4 + @as(usize, rd(u16, r.ops, at + 2))) {
            if (rd(u16, r.ops, at) != Tag.add_range or rd(u16, r.ops, at + 2) < 16) continue;
            const e: f.Extent = .decode(r.ops[at + 8 ..][0..12]);
            if (e.len == 0) continue;
            for (geo.clusterOf(e.pblk)..geo.clusterOf(e.pblk + e.len - 1) + 1) |k| _ = try used.set(k);
        }
        return used;
    }
};

fn ready(fs: *const reader.Fs, g: u32) u32 {
    const ipg = fs.geo.inodes_per_group;
    if (!fs.geo.groupCsum()) return ipg;
    const d = fs.desc(g);
    if (d.flags() & G.inode_uninit != 0) return 0;
    return ipg - @min(ipg, d.itableUnused());
}

/// Append an extent, to the last one if it continues that.
fn put(a: Allocator, list: *std.ArrayList(f.Extent), e: f.Extent) error{OutOfMemory}!void {
    const cap: u32 = if (e.unwritten) f.Extent.max_len - 1 else f.Extent.max_len;
    if (list.items.len != 0) {
        const p = &list.items[list.items.len - 1];
        if (p.end() == e.lblk and p.pblk + p.len == e.pblk and p.unwritten == e.unwritten and p.len + e.len <= cap) {
            p.len += e.len;
            return;
        }
    }
    try list.append(a, e);
}
