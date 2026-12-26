//! SquashFS 4.0: reading. `Builder` makes images.

const std = @import("std");
const device = @import("device.zig");
const names = @import("names.zig");
const f = @import("squashfs_format.zig");
const codec = @import("codec.zig");
const rd = @import("bytes.zig").rd;
const Allocator = std.mem.Allocator;

pub const Super = f.Super;
pub const Kind = f.Kind;
pub const Compression = f.Compression;
pub const check = @import("squashfs_check.zig").check;
pub const Builder = @import("squashfs_write.zig").Builder;
pub const write = @import("squashfs_write.zig");
pub const empty_dirs = false;
pub const max_depth = 1024;

pub const Error = device.Error || Allocator.Error || error{
    /// Not SquashFS 4.0, or one that is cut short.
    NotSquashfs,
    /// LZMA, LZO and LZ4.
    UnsupportedCompression,
    Corrupt,
    NotFound,
    BadName,
    NameTooLong,
    IsDirectory,
    NotDirectory,
    /// The node has no target, or no contents.
    WrongKind,
    ReadOnlyVolume,
};

pub const Options = struct {
    write: bool = false,
    now: i64 = 0,
    unordered: bool = false,
};

/// A place in the metadata. `end` is where its table ends on the disk.
pub const Cursor = struct { at: u64, off: u32, end: u64 };

pub const Dir = struct {
    /// Where its inode is, which no other directory shares.
    ref: u64,
    block: u32,
    off: u16,
    len: u32,

    pub fn id(d: *const Dir) u64 {
        return d.ref;
    }
};

pub const Time = struct {
    seconds: u32,

    pub fn toUnix(t: Time) ?i64 {
        return t.seconds;
    }
};

pub const Node = struct {
    kind: Kind,
    ref: u64,
    /// Permissions, without the type.
    mode: u16,
    uid: u32,
    gid: u32,
    mtime: u32,
    number: u32,
    links: u32,
    /// Of a file or the target of a symbolic link; 0 for the others.
    size: u64 = 0,
    /// Of a device, as Linux packs it: the minor number's low 8 bits, 12 bits of the major, the
    /// rest of the minor.
    rdev: u32 = 0,
    xattr: u32 = f.no_xattr,
    dir: Dir = undefined,
    /// The number of the directory it is in, and how many index entries follow the inode.
    parent: u32 = 0,
    indexes: u16 = 0,
    start: u64 = 0,
    fragment: u32 = f.no_fragment,
    fragment_off: u32 = 0,
    /// Behind the fixed part of the inode: the sizes of the blocks, or the target.
    tail: Cursor,
    name_buf: [f.max_name]u8 = undefined,
    name_len: u16 = 0,
    // Where the last read ended: the block with number `index` is at `at`, and its size is what
    // `list` leads to.
    index: u64 = 0,
    at: u64 = 0,
    list: Cursor,

    pub fn name(n: *const Node) []const u8 {
        return n.name_buf[0..n.name_len];
    }
    pub fn isDir(n: *const Node) bool {
        return n.kind == .directory;
    }
    pub fn asDir(n: *const Node) Error!Dir {
        return if (n.isDir()) n.dir else error.NotDirectory;
    }
    pub fn modified(n: *const Node) Time {
        return .{ .seconds = n.mtime };
    }
};

const Meta = struct {
    at: u64,
    next: u64,
    len: u32,
    used: u64,
    data: [f.meta_size]u8,
};

const Block = struct {
    at: u64 = 0,
    size: u32 = 0,
    data: []u8,
    len: usize = 0,
};

pub const Volume = struct {
    gpa: Allocator,
    dev: device.Device,
    super: Super,
    ids: []u32,
    unpacker: codec.Unpacker,
    metas: [16]?*Meta = @splat(null),
    tick: u64 = 0,
    block: Block,
    fragment: Block,
    /// A block as it is on the disk, of data or of metadata.
    raw: []u8,
    was_dirty: bool = false,

    pub fn open(gpa: Allocator, dev: device.Device, options: Options) Error!Volume {
        if (options.write) return error.ReadOnlyVolume;
        var b: [Super.len]u8 = undefined;
        if (dev.size < b.len) return error.NotSquashfs;
        try dev.read(0, &b);
        const super = Super.parse(&b, dev.size) orelse return error.NotSquashfs;
        const bs = super.block_size;
        const raw = try gpa.alloc(u8, @max(bs, f.meta_size));
        errdefer gpa.free(raw);
        const block = try gpa.alloc(u8, bs);
        errdefer gpa.free(block);
        const fragment = try gpa.alloc(u8, bs);
        errdefer gpa.free(fragment);
        const ids = try gpa.alloc(u32, super.ids);
        errdefer gpa.free(ids);
        var v: Volume = .{
            .gpa = gpa,
            .dev = dev,
            .super = super,
            .ids = ids,
            .unpacker = try .init(gpa, super.compression),
            .block = .{ .data = block },
            .fragment = .{ .data = fragment },
            .raw = raw,
        };
        errdefer v.unpacker.deinit(gpa);
        errdefer for (v.metas) |m| if (m) |x| gpa.destroy(x);
        for (ids, 0..) |*id, i| {
            var four: [4]u8 = undefined;
            try v.entry(super.id_table, i, &four);
            id.* = std.mem.readInt(u32, &four, .little);
        }
        const top = try v.inode(super.root);
        if (!top.isDir()) return error.Corrupt;
        return v;
    }

    pub fn close(v: *Volume) Error!void {
        v.deinit();
    }

    pub fn deinit(v: *Volume) void {
        for (v.metas) |m| if (m) |x| v.gpa.destroy(x);
        v.unpacker.deinit(v.gpa);
        v.gpa.free(v.raw);
        v.gpa.free(v.block.data);
        v.gpa.free(v.fragment.data);
        v.gpa.free(v.ids);
        v.* = undefined;
    }

    pub fn info(v: *const Volume, out: *std.Io.Writer) std.Io.Writer.Error!void {
        const s = &v.super;
        try out.print("type: squashfs\nsize: {d}\nblock: {d}\ncompression: {s}\nmade: {d}\ninodes: {d}\n", .{
            s.used, s.block_size, @tagName(s.compression), s.time, s.inodes,
        });
    }

    // --- metadata

    /// Good until the next call.
    fn meta(v: *Volume, at: u64, end: u64) Error!*Meta {
        // A slot whose block could not be read is at 0.
        if (at < Super.len or at > end or end - at < 2) return error.Corrupt;
        v.tick += 1;
        var oldest: *?*Meta = &v.metas[0];
        for (&v.metas) |*slot| {
            const m = slot.* orelse {
                oldest = slot;
                break;
            };
            if (m.at == at) {
                if (m.next > end) return error.Corrupt;
                m.used = v.tick;
                return m;
            }
            if (m.used < oldest.*.?.used) oldest = slot;
        }
        var head: [2]u8 = undefined;
        try v.dev.read(at, &head);
        const h = std.mem.readInt(u16, &head, .little);
        const size: u32 = h & (f.plain_meta - 1);
        if (size == 0 or size > f.meta_size or size > end - at - 2) return error.Corrupt;
        if (oldest.* == null) oldest.* = try v.gpa.create(Meta);
        const m = oldest.*.?;
        // Not the block it was, should this fail.
        m.* = .{ .at = 0, .next = 0, .len = 0, .used = 0, .data = undefined };
        if (h & f.plain_meta != 0) {
            try v.dev.read(at + 2, m.data[0..size]);
            m.len = size;
        } else {
            try v.dev.read(at + 2, v.raw[0..size]);
            m.len = @intCast(try v.unpacker.unpack(v.raw[0..size], &m.data));
            if (m.len == 0) return error.Corrupt;
        }
        m.at = at;
        m.next = at + 2 + size;
        m.used = v.tick;
        return m;
    }

    /// Fill `buf` and go on behind it.
    pub fn take(v: *Volume, c: *Cursor, buf: []u8) Error!void {
        var done: usize = 0;
        while (done < buf.len) {
            const m = try v.meta(c.at, c.end);
            if (c.off > m.len) return error.Corrupt;
            const n = @min(buf.len - done, m.len - c.off);
            @memcpy(buf[done..][0..n], m.data[c.off..][0..n]);
            done += n;
            c.off += @intCast(n);
            if (c.off == m.len) {
                c.at = m.next;
                c.off = 0;
            }
        }
    }

    fn cursor(start: u64, ref: u64, end: u64) Error!Cursor {
        const off: u32 = @intCast(ref & 0xffff);
        if (off >= f.meta_size) return error.Corrupt;
        return .{ .at = std.math.add(u64, start, ref >> 16) catch return error.Corrupt, .off = off, .end = end };
    }

    /// Entry `i` of a table whose blocks are found by a list of pointers at `table`.
    pub fn entry(v: *Volume, table: u64, i: u64, buf: []u8) Error!void {
        const off = i * buf.len;
        var p: [8]u8 = undefined;
        try v.dev.read(table + off / f.meta_size * 8, &p);
        var c: Cursor = .{ .at = std.mem.readInt(u64, &p, .little), .off = @intCast(off % f.meta_size), .end = table };
        return v.take(&c, buf);
    }

    pub fn inode(v: *Volume, ref: u64) Error!Node {
        const s = &v.super;
        var c = try cursor(s.inode_table, ref, s.dir_table);
        var h: [16]u8 = undefined;
        try v.take(&c, &h);
        const t = rd(u16, &h, 0);
        if (t < 1 or t > 14) return error.Corrupt;
        const long = t > 7;
        const uid = rd(u16, &h, 4);
        const gid = rd(u16, &h, 6);
        if (uid >= v.ids.len or gid >= v.ids.len) return error.Corrupt;
        var n: Node = .{
            .kind = @enumFromInt(if (long) t - 7 else t),
            .ref = ref,
            .mode = rd(u16, &h, 2) & 0o7777,
            .uid = v.ids[uid],
            .gid = v.ids[gid],
            .mtime = rd(u32, &h, 8),
            .number = rd(u32, &h, 12),
            .links = 1,
            .tail = undefined,
            .list = undefined,
        };
        var b: [40]u8 = undefined;
        switch (n.kind) {
            .directory => {
                const len: usize = if (long) 24 else 16;
                try v.take(&c, b[0..len]);
                n.links = rd(u32, &b, if (long) 0 else 4);
                const size: u32 = if (long) rd(u32, &b, 4) else rd(u16, &b, 8);
                n.dir = .{
                    .ref = ref,
                    .block = rd(u32, &b, if (long) 8 else 0),
                    .off = rd(u16, &b, if (long) 18 else 10),
                    // "." and ".." count for three bytes, and are not there.
                    .len = size -| 3,
                };
                n.parent = rd(u32, &b, 12);
                if (long) {
                    n.indexes = rd(u16, &b, 16);
                    n.xattr = rd(u32, &b, 20);
                }
            },
            .file => {
                const len: usize = if (long) 40 else 16;
                try v.take(&c, b[0..len]);
                if (long) {
                    n.start = rd(u64, &b, 0);
                    n.size = rd(u64, &b, 8);
                    n.links = rd(u32, &b, 24);
                    n.fragment = rd(u32, &b, 28);
                    n.fragment_off = rd(u32, &b, 32);
                    n.xattr = rd(u32, &b, 36);
                } else {
                    n.start = rd(u32, &b, 0);
                    n.fragment = rd(u32, &b, 4);
                    n.fragment_off = rd(u32, &b, 8);
                    n.size = rd(u32, &b, 12);
                }
                n.at = n.start;
            },
            .symlink => {
                try v.take(&c, b[0..8]);
                n.links = rd(u32, &b, 0);
                n.size = rd(u32, &b, 4);
                if (n.size == 0 or n.size > 65535) return error.Corrupt;
                if (long) {
                    var end = c;
                    try v.skip(&end, n.size);
                    try v.take(&end, b[0..4]);
                    n.xattr = rd(u32, &b, 0);
                }
            },
            .block_device, .char_device => {
                try v.take(&c, b[0..if (long) 12 else 8]);
                n.links = rd(u32, &b, 0);
                n.rdev = rd(u32, &b, 4);
                if (long) n.xattr = rd(u32, &b, 8);
            },
            .fifo, .socket => {
                try v.take(&c, b[0..if (long) 8 else 4]);
                n.links = rd(u32, &b, 0);
                if (long) n.xattr = rd(u32, &b, 4);
            },
        }
        n.tail = c;
        n.list = c;
        return n;
    }

    fn skip(v: *Volume, c: *Cursor, len: u64) Error!void {
        var some: [256]u8 = undefined;
        var left = len;
        while (left != 0) {
            const k: usize = @intCast(@min(left, some.len));
            try v.take(c, some[0..k]);
            left -= k;
        }
    }

    /// Where the inode after this one is.
    pub fn behind(v: *Volume, n: *const Node) Error!Cursor {
        var c = n.tail;
        switch (n.kind) {
            .file => {
                const bs = v.super.block_size;
                const blocks = n.size / bs + @intFromBool(n.fragment == f.no_fragment and n.size % bs != 0);
                try v.skip(&c, blocks * 4);
            },
            .symlink => {
                var h: [2]u8 = undefined;
                var at: Cursor = try cursor(v.super.inode_table, n.ref, v.super.dir_table);
                try v.take(&at, &h);
                try v.skip(&c, n.size + @as(u64, if (rd(u16, &h, 0) > 7) 4 else 0));
            },
            .directory => for (0..n.indexes) |_| {
                var h: [12]u8 = undefined;
                try v.take(&c, &h);
                const len = @as(u64, rd(u32, &h, 8)) + 1;
                if (len > f.max_name) return error.Corrupt;
                try v.skip(&c, len);
            },
            else => {},
        }
        return c;
    }

    /// At least as many bytes as all listings have together.
    pub fn dirBytes(v: *Volume) Error!u64 {
        const s = &v.super;
        var sum: u64 = 0;
        var at = s.dir_table;
        while (at < s.dirEnd()) {
            const m = v.meta(at, s.dirEnd()) catch |e| switch (e) {
                // Another table may begin here.
                error.Corrupt => break,
                else => return e,
            };
            sum += m.len;
            at = m.next;
        }
        return sum;
    }

    // --- directories

    pub fn root(v: *Volume) Dir {
        // `open` has seen that it is one.
        const n = v.inode(v.super.root) catch return .{ .ref = v.super.root, .block = 0, .off = 0, .len = 0 };
        return n.dir;
    }

    pub const Iterator = struct {
        v: *Volume,
        left: u32,
        c: Cursor,
        /// Entries that share the header read last.
        shared: u32 = 0,
        block: u32 = 0,
        number: u32 = 0,

        fn bytes(it: *Iterator, buf: []u8) Error!void {
            if (buf.len > it.left) return error.Corrupt;
            try it.v.take(&it.c, buf);
            it.left -= @intCast(buf.len);
        }

        pub const Entry = struct {
            ref: u64,
            number: u32,
            kind: Kind,
            buf: [f.max_name]u8,
            len: u16,

            pub fn name(e: *const Entry) []const u8 {
                return e.buf[0..e.len];
            }
        };

        /// What the directory itself says.
        pub fn entry(it: *Iterator) Error!?Entry {
            if (it.shared == 0) {
                if (it.left == 0) return null;
                var h: [12]u8 = undefined;
                try it.bytes(&h);
                it.shared = std.math.add(u32, rd(u32, &h, 0), 1) catch return error.Corrupt;
                if (it.shared > 256) return error.Corrupt;
                it.block = rd(u32, &h, 4);
                it.number = rd(u32, &h, 8);
            }
            it.shared -= 1;
            var e: [8]u8 = undefined;
            try it.bytes(&e);
            const len = @as(u32, rd(u16, &e, 6)) + 1;
            if (len > f.max_name) return error.Corrupt;
            const kind = rd(u16, &e, 4);
            if (kind < 1 or kind > 7) return error.Corrupt;
            const off: i16 = @bitCast(rd(u16, &e, 2));
            var x: Entry = .{
                .ref = @as(u64, it.block) << 16 | rd(u16, &e, 0),
                .number = it.number +% @as(u32, @bitCast(@as(i32, off))),
                .kind = @enumFromInt(kind),
                .buf = undefined,
                .len = @intCast(len),
            };
            try it.bytes(x.buf[0..len]);
            if (!f.safeName(x.name())) return error.Corrupt;
            return x;
        }

        pub fn next(it: *Iterator) Error!?Node {
            const e = try it.entry() orelse return null;
            var n = try it.v.inode(e.ref);
            if (n.kind != e.kind or n.number != e.number) return error.Corrupt;
            n.name_buf = e.buf;
            n.name_len = e.len;
            return n;
        }
    };

    pub fn iterate(v: *Volume, d: Dir) Iterator {
        const s = &v.super;
        return .{ .v = v, .left = d.len, .c = .{ .at = s.dir_table + d.block, .off = d.off, .end = s.dirEnd() } };
    }

    pub fn find(v: *Volume, d: Dir, name: []const u8) Error!?Node {
        if (name.len > f.max_name) return error.NameTooLong;
        if (!f.safeName(name)) return error.BadName;
        var it = v.iterate(d);
        while (try it.next()) |n| if (std.mem.eql(u8, n.name(), name)) return n;
        return null;
    }

    /// The directory at a path; "" and "/" are the root. Symbolic links are not followed.
    pub fn openDir(v: *Volume, path: []const u8) Error!Dir {
        var d = v.root();
        var it = std.mem.tokenizeScalar(u8, path, '/');
        while (it.next()) |step| {
            const n = try v.find(d, step) orelse return error.NotFound;
            d = try n.asDir();
        }
        return d;
    }

    /// The node at a path that is not the root.
    pub fn lookup(v: *Volume, path: []const u8) Error!Node {
        const p = try names.split(path);
        return try v.find(try v.openDir(p.parent), p.name) orelse error.NotFound;
    }

    // --- contents

    /// Where a symbolic link leads: any bytes at all. `buf` has room for `n.size`.
    pub fn target(v: *Volume, n: *const Node, buf: []u8) Error![]const u8 {
        if (n.kind != .symlink) return error.WrongKind;
        var c = n.tail;
        const out = buf[0..@intCast(n.size)];
        try v.take(&c, out);
        return out;
    }

    /// Unpack a data block or a fragment.
    fn fill(v: *Volume, b: *Block, at: u64, size: u32) Error!void {
        if (b.len != 0 and b.at == at and b.size == size) return;
        const packed_len = size & (f.plain_block - 1);
        if (size & ~@as(u32, 2 * f.plain_block - 1) != 0 or packed_len == 0 or packed_len > v.super.block_size) return error.Corrupt;
        if (at < Super.len or at > v.super.used or packed_len > v.super.used - at) return error.Corrupt;
        b.len = 0;
        if (size & f.plain_block != 0) {
            try v.dev.read(at, b.data[0..packed_len]);
            b.len = packed_len;
        } else {
            try v.dev.read(at, v.raw[0..packed_len]);
            b.len = try v.unpacker.unpack(v.raw[0..packed_len], b.data);
        }
        b.at = at;
        b.size = size;
    }

    /// How long a block is, for the checker.
    pub fn unpacked(v: *Volume, at: u64, size: u32) Error!usize {
        try v.fill(&v.block, at, size);
        return v.block.len;
    }

    /// Fills `buf` from `off` on; less only at the end of the file.
    pub fn read(v: *Volume, n: *Node, off: u64, buf: []u8) Error!usize {
        if (n.isDir()) return error.IsDirectory;
        if (n.kind != .file) return error.WrongKind;
        if (off >= n.size) return 0;
        const len: usize = @intCast(@min(buf.len, n.size - off));
        const bs = v.super.block_size;
        const in_blocks = if (n.fragment == f.no_fragment) n.size else n.size - n.size % bs;
        var done: usize = 0;
        while (done < len) {
            const at = off + done;
            const in: usize = @intCast(at % bs);
            const part = @min(len - done, bs - in);
            const out = buf[done..][0..part];
            done += part;
            if (at >= in_blocks) {
                const tail: usize = @intCast(n.size - in_blocks);
                try v.fragmentOf(n);
                if (n.fragment_off > v.fragment.len or tail > v.fragment.len - n.fragment_off) return error.Corrupt;
                @memcpy(out, v.fragment.data[n.fragment_off + in ..][0..part]);
                continue;
            }
            const size = try v.seek(n, at / bs);
            if (size == 0) {
                // A hole.
                @memset(out, 0);
                continue;
            }
            try v.fill(&v.block, n.at, size);
            if (v.block.len != @min(bs, n.size - (at - in))) return error.Corrupt;
            @memcpy(out, v.block.data[in..][0..part]);
        }
        return len;
    }

    fn fragmentOf(v: *Volume, n: *const Node) Error!void {
        if (n.fragment >= v.super.fragments) return error.Corrupt;
        var e: [16]u8 = undefined;
        try v.entry(v.super.fragment_table, n.fragment, &e);
        return v.fill(&v.fragment, rd(u64, &e, 0), rd(u32, &e, 8));
    }

    /// The size of block `index`, which `n.at` points to afterwards.
    fn seek(v: *Volume, n: *Node, index: u64) Error!u32 {
        if (index < n.index) {
            n.index = 0;
            n.at = n.start;
            n.list = n.tail;
        }
        while (true) {
            var c = n.list;
            var four: [4]u8 = undefined;
            try v.take(&c, &four);
            const size = std.mem.readInt(u32, &four, .little);
            if (n.index == index) return size;
            n.at = std.math.add(u64, n.at, size & (f.plain_block - 1)) catch return error.Corrupt;
            n.index += 1;
            n.list = c;
        }
    }

    // --- extended attributes

    pub const Xattr = struct { name: []const u8, value: []const u8 };

    pub const Xattrs = struct {
        v: *Volume,
        left: u32,
        c: Cursor,
        kv: u64,

        /// In memory from `a`.
        pub fn next(it: *Xattrs, a: Allocator) Error!?Xattr {
            if (it.left == 0) return null;
            it.left -= 1;
            var h: [4]u8 = undefined;
            try it.v.take(&it.c, &h);
            const t = rd(u16, &h, 0);
            const prefix = switch (t & 0xff) {
                0 => "user.",
                1 => "trusted.",
                2 => "security.",
                else => return error.Corrupt,
            };
            const len = rd(u16, &h, 2);
            if (len > 255) return error.Corrupt;
            const name = try a.alloc(u8, prefix.len + len);
            @memcpy(name[0..prefix.len], prefix);
            try it.v.take(&it.c, name[prefix.len..]);
            try it.v.take(&it.c, &h);
            var c = it.c;
            const direct = t & 0x100 == 0;
            if (!direct) {
                // A value that another attribute has too: only where it is.
                if (rd(u32, &h, 0) != 8) return error.Corrupt;
                var ref: [8]u8 = undefined;
                try it.v.take(&it.c, &ref);
                c = try cursor(it.kv, std.mem.readInt(u64, &ref, .little), it.c.end);
                try it.v.take(&c, &h);
            }
            const size = rd(u32, &h, 0);
            // The limit of Linux.
            if (size > 65536) return error.Corrupt;
            const value = try a.alloc(u8, size);
            try it.v.take(&c, value);
            if (direct) it.c = c;
            return .{ .name = name, .value = value };
        }
    };

    pub fn xattrs(v: *Volume, n: *const Node) Error!Xattrs {
        if (n.xattr == f.no_xattr or v.super.xattr_table == f.none) return .{ .v = v, .left = 0, .c = undefined, .kv = 0 };
        if (n.xattr >= try v.xattrCount()) return error.Corrupt;
        return v.xattrsAt(n.xattr);
    }

    pub fn xattrCount(v: *Volume) Error!u32 {
        const table = v.super.xattr_table;
        if (table == f.none) return 0;
        var h: [16]u8 = undefined;
        try v.dev.read(table, &h);
        const count = rd(u32, &h, 8);
        if (f.pointers(count, 16) > v.super.used - table - 16) return error.Corrupt;
        return count;
    }

    /// List `i` of fewer than `xattrCount`.
    pub fn xattrsAt(v: *Volume, i: u32) Error!Xattrs {
        const table = v.super.xattr_table;
        var h: [16]u8 = undefined;
        try v.dev.read(table, &h);
        var it: Xattrs = .{ .v = v, .left = 0, .c = undefined, .kv = rd(u64, &h, 0) };
        try v.entry(table + 16, i, &h);
        it.left = rd(u32, &h, 8);
        it.c = try cursor(it.kv, rd(u64, &h, 0), table);
        return it;
    }
};
