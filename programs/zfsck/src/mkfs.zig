//! Making a filesystem, empty or holding a tree the caller describes. The result depends only
//! on the parameters and the tree: no clock, no randomness and no iteration over anything
//! unordered, so the same input gives the same bytes. The caller supplies the UUID, the hash
//! seed and the time.

const std = @import("std");
const f = @import("format.zig");
const bytes = @import("bytes.zig");
const dev = @import("device.zig");
const edit = @import("edit.zig");
const jnl = @import("journal.zig");
const reader = @import("fs.zig");
const xattr = @import("xattr.zig");
const check = @import("check.zig");
const inodes = @import("check_inodes.zig");
const Bitmap = @import("bitmap.zig").Bitmap;
const wr = bytes.wr;
const S = f.S;
const I = f.I;
const G = f.G;
const Ino = f.Ino;
const Allocator = std.mem.Allocator;

pub const Version = enum { ext2, ext3, ext4 };

pub const Params = struct {
    version: Version = .ext4,
    /// 1024, 2048 or 4096 (more needs a kernel with larger pages). 0: 4096, or 1024 below 16 MiB.
    block_size: u32 = 0,
    /// Inodes in total; 0 for one per `bytes_per_inode`, and at least what the tree needs.
    inodes: u32 = 0,
    bytes_per_inode: u32 = 16384,
    inode_size: u16 = 256,
    /// Journal blocks; 0 for a size that suits the filesystem, which is none below 2048
    /// blocks. ext3 and ext4 only.
    journal_blocks: u32 = 0,
    journal: bool = true,
    /// ext4 only.
    metadata_csum: bool = true,
    @"64bit": bool = true,
    /// Keep room to grow the descriptor table, for online resizing.
    resize_inode: bool = true,
    reserved_percent: u8 = 5,
    label: []const u8 = "",
    uuid: [16]u8,
    hash_seed: [16]u8,
    /// Seconds since 1970: creation time, and the times of what mkfs makes itself.
    time: u32,
    root_mode: u16 = 0o755,
    root_uid: u32 = 0,
    root_gid: u32 = 0,
    /// The device already reads as zeros, so unused inode tables need not be written.
    zeroed: bool = false,
};

pub const Time = struct { sec: i64, nsec: u32 = 0 };

pub const Attr = struct { index: u8, name: []const u8, value: []const u8 };

/// A file's bytes, read when they are needed.
pub const Content = struct {
    ptr: *anyopaque,
    readFn: *const fn (ptr: *anyopaque, off: u64, buf: []u8) dev.Error!void,
};

pub const Node = struct {
    name: []const u8 = "",
    /// Type and permissions, as in the inode.
    mode: u16,
    uid: u32 = 0,
    gid: u32 = 0,
    mtime: Time,
    size: u64 = 0,
    content: ?Content = null,
    /// A symbolic link's text.
    target: []const u8 = "",
    device: [2]u32 = .{ 0, 0 },
    attrs: []const Attr = &.{},
    /// Sorted by name, bytewise, without repeats. (Not sorted here: `link_to` points into
    /// these arrays.)
    children: []Node = &.{},
    /// Another name of this node, which must come earlier in the tree.
    link_to: ?*Node = null,

    // Filled in while writing.
    ino: u32 = 0,
    links: u32 = 0,
};

pub const Error = edit.Error || f.GeometryError || error{
    /// The size leaves no room for a filesystem's own structures.
    TooSmall,
    /// A parameter is out of range or two contradict each other.
    BadParameter,
    /// The tree needs more inodes than the filesystem was given.
    NoInodes,
    /// A name, link text or attribute does not fit the format, or siblings are out of order.
    BadNode,
    /// Attributes larger than one block.
    AttrsTooLarge,
    FileTooLarge,
};

pub const Result = struct { blocks: u64, free_blocks: u64, inodes: u32, free_inodes: u32, block_size: u32, journal: bool };

const max_depth = 512;

/// Write a filesystem that fills `d`. `root` may be null for an empty one; its own name is
/// ignored.
pub fn make(gpa: Allocator, d: dev.Device, p: Params, root: ?*Node) Error!Result {
    var need: u64 = 0;
    if (root) |r| need = try countNodes(r, 0);
    var fs = try layout(gpa, d, p, need);
    defer fs.deinit();
    var used: Bitmap = try .init(gpa, fs.geo.blocks_count);
    defer used.deinit();
    var meta: Bitmap = try .init(gpa, fs.geo.blocks_count);
    defer meta.deinit();
    var hosts: Bitmap = try .init(gpa, fs.geo.groups);
    defer hosts.deinit();
    var m: Maker = .{ .gpa = gpa, .p = p, .fs = &fs, .used = &used, .meta = &meta, .hosts = &hosts };
    return m.run(root);
}

fn countNodes(n: *const Node, depth: u32) Error!u64 {
    if (depth > max_depth) return error.BadNode;
    var total: u64 = @intFromBool(n.link_to == null);
    for (n.children) |*c| total += try countNodes(c, depth + 1);
    return total;
}

/// Decide the geometry and write it into a superblock.
fn layout(gpa: Allocator, d: dev.Device, p: Params, tree_inodes: u64) Error!reader.Fs {
    const bs: u32 = if (p.block_size != 0) p.block_size else if (d.size < 16 << 20) 1024 else 4096;
    if (bs < 1024 or bs > f.max_block_size or !std.math.isPowerOfTwo(bs)) return error.BadParameter;
    if (p.inode_size < 128 or p.inode_size > bs or !std.math.isPowerOfTwo(p.inode_size)) return error.BadParameter;
    if (p.label.len > 16 or p.reserved_percent > 50 or p.bytes_per_inode < 1024) return error.BadParameter;
    const ext4 = p.version == .ext4;
    if (ext4 and p.metadata_csum and p.inode_size < 256) return error.BadParameter;
    var blocks = d.size / bs;
    if (!(ext4 and p.@"64bit")) blocks = @min(blocks, 0xffffffff);
    const fdb: u32 = @intFromBool(bs == 1024);
    // 65528 is the largest group whose free count fits 16 bits.
    const bpg: u32 = @min(bs * 8, 65528);
    if (blocks < 64) return error.TooSmall;
    const desc: u32 = if (ext4 and p.@"64bit") 64 else 32;

    var inode_total: u64 = if (p.inodes != 0) p.inodes else blocks * bs / p.bytes_per_inode;
    if (p.inodes == 0) inode_total = @max(inode_total, tree_inodes + tree_inodes / 8);
    // Ten reserved ones, /lost+found, and the tree without its root, which is reserved too.
    inode_total = @max(inode_total, 16);
    if (p.inodes != 0 and tree_inodes + 10 > p.inodes) return error.NoInodes;
    if (p.inodes == 0) inode_total = @max(inode_total, tree_inodes + 11);

    var sb: f.Super = .{ .raw = @splat(0) };
    while (true) {
        const groups = std.math.cast(u32, (blocks - fdb + bpg - 1) / bpg) orelse return error.BadParameter;
        const per_block = bs / p.inode_size;
        // Whole table blocks, and a multiple of 8 so the bitmap ends on a byte.
        const unit = @max(per_block, 8);
        const want = (inode_total + groups - 1) / groups;
        const ipg64 = (want + unit - 1) / unit * unit;
        if (ipg64 > @min(bs * 8, 65528) / unit * unit) return if (p.inodes != 0) error.BadParameter else error.NoInodes;
        const ipg: u32 = @intCast(ipg64);

        var compat = f.Compat.ext_attr | f.Compat.dir_index;
        var incompat = f.Incompat.filetype;
        var ro = f.RoCompat.sparse_super | f.RoCompat.large_file;
        const room = p.journal_blocks != 0 or blocks >= 2 * jnl.min_blocks;
        if (p.version != .ext2 and p.journal and room) compat |= f.Compat.has_journal;
        if (ext4) {
            incompat |= f.Incompat.extents | f.Incompat.flex_bg;
            if (p.@"64bit") incompat |= f.Incompat.@"64bit";
            ro |= f.RoCompat.huge_file | f.RoCompat.dir_nlink;
            if (p.inode_size > 128) ro |= f.RoCompat.extra_isize;
            if (p.metadata_csum) ro |= f.RoCompat.metadata_csum;
        }
        var reserved: u32 = 0;
        if (p.resize_inode) {
            // Room to grow a thousandfold, or to 2^32 blocks.
            const max: u64 = @max(blocks, @min(blocks *| 1024, 0xffffffff));
            const dpb = bs / desc;
            const max_desc = ((max - fdb + bpg - 1) / bpg + dpb - 1) / dpb;
            reserved = @intCast(@min(max_desc - ((groups - 1) / dpb + 1), bs / 4));
            if (reserved != 0) compat |= f.Compat.resize_inode;
        }

        sb = .{ .raw = @splat(0) };
        sb.set(u32, S.incompat, incompat);
        sb.set(u32, S.inodes_count, std.math.mul(u32, ipg, groups) catch return error.BadParameter);
        sb.setWide(S.blocks_count_lo, S.blocks_count_hi, blocks);
        sb.setWide(S.r_blocks_count_lo, S.r_blocks_count_hi, blocks * p.reserved_percent / 100);
        sb.set(u32, S.first_data_block, fdb);
        const log_bs: u32 = std.math.log2_int(u32, bs) - 10;
        sb.set(u32, S.log_block_size, log_bs);
        sb.set(u32, S.log_cluster_size, log_bs);
        sb.set(u32, S.blocks_per_group, bpg);
        sb.set(u32, S.clusters_per_group, bpg);
        sb.set(u32, S.inodes_per_group, ipg);
        sb.set(u32, S.wtime, p.time);
        sb.set(u16, S.max_mnt_count, 0xffff);
        sb.set(u16, S.magic_off, f.magic);
        sb.set(u16, S.state, f.state_valid);
        sb.set(u16, S.errors, 1);
        sb.set(u32, S.lastcheck, p.time);
        sb.set(u32, S.rev_level, 1);
        sb.set(u32, S.first_ino, 11);
        sb.set(u16, S.inode_size, p.inode_size);
        sb.set(u32, S.compat, compat);
        sb.set(u32, S.ro_compat, ro);
        @memcpy(sb.raw[S.uuid..][0..16], &p.uuid);
        @memcpy(sb.raw[S.volume_name..][0..p.label.len], p.label);
        sb.set(u16, S.reserved_gdt_blocks, @intCast(reserved));
        @memcpy(sb.raw[S.hash_seed..][0..16], &p.hash_seed);
        sb.raw[S.def_hash_version] = 1; // half MD4
        if (desc == 64) sb.set(u16, S.desc_size, 64);
        sb.set(u32, S.mkfs_time, p.time);
        if (p.inode_size > 128) {
            sb.set(u16, S.min_extra_isize, 32);
            sb.set(u16, S.want_extra_isize, 32);
        }
        // Names are hashed as signed characters whatever the CPU's own habit.
        sb.set(u32, S.flags, f.flag_signed_hash);
        if (ext4) sb.raw[S.log_groups_per_flex] = 4;
        if (ext4 and p.metadata_csum) sb.raw[S.checksum_type] = 1;

        const geo = f.Geometry.parse(&sb.raw) catch return error.TooSmall;
        // A last group too small for its own tables and a little data is left out.
        const last = geo.groups - 1;
        const meta = geo.groupMeta(last);
        const overhead = @as(u64, @intFromBool(meta.super != null)) + meta.desc_blocks + meta.reserved_blocks + 2 + geo.itable_blocks;
        const have = geo.groupEnd(last) - geo.groupFirst(last);
        if (have < overhead + 50) {
            if (last == 0) return error.TooSmall;
            blocks = geo.groupFirst(last);
            continue;
        }
        const table = try gpa.alloc(u8, @as(usize, geo.desc_blocks) * bs);
        @memset(table, 0);
        return .{ .gpa = gpa, .dev = d, .sb = sb, .geo = geo, .descs = table, .seed = sb.csumSeed() };
    }
}

const Maker = struct {
    gpa: Allocator,
    p: Params,
    fs: *reader.Fs,
    used: *Bitmap,
    /// Blocks an unwritten block bitmap is understood to cover.
    meta: *Bitmap,
    /// Groups that hold a table of another group.
    hosts: *Bitmap,
    hint: u64 = 0,
    next_ino: u32 = 12,

    fn run(m: *Maker, root: ?*Node) Error!Result {
        const geo = &m.fs.geo;
        try m.tables();
        if (geo.hasCompat(f.Compat.resize_inode)) try m.resizeInode();
        if (geo.hasCompat(f.Compat.has_journal)) try m.journal();
        var empty: Node = .{
            .mode = f.Mode.dir | m.p.root_mode,
            .uid = m.p.root_uid,
            .gid = m.p.root_gid,
            .mtime = .{ .sec = m.p.time },
        };
        const top = root orelse &empty;
        if (top.mode & f.Mode.fmt != f.Mode.dir) return error.BadNode;
        top.ino = Ino.root;
        try m.number(top);
        const own = for (top.children) |*c| {
            if (c.ino == 11) break true;
        } else false;
        if (!own) try m.lostFound();
        try m.write(top, Ino.root, true);
        return m.finish();
    }

    // ---- blocks ----

    fn take(m: *Maker, blk: u64, n: u64) Error!void {
        for (blk..blk + n) |b| if (try m.used.set(b)) return error.TooSmall;
    }

    fn allocate(m: *Maker) Error!u64 {
        const b = m.used.firstClear(m.hint, m.fs.geo.blocks_count) orelse return error.NoSpace;
        _ = try m.used.set(b);
        m.hint = b + 1;
        return b;
    }

    fn source(m: *Maker) edit.BlockSource {
        const T = struct {
            fn next(ptr: *anyopaque) edit.Error!u64 {
                const self: *Maker = @ptrCast(@alignCast(ptr));
                const b = self.used.firstClear(self.hint, self.fs.geo.blocks_count) orelse return error.NoSpace;
                _ = try self.used.set(b);
                self.hint = b + 1;
                return b;
            }
        };
        return .{ .ptr = m, .nextFn = T.next };
    }

    /// `n` free blocks in a row at or after `goal`.
    fn contiguous(m: *Maker, goal: u64, end: u64, n: u64) Error!u64 {
        var start = goal;
        while (m.used.firstClear(start, end)) |s| {
            const stop = m.used.firstSet(s, @min(end, s + n)) orelse @min(end, s + n);
            if (stop - s >= n) {
                try m.take(s, n);
                return s;
            }
            start = stop;
        }
        return error.TooSmall;
    }

    /// Place superblock copies, descriptors, bitmaps and inode tables.
    fn tables(m: *Maker) Error!void {
        const geo = &m.fs.geo;
        const zero = try m.fs.allocBlock();
        defer m.gpa.free(zero);
        @memset(zero, 0);
        if (geo.first_data_block != 0) {
            try m.fs.dev.write(0, zero[0..1024]);
        } else if (geo.block_size > 1024) try m.fs.writeBlock(0, zero);
        for (0..geo.first_data_block) |b| _ = try m.used.set(b);
        for (0..geo.groups) |g| {
            const x = geo.groupMeta(@intCast(g));
            if (x.super) |b| try m.take(b, 1);
            try m.take(x.desc_start, x.desc_blocks + x.reserved_blocks);
            for (x.desc_start + x.desc_blocks..x.desc_start + x.desc_blocks + x.reserved_blocks) |b| try m.fs.writeBlock(b, zero);
        }
        // With flex_bg the tables of 16 groups sit together in the first.
        const flex: u32 = if (geo.hasIncompat(f.Incompat.flex_bg)) 16 else 1;
        var g0: u32 = 0;
        while (g0 < geo.groups) : (g0 += flex) {
            const g1 = @min(g0 + flex, geo.groups);
            const end = if (flex == 1) geo.groupEnd(g0) else geo.blocks_count;
            for (0..3) |which| for (g0..g1) |gi| {
                const d = m.fs.desc(@intCast(gi));
                const len: u64 = if (which == 2) geo.itable_blocks else 1;
                const at = try m.contiguous(geo.groupFirst(g0), end, len);
                for (geo.groupOf(at)..geo.groupOf(at + len - 1) + 1) |host| if (host != gi) {
                    _ = try m.hosts.set(host);
                };
                switch (which) {
                    0 => d.setBlockBitmap(at),
                    1 => d.setInodeBitmap(at),
                    else => {
                        d.setInodeTable(at);
                        if (!m.p.zeroed) for (at..at + len) |b| try m.fs.writeBlock(b, zero);
                    },
                }
            };
        }
        for (0..geo.groups) |g| {
            var b = geo.groupFirst(@intCast(g));
            while (m.used.firstSet(b, geo.groupEnd(@intCast(g)))) |x| : (b = x + 1) _ = try m.meta.set(x);
        }
    }

    fn resizeInode(m: *Maker) Error!void {
        const geo = &m.fs.geo;
        const buf = try m.fs.allocBlock();
        defer m.gpa.free(buf);
        const dind = try m.allocate();
        inodes.resizeDind(geo, buf);
        try m.fs.writeBlock(dind, buf);
        for (0..geo.reserved_gdt) |i| {
            inodes.resizeLeaf(geo, @intCast(i), buf);
            try m.fs.writeBlock(geo.superBlock(0) + 1 + geo.desc_blocks + i, buf);
        }
        const raw = try m.gpa.alloc(u8, geo.inode_size);
        defer m.gpa.free(raw);
        const n = m.newInode(raw, Ino.resize, f.Mode.reg | 0o600, .{ .sec = m.p.time });
        n.set(u16, I.links, 1);
        wr(u32, n.blockArea(), 4 * 13, std.math.cast(u32, dind) orelse return error.TooSmall);
        const ptrs: u64 = geo.ptrsPerBlock();
        n.setSize((12 + ptrs + ptrs * ptrs) * geo.block_size);
        n.setSectors(geo, inodes.resizeBlocks(geo) * (geo.block_size / 512));
        try m.fs.writeInode(n);
    }

    fn journal(m: *Maker) Error!void {
        const geo = &m.fs.geo;
        const blocks = geo.blocks_count;
        const want: u32 = if (m.p.journal_blocks != 0) m.p.journal_blocks else if (blocks < 32768) 1024 else if (blocks < 256 * 1024) 4096 else if (blocks < 512 * 1024) 8192 else if (blocks < 4096 * 1024) 16384 else 32768;
        if (want < jnl.min_blocks or want > 10_240_000) return error.BadParameter;
        if (want > blocks / 2) return error.TooSmall;
        const buf = try m.fs.allocBlock();
        defer m.gpa.free(buf);
        @memset(buf, 0);
        var map: std.ArrayList(f.Extent) = .empty;
        defer map.deinit(m.gpa);
        for (0..want) |i| {
            const b = try m.allocate();
            // Old log blocks must not be mistaken for new ones.
            if (!m.p.zeroed) try m.fs.writeBlock(b, buf);
            try append(m.gpa, &map, @intCast(i), b);
        }
        jnl.formatSuper(buf, want, geo, &m.p.uuid);
        try m.fs.writeBlock(map.items[0].pblk, buf);
        const raw = try m.gpa.alloc(u8, geo.inode_size);
        defer m.gpa.free(raw);
        const n = m.newInode(raw, Ino.journal, f.Mode.reg | 0o600, .{ .sec = m.p.time });
        n.set(u16, I.links, 1);
        const tree = try edit.writeMap(m.fs, n, map.items, m.source());
        n.setSize(@as(u64, want) * geo.block_size);
        n.setSectors(geo, (want + tree) * (geo.block_size / 512));
        try m.fs.writeInode(n);
        // The superblock keeps a copy of where the journal is, in case the inode is lost.
        const sb = &m.fs.sb;
        sb.set(u32, S.journal_inum, Ino.journal);
        sb.raw[S.jnl_backup_type] = 1;
        @memcpy(sb.raw[S.jnl_blocks..][0..60], n.blockArea());
        sb.set(u32, S.jnl_blocks + 60, @truncate(n.size() >> 32));
        sb.set(u32, S.jnl_blocks + 64, @truncate(n.size()));
    }

    // ---- inodes ----

    fn newInode(m: *Maker, raw: []u8, ino: u32, mode: u16, mtime: Time) f.Inode {
        @memset(raw, 0);
        const n: f.Inode = .{ .ino = ino, .raw = raw };
        n.set(u16, I.mode, mode);
        if (raw.len > 128) n.set(u16, I.extra_isize, 32);
        const now: Time = .{ .sec = m.p.time };
        setTime(n, I.atime, I.atime_extra, mtime);
        setTime(n, I.mtime, I.mtime_extra, mtime);
        setTime(n, I.ctime, I.ctime_extra, now);
        if (raw.len > 128) setTime(n, I.crtime, I.crtime_extra, now);
        return n;
    }

    /// Give every node its inode number, parents before children and siblings by name, and
    /// count links.
    fn number(m: *Maker, dir: *Node) Error!void {
        dir.links = 2;
        var prev: []const u8 = "";
        for (dir.children) |*c| {
            if (c.name.len == 0 or c.name.len > f.max_name or std.mem.indexOfAny(u8, c.name, "/\x00") != null or
                std.mem.eql(u8, c.name, ".") or std.mem.eql(u8, c.name, "..") or !std.mem.lessThan(u8, prev, c.name))
                return error.BadNode;
            prev = c.name;
            if (dir.ino == Ino.root and std.mem.eql(u8, c.name, "lost+found")) {
                if (c.mode & f.Mode.fmt != f.Mode.dir) return error.BadNode;
                c.ino = 11;
            } else if (c.link_to == null) {
                if (m.next_ino > m.fs.geo.inodes_count) return error.NoInodes;
                c.ino = m.next_ino;
                m.next_ino += 1;
            }
            if (c.mode & f.Mode.fmt == f.Mode.dir) {
                if (c.link_to != null) return error.BadNode;
                dir.links += 1;
            } else if (c.link_to == null) c.links += 1;
        }
        for (dir.children) |*c| if (c.mode & f.Mode.fmt == f.Mode.dir) try m.number(c);
    }

    /// Resolve second names once everything has a number: a link's target may be numbered
    /// after the link itself.
    fn resolveLinks(dir: *Node) Error!void {
        for (dir.children) |*c| {
            if (c.link_to) |t| {
                if (t.ino == 0 or t.link_to != null) return error.BadNode;
                c.ino = t.ino;
                t.links += 1;
            }
            try resolveLinks(c);
        }
    }

    fn lostFound(m: *Maker) Error!void {
        const geo = &m.fs.geo;
        const raw = try m.gpa.alloc(u8, geo.inode_size);
        defer m.gpa.free(raw);
        const n = m.newInode(raw, 11, f.Mode.dir | 0o700, .{ .sec = m.p.time });
        n.set(u16, I.links, 2);
        // Room for a repair to file things without needing free space.
        try m.directory(n, Ino.root, &.{}, @max(2, 16384 / geo.block_size), 0);
        try m.fs.writeInode(n);
    }

    fn write(m: *Maker, node: *Node, parent: u32, top: bool) Error!void {
        const geo = &m.fs.geo;
        if (top) try resolveLinks(node);
        const raw = try m.gpa.alloc(u8, geo.inode_size);
        defer m.gpa.free(raw);
        const n = m.newInode(raw, node.ino, node.mode, node.mtime);
        n.setOwner(node.uid, node.gid);
        const xattr_blocks = try m.attributes(n, node.attrs);
        switch (node.mode & f.Mode.fmt) {
            f.Mode.dir => {
                var has_lf = false;
                var list: std.ArrayList(edit.DirEntry) = .empty;
                defer list.deinit(m.gpa);
                for (node.children) |*c| {
                    if (c.ino == 11) has_lf = true;
                    try list.append(m.gpa, .{ .ino = c.ino, .file_type = f.Mode.dirType(c.mode), .name = c.name });
                }
                if (top and !has_lf) {
                    try list.insert(m.gpa, 0, .{ .ino = 11, .file_type = 2, .name = "lost+found" });
                    node.links += 1;
                }
                n.set(u16, I.links, try m.dirLinks(node.links));
                try m.directory(n, parent, list.items, if (node.ino == 11) @max(2, 16384 / geo.block_size) else 1, xattr_blocks);
            },
            f.Mode.reg => {
                n.set(u16, I.links, std.math.cast(u16, node.links) orelse return error.BadNode);
                if (node.links > 65000) return error.BadNode;
                try m.file(n, node, xattr_blocks);
            },
            f.Mode.lnk => {
                n.set(u16, I.links, std.math.cast(u16, node.links) orelse return error.BadNode);
                try m.symlink(n, node.target, xattr_blocks);
            },
            f.Mode.chr, f.Mode.blk, f.Mode.fifo, f.Mode.sock => |kind| {
                n.set(u16, I.links, std.math.cast(u16, node.links) orelse return error.BadNode);
                if (kind == f.Mode.chr or kind == f.Mode.blk) {
                    const major, const minor = node.device;
                    if (major > 0xfff or minor > 0xfffff) return error.BadNode;
                    if (major < 256 and minor < 256 and major | minor != 0)
                        wr(u32, n.blockArea(), 0, major << 8 | minor)
                    else
                        wr(u32, n.blockArea(), 4, (minor & 0xff) | major << 8 | (minor & 0xfff00) << 12);
                }
                n.setSectors(geo, xattr_blocks * (geo.block_size / 512));
            },
            else => return error.BadNode,
        }
        try m.fs.writeInode(n);
        for (node.children) |*c| if (c.link_to == null) try m.write(c, node.ino, false);
    }

    fn dirLinks(m: *Maker, links: u32) Error!u16 {
        if (links <= 65000) return @intCast(links);
        return if (m.fs.geo.hasRo(f.RoCompat.dir_nlink)) 1 else error.BadNode;
    }

    fn directory(m: *Maker, n: f.Inode, parent: u32, entries: []const edit.DirEntry, min_blocks: usize, extra: u64) Error!void {
        const geo = &m.fs.geo;
        const built = try edit.buildDir(m.gpa, &m.fs.sb, geo, .{
            .ino = n.ino,
            .parent = parent,
            .seed = n.blockSeed(m.fs.seed),
            .index = if (min_blocks > 1) null else 1,
            .min_blocks = min_blocks,
        }, entries);
        defer m.gpa.free(built.data);
        if (built.indexed) n.set(u32, I.flags, n.flags() | f.InodeFlags.index);
        const count = built.data.len / geo.block_size;
        var map: std.ArrayList(f.Extent) = .empty;
        defer map.deinit(m.gpa);
        for (0..count) |i| {
            const b = try m.allocate();
            try m.fs.writeBlock(b, built.data[i * geo.block_size ..][0..geo.block_size]);
            try append(m.gpa, &map, @intCast(i), b);
        }
        const tree = try edit.writeMap(m.fs, n, map.items, m.source());
        n.setSize(built.data.len);
        n.setSectors(geo, (count + tree + extra) * (geo.block_size / 512));
    }

    fn file(m: *Maker, n: f.Inode, node: *const Node, extra: u64) Error!void {
        const geo = &m.fs.geo;
        const bs = geo.block_size;
        const limit: u64 = if (geo.hasIncompat(f.Incompat.extents)) 1 << 32 else geo.maxIndirect();
        const count = node.size / bs + @intFromBool(node.size % bs != 0);
        if (count > limit or (count > 0xffffffff / (bs / 512) and !geo.hasRo(f.RoCompat.huge_file))) return error.FileTooLarge;
        var map: std.ArrayList(f.Extent) = .empty;
        defer map.deinit(m.gpa);
        var stored: u64 = 0;
        if (node.content) |content| {
            const chunk_blocks = @max(1, 262144 / bs);
            const chunk = try m.gpa.alloc(u8, chunk_blocks * bs);
            defer m.gpa.free(chunk);
            var lblk: u64 = 0;
            while (lblk < count) {
                const some: usize = @intCast(@min(chunk_blocks, count - lblk));
                const have: usize = @intCast(@min(some * bs, node.size - lblk * bs));
                try content.readFn(content.ptr, lblk * bs, chunk[0..have]);
                @memset(chunk[have .. some * bs], 0);
                for (0..some) |i| {
                    const data = chunk[i * bs ..][0..bs];
                    // Zeros become holes, whether or not the source had them as holes.
                    if (bytes.isZero(data)) continue;
                    const b = try m.allocate();
                    try m.fs.writeBlock(b, data);
                    try append(m.gpa, &map, @intCast(lblk + i), b);
                    stored += 1;
                }
                lblk += some;
            }
        } else if (node.size != 0) return error.BadNode;
        const tree = try edit.writeMap(m.fs, n, map.items, m.source());
        n.setSize(node.size);
        n.setSectors(geo, (stored + tree + extra) * (bs / 512));
    }

    fn symlink(m: *Maker, n: f.Inode, target: []const u8, extra: u64) Error!void {
        const geo = &m.fs.geo;
        if (target.len == 0 or target.len >= geo.block_size or std.mem.indexOfScalar(u8, target, 0) != null) return error.BadNode;
        var blocks = extra;
        if (target.len < I.block_len) {
            @memcpy(n.blockArea()[0..target.len], target);
        } else {
            const buf = try m.fs.allocBlock();
            defer m.gpa.free(buf);
            @memset(buf, 0);
            @memcpy(buf[0..target.len], target);
            const b = try m.allocate();
            try m.fs.writeBlock(b, buf);
            blocks += 1 + try edit.writeMap(m.fs, n, &.{.{ .lblk = 0, .len = 1, .pblk = b }}, m.source());
        }
        n.setSize(target.len);
        n.setSectors(geo, blocks * (geo.block_size / 512));
    }

    /// Store attributes in the inode if they all fit there, else in a block of their own.
    /// Returns the blocks used.
    fn attributes(m: *Maker, n: f.Inode, attrs: []const Attr) Error!u64 {
        if (attrs.len == 0) return 0;
        const geo = &m.fs.geo;
        const sorted = try m.gpa.dupe(Attr, attrs);
        defer m.gpa.free(sorted);
        // The kernel searches attribute blocks assuming this order.
        std.mem.sortUnstable(Attr, sorted, {}, struct {
            fn less(_: void, a: Attr, b: Attr) bool {
                if (a.index != b.index) return a.index < b.index;
                if (a.name.len != b.name.len) return a.name.len < b.name.len;
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.less);
        var total: usize = 4;
        for (sorted) |a| {
            if (a.name.len > 255 or a.index == 0) return error.BadNode;
            total += 16 + pad(a.name.len) + pad(a.value.len);
        }
        if (n.raw.len > 160) {
            const area = n.raw[160..];
            if (total + 4 <= area.len) {
                wr(u32, area, 0, f.xattr_magic);
                putAttrs(area[4..], 0, sorted);
                return 0;
            }
        }
        if (total + 32 > geo.block_size) return error.AttrsTooLarge;
        const buf = try m.fs.allocBlock();
        defer m.gpa.free(buf);
        @memset(buf, 0);
        const b = try m.allocate();
        wr(u32, buf, 0, f.xattr_magic);
        wr(u32, buf, 4, 1);
        wr(u32, buf, 8, 1);
        putAttrs(buf, 32, sorted);
        wr(u32, buf, 12, xattr.blockHash(buf));
        if (geo.metadataCsum()) wr(u32, buf, 16, f.xattrBlockCsum(m.fs.seed, b, buf));
        try m.fs.writeBlock(b, buf);
        n.setFileAcl(b);
        return 1;
    }

    // ---- the end ----

    fn finish(m: *Maker) Error!Result {
        const geo = &m.fs.geo;
        const buf = try m.fs.allocBlock();
        defer m.gpa.free(buf);
        const dirs = try m.gpa.alloc(u32, geo.groups);
        defer m.gpa.free(dirs);
        @memset(dirs, 0);
        const last_ino = m.next_ino - 1;
        const raw = try m.gpa.alloc(u8, geo.inode_size);
        defer m.gpa.free(raw);
        dirs[0] = 1; // the root
        for (11..last_ino + 1) |i| if ((try m.fs.readInode(@intCast(i), raw)).isDir()) {
            dirs[geo.inodeGroup(@intCast(i))] += 1;
        };
        var free_blocks: u64 = 0;
        for (0..geo.groups) |gi| {
            const g: u32 = @intCast(gi);
            const d = m.fs.desc(g);
            const first = geo.groupFirst(g);
            const n = geo.groupEnd(g) - first;
            const in_use = m.used.count(first, first + n);
            d.setFreeBlocks(@intCast(n - in_use));
            free_blocks += n - in_use;
            const base = @as(u64, g) * geo.inodes_per_group;
            const used_inodes: u32 = @intCast(@min(geo.inodes_per_group, @max(last_ino, base) - base));
            d.setFreeInodes(geo.inodes_per_group - used_inodes);
            d.setUsedDirs(dirs[gi]);
            var flags: u16 = 0;
            if (geo.groupCsum()) {
                flags |= G.inode_zeroed;
                d.setItableUnused(geo.inodes_per_group - used_inodes);
                if (used_inodes == 0) flags |= G.inode_uninit;
                // The last group's bitmap needs its padding, so it is always written.
                // Nor can one that holds others' tables be left to the kernel to reconstruct.
                if (g + 1 < geo.groups and !m.hosts.get(g) and in_use == m.meta.count(first, first + n)) flags |= G.block_uninit;
            }
            d.setFlags(flags);
            m.used.exportBits(first, n, buf);
            check.setTail(buf, n);
            try m.fs.writeBlock(d.blockBitmap(), buf);
            if (geo.metadataCsum()) d.setBitmapCsum(.block, m.fs.seed, buf[0 .. geo.clusters_per_group / 8]);
            @memset(buf, 0);
            for (0..used_inodes) |i| buf[i / 8] |= @as(u8, 1) << @intCast(i % 8);
            check.setTail(buf, geo.inodes_per_group);
            try m.fs.writeBlock(d.inodeBitmap(), buf);
            if (geo.metadataCsum()) d.setBitmapCsum(.inode, m.fs.seed, buf[0 .. geo.inodes_per_group / 8]);
        }
        const free_inodes = geo.inodes_count - last_ino;
        m.fs.sb.setFreeBlocks(free_blocks);
        m.fs.sb.set(u32, S.free_inodes, free_inodes);
        try check.writeSupers(m.fs, true);
        try m.fs.dev.flush();
        return .{ .blocks = geo.blocks_count, .free_blocks = free_blocks, .inodes = geo.inodes_count, .free_inodes = free_inodes, .block_size = geo.block_size, .journal = geo.hasCompat(f.Compat.has_journal) };
    }
};

fn pad(n: usize) usize {
    return (n + 3) & ~@as(usize, 3);
}

/// Entries from `start` up, values from the end of `area` down.
fn putAttrs(area: []u8, start: usize, attrs: []const Attr) void {
    var at = start;
    var end = area.len;
    for (attrs) |a| {
        end -= pad(a.value.len);
        @memcpy(area[end..][0..a.value.len], a.value);
        area[at] = @intCast(a.name.len);
        area[at + 1] = a.index;
        wr(u16, area, at + 2, if (a.value.len == 0) 0 else @intCast(end));
        wr(u32, area, at + 8, @intCast(a.value.len));
        wr(u32, area, at + 12, xattr.entryHash(a.name, a.value, false));
        @memcpy(area[at + 16 ..][0..a.name.len], a.name);
        at += 16 + pad(a.name.len);
    }
}

fn append(gpa: Allocator, map: *std.ArrayList(f.Extent), lblk: u32, pblk: u64) error{OutOfMemory}!void {
    if (map.items.len > 0) {
        const p = &map.items[map.items.len - 1];
        if (p.end() == lblk and p.pblk + p.len == pblk and p.len < f.Extent.max_len) {
            p.len += 1;
            return;
        }
    }
    try map.append(gpa, .{ .lblk = lblk, .len = 1, .pblk = pblk });
}

/// Seconds go in 32 signed bits, with two more bits and the nanoseconds in the extra field.
/// Times that do not fit are clamped.
fn setTime(n: f.Inode, off: usize, extra: usize, t: Time) void {
    const large = n.raw.len > 128;
    const max: i64 = if (large) 0x37fffffff else 0x7fffffff;
    const sec = std.math.clamp(t.sec, -0x80000000, max);
    const low: i32 = @truncate(sec);
    n.set(u32, off, @bitCast(low));
    if (!large) return;
    const epoch: u32 = @intCast((sec - low) >> 32);
    n.set(u32, extra, (@min(t.nsec, 999_999_999) << 2) | epoch);
}
