//! Passes 2 to 4: directory contents and indexes, connection to the root, link counts.

const std = @import("std");
const f = @import("format.zig");
const bytes = @import("bytes.zig");
const edit = @import("edit.zig");
const hash = @import("hash.zig");
const reader = @import("fs.zig");
const check = @import("check.zig");
const inodes = @import("check_inodes.zig");
const Kind = @import("problem.zig").Kind;
const Checker = check.Checker;
const Error = check.Error;
const DirInfo = check.DirInfo;
const rd = bytes.rd;
const wr = bytes.wr;
const I = f.I;
const Ino = f.Ino;
const IF = f.InodeFlags;

const max_links = 65000;

pub fn run(c: *Checker) Error!void {
    if (c.dir_index.get(Ino.root) == null) {
        try c.report(.{ .kind = .root_missing, .ino = Ino.root });
        try createRoot(c);
        return error.Restart;
    }
    var arena: std.heap.ArenaAllocator = .init(c.gpa);
    defer arena.deinit();
    for (0..c.dir_list.items.len) |i| {
        _ = arena.reset(.retain_capacity);
        var p: Pass2 = .{ .c = c, .arena = arena.allocator(), .index = i, .ino = c.dir_list.items[i].ino };
        try p.directory();
    }
    if (c.restart) return error.Restart;
    try evict(c);
    for (0..c.dir_list.items.len) |i| if (c.dir_list.items[i].rebuild) {
        _ = try rebuild(c, @intCast(i), &.{});
    };
    try connect(c);
    try linkCounts(c);
}

/// Remove the entries pass 2 decided against after it had left their directory.
fn evict(c: *Checker) Error!void {
    const list = c.evicted.items;
    std.mem.sort(check.Evicted, list, {}, struct {
        fn less(_: void, a: check.Evicted, b: check.Evicted) bool {
            return if (a.dir != b.dir) a.dir < b.dir else a.ino < b.ino;
        }
    }.less);
    var i: usize = 0;
    while (i < list.len) {
        var end = i;
        while (end < list.len and list[end].dir == list[i].dir) end += 1;
        try removeEntries(c, list[i].dir, list[i..end]);
        i = end;
    }
}

// ---- pass 2 ----

const Range = struct { lo: u32, hi: u32, index: bool };

const Pass2 = struct {
    c: *Checker,
    arena: std.mem.Allocator,
    index: usize,
    ino: u32,
    names: std.StringHashMapUnmanaged(u32) = .empty,
    /// For an indexed directory: the hash range the index gives each block.
    ranges: std.AutoHashMapUnmanaged(u32, Range) = .empty,
    version: ?hash.Version = null,
    /// Names are hashed or encrypted in ways this library does not reproduce.
    opaque_names: bool = false,
    encrypted: bool = false,
    policy: u32 = 0,
    /// Names must be valid UTF-8.
    strict_names: bool = false,
    range_reported: bool = false,

    fn info(p: *Pass2) *DirInfo {
        return &p.c.dir_list.items[p.index];
    }

    fn bad(p: *Pass2, kind: Kind, blk: ?u64) Error!void {
        try p.c.report(.{ .kind = kind, .ino = p.ino, .block = blk });
    }

    fn directory(p: *Pass2) Error!void {
        const c = p.c;
        const geo = &c.fs.geo;
        const raw = try p.arena.alloc(u8, geo.inode_size);
        const n = try c.fs.readInode(p.ino, raw);
        p.encrypted = n.has(IF.encrypt);
        if (c.info.get(p.ino)) |x| p.policy = x.policy;
        p.strict_names = n.has(IF.casefold) and !p.encrypted and rd(u16, &c.fs.sb.raw, 0x27E) & 1 != 0;
        p.opaque_names = p.encrypted or n.has(IF.casefold);
        if (n.has(IF.inline_data)) return p.inlineDir(n);
        const seed = n.blockSeed(c.fs.seed);
        const d = p.info().*;
        const blocks = c.dir_blocks.items[d.first_block..][0..d.block_count];
        const buf = try p.arena.alloc(u8, geo.block_size);
        var indexed = n.has(IF.index) and !d.rebuild;
        if (indexed and !try p.readIndex(n, seed, blocks, buf)) {
            indexed = false;
            p.info().rebuild = true;
        }
        for (blocks) |b| {
            try c.fs.readBlock(b.pblk, buf);
            const r: ?Range = if (indexed) p.ranges.get(b.lblk) else null;
            if (r != null and r.?.index) {
                // Its entries are only "." and ".." in the root, and nothing elsewhere.
                if (b.lblk == 0) {
                    if (try p.entries(buf, 0, null)) {
                        if (geo.metadataCsum()) f.sealDx(seed, buf, 0x20);
                        try p.write(b.pblk, buf);
                    }
                }
                continue;
            }
            try p.leaf(n, seed, b, buf, r);
        }
    }

    fn write(p: *Pass2, blk: u64, buf: []const u8) Error!void {
        if (p.c.isMeta(blk)) return;
        try p.c.fs.writeBlock(blk, buf);
    }

    fn leaf(p: *Pass2, n: f.Inode, seed: u32, b: check.DirBlock, buf: []u8, r: ?Range) Error!void {
        const c = p.c;
        const geo = &c.fs.geo;
        var end: usize = geo.block_size;
        var csum_ok = true;
        var sealed = false;
        if (geo.metadataCsum()) {
            if (f.hasDirTail(buf)) {
                end -= f.dir_tail_size;
                sealed = true;
                csum_ok = f.dirTailOk(seed, buf);
            } else if (p.info().rebuild and n.has(IF.index) and rd(u32, buf, 0) == 0 and
                f.decodeRecLen(rd(u16, buf, 4), geo.block_size) == geo.block_size)
            {
                // An index block of a directory whose index is being thrown away.
                return;
            } else {
                try p.bad(.dir_no_tail, b.pblk);
                p.info().rebuild = true;
            }
        }
        const before = c.log.damage;
        const changed = try p.entries(buf[0..end], b.lblk, r);
        if (!csum_ok and c.log.damage == before) try p.bad(.dir_checksum, b.pblk);
        if (changed or !csum_ok) {
            if (sealed) f.sealDirBlock(seed, buf);
            try p.write(b.pblk, buf);
        }
    }

    fn inlineDir(p: *Pass2, n: f.Inode) Error!void {
        const c = p.c;
        const d = p.info();
        d.dotdot = rd(u32, n.blockArea(), 0);
        d.inlined = true;
        if (c.info.getPtr(p.ino)) |i| i.refs += 1;
        var changed = try p.entries(n.blockArea()[4..], 1, null);
        const value = c.fs.inodeAttr(n, 7, "data") catch null;
        if (value) |v| if (v.len != 0) {
            if (v.len % 4 != 0 or v.len < 12) {
                try p.bad(.dir_inline_size, null);
                d.rebuild = true;
            } else {
                // The attribute lies inside n.raw, which this function owns.
                const at = @intFromPtr(v.ptr) - @intFromPtr(n.raw.ptr);
                if (try p.entries(n.raw[at..][0..v.len], 2, null)) changed = true;
                fixDataHash(n);
            }
        };
        if (changed) try c.fs.writeInode(n);
    }

    /// Check the records of one block (or inline area) and fix them in place. `lblk` 0 is
    /// where "." and ".." belong. Returns whether anything changed.
    fn entries(p: *Pass2, area: []u8, lblk: u32, r: ?Range) Error!bool {
        const c = p.c;
        const bs = c.fs.geo.block_size;
        var changed = false;
        var pos: usize = 0;
        var prev: ?usize = null;
        var i: usize = 0;
        while (pos < area.len) : (i += 1) {
            if (!recordOk(area, pos, bs)) {
                try p.bad(.dir_corrupt, null);
                changed = true;
                try salvage(p.arena, area, pos, prev, bs, c.fs.geo.inodes_count);
                if (!recordOk(area, pos, bs)) break; // absorbed by the previous record
            }
            if (lblk == 0 and i == 0 and swallowsDotdot(area, bs)) {
                try p.bad(.dir_dot, null);
                wr(u16, area, 4, f.encodeRecLen(12, bs));
                changed = true;
            }
            const len = f.decodeRecLen(rd(u16, area, pos + 4), bs);
            const e = area[pos..][0..len];
            prev = pos;
            pos += len;
            if (lblk == 0 and i < 2) {
                if (try p.dots(e, i)) |did| {
                    changed = changed or did;
                    continue;
                }
            }
            if (try p.entry(e, r)) changed = true;
        }
        if (lblk == 0 and i < 2) {
            try p.bad(if (i == 0) .dir_dot else .dir_dotdot, null);
            p.info().rebuild = true;
        }
        return changed;
    }

    /// The first two records of a directory. Null when the record is something else and has
    /// to be judged as an ordinary entry; otherwise whether it was changed.
    fn dots(p: *Pass2, e: []u8, i: usize) Error!?bool {
        const c = p.c;
        const want: []const u8 = if (i == 0) "." else "..";
        const ino = rd(u32, e, 0);
        const is = ino != 0 and std.mem.eql(u8, e[8..][0..e[6]], want);
        if (!is) {
            try p.bad(if (i == 0) .dir_dot else .dir_dotdot, null);
            p.info().rebuild = true;
            return if (ino == 0) false else null;
        }
        var changed = false;
        if (e.len > 8 + want.len and e[8 + want.len] != 0) {
            // Old kernels took the name for a C string.
            try p.bad(if (i == 0) .dir_dot else .dir_dotdot, null);
            e[8 + want.len] = 0;
            changed = true;
        }
        if (i == 0) {
            if (c.info.getPtr(p.ino)) |x| x.refs += 1;
            if (ino != p.ino) {
                try p.c.report(.{ .kind = .dir_dot_inode, .ino = p.ino, .found = ino, .expected = p.ino });
                wr(u32, e, 0, p.ino);
                changed = true;
            }
            if (e.len > 12) {
                try p.bad(.dir_dot, null);
                p.info().rebuild = true;
            }
        } else if (ino > c.fs.geo.inodes_count) {
            // The right parent is known only later. Until then the block must be readable:
            // this may be the directory that others get attached to.
            try c.report(.{ .kind = .dir_parent, .ino = p.ino, .found = ino, .expected = Ino.root });
            wr(u32, e, 0, Ino.root);
            p.info().dotdot = Ino.root;
            changed = true;
        } else p.info().dotdot = ino;
        if (try p.fileType(e, 2)) changed = true;
        return changed;
    }

    fn fileType(p: *Pass2, e: []u8, actual: u8) Error!bool {
        const want = if (p.c.fs.geo.hasIncompat(f.Incompat.filetype)) actual else 0;
        if (e[7] == want) return false;
        // "Unknown" is a legal answer that only costs readers a lookup.
        try p.c.report(.{ .kind = if (e[7] == 0) .dir_entry_no_type else .dir_entry_type, .ino = p.ino, .found = e[7], .expected = want });
        e[7] = want;
        return true;
    }

    fn drop(p: *Pass2, e: []u8, kind: Kind) Error!bool {
        try p.c.report(.{ .kind = kind, .ino = p.ino, .found = rd(u32, e, 0) });
        wr(u32, e, 0, 0);
        return true;
    }

    fn entry(p: *Pass2, e: []u8, r: ?Range) Error!bool {
        const c = p.c;
        const geo = &c.fs.geo;
        const ino = rd(u32, e, 0);
        if (ino == 0) return false;
        var changed = false;
        if (!p.encrypted) {
            // A length that takes in the padding: the name ends before it.
            const len = std.mem.trimEnd(u8, e[8..][0..e[6]], "\x00").len;
            if (len != 0 and len != e[6]) {
                try c.report(.{ .kind = .dir_entry_name, .ino = p.ino, .found = ino });
                e[6] = @intCast(len);
                changed = true;
            }
        }
        const name = e[8..][0..e[6]];
        if (ino == p.ino) return p.drop(e, .dir_entry_self);
        if (ino != Ino.root and ino < geo.first_ino or ino > geo.inodes_count) return p.drop(e, .dir_entry_inode);
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return p.drop(e, .dir_entry_dup_dot);
        if (ino == Ino.root) return p.drop(e, .dir_entry_root);
        if (name.len == 0) return p.drop(e, .dir_entry_name);
        const target = c.info.getPtr(ino) orelse {
            const g = geo.inodeGroup(ino);
            if ((ino - 1) % geo.inodes_per_group >= c.scanLimit(g) and !c.bad_itable.contains(g)) {
                // Pass 1 never looked at it. Believe the entry, not the descriptor.
                try c.report(.{ .kind = .dir_entry_uninit, .ino = p.ino, .found = ino });
                const d = c.fs.desc(g);
                d.setFlags(d.flags() & ~f.G.inode_uninit);
                d.setItableUnused(0);
                c.sb_dirty = true;
                c.restart = true;
                return false;
            }
            // The inode may appear once the descriptors stop hiding it.
            if (c.restart) return false;
            return p.drop(e, .dir_entry_unused);
        };
        if (target.special) return p.drop(e, .dir_entry_inode);
        if (target.ea_inode and c.ea_refs.contains(ino)) return p.drop(e, .dir_entry_ea_inode);
        // Ciphertext names are padded to at least one cipher block, and whatever can be
        // encrypted in an encrypted directory must be.
        if (p.encrypted and (name.len < 16 or ((!target.encrypted or target.policy != p.policy) and (target.file_type == 1 or target.file_type == 2 or target.file_type == 7))))
            return p.drop(e, .dir_entry_encryption);
        if (!p.encrypted) for (name) |*ch| if (ch.* == '/' or ch.* == 0) {
            if (!changed) try c.report(.{ .kind = .dir_entry_name, .ino = p.ino, .found = ino });
            ch.* = '.';
            changed = true;
        };
        // Which must not make it one of the two special names.
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) name[0] = '_';
        if (p.strict_names and !std.unicode.utf8ValidateSlice(name)) {
            try c.report(.{ .kind = .dir_entry_name, .ino = p.ino, .found = ino });
            for (name) |*ch| if (ch.* >= 0x80) {
                ch.* = '.';
            };
            changed = true;
        }
        if (target.file_type == 2) {
            const sub = &c.dir_list.items[c.dir_index.get(ino) orelse return p.drop(e, .dir_entry_unused)];
            if (sub.parent != 0) {
                // The directory itself knows which of the two is its parent.
                const first = c.dir_index.get(sub.parent).?;
                if (sub.parent == p.ino or c.dir_list.items[first].inlined or try dotdotOf(c, ino) != p.ino) {
                    _ = try p.drop(e, .dir_entry_second_link);
                    return true;
                }
                try c.report(.{ .kind = .dir_entry_second_link, .ino = sub.parent, .found = ino });
                try c.evicted.append(c.gpa, .{ .dir = first, .ino = ino });
                target.refs -= 1;
            }
            sub.parent = p.ino;
        }
        const slot = try p.names.getOrPut(p.arena, name);
        if (slot.found_existing) {
            try c.report(.{ .kind = .dir_entry_duplicate, .ino = p.ino, .found = ino });
            if (slot.value_ptr.* == ino and target.file_type != 2) {
                wr(u32, e, 0, 0);
                return true;
            }
            // Two files, one name: both are kept, the second renamed when the directory is
            // rewritten.
            p.info().rebuild = true;
        } else {
            slot.key_ptr.* = try p.arena.dupe(u8, name);
            slot.value_ptr.* = ino;
        }
        if (try p.fileType(e, target.file_type)) changed = true;
        target.refs += 1;
        if (r) |x| if (p.version) |v| if (!p.range_reported) {
            const h = (hash.dirHash(v, name, c.fs.sb.hashSeed()) orelse return changed).major;
            if (h < x.lo or h > x.hi) {
                try p.bad(.htree_range, null);
                p.range_reported = true;
                p.info().rebuild = true;
            }
        };
        return changed;
    }

    /// Read the whole index into `ranges`. False if it has to go.
    fn readIndex(p: *Pass2, n: f.Inode, seed: u32, blocks: []const check.DirBlock, buf: []u8) Error!bool {
        const c = p.c;
        const geo = &c.fs.geo;
        _ = n;
        if (blocks.len == 0 or blocks[0].lblk != 0) return false;
        try c.fs.readBlock(blocks[0].pblk, buf);
        const max_level: u8 = if (geo.hasIncompat(f.Incompat.largedir)) 2 else 1;
        const version = buf[0x1C];
        const levels = buf[0x1E];
        const known = version <= 2 or version == 6;
        if (rd(u32, buf, 0x18) != 0 or buf[0x1D] < 8 or buf[0x1D] != 8 or !known or buf[0x1F] & 1 != 0 or levels > max_level) {
            try p.bad(.htree_root, blocks[0].pblk);
            return false;
        }
        if (!p.opaque_names and version != 6) p.version = c.fs.sb.hashVersion(version);
        try p.ranges.put(p.arena, 0, .{ .lo = 0, .hi = 0xffffffff, .index = true });
        if (!try p.indexNode(buf, 0x20, levels, .{ .lo = 0, .hi = 0xffffffff, .index = true }, blocks, seed)) {
            try p.bad(.htree_node, null);
            return false;
        }
        if (p.ranges.count() != blocks.len) {
            try p.bad(.htree_node, null);
            return false;
        }
        if (geo.metadataCsum()) for (blocks) |b| {
            const r = p.ranges.get(b.lblk) orelse return false;
            if (!r.index) continue;
            try c.fs.readBlock(b.pblk, buf);
            if (!f.dxCsumOk(seed, buf, if (b.lblk == 0) 0x20 else 8)) {
                try p.bad(.htree_checksum, b.pblk);
                return false;
            }
        };
        return true;
    }

    fn indexNode(p: *Pass2, b: []const u8, off: usize, level: u8, r: Range, blocks: []const check.DirBlock, seed: u32) Error!bool {
        const c = p.c;
        const geo = &c.fs.geo;
        const room = geo.block_size - off - @as(usize, if (geo.metadataCsum()) 8 else 0);
        const limit = rd(u16, b, off);
        const n = rd(u16, b, off + 2);
        if (limit != room / 8 or n > limit or n == 0) return false;
        var prev = r.lo;
        const child: []u8 = if (level > 0) try p.arena.alloc(u8, geo.block_size) else &.{};
        for (0..n) |i| {
            const lo = if (i == 0) r.lo else rd(u32, b, off + 8 * i) & ~@as(u32, 1);
            const hi = if (i + 1 < n) rd(u32, b, off + 8 * (i + 1)) & ~@as(u32, 1) else r.hi;
            if (lo < prev or hi < lo) return false;
            prev = lo;
            const lblk = rd(u32, b, off + 8 * i + 4) & 0x0fffffff;
            if (lblk >= blocks.len or blocks[lblk].lblk != lblk) return false;
            const slot = try p.ranges.getOrPut(p.arena, lblk);
            if (slot.found_existing) return false;
            slot.value_ptr.* = .{ .lo = lo, .hi = hi, .index = level > 0 };
            if (level == 0) continue;
            try c.fs.readBlock(blocks[lblk].pblk, child);
            if (rd(u32, child, 0) != 0 or f.decodeRecLen(rd(u16, child, 4), geo.block_size) != geo.block_size) return false;
            if (!try p.indexNode(child, 8, level - 1, slot.value_ptr.*, blocks, seed)) return false;
        }
        return true;
    }
};

/// The parent a directory names, or 0.
fn dotdotOf(c: *Checker, ino: u32) Error!u32 {
    const raw = try c.gpa.alloc(u8, c.fs.geo.inode_size);
    defer c.gpa.free(raw);
    const n = try c.fs.readInode(ino, raw);
    if (n.has(IF.inline_data)) return rd(u32, n.blockArea(), 0);
    const m = c.fs.map(n, 0) catch |e| switch (e) {
        error.OutOfMemory, error.InputOutput => return e,
        else => return 0,
    };
    const blk = m.pblk orelse return 0;
    if (!c.inRange(blk)) return 0;
    var head: [24]u8 = undefined;
    try c.fs.dev.read(blk << c.fs.geo.log_block_size, &head);
    return if (head[18] == 2 and head[20] == '.' and head[21] == '.') rd(u32, &head, 12) else 0;
}

fn recordOk(area: []const u8, pos: usize, bs: u32) bool {
    if (area.len - pos < 12) return false;
    const len = f.decodeRecLen(rd(u16, area, pos + 4), bs);
    return len >= 12 and len % 4 == 0 and len <= area.len - pos and f.direntSize(area[pos + 6]) <= len;
}

/// The record at `pos` is broken. Find where a run of good records that reaches the end of
/// the area resumes, keep the broken record's own name if it still makes sense, and make the
/// records in between add up again.
fn salvage(arena: std.mem.Allocator, area: []u8, pos: usize, prev: ?usize, bs: u32, max_ino: u32) Error!void {
    const words = area.len / 4 + 1;
    // good[w]: a chain of plausible records starting at 4*w ends exactly at the end.
    var good: std.DynamicBitSetUnmanaged = try .initEmpty(arena, words);
    defer good.deinit(arena);
    good.set(area.len / 4);
    var at = area.len;
    while (at >= pos + 4) {
        at -= 4;
        if (!recordOk(area, at, bs)) continue;
        const ino = rd(u32, area, at);
        if (ino > max_ino or (ino != 0 and !plausibleName(area[at + 8 ..][0..area[at + 6]]))) continue;
        const len = f.decodeRecLen(rd(u16, area, at + 4), bs);
        if (good.isSet((at + len) / 4)) good.set(at / 4);
    }
    const rest = area.len - pos;
    if (rest >= 12) {
        // Where the length leads to a good record, only the name can be too long for it.
        const len = f.decodeRecLen(rd(u16, area, pos + 4), bs);
        if (len >= 12 and len % 4 == 0 and len <= rest and good.isSet((pos + len) / 4) and f.direntSize(area[pos + 6]) > len) {
            const name = std.mem.trimEnd(u8, area[pos + 8 .. pos + @min(len, 8 + f.max_name)], "\x00");
            if (rd(u32, area, pos) != 0 and plausibleName(name)) {
                area[pos + 6] = @intCast(name.len);
                return;
            }
        }
    }
    const keep = rest >= 12 and blk: {
        const ino = rd(u32, area, pos);
        const name_len = area[pos + 6];
        break :blk ino != 0 and ino <= max_ino and name_len != 0 and f.direntSize(name_len) <= rest and
            plausibleName(area[pos + 8 ..][0..name_len]);
    };
    const own: usize = if (keep) f.direntSize(area[pos + 6]) else 12;
    // Where the good chain resumes; the end of the area always counts.
    var next = pos + own;
    while (next < area.len and !good.isSet(next / 4)) next += 4;
    if (rest < 12) {
        // Too little left for a record: the previous one takes it.
        if (prev) |q| wr(u16, area, q + 4, f.encodeRecLen(@intCast(area.len - q), bs));
        return;
    }
    if (!keep) {
        wr(u32, area, pos, 0);
        area[pos + 6] = 0;
        area[pos + 7] = 0;
    }
    wr(u16, area, pos + 4, f.encodeRecLen(@intCast(next - pos), bs));
}

/// Whether a block begins with a "." whose length covers a ".." right behind it. No kernel
/// writes that: only the length is wrong, and what it covers is still in use.
fn swallowsDotdot(area: []const u8, bs: u32) bool {
    return area.len >= 24 and area[6] == 1 and area[8] == '.' and f.decodeRecLen(rd(u16, area, 4), bs) > 12 and
        rd(u32, area, 12) != 0 and area[18] == 2 and std.mem.eql(u8, area[20..22], "..") and recordOk(area, 12, bs);
}

fn plausibleName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |ch| if (ch == 0 or ch == '/') return false;
    return true;
}

/// Recompute the entry hash of an inode's inline data attribute after editing its value.
fn fixDataHash(n: f.Inode) void {
    const base = 128 + @as(usize, n.get(u16, I.extra_isize)) + 4;
    var it = reader.inodeAttrs(n) orelse return;
    while (true) {
        const at = it.pos;
        const a = (it.next() catch return) orelse return;
        if (a.index != 7 or !std.mem.eql(u8, a.name, "data") or a.hash == 0) continue;
        const v = it.value(a) catch return;
        wr(u32, n.raw, base + at + 12, @import("xattr.zig").entryHash(a.name, v, false));
        return;
    }
}

// ---- rewriting directories ----

/// Everything a directory holds except "." and "..", names copied into `arena`. Records that
/// are out of shape end the block they are in; pass 2 has already made them good.
fn gather(c: *Checker, arena: std.mem.Allocator, n: f.Inode, m: *const inodes.Mapping) Error!std.ArrayList(edit.DirEntry) {
    var out: std.ArrayList(edit.DirEntry) = .empty;
    const geo = &c.fs.geo;
    var names: Names = .{};
    if (n.has(IF.inline_data)) {
        try gatherArea(c, arena, n.blockArea()[4..], &out, &names);
        if (c.fs.inodeAttr(n, 7, "data") catch null) |v| try gatherArea(c, arena, v, &out, &names);
        return out;
    }
    const buf = try arena.alloc(u8, geo.block_size);
    for (m.extents.items) |e| for (0..e.len) |i| {
        try c.fs.readBlock(e.pblk + i, buf);
        try gatherArea(c, arena, buf, &out, &names);
    };
    return out;
}

/// The names in a directory, for telling repeated ones apart.
const Names = struct {
    taken: std.StringHashMapUnmanaged(void) = .empty,
    /// The number to try next for each stem, so that many repeats of a name take linear time.
    next: std.StringHashMapUnmanaged(u32) = .empty,

    const max_tag = 1 + 10; // "~" and the digits of a u32

    /// `name` with a number behind it that makes it unique.
    fn other(names: *Names, arena: std.mem.Allocator, name: []const u8) Error![]const u8 {
        const stem = try names.next.getOrPut(arena, name[0..@min(name.len, f.max_name - max_tag)]);
        if (!stem.found_existing) {
            stem.key_ptr.* = try arena.dupe(u8, stem.key_ptr.*);
            stem.value_ptr.* = 0;
        }
        var buf: [f.max_name]u8 = undefined;
        while (true) {
            var tag: [max_tag]u8 = undefined;
            tag[0] = '~';
            const t = tag[0 .. 1 + std.fmt.printInt(tag[1..], stem.value_ptr.*, 10, .lower, .{})];
            stem.value_ptr.* +%= 1;
            const len = @min(name.len, f.max_name - t.len);
            @memcpy(buf[0..len], name[0..len]);
            @memcpy(buf[len..][0..t.len], t);
            const text = buf[0 .. len + t.len];
            if (!names.taken.contains(text)) return arena.dupe(u8, text);
        }
    }
};

fn gatherArea(c: *Checker, arena: std.mem.Allocator, area: []const u8, out: *std.ArrayList(edit.DirEntry), names: *Names) Error!void {
    var pos: usize = 0;
    while (pos < area.len and recordOk(area, pos, c.fs.geo.block_size)) {
        const e = area[pos..];
        pos += f.decodeRecLen(rd(u16, e, 4), c.fs.geo.block_size);
        const ino = rd(u32, e, 0);
        var name: []const u8 = e[8..][0..e[6]];
        if (ino == 0 or name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
        name = if (names.taken.contains(name)) try names.other(arena, name) else try arena.dupe(u8, name);
        try names.taken.put(arena, name, {});
        try out.append(arena, .{ .ino = ino, .file_type = e[7], .name = name });
    }
}

/// Write `data` as the whole contents of a file, in the blocks it has as far as they go. `m` is
/// its mapping. The caller sets the size and writes the inode. False: no room, nothing done.
pub fn replaceContents(c: *Checker, n: f.Inode, m: *inodes.Mapping, data: []const u8) Error!bool {
    const geo = &c.fs.geo;
    const blocks: u32 = @intCast((data.len + geo.block_size - 1) / geo.block_size);
    var old: std.ArrayList(u64) = .empty;
    defer old.deinit(c.gpa);
    const ratio = geo.cluster_ratio;
    for (m.extents.items) |e| for (0..e.len) |i| {
        // Whole clusters are taken over by their first block.
        const b = e.pblk + i;
        if (ratio == 1) try old.append(c.gpa, b) else if (old.items.len == 0 or geo.clusterOf(old.items[old.items.len - 1]) != geo.clusterOf(b))
            try old.append(c.gpa, geo.clusterOf(b) * ratio);
    };
    std.mem.reverse(u64, old.items);
    const need = (blocks + ratio - 1) / ratio;
    if (c.freeClusters() + old.items.len + m.tree.items.len < need + need / 80 + 8 and need > old.items.len) {
        try c.report(.{ .kind = .block_shared_unresolved, .ino = n.ino, .expected = need });
        return false;
    }
    var extents: std.ArrayList(f.Extent) = .empty;
    defer extents.deinit(c.gpa);
    var base: u64 = 0;
    for (0..blocks) |i| {
        if (i % ratio == 0) base = old.pop() orelse try c.allocate();
        const b = base + i % ratio;
        const part = data[i * geo.block_size ..];
        if (part.len >= geo.block_size) {
            try c.fs.writeBlock(b, part[0..geo.block_size]);
        } else {
            const last = try c.fs.allocBlock();
            defer c.gpa.free(last);
            @memcpy(last[0..part.len], part);
            @memset(last[part.len..], 0);
            try c.fs.writeBlock(b, last);
        }
        if (extents.items.len > 0) {
            const p = &extents.items[extents.items.len - 1];
            if (p.pblk + p.len == b and p.len < f.Extent.max_len) {
                p.len += 1;
                continue;
            }
        }
        try extents.append(c.gpa, .{ .lblk = @intCast(i), .len = 1, .pblk = b });
    }
    for (old.items) |b| c.release(b);
    if (n.has(IF.inline_data)) dropInlineData(n);
    var pool: inodes.Pool = .{ .c = c, .blocks = &m.tree, .fallback = true };
    const tree = if (n.has(IF.extents) or n.has(IF.inline_data) and geo.hasIncompat(f.Incompat.extents))
        try edit.writeExtentTree(c.fs, n, extents.items, pool.source())
    else
        try edit.writeIndirect(c.fs, n, extents.items, pool.source());
    for (m.tree.items) |b| c.release(b);
    if (n.has(IF.inline_data)) {
        const extents_flag = if (geo.hasIncompat(f.Incompat.extents)) IF.extents else 0;
        n.set(u32, I.flags, n.flags() & ~IF.inline_data | extents_flag);
    }
    const acl: u64 = if (n.fileAcl(geo) == 0) 0 else if (c.ea_blocks.get(n.fileAcl(geo))) |e| e.clusters else 1;
    n.setSectors(geo, (need + tree + acl) * ratio * (geo.block_size / 512));
    return true;
}

/// Write a directory afresh from the entries it has, plus `extra`: compact, with good "."
/// and "..", indexed when that is worth it. Reuses its blocks and allocates what is missing.
/// False, and nothing written, when that cannot be done.
fn rebuild(c: *Checker, index: u32, extra: []const edit.DirEntry) Error!bool {
    const geo = &c.fs.geo;
    var arena_state: std.heap.ArenaAllocator = .init(c.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const d = &c.dir_list.items[index];
    const n = try c.fs.readInode(d.ino, try arena.alloc(u8, geo.inode_size));
    // Names that carry a keyed hash beside them cannot be rewritten without the key.
    if (n.has(IF.encrypt) and n.has(IF.casefold)) return false;
    var m: inodes.Mapping = try .read(c, n);
    defer m.deinit(c.gpa);
    var list = try gather(c, arena, n, &m);
    try list.appendSlice(arena, extra);
    const parent = if (d.parent != 0) d.parent else if (d.ino == Ino.root or d.dotdot == 0) Ino.root else d.dotdot;
    const can_index = geo.hasCompat(f.Compat.dir_index) and !n.has(IF.encrypt) and !n.has(IF.casefold);
    const def = c.fs.sb.raw[f.S.def_hash_version];
    const old_blocks = n.size() >> geo.log_block_size;
    const built = try edit.buildDir(c.gpa, &c.fs.sb, geo, .{
        .ino = d.ino,
        .parent = parent,
        .seed = n.blockSeed(c.fs.seed),
        .index = if (can_index) (if (def <= 2) def else 1) else null,
        // /lost+found keeps its spare room.
        .min_blocks = if (extra.len != 0 and list.items.len < 1000) @intCast(@min(@max(old_blocks, 1), 64)) else 1,
    }, list.items);
    defer c.gpa.free(built.data);
    if (!try replaceContents(c, n, &m, built.data)) return false;
    n.set(u32, I.flags, n.flags() & ~IF.index | if (built.indexed) IF.index else 0);
    n.setSize(built.data.len);
    try c.fs.writeInode(n);
    d.dotdot = parent;
    d.rebuild = false;
    return true;
}

/// Remove the `system.data` attribute, closing the gap its entry leaves.
fn dropInlineData(n: f.Inode) void {
    const base = 128 + @as(usize, n.get(u16, I.extra_isize)) + 4;
    var it = reader.inodeAttrs(n) orelse return;
    while (true) {
        const at = it.pos;
        const a = (it.next() catch return) orelse return;
        if (a.index != 7 or !std.mem.eql(u8, a.name, "data")) continue;
        const len = it.pos - at;
        // The entries after it, up to and including the zero word, move down.
        var tail = it;
        while (tail.next() catch null) |_| {}
        const end = @min(base + tail.pos + 4, n.raw.len);
        const src = n.raw[base + it.pos .. end];
        std.mem.copyForwards(u8, n.raw[base + at ..][0..src.len], src);
        @memset(n.raw[base + at + src.len ..][0..@min(len, n.raw.len - (base + at + src.len))], 0);
        return;
    }
}

/// Put entries into a directory: where it has room, and by rewriting it once for the rest.
/// Returns how many of them are in, the first ones.
fn addEntries(c: *Checker, index: u32, list: []const edit.DirEntry) Error!usize {
    const geo = &c.fs.geo;
    const d = c.dir_list.items[index];
    const raw = try c.gpa.alloc(u8, geo.inode_size);
    defer c.gpa.free(raw);
    const n = try c.fs.readInode(d.ino, raw);
    var done: usize = 0;
    if (!n.has(IF.index) and !n.has(IF.inline_data)) {
        var m: inodes.Mapping = try .read(c, n);
        defer m.deinit(c.gpa);
        const buf = try c.fs.allocBlock();
        defer c.gpa.free(buf);
        const end: usize = geo.block_size - @as(usize, if (geo.metadataCsum()) f.dir_tail_size else 0);
        for (m.extents.items) |x| for (0..x.len) |i| {
            if (done == list.len) return done;
            try c.fs.readBlock(x.pblk + i, buf);
            const before = done;
            var pos: usize = 0;
            while (done < list.len and pos < end and recordOk(buf[0..end], pos, geo.block_size)) {
                const e = list[done];
                const len = f.decodeRecLen(rd(u16, buf, pos + 4), geo.block_size);
                const own: u32 = if (rd(u32, buf, pos) == 0) 0 else f.direntSize(buf[pos + 6]);
                if (len - own < f.direntSize(e.name.len)) {
                    pos += len;
                    continue;
                }
                if (own != 0) wr(u16, buf, pos + 4, f.encodeRecLen(own, geo.block_size));
                pos += own;
                wr(u32, buf, pos, e.ino);
                wr(u16, buf, pos + 4, f.encodeRecLen(len - own, geo.block_size));
                buf[pos + 6] = @intCast(e.name.len);
                buf[pos + 7] = if (geo.hasIncompat(f.Incompat.filetype)) e.file_type else 0;
                @memcpy(buf[pos + 8 ..][0..e.name.len], e.name);
                done += 1;
            }
            if (done == before) continue;
            if (geo.metadataCsum()) f.sealDirBlock(n.blockSeed(c.fs.seed), buf);
            try c.fs.writeBlock(x.pblk + i, buf);
        };
        if (done == list.len) return done;
    }
    const all = rebuild(c, index, list[done..]) catch |e| switch (e) {
        error.NoSpace => false,
        else => return e,
    };
    return if (all) list.len else done;
}

fn removeEntry(c: *Checker, index: u32, ino: u32) Error!void {
    return removeEntries(c, index, &.{.{ .dir = index, .ino = ino }});
}

/// Clear the entries of directory `index` for the inodes in `list`, which is in their order.
/// Not for directories inside their inode.
fn removeEntries(c: *Checker, index: u32, list: []const check.Evicted) Error!void {
    const geo = &c.fs.geo;
    const d = c.dir_list.items[index];
    const raw = try c.gpa.alloc(u8, geo.inode_size);
    defer c.gpa.free(raw);
    const n = try c.fs.readInode(d.ino, raw);
    if (n.has(IF.inline_data)) return;
    var m: inodes.Mapping = try .read(c, n);
    defer m.deinit(c.gpa);
    const buf = try c.fs.allocBlock();
    defer c.gpa.free(buf);
    const end: usize = geo.block_size - @as(usize, if (geo.metadataCsum()) f.dir_tail_size else 0);
    for (m.extents.items) |x| for (0..x.len) |i| {
        try c.fs.readBlock(x.pblk + i, buf);
        var pos: usize = 0;
        var hit = false;
        while (pos < end and recordOk(buf[0..end], pos, geo.block_size)) {
            const name = buf[pos + 8 ..][0..buf[pos + 6]];
            const found = std.sort.binarySearch(check.Evicted, list, rd(u32, buf, pos), struct {
                fn order(ino: u32, e: check.Evicted) std.math.Order {
                    return std.math.order(ino, e.ino);
                }
            }.order);
            if (found != null and !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..")) {
                wr(u32, buf, pos, 0);
                hit = true;
            }
            pos += f.decodeRecLen(rd(u16, buf, pos + 4), geo.block_size);
        }
        if (!hit) continue;
        if (geo.metadataCsum()) f.sealDirBlock(n.blockSeed(c.fs.seed), buf);
        try c.fs.writeBlock(x.pblk + i, buf);
    };
}

/// A new directory inode with one block, in the tables but in no directory yet.
fn makeDir(c: *Checker, ino: u32, parent: u32, mode: u16) Error!void {
    const geo = &c.fs.geo;
    const raw = try c.gpa.alloc(u8, geo.inode_size);
    defer c.gpa.free(raw);
    @memset(raw, 0);
    const n: f.Inode = .{ .ino = ino, .raw = raw };
    n.set(u16, I.mode, f.Mode.dir | mode);
    n.set(u16, I.links, 2);
    for ([_]usize{ I.atime, I.ctime, I.mtime }) |off| n.set(u32, off, c.opt.now);
    if (raw.len > 128) {
        const want = c.fs.sb.get(u16, f.S.want_extra_isize);
        n.set(u16, I.extra_isize, if (want >= 4 and want % 4 == 0 and want <= raw.len - 128) want else 32);
        if (raw.len >= I.crtime + 4) n.set(u32, I.crtime, c.opt.now);
    }
    const built = try edit.buildDir(c.gpa, &c.fs.sb, geo, .{ .ino = ino, .parent = parent, .seed = n.blockSeed(c.fs.seed) }, &.{});
    defer c.gpa.free(built.data);
    const b = try c.allocate();
    try c.fs.writeBlock(b, built.data);
    _ = try edit.writeMap(c.fs, n, &.{.{ .lblk = 0, .len = 1, .pblk = b }}, c.source());
    n.setSize(geo.block_size);
    n.setSectors(geo, geo.cluster_ratio * (geo.block_size / 512));
    try c.fs.writeInode(n);
}

fn createRoot(c: *Checker) Error!void {
    if (c.bad_itable.contains(0)) return error.NoSpace;
    // Whatever pass 1 left in the root inode's blocks stays claimed, which is only wasteful
    // until the restart recounts.
    try makeDir(c, Ino.root, Ino.root, 0o755);
}

// ---- pass 3 ----

fn connect(c: *Checker) Error!void {
    const root = c.dir_index.get(Ino.root).?;
    c.dir_list.items[root].parent = Ino.root;
    c.dir_list.items[root].connected = true;
    var lf: LostFound = .{ .c = c };
    defer lf.waiting.deinit(c.gpa);
    if (c.opt.want_lost_found) _ = try lf.get();
    var path: std.ArrayList(u32) = .empty;
    defer path.deinit(c.gpa);
    var on_path: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer on_path.deinit(c.gpa);
    var i: usize = 0;
    while (i < c.dir_list.items.len) : (i += 1) {
        // Climb until something known to be connected; everything passed on the way is too.
        path.clearRetainingCapacity();
        on_path.clearRetainingCapacity();
        var at: u32 = @intCast(i);
        while (!c.dir_list.items[at].connected) {
            const d = c.dir_list.items[at];
            const up = if (d.parent == 0) null else c.dir_index.get(d.parent);
            try path.append(c.gpa, at);
            try on_path.put(c.gpa, at, {});
            const loop = up != null and on_path.contains(up.?);
            if (up == null or loop) {
                try c.report(.{ .kind = .dir_unconnected, .ino = d.ino });
                if (loop) {
                    // `at` hangs below itself: cut it loose there and hang it on lost+found.
                    try removeEntry(c, up.?, d.ino);
                    c.info.getPtr(d.ino).?.refs -|= 1;
                    c.dir_list.items[at].parent = 0;
                }
                try lf.waiting.append(c.gpa, .{ .ino = d.ino, .file_type = 2 });
                break;
            }
            at = up.?;
        }
        for (path.items) |x| c.dir_list.items[x].connected = true;
    }
    try lf.attach();
    for (0..c.dir_list.items.len) |k| {
        const d = c.dir_list.items[k];
        if (d.parent == 0) continue;
        if (c.info.getPtr(d.parent)) |p| p.refs += 1;
        if (d.dotdot == d.parent) continue;
        try c.report(.{ .kind = .dir_parent, .ino = d.ino, .found = d.dotdot, .expected = d.parent });
        try setDotdot(c, d.ino, d.parent);
    }
    // Pass 4, first half: files nobody names.
    var next: u64 = c.fs.geo.first_ino;
    const buf = try c.gpa.alloc(u8, c.fs.geo.inode_size);
    defer c.gpa.free(buf);
    while (c.inode_used.firstSet(next, @as(u64, c.fs.geo.inodes_count) + 1)) |x| : (next = x + 1) {
        const ino: u32 = @intCast(x);
        const info = c.info.get(ino) orelse continue;
        if (info.special or info.refs != 0 or info.file_type == 2) continue;
        if (info.ea_inode and c.ea_refs.contains(ino)) continue;
        const n = try c.fs.readInode(ino, buf);
        if (n.sectors(&c.fs.geo) == 0 and n.isReg() and !n.has(IF.inline_data)) {
            try c.report(.{ .kind = .inode_unattached_empty, .ino = ino });
            n.set(u16, I.links, 0);
            n.set(u32, I.dtime, @max(c.opt.now, 1));
            try c.fs.writeInode(n);
            c.inode_used.clear(ino);
            _ = c.info.remove(ino);
            continue;
        }
        try c.report(.{ .kind = .inode_unattached, .ino = ino });
        try lf.waiting.append(c.gpa, .{ .ino = ino, .file_type = info.file_type });
    }
    try lf.attach();
}

fn setDotdot(c: *Checker, ino: u32, parent: u32) Error!void {
    const geo = &c.fs.geo;
    const raw = try c.gpa.alloc(u8, geo.inode_size);
    defer c.gpa.free(raw);
    const n = try c.fs.readInode(ino, raw);
    if (n.has(IF.inline_data)) {
        wr(u32, n.blockArea(), 0, parent);
        return c.fs.writeInode(n);
    }
    const m = try c.fs.map(n, 0);
    const blk = m.pblk orelse return;
    const buf = try c.fs.allocBlock();
    defer c.gpa.free(buf);
    try c.fs.readBlock(blk, buf);
    if (c.isMeta(blk) or !recordOk(buf, 0, geo.block_size)) return;
    const at = f.decodeRecLen(rd(u16, buf, 4), geo.block_size);
    if (at + 12 > buf.len or buf[at + 6] != 2) return;
    wr(u32, buf, at, parent);
    if (geo.metadataCsum()) {
        const seed = n.blockSeed(c.fs.seed);
        if (n.has(IF.index)) f.sealDx(seed, buf, 0x20) else f.sealDirBlock(seed, buf);
    }
    try c.fs.writeBlock(blk, buf);
}

const LostFound = struct {
    c: *Checker,
    index: ?u32 = null,
    failed: bool = false,
    /// What is to be given a name.
    waiting: std.ArrayList(Orphan) = .empty,

    const Orphan = struct { ino: u32, file_type: u8 };
    const dir_name = "lost+found";

    /// The directory's place in `dir_list`, creating it if need be. Null if that failed.
    fn get(l: *LostFound) Error!?u32 {
        if (l.index != null or l.failed) return l.index;
        l.index = l.find() catch |e| switch (e) {
            error.NoSpace => blk: {
                l.failed = true;
                break :blk null;
            },
            else => return e,
        };
        return l.index;
    }

    fn find(l: *LostFound) Error!?u32 {
        const c = l.c;
        const buf = try c.gpa.alloc(u8, c.fs.geo.inode_size);
        defer c.gpa.free(buf);
        const root = c.dir_index.get(Ino.root).?;
        const n = try c.fs.readInode(Ino.root, buf);
        const there: ?u32 = c.fs.lookup(n, dir_name) catch |e| switch (e) {
            error.NotFound => null,
            else => return e,
        };
        if (there) |ino| {
            const encrypted = if (c.info.get(ino)) |x| x.encrypted else false;
            if (c.dir_index.get(ino)) |i| if (!encrypted) return i;
            // Something else has the name, or a directory nobody can add plain names to. It
            // gives the name up and is found nameless in the next run.
            try c.report(.{ .kind = .lost_found, .ino = ino });
            try removeEntry(c, root, ino);
            return error.Restart;
        }
        const ino = try c.allocateInode();
        // Said only once it can be done: a full filesystem without one is not damaged.
        try c.report(.{ .kind = .lost_found });
        try makeDir(c, ino, Ino.root, 0o700);
        try c.info.put(c.gpa, ino, .{ .links = 2, .refs = 2, .file_type = 2 });
        const i: u32 = @intCast(c.dir_list.items.len);
        try c.dir_list.append(c.gpa, .{ .ino = ino, .parent = Ino.root, .dotdot = Ino.root, .connected = true });
        try c.dir_index.put(c.gpa, ino, i);
        if (try addEntries(c, root, &.{.{ .ino = ino, .file_type = 2, .name = dir_name }}) == 0) return error.NoSpace;
        return i;
    }

    /// Give everything that waits the name "#<number>" there, all at once.
    fn attach(l: *LostFound) Error!void {
        const c = l.c;
        if (l.waiting.items.len == 0) return;
        defer l.waiting.clearRetainingCapacity();
        // Without room for the directory, the root has to do.
        const i = try l.get() orelse c.dir_index.get(Ino.root).?;
        const home = c.dir_list.items[i].ino;
        var arena_state: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var taken: std.StringHashMapUnmanaged(void) = .empty;
        {
            const n = try c.fs.readInode(home, try arena.alloc(u8, c.fs.geo.inode_size));
            var m: inodes.Mapping = try .read(c, n);
            defer m.deinit(c.gpa);
            for ((try gather(c, arena, n, &m)).items) |e| try taken.put(arena, e.name, {});
        }
        const list = try arena.alloc(edit.DirEntry, l.waiting.items.len);
        for (list, l.waiting.items) |*e, o| {
            var name: []const u8 = try std.fmt.allocPrint(arena, "#{d}", .{o.ino});
            var k: u32 = 0;
            while (taken.contains(name)) : (k += 1) name = try std.fmt.allocPrint(arena, "#{d}_{d}", .{ o.ino, k });
            e.* = .{ .ino = o.ino, .file_type = o.file_type, .name = name };
        }
        const done = try addEntries(c, i, list);
        for (l.waiting.items[0..done]) |o| {
            c.info.getPtr(o.ino).?.refs += 1;
            if (o.file_type == 2) c.dir_list.items[c.dir_index.get(o.ino).?].parent = home;
        }
    }
};

// ---- pass 4 ----

fn linkCounts(c: *Checker) Error!void {
    const geo = &c.fs.geo;
    const buf = try c.gpa.alloc(u8, geo.inode_size);
    defer c.gpa.free(buf);
    var next: u64 = Ino.root;
    while (c.inode_used.firstSet(next, @as(u64, geo.inodes_count) + 1)) |x| : (next = x + 1) {
        const ino: u32 = @intCast(x);
        if (ino != Ino.root and ino < geo.first_ino) continue;
        const info = c.info.get(ino) orelse continue;
        if (info.special) continue;
        var want = info.refs;
        if (info.ea_inode) {
            if (c.ea_refs.get(ino)) |refs| {
                want = 1;
                const n = try c.fs.readInode(ino, buf);
                const have = @as(u64, n.get(u32, I.ctime)) << 32 | n.get(u32, I.version_lo);
                if (have != refs) {
                    try c.report(.{ .kind = .ea_inode_refs, .ino = ino, .found = have, .expected = refs });
                    n.set(u32, I.ctime, 0);
                    n.set(u32, I.version_lo, refs);
                    try c.fs.writeInode(n);
                }
            } else {
                // Reached by name but by no attribute: an ordinary file with a stray flag.
                const n = try c.fs.readInode(ino, buf);
                try c.report(.{ .kind = .inode_flag_ea_stray, .ino = ino });
                n.set(u32, I.flags, n.flags() & ~IF.ea_inode);
                try c.fs.writeInode(n);
            }
        }
        if (want == 0) continue; // could not be given a name; already reported
        if (info.file_type == 2 and want > max_links) {
            want = 1;
            if (!geo.hasRo(f.RoCompat.dir_nlink)) {
                try c.report(.{ .kind = .super_dir_nlink, .ino = ino });
                c.setFeature(f.S.ro_compat, f.RoCompat.dir_nlink, true);
            }
        }
        if (want == info.links) continue;
        if (!c.opt.quiet_counts) try c.report(.{ .kind = .link_count, .ino = ino, .found = info.links, .expected = want });
        const n = try c.fs.readInode(ino, buf);
        n.set(u16, I.links, @intCast(@min(want, 65535)));
        try c.fs.writeInode(n);
    }
}
