//! What a SquashFS 4.0 image looks like: the superblock and the numbers in it. After the format
//! description in the Linux kernel, Documentation/filesystems/squashfs.rst, and the one of
//! squashfs-tools-ng, doc/format.adoc.

const std = @import("std");
const rd = @import("bytes.zig").rd;
const wr = @import("bytes.zig").wr;

pub const magic = 0x73717368;
pub const none = 0xffff_ffff_ffff_ffff;
pub const no_fragment = 0xffff_ffff;
pub const no_xattr = 0xffff_ffff;
/// Metadata comes in blocks of this many bytes, before they are compressed.
pub const meta_size = 8192;
/// Set in the size of a data block that is stored as it is.
pub const plain_block = 1 << 24;
pub const plain_meta = 1 << 15;
pub const max_name = 256;

pub const Compression = enum(u16) { gzip = 1, lzma = 2, lzo = 3, xz = 4, lz4 = 5, zstd = 6, _ };

pub const Flags = struct {
    pub const plain_inodes = 0x0001;
    pub const plain_data = 0x0002;
    pub const plain_fragments = 0x0008;
    pub const no_fragments = 0x0010;
    pub const always_fragments = 0x0020;
    pub const duplicates = 0x0040;
    pub const exportable = 0x0080;
    pub const plain_xattrs = 0x0100;
    pub const no_xattrs = 0x0200;
    pub const options = 0x0400;
    pub const plain_ids = 0x0800;
};

pub const Kind = enum(u4) {
    directory = 1,
    file,
    symlink,
    block_device,
    char_device,
    fifo,
    socket,

    /// The type bits of a mode, as stat has them.
    pub fn bits(k: Kind) u16 {
        return switch (k) {
            .directory => 0o040000,
            .file => 0o100000,
            .symlink => 0o120000,
            .block_device => 0o060000,
            .char_device => 0o020000,
            .fifo => 0o010000,
            .socket => 0o140000,
        };
    }
};

pub const Super = struct {
    pub const len = 96;

    inodes: u32,
    time: u32,
    block_size: u32,
    fragments: u32,
    compression: Compression,
    flags: u16,
    ids: u16,
    root: u64,
    used: u64,
    id_table: u64,
    xattr_table: u64,
    inode_table: u64,
    dir_table: u64,
    fragment_table: u64,
    export_table: u64,

    /// Null if it is none, or if its tables cannot be where it says.
    pub fn parse(b: *const [len]u8, dev_size: u64) ?Super {
        if (rd(u32, b, 0) != magic or rd(u16, b, 28) != 4 or rd(u16, b, 30) != 0) return null;
        const block_log = rd(u16, b, 22);
        if (block_log < 12 or block_log > 20) return null;
        const s: Super = .{
            .inodes = rd(u32, b, 4),
            .time = rd(u32, b, 8),
            .block_size = rd(u32, b, 12),
            .fragments = rd(u32, b, 16),
            .compression = @enumFromInt(rd(u16, b, 20)),
            .flags = rd(u16, b, 24),
            .ids = rd(u16, b, 26),
            .root = rd(u64, b, 32),
            .used = rd(u64, b, 40),
            .id_table = rd(u64, b, 48),
            .xattr_table = rd(u64, b, 56),
            .inode_table = rd(u64, b, 64),
            .dir_table = rd(u64, b, 72),
            .fragment_table = rd(u64, b, 80),
            .export_table = rd(u64, b, 88),
        };
        if (s.block_size != @as(u32, 1) << @intCast(block_log)) return null;
        if (s.used > dev_size or s.ids == 0) return null;
        if (s.inode_table < len or s.dir_table <= s.inode_table) return null;
        for ([_]struct { at: u64, bytes: u64 }{
            .{ .at = s.id_table, .bytes = pointers(s.ids, 4) },
            .{ .at = s.fragment_table, .bytes = pointers(s.fragments, 16) },
            .{ .at = s.export_table, .bytes = pointers(s.inodes, 8) },
            .{ .at = s.xattr_table, .bytes = 16 },
        }) |t| {
            if (t.at == none) continue;
            // At the same place if there are no listings, and nothing in the table.
            if (t.at < s.dir_table or t.at > s.used or t.bytes > s.used - t.at) return null;
        }
        if (s.id_table == none or s.fragments != 0 and s.fragment_table == none) return null;
        return s;
    }

    pub fn write(s: *const Super, b: *[len]u8) void {
        wr(u32, b, 0, magic);
        wr(u32, b, 4, s.inodes);
        wr(u32, b, 8, s.time);
        wr(u32, b, 12, s.block_size);
        wr(u32, b, 16, s.fragments);
        wr(u16, b, 20, @intFromEnum(s.compression));
        wr(u16, b, 22, @ctz(s.block_size));
        wr(u16, b, 24, s.flags);
        wr(u16, b, 26, s.ids);
        wr(u16, b, 28, 4);
        wr(u16, b, 30, 0);
        for ([_]u64{ s.root, s.used, s.id_table, s.xattr_table, s.inode_table, s.dir_table, s.fragment_table, s.export_table }, 0..) |x, i|
            wr(u64, b, 32 + i * 8, x);
    }

    /// Where the listings of directories end at the latest.
    pub fn dirEnd(s: *const Super) u64 {
        return @min(s.id_table, @min(s.fragment_table, s.export_table));
    }
};

/// Bytes of pointers to the blocks of a table with `n` entries of `size` bytes.
pub fn pointers(n: u64, size: u64) u64 {
    return (n * size + meta_size - 1) / meta_size * 8;
}

/// A step of a path: anything but what leads somewhere else.
pub fn safeName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    return std.mem.indexOfAny(u8, name, "/\x00") == null;
}
