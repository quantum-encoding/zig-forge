//! The reader: open a filesystem, read inodes, map file blocks, list directories, resolve
//! paths, read files and attributes. Every pointer and length is checked before it is
//! followed; a corrupt structure is an error, never a panic, and every loop is bounded by a
//! count that was validated first.

const std = @import("std");
const f = @import("format.zig");
const bytes = @import("bytes.zig");
const crc = @import("crc.zig");
const dev = @import("device.zig");
const rd = bytes.rd;
const S = f.S;
const I = f.I;
const Allocator = std.mem.Allocator;

pub const Error = dev.Error || error{
    /// The on-disk structure contradicts itself or points outside the filesystem.
    Corrupt,
    NotFound,
    NotDir,
    TooManyLinks,
};
pub const OpenError = dev.Error || f.GeometryError || error{
    /// The device is shorter than the superblock says.
    Truncated,
    BadSuperChecksum,
};

pub const OpenOptions = struct {
    /// Byte offset of the superblock; a backup's when the primary is gone.
    super_at: u64 = f.super_offset,
    /// Open despite a wrong superblock checksum (the checker reports it itself).
    ignore_super_csum: bool = false,
    /// Open although the device is too short (the checker reports it itself).
    allow_truncated: bool = false,
};

pub const Mapping = struct {
    /// Null for a hole.
    pblk: ?u64,
    /// Logical blocks this answer covers, starting at the one asked for.
    len: u64,
    unwritten: bool = false,
};

pub const Entry = struct {
    ino: u32,
    file_type: u8,
    name: []const u8,
};

pub const Fs = struct {
    gpa: Allocator,
    dev: dev.Device,
    sb: f.Super,
    geo: f.Geometry,
    /// The whole descriptor table, `geo.desc_size` bytes per group.
    descs: []u8,
    /// `csumSeed` of the superblock.
    seed: u32,

    pub fn open(gpa: Allocator, d: dev.Device, opts: OpenOptions) OpenError!Fs {
        var sb: f.Super = undefined;
        d.read(opts.super_at, &sb.raw) catch |e| return if (e == error.OutOfBounds) error.BadMagic else e;
        const geo = try f.Geometry.parse(&sb.raw);
        if (!opts.ignore_super_csum and !sb.checksumOk()) return error.BadSuperChecksum;
        if (geo.blocks_count > d.size >> geo.log_block_size and !opts.allow_truncated) return error.Truncated;
        // The table is read from the device, so its size cannot exceed what is there.
        const table = @as(u64, geo.desc_blocks) * geo.block_size;
        if (table > d.size) return error.Truncated;
        const descs = try gpa.alloc(u8, std.math.cast(usize, table) orelse return error.OutOfMemory);
        errdefer gpa.free(descs);
        const super_blk = opts.super_at >> geo.log_block_size;
        const super_group: u32 = if (super_blk <= geo.first_data_block) 0 else @intCast(@min((super_blk - geo.first_data_block) / geo.blocks_per_group, geo.groups - 1));
        for (0..geo.desc_blocks) |i| {
            const blk = geo.descBlock(@intCast(i), super_group);
            d.read(blk << geo.log_block_size, descs[i * geo.block_size ..][0..geo.block_size]) catch |e|
                return if (e == error.OutOfBounds) error.Truncated else e;
        }
        return .{ .gpa = gpa, .dev = d, .sb = sb, .geo = geo, .descs = descs, .seed = sb.csumSeed() };
    }

    pub fn deinit(fs: *Fs) void {
        fs.gpa.free(fs.descs);
        fs.* = undefined;
    }

    pub fn desc(fs: *const Fs, group: u32) f.Desc {
        return .{ .raw = fs.descs[@as(usize, group) * fs.geo.desc_size ..][0..fs.geo.desc_size] };
    }

    pub fn readBlock(fs: *const Fs, blk: u64, buf: []u8) Error!void {
        if (blk >= fs.geo.blocks_count) return error.Corrupt;
        return fs.dev.read(blk << fs.geo.log_block_size, buf[0..fs.geo.block_size]);
    }

    pub fn writeBlock(fs: *const Fs, blk: u64, buf: []const u8) Error!void {
        if (blk >= fs.geo.blocks_count) return error.Corrupt;
        return fs.dev.write(blk << fs.geo.log_block_size, buf[0..fs.geo.block_size]);
    }

    pub fn allocBlock(fs: *const Fs) error{OutOfMemory}![]u8 {
        return fs.gpa.alloc(u8, fs.geo.block_size);
    }

    /// The byte offset of an inode on the device.
    pub fn inodeOffset(fs: *const Fs, ino: u32) Error!u64 {
        if (ino == 0 or ino > fs.geo.inodes_count) return error.Corrupt;
        const table = fs.desc(fs.geo.inodeGroup(ino)).inodeTable();
        if (table >= fs.geo.blocks_count) return error.Corrupt;
        return (table << fs.geo.log_block_size) + @as(u64, (ino - 1) % fs.geo.inodes_per_group) * fs.geo.inode_size;
    }

    /// Read inode `ino` into `buf`, which must hold `geo.inode_size` bytes.
    pub fn readInode(fs: *const Fs, ino: u32, buf: []u8) Error!f.Inode {
        const raw = buf[0..fs.geo.inode_size];
        try fs.dev.read(try fs.inodeOffset(ino), raw);
        return .{ .ino = ino, .raw = raw };
    }

    /// Checksum and write an inode back.
    pub fn writeInode(fs: *const Fs, n: f.Inode) Error!void {
        n.seal(&fs.geo, fs.seed);
        try fs.dev.write(try fs.inodeOffset(n.ino), n.raw);
    }

    /// Where logical block `lblk` of an inode lives.
    pub fn map(fs: *const Fs, n: f.Inode, lblk: u32) Error!Mapping {
        if (n.has(f.InodeFlags.inline_data)) return error.Corrupt;
        return if (n.has(f.InodeFlags.extents)) fs.mapExtent(n, lblk) else fs.mapIndirect(n, lblk);
    }

    fn mapExtent(fs: *const Fs, n: f.Inode, lblk: u32) Error!Mapping {
        const buf = try fs.allocBlock();
        defer fs.gpa.free(buf);
        var node: []const u8 = n.blockArea();
        var h = f.ExtentHeader.parse(node) catch return error.Corrupt;
        // The first logical block after the subtree being searched.
        var limit: u64 = 1 << 32;
        while (true) {
            // Binary search for the last entry that starts at or before lblk.
            var lo: usize = 0;
            var hi: usize = h.entries;
            while (lo < hi) {
                const mid = (lo + hi) / 2;
                if (rd(u32, node, 12 + 12 * mid) <= lblk) lo = mid + 1 else hi = mid;
            }
            if (lo < h.entries) limit = @min(limit, rd(u32, node, 12 + 12 * lo));
            if (limit <= lblk) return error.Corrupt;
            if (lo == 0) return .{ .pblk = null, .len = limit - lblk };
            const at = 12 + 12 * (lo - 1);
            if (h.depth == 0) {
                const e: f.Extent = .decode(node[at..][0..12]);
                if (e.len == 0 or e.pblk >= fs.geo.blocks_count or e.len > fs.geo.blocks_count - e.pblk) return error.Corrupt;
                if (lblk >= e.end()) return .{ .pblk = null, .len = limit - lblk };
                const in = lblk - e.lblk;
                return .{ .pblk = e.pblk + in, .len = @min(e.len - in, limit - lblk), .unwritten = e.unwritten };
            }
            const x: f.ExtentIndex = .decode(node[at..][0..12]);
            const depth = h.depth;
            try fs.readBlock(x.child, buf);
            node = buf;
            h = f.ExtentHeader.parse(node) catch return error.Corrupt;
            if (h.depth != depth - 1) return error.Corrupt;
        }
    }

    fn mapIndirect(fs: *const Fs, n: f.Inode, lblk: u32) Error!Mapping {
        const p: u64 = fs.geo.ptrsPerBlock();
        if (lblk < 12) return fs.pointer(rd(u32, n.blockArea(), 4 * @as(usize, lblk)));
        var rel: u64 = lblk - 12;
        var level: u32 = 1;
        var span: u64 = p;
        while (rel >= span) {
            rel -= span;
            level += 1;
            if (level > 3) return error.Corrupt;
            span *= p;
        }
        var ptr: u32 = rd(u32, n.blockArea(), 4 * (11 + @as(usize, level)));
        while (level > 0) : (level -= 1) {
            span /= p;
            if (ptr == 0) return .{ .pblk = null, .len = span * p - rel % (span * p) };
            if (ptr >= fs.geo.blocks_count) return error.Corrupt;
            var b: [4]u8 = undefined;
            try fs.dev.read((@as(u64, ptr) << fs.geo.log_block_size) + (rel / span % p) * 4, &b);
            ptr = std.mem.readInt(u32, &b, .little);
        }
        return fs.pointer(ptr);
    }

    fn pointer(fs: *const Fs, ptr: u32) Error!Mapping {
        if (ptr >= fs.geo.blocks_count) return error.Corrupt;
        return .{ .pblk = if (ptr == 0) null else ptr, .len = 1 };
    }

    /// The bytes an inline-data inode keeps: 60 in the block area, the rest in the
    /// `system.data` attribute. Caller frees.
    pub fn inlineData(fs: *const Fs, n: f.Inode) Error![]u8 {
        const value = try fs.inodeAttr(n, 7, "data") orelse &.{};
        const out = try fs.gpa.alloc(u8, I.block_len + value.len);
        @memcpy(out[0..I.block_len], n.blockArea());
        @memcpy(out[I.block_len..], value);
        return out;
    }

    /// Read file bytes at `off` into `buf`; returns how many there were.
    pub fn read(fs: *const Fs, n: f.Inode, off: u64, buf: []u8) Error!usize {
        const size = n.size();
        if (off >= size) return 0;
        const want: usize = @intCast(@min(buf.len, size - off));
        if (n.has(f.InodeFlags.inline_data)) {
            const data = try fs.inlineData(n);
            defer fs.gpa.free(data);
            // As Linux has it: a size past what is there means zeros.
            const from: usize = @intCast(@min(off, data.len));
            const have = @min(want, data.len - from);
            @memcpy(buf[0..have], data[from..][0..have]);
            @memset(buf[have..want], 0);
            return want;
        }
        var done: usize = 0;
        while (done < want) {
            const at = off + done;
            const lblk = std.math.cast(u32, at >> fs.geo.log_block_size) orelse return error.Corrupt;
            const m = try fs.map(n, lblk);
            const in = at & (fs.geo.block_size - 1);
            const run: usize = @intCast(@min((m.len << fs.geo.log_block_size) - in, want - done));
            if (m.pblk != null and !m.unwritten) {
                try fs.dev.read((m.pblk.? << fs.geo.log_block_size) + in, buf[done..][0..run]);
            } else @memset(buf[done..][0..run], 0);
            done += run;
        }
        return want;
    }

    /// A symbolic link's target, into `buf`.
    pub fn readLink(fs: *const Fs, n: f.Inode, buf: []u8) Error![]u8 {
        if (!n.isLnk() or n.size() > buf.len) return error.Corrupt;
        const len: usize = @intCast(n.size());
        if (isFastLink(&fs.geo, n)) {
            @memcpy(buf[0..len], n.blockArea()[0..len]);
            return buf[0..len];
        }
        return buf[0..try fs.read(n, 0, buf[0..len])];
    }

    pub const DirIterator = struct {
        fs: *const Fs,
        n: f.Inode,
        buf: []u8,
        lblk: u32 = 0,
        blocks: u32,
        /// Position in `data`; the block is loaded when it reaches the end.
        pos: usize = 0,
        data: []const u8 = &.{},
        inline_part: u8 = 0,

        pub fn deinit(it: *DirIterator) void {
            it.fs.gpa.free(it.buf);
        }

        /// The next entry in use. Its name lives until the next call.
        pub fn next(it: *DirIterator) Error!?Entry {
            while (true) {
                if (it.pos >= it.data.len) if (!try it.load()) return null;
                const b = it.data[it.pos..];
                if (b.len < 8) return error.Corrupt;
                const len = f.decodeRecLen(rd(u16, b, 4), it.fs.geo.block_size);
                const name_len: usize = b[6];
                if (len < 12 or len % 4 != 0 or len > b.len or 8 + name_len > len) return error.Corrupt;
                it.pos += len;
                const ino = rd(u32, b, 0);
                if (ino == 0) continue;
                if (ino > it.fs.geo.inodes_count or name_len == 0) return error.Corrupt;
                return .{ .ino = ino, .file_type = if (it.fs.geo.hasIncompat(f.Incompat.filetype)) b[7] else 0, .name = b[8..][0..name_len] };
            }
        }

        fn load(it: *DirIterator) Error!bool {
            const fs = it.fs;
            if (it.n.has(f.InodeFlags.inline_data)) {
                it.inline_part += 1;
                it.pos = 0;
                switch (it.inline_part) {
                    1 => it.data = it.n.blockArea()[4..],
                    2 => it.data = try fs.inodeAttr(it.n, 7, "data") orelse &.{},
                    else => return false,
                }
                return it.data.len != 0;
            }
            while (it.lblk < it.blocks) {
                const m = try fs.map(it.n, it.lblk);
                it.lblk += 1;
                const p = m.pblk orelse continue;
                try fs.readBlock(p, it.buf);
                it.data = it.buf;
                it.pos = 0;
                return true;
            }
            return false;
        }
    };

    /// Iterate a directory. An indexed directory reads as a plain one: its index blocks
    /// look like a single unused entry.
    pub fn iterate(fs: *const Fs, n: f.Inode) Error!DirIterator {
        if (!n.isDir()) return error.NotDir;
        const blocks = std.math.cast(u32, n.size() >> fs.geo.log_block_size) orelse return error.Corrupt;
        return .{ .fs = fs, .n = n, .buf = try fs.allocBlock(), .blocks = blocks };
    }

    pub fn lookup(fs: *const Fs, dir: f.Inode, name: []const u8) Error!u32 {
        if (dir.has(f.InodeFlags.inline_data)) {
            if (std.mem.eql(u8, name, ".")) return dir.ino;
            if (std.mem.eql(u8, name, "..")) return rd(u32, dir.blockArea(), 0);
        }
        var it = try fs.iterate(dir);
        defer it.deinit();
        while (try it.next()) |e| if (std.mem.eql(u8, e.name, name)) return e.ino;
        return error.NotFound;
    }

    /// Resolve an absolute path, following symbolic links except in the last component.
    pub fn resolve(fs: *const Fs, path: []const u8) Error!u32 {
        var hops: u32 = 0;
        return fs.resolveFrom(f.Ino.root, path, &hops);
    }

    const max_hops = 40;

    fn resolveFrom(fs: *const Fs, start: u32, path: []const u8, hops: *u32) Error!u32 {
        const ibuf = try fs.gpa.alloc(u8, fs.geo.inode_size);
        defer fs.gpa.free(ibuf);
        var cur: u32 = if (path.len > 0 and path[0] == '/') f.Ino.root else start;
        var it = std.mem.tokenizeScalar(u8, path, '/');
        while (it.next()) |part| {
            const dir = try fs.readInode(cur, ibuf);
            if (!dir.isDir()) return error.NotDir;
            const next = try fs.lookup(dir, part);
            if (it.peek() != null) {
                const n = try fs.readInode(next, ibuf);
                if (n.isLnk()) {
                    hops.* += 1;
                    if (hops.* > max_hops) return error.TooManyLinks;
                    const buf = try fs.gpa.alloc(u8, 4096);
                    defer fs.gpa.free(buf);
                    cur = try fs.resolveFrom(cur, try fs.readLink(n, buf), hops);
                    continue;
                }
            }
            cur = next;
        }
        return cur;
    }

    /// The value of an attribute stored inside the inode, pointing into the inode's buffer.
    pub fn inodeAttr(fs: *const Fs, n: f.Inode, index: u8, name: []const u8) Error!?[]const u8 {
        var it = inodeAttrs(n) orelse return null;
        _ = fs;
        while (try it.next()) |a| {
            if (a.index == index and std.mem.eql(u8, a.name, name)) {
                if (a.value_ino != 0) return error.Corrupt;
                return try it.value(a);
            }
        }
        return null;
    }
};

/// Whether a symbolic link's target is in the inode itself.
pub fn isFastLink(geo: *const f.Geometry, n: f.Inode) bool {
    if (n.has(f.InodeFlags.inline_data)) return false;
    if (n.size() >= I.block_len) return false;
    // An extents flag means there is a tree in the block area, not text.
    if (n.has(f.InodeFlags.extents)) return false;
    // With values in other inodes the block count includes those, and says nothing; the
    // kernel then goes by the size alone.
    return geo.hasIncompat(f.Incompat.ea_inode) or noBlocks(geo, n);
}

/// Whether the inode is charged for no block other than its attribute block.
pub fn noBlocks(geo: *const f.Geometry, n: f.Inode) bool {
    const acl: u64 = if (n.fileAcl(geo) != 0) geo.block_size * @as(u64, geo.cluster_ratio) / 512 else 0;
    return n.sectors(geo) == acl;
}

pub const Attr = struct {
    index: u8,
    name: []const u8,
    value_off: u16,
    /// Non-zero when the value is another inode's data (the ea_inode feature).
    value_ino: u32,
    value_size: u32,
    hash: u32,
};

/// Walks attribute entries. `area` is everything offsets are relative to; `start` is where
/// the entries begin inside it.
pub const AttrIterator = struct {
    area: []const u8,
    pos: usize,

    pub fn next(it: *AttrIterator) error{Corrupt}!?Attr {
        if (it.pos + 4 > it.area.len or rd(u32, it.area, it.pos) == 0) return null;
        if (it.pos + 16 > it.area.len) return error.Corrupt;
        const e = it.area[it.pos..];
        const name_len: usize = e[0];
        const total = 16 + ((name_len + 3) & ~@as(usize, 3));
        if (total > e.len) return error.Corrupt;
        it.pos += total;
        return .{
            .index = e[1],
            .name = e[16..][0..name_len],
            .value_off = rd(u16, e, 2),
            .value_ino = rd(u32, e, 4),
            .value_size = rd(u32, e, 8),
            .hash = rd(u32, e, 12),
        };
    }

    pub fn value(it: *const AttrIterator, a: Attr) error{Corrupt}![]const u8 {
        if (a.value_off > it.area.len or a.value_size > it.area.len - a.value_off) return error.Corrupt;
        return it.area[a.value_off..][0..a.value_size];
    }
};

/// Attributes in the inode's own spare space, or null if there are none.
pub fn inodeAttrs(n: f.Inode) ?AttrIterator {
    if (n.raw.len <= 128) return null;
    const at = 128 + @as(usize, n.get(u16, I.extra_isize));
    if (n.get(u16, I.extra_isize) % 4 != 0 or at + 8 > n.raw.len) return null;
    if (rd(u32, n.raw, at) != f.xattr_magic) return null;
    return .{ .area = n.raw[at + 4 ..], .pos = 0 };
}

/// Attributes in a shared attribute block that was read into `block`.
pub fn blockAttrs(block: []const u8) error{Corrupt}!AttrIterator {
    if (rd(u32, block, 0) != f.xattr_magic or rd(u32, block, 8) != 1) return error.Corrupt;
    return .{ .area = block, .pos = 32 };
}

/// The text prefix an attribute name index stands for.
pub fn attrPrefix(index: u8) []const u8 {
    return switch (index) {
        1 => "user.",
        2 => "system.posix_acl_access",
        3 => "system.posix_acl_default",
        4 => "trusted.",
        6 => "security.",
        7 => "system.",
        8 => "system.richacl",
        9 => "encryption.",
        10 => "hurd.",
        11 => "verity.",
        else => "",
    };
}
