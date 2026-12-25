//! Reading ext2 and ext4 filesystems: enough for a boot loader to find a file by its path, read it, and
//! learn where on the disk its blocks are. Read-only, no allocation, no journal replay (Zigix writes none).
//! What the disk says is not trusted: every number is bounded, every walk ends.

const std = @import("std");

pub const Error = error{
    /// Not a filesystem this reads.
    Unsupported,
    Damaged,
    NotFound,
    ReadFailed,
};

pub const Disk = struct {
    ctx: *anyopaque,
    /// All of `buf`, from `offset` bytes into the filesystem.
    read: *const fn (ctx: *anyopaque, offset: u64, buf: []u8) bool,
};

const max_block = 4096;
/// Names looked at in one directory, and blocks of it.
const max_dir_blocks = 4096;
const root_inode = 2;

// Incompatible features that do not matter here, or are handled.
const filetype = 0x2;
const recover = 0x4;
const extents = 0x40;
const has_64bit = 0x80;
const flex_bg = 0x200;
const csum_seed = 0x2000;

pub const Inode = struct {
    mode: u16,
    size: u64,
    has_extents: bool,
    map: [60]u8,

    pub fn isDir(n: Inode) bool {
        return n.mode & 0xf000 == 0x4000;
    }
    pub fn isFile(n: Inode) bool {
        return n.mode & 0xf000 == 0x8000;
    }
};

fn le(comptime T: type, bytes: []const u8, at: usize) T {
    return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
}

pub const Volume = struct {
    disk: Disk,
    block_size: u32,
    blocks: u64,
    inodes: u32,
    inodes_per_group: u32,
    inode_size: u32,
    desc_size: u32,
    first_data_block: u32,
    /// Whoever used the filesystem last found damage in it (EXT2_ERROR_FS); e2fsck takes the mark away.
    errors: bool,

    pub fn open(disk: Disk) Error!Volume {
        var sb: [1024]u8 = undefined;
        if (!disk.read(disk.ctx, 1024, &sb)) return error.ReadFailed;
        if (le(u16, &sb, 56) != 0xef53) return error.Unsupported;
        const log = le(u32, &sb, 24);
        if (log > 2) return error.Unsupported;
        const old = le(u32, &sb, 76) == 0;
        const incompat = if (old) 0 else le(u32, &sb, 96);
        if (incompat & ~@as(u32, filetype | recover | extents | has_64bit | flex_bg | csum_seed) != 0) return error.Unsupported;
        const wide = incompat & has_64bit != 0;
        const v: Volume = .{
            .disk = disk,
            .block_size = @as(u32, 1024) << @intCast(log),
            .blocks = le(u32, &sb, 4) | if (wide) @as(u64, le(u32, &sb, 336)) << 32 else 0,
            .inodes = le(u32, &sb, 0),
            .inodes_per_group = le(u32, &sb, 40),
            .inode_size = if (old) 128 else le(u16, &sb, 88),
            .desc_size = if (wide) le(u16, &sb, 254) else 32,
            .first_data_block = le(u32, &sb, 20),
            .errors = le(u16, &sb, 58) & 2 != 0,
        };
        if (v.inodes_per_group == 0 or v.blocks == 0 or v.blocks > 1 << 48 or v.first_data_block > 1) return error.Damaged;
        if (v.inode_size < 128 or v.inode_size > v.block_size or !std.math.isPowerOfTwo(v.inode_size)) return error.Damaged;
        if (v.desc_size < 32 or v.desc_size > 1024 or !std.math.isPowerOfTwo(v.desc_size)) return error.Damaged;
        return v;
    }

    fn readAt(v: Volume, block: u64, offset: u64, buf: []u8) Error!void {
        if (block == 0 or block >= v.blocks) return error.Damaged;
        if (!v.disk.read(v.disk.ctx, block * v.block_size + offset, buf)) return error.ReadFailed;
    }

    pub fn inode(v: Volume, number: u32) Error!Inode {
        if (number == 0 or number > v.inodes) return error.Damaged;
        const group = (number - 1) / v.inodes_per_group;
        const index = (number - 1) % v.inodes_per_group;
        const at = @as(u64, group) * v.desc_size;
        var desc: [64]u8 = @splat(0);
        try v.readAt(v.first_data_block + 1 + at / v.block_size, at % v.block_size, desc[0..@min(64, v.desc_size)]);
        const table = le(u32, &desc, 8) | if (v.desc_size >= 64) @as(u64, le(u32, &desc, 40)) << 32 else 0;
        const byte = @as(u64, index) * v.inode_size;
        var raw: [128]u8 = undefined;
        try v.readAt(std.math.add(u64, table, byte / v.block_size) catch return error.Damaged, byte % v.block_size, &raw);
        const flags = le(u32, &raw, 32);
        const mode = le(u16, &raw, 0);
        // Inline data, encryption, verity.
        if (flags & 0x10000000 != 0 or flags & 0x800 != 0) return error.Unsupported;
        return .{
            .mode = mode,
            .size = le(u32, &raw, 4) | if (mode & 0xf000 == 0x8000) @as(u64, le(u32, &raw, 108)) << 32 else 0,
            .has_extents = flags & 0x80000 != 0,
            .map = raw[40..100].*,
        };
    }

    /// The block of the disk that holds block `n` of the file, or null for a hole.
    pub fn blockOf(v: Volume, i: Inode, n: u64) Error!?u64 {
        if (n > std.math.maxInt(u32)) return error.Damaged;
        return if (i.has_extents) v.byExtent(i, @intCast(n)) else v.byPointer(i, n);
    }

    fn byExtent(v: Volume, i: Inode, n: u32) Error!?u64 {
        var node: [max_block]u8 = undefined;
        @memcpy(node[0..60], &i.map);
        var len: usize = 60;
        var depth_above: u16 = 6;
        while (true) {
            if (le(u16, &node, 0) != 0xf30a) return error.Damaged;
            const entries = le(u16, &node, 2);
            const depth = le(u16, &node, 6);
            if (depth >= depth_above or 12 + @as(usize, entries) * 12 > len) return error.Damaged;
            // The last entry that starts at or before n.
            var found: ?usize = null;
            for (0..entries) |e| {
                if (le(u32, &node, 12 + e * 12) > n) break;
                found = 12 + e * 12;
            }
            const at = found orelse return null;
            if (depth == 0) {
                const raw = le(u16, &node, at + 4);
                // Over 32768: reserved but never written, which reads as zeroes.
                const written = raw <= 32768;
                const count: u32 = if (written) raw else raw - 32768;
                const into = n - le(u32, &node, at);
                if (into >= count or !written) return null;
                const b = (@as(u64, le(u16, &node, at + 6)) << 32 | le(u32, &node, at + 8)) + into;
                return if (b == 0 or b >= v.blocks) error.Damaged else b;
            }
            const child = @as(u64, le(u16, &node, at + 8)) << 32 | le(u32, &node, at + 4);
            depth_above = depth;
            try v.readAt(child, 0, node[0..v.block_size]);
            len = v.block_size;
        }
    }

    fn byPointer(v: Volume, i: Inode, n: u64) Error!?u64 {
        const per: u64 = v.block_size / 4;
        if (n < 12) return v.pointer(le(u32, &i.map, @intCast(n * 4)));
        var left = n - 12;
        var span = per;
        for (12..15) |slot| {
            if (left < span) {
                var at = try v.pointer(le(u32, &i.map, slot * 4)) orelse return null;
                while (span > 1) {
                    span /= per;
                    var raw: [4]u8 = undefined;
                    try v.readAt(at, left / span * 4, &raw);
                    at = try v.pointer(le(u32, &raw, 0)) orelse return null;
                    left %= span;
                }
                return at;
            }
            left -= span;
            span *= per;
        }
        return error.Damaged;
    }

    fn pointer(v: Volume, p: u32) Error!?u64 {
        if (p == 0) return null;
        return if (p >= v.blocks) error.Damaged else p;
    }

    /// Fill `buf` from `offset` of the file. All of it must be inside the file.
    pub fn read(v: Volume, i: Inode, offset: u64, buf: []u8) Error!void {
        if (offset > i.size or buf.len > i.size - offset) return error.Damaged;
        var done: usize = 0;
        while (done < buf.len) {
            const at = offset + done;
            const n = at / v.block_size;
            const into = at % v.block_size;
            const first = try v.blockOf(i, n);
            var len: u64 = @min(v.block_size - into, buf.len - done);
            const b = first orelse {
                @memset(buf[done..][0..@intCast(len)], 0);
                done += @intCast(len);
                continue;
            };
            // Neighbouring blocks in one go: firmware is slow at small reads.
            var more: u64 = 1;
            while (len < buf.len - done and more < 256) : (more += 1) {
                if (try v.blockOf(i, n + more) != b + more) break;
                len += @min(v.block_size, buf.len - done - len);
            }
            try v.readAt(b, into, buf[done..][0..@intCast(len)]);
            done += @intCast(len);
        }
    }

    /// The inode at `path`, relative to the root. Links are not followed.
    pub fn find(v: Volume, path: []const u8) Error!Inode {
        var at = try v.inode(root_inode);
        var it = std.mem.tokenizeScalar(u8, path, '/');
        var parts: usize = 0;
        while (it.next()) |name| : (parts += 1) {
            if (parts > 32 or !at.isDir()) return error.NotFound;
            at = try v.inode(try v.entry(at, name));
        }
        return at;
    }

    fn entry(v: Volume, dir: Inode, name: []const u8) Error!u32 {
        var block: [max_block]u8 = undefined;
        const blocks = dir.size / v.block_size;
        if (blocks > max_dir_blocks) return error.Unsupported;
        // An indexed directory's inner blocks look like one empty entry, so a plain walk sees all names.
        for (0..@intCast(blocks)) |n| {
            const b = block[0..v.block_size];
            try v.read(dir, n * v.block_size, b);
            var at: usize = 0;
            while (at + 8 <= b.len) {
                const len = le(u16, b, at + 4);
                if (len < 8 or len % 4 != 0 or at + len > b.len) return error.Damaged;
                const number = le(u32, b, at);
                const name_len = b[at + 6];
                if (@as(usize, name_len) + 8 > len) return error.Damaged;
                if (number != 0 and std.mem.eql(u8, b[at + 8 ..][0..name_len], name)) return number;
                at += len;
            }
        }
        return error.NotFound;
    }

    /// Where on the disk the whole file is, if it is in one piece and all of it was written.
    pub fn whole(v: Volume, i: Inode) Error!u64 {
        const first = try v.blockOf(i, 0) orelse return error.Damaged;
        for (1..@intCast((i.size + v.block_size - 1) / v.block_size)) |n|
            if (try v.blockOf(i, n) != first + n) return error.Damaged;
        return first * v.block_size;
    }
};
