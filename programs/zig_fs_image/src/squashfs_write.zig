//! Makes SquashFS 4.0 images. Files go to the device as they come; what the image knows about
//! them is kept in memory and written by `finish`.
//!
//! The superblock is the last thing written, after a flush, so whatever a power cut leaves is
//! either the whole image or none.

const std = @import("std");
const device = @import("device.zig");
const codec = @import("codec.zig");
const Output = @import("output.zig").Output;
const f = @import("squashfs_format.zig");
const sq = @import("squashfs.zig");
const wr = @import("bytes.zig").wr;
const Allocator = std.mem.Allocator;

pub const Error = device.Error || Allocator.Error || error{
    UnsupportedCompression,
    BadOption,
    BadName,
    NameTooLong,
    /// Two files in one directory have the same name. Only `finish` notices.
    AlreadyExists,
    NotDirectory,
    IsDirectory,
    /// More than the format has numbers for, or the device has room for.
    TooBig,
    ReadFailed,
};

pub const Options = struct {
    /// gzip or zstd; null stores everything as it is.
    compression: ?f.Compression = .zstd,
    level: ?u8 = null,
    /// 4 KiB to 1 MiB, a power of two.
    block_size: u32 = 128 << 10,
    /// When the image was made, since 1970.
    time: u32 = 0,
    /// Lets NFS serve the image.
    exports: bool = true,
};

pub const Xattr = struct { name: []const u8, value: []const u8 };

pub const Meta = struct {
    /// Permissions, with set-ID and sticky bits.
    mode: u16,
    uid: u32 = 0,
    gid: u32 = 0,
    mtime: u32 = 0,
    /// Names begin with "user.", "trusted." or "security.".
    xattrs: []const Xattr = &.{},
};

pub const Id = enum(u32) { root = 0, _ };

const Data = struct {
    size: u64 = 0,
    start: u64 = 0,
    /// Bytes in holes.
    holes: u64 = 0,
    first: usize = 0,
    count: usize = 0,
    fragment: u32 = f.no_fragment,
    off: u32 = 0,
};

const Node = struct {
    kind: f.Kind,
    mode: u16,
    uid: u16,
    gid: u16,
    mtime: u32,
    xattr: u32,
    links: u32 = 0,
    depth: u16 = 0,
    data: Data = .{},
    rdev: u32 = 0,
    target: []const u8 = "",
    // Known in `finish`.
    number: u32 = 0,
    ref: u64 = 0,
    parent: u32 = 0,
    subdirs: u32 = 0,
    first: usize = 0,
    count: usize = 0,
};

const Entry = struct { dir: u32, node: u32, name: []const u8 };

/// Bytes that are packed in blocks of 8 KiB.
const Table = struct {
    raw: [f.meta_size]u8 = undefined,
    len: usize = 0,
    out: std.ArrayList(u8) = .empty,

    /// Where the next byte will be, as inodes and directories refer to it.
    fn ref(t: *const Table) u64 {
        return @as(u64, t.out.items.len) << 16 | t.len;
    }

    fn add(t: *Table, b: *Builder, bytes: []const u8) Error!void {
        var rest = bytes;
        while (rest.len != 0) {
            const n = @min(rest.len, t.raw.len - t.len);
            @memcpy(t.raw[t.len..][0..n], rest[0..n]);
            t.len += n;
            rest = rest[n..];
            if (t.len == t.raw.len) try t.end(b);
        }
    }

    fn end(t: *Table, b: *Builder) Error!void {
        if (t.len == 0) return;
        var room: [f.meta_size]u8 = undefined;
        // Smaller, or it is stored as it is.
        const n = try b.packer.pack(t.raw[0..t.len], room[0 .. t.len - 1]);
        const body = if (n) |x| room[0..x] else t.raw[0..t.len];
        var head: [2]u8 = undefined;
        wr(u16, &head, 0, @intCast(body.len | if (n == null) @as(usize, f.plain_meta) else 0));
        try t.out.appendSlice(b.gpa, &head);
        try t.out.appendSlice(b.gpa, body);
        t.len = 0;
        // Directories and inodes refer to blocks with 32 bits.
        if (t.out.items.len > std.math.maxInt(u32)) return error.TooBig;
    }
};

pub const Builder = struct {
    gpa: Allocator,
    dev: device.Device,
    options: Options,
    packer: codec.Packer,
    /// Names, targets and attributes.
    arena: std.heap.ArenaAllocator,
    nodes: std.ArrayList(Node) = .empty,
    entries: std.ArrayList(Entry) = .empty,
    /// The sizes of blocks as they are in the inodes.
    sizes: std.ArrayList(u32) = .empty,
    fragments: std.ArrayList([16]u8) = .empty,
    ids: std.ArrayList(u32) = .empty,
    id_index: std.AutoHashMapUnmanaged(u32, u16) = .empty,
    xattrs: std.ArrayList([]const u8) = .empty,
    xattr_index: std.StringHashMapUnmanaged(u32) = .empty,
    xattr_counts: std.ArrayList(u32) = .empty,
    /// Files by the hash of their contents.
    known: std.AutoHashMapUnmanaged([32]u8, Data) = .empty,
    /// One block as it is, one packed, and the fragment block that is being filled.
    raw: []u8,
    small: []u8,
    fragment: []u8,
    fragment_len: u32 = 0,
    out: Output,

    const chunk = Output.chunk;

    /// `root`: of the directory that everything is in. The device is changed from here on, and
    /// holds no image until `finish` is done.
    pub fn init(gpa: Allocator, dev: device.Device, root: Meta, options: Options) Error!Builder {
        const bs = options.block_size;
        if (bs < 4096 or bs > 1 << 20 or !std.math.isPowerOfTwo(bs)) return error.BadOption;
        if (dev.size < chunk) return error.TooBig;
        var packer: codec.Packer = codec.Packer.init(gpa, options.compression, options.level) catch |e| return switch (e) {
            error.Corrupt => unreachable,
            else => |x| x,
        };
        errdefer packer.deinit(gpa);
        const raw = try gpa.alloc(u8, bs);
        errdefer gpa.free(raw);
        const small = try gpa.alloc(u8, bs);
        errdefer gpa.free(small);
        const fragment = try gpa.alloc(u8, bs);
        errdefer gpa.free(fragment);
        var b: Builder = .{
            .gpa = gpa,
            .dev = dev,
            .options = options,
            .packer = packer,
            .arena = .init(gpa),
            .raw = raw,
            .small = small,
            .fragment = fragment,
            .out = try .init(gpa, dev, 0),
        };
        errdefer b.lists();
        // Whatever image was here is none before the first of it is overwritten: this is one
        // sector, which is written whole or not at all.
        try dev.zero(0, 512);
        try dev.flush();
        try b.out.put(&@as([f.Super.len]u8, @splat(0)));
        _ = try b.node(.directory, root);
        return b;
    }

    /// Everything that only `init` may have to free by itself is not in here.
    fn lists(b: *Builder) void {
        b.out.deinit(b.gpa);
        b.arena.deinit();
        b.nodes.deinit(b.gpa);
        b.entries.deinit(b.gpa);
        b.sizes.deinit(b.gpa);
        b.fragments.deinit(b.gpa);
        b.ids.deinit(b.gpa);
        b.id_index.deinit(b.gpa);
        b.xattrs.deinit(b.gpa);
        b.xattr_index.deinit(b.gpa);
        b.xattr_counts.deinit(b.gpa);
        b.known.deinit(b.gpa);
    }

    pub fn deinit(b: *Builder) void {
        b.lists();
        b.packer.deinit(b.gpa);
        b.gpa.free(b.raw);
        b.gpa.free(b.small);
        b.gpa.free(b.fragment);
        b.* = undefined;
    }

    // --- what is in the image

    fn id(b: *Builder, number: u32) Error!u16 {
        const slot = try b.id_index.getOrPut(b.gpa, number);
        if (!slot.found_existing) {
            errdefer _ = b.id_index.remove(number);
            if (b.ids.items.len == std.math.maxInt(u16)) return error.TooBig;
            slot.value_ptr.* = @intCast(b.ids.items.len);
            try b.ids.append(b.gpa, number);
        }
        return slot.value_ptr.*;
    }

    fn attributes(b: *Builder, list: []const Xattr) Error!u32 {
        if (list.len == 0) return f.no_xattr;
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(b.gpa);
        for (list) |x| {
            const prefix: u16, const len: usize = for ([_][]const u8{ "user.", "trusted.", "security." }, 0..) |p, i| {
                if (std.mem.startsWith(u8, x.name, p)) break .{ @intCast(i), p.len };
            } else return error.BadName;
            const name = x.name[len..];
            if (name.len == 0 or std.mem.indexOfScalar(u8, name, 0) != null) return error.BadName;
            if (x.name.len > 255) return error.NameTooLong;
            if (x.value.len > 65536) return error.TooBig;
            var h: [4]u8 = undefined;
            wr(u16, &h, 0, prefix);
            wr(u16, &h, 2, @intCast(name.len));
            try bytes.appendSlice(b.gpa, &h);
            try bytes.appendSlice(b.gpa, name);
            wr(u32, &h, 0, @intCast(x.value.len));
            try bytes.appendSlice(b.gpa, &h);
            try bytes.appendSlice(b.gpa, x.value);
        }
        if (b.xattr_index.get(bytes.items)) |i| return i;
        const i: u32 = @intCast(b.xattrs.items.len);
        const kept = try b.arena.allocator().dupe(u8, bytes.items);
        try b.xattrs.ensureUnusedCapacity(b.gpa, 1);
        try b.xattr_counts.ensureUnusedCapacity(b.gpa, 1);
        try b.xattr_index.put(b.gpa, kept, i);
        b.xattrs.appendAssumeCapacity(kept); // zig-lens-ignore: ASSUME-CAPACITY reserved above
        b.xattr_counts.appendAssumeCapacity(@intCast(list.len)); // zig-lens-ignore: ASSUME-CAPACITY reserved above
        return i;
    }

    fn node(b: *Builder, kind: f.Kind, m: Meta) Error!Id {
        // One number stays free: that of the root's parent.
        if (b.nodes.items.len >= std.math.maxInt(u32) - 1) return error.TooBig;
        const n: Node = .{
            .kind = kind,
            .mode = m.mode & 0o7777,
            .uid = try b.id(m.uid),
            .gid = try b.id(m.gid),
            .mtime = m.mtime,
            .xattr = try b.attributes(m.xattrs),
        };
        try b.nodes.append(b.gpa, n);
        return @enumFromInt(b.nodes.items.len - 1);
    }

    /// Give a node a name.
    fn enter(b: *Builder, dir: Id, name: []const u8, n: Id) Error!void {
        const kept = try b.arena.allocator().dupe(u8, name);
        try b.entries.append(b.gpa, .{ .dir = @intFromEnum(dir), .node = @intFromEnum(n), .name = kept });
        b.nodes.items[@intFromEnum(n)].links += 1;
    }

    /// Whether `name` can be in `dir`. Linux has room for 255 bytes, not the 256 of the format.
    fn allowed(b: *const Builder, dir: Id, name: []const u8) Error!void {
        if (b.nodes.items[@intFromEnum(dir)].kind != .directory) return error.NotDirectory;
        if (name.len > 255) return error.NameTooLong;
        if (!f.safeName(name)) return error.BadName;
    }

    pub fn addDir(b: *Builder, dir: Id, name: []const u8, m: Meta) Error!Id {
        try b.allowed(dir, name);
        const depth = b.nodes.items[@intFromEnum(dir)].depth + 1;
        if (depth >= sq.max_depth) return error.TooBig;
        const n = try b.node(.directory, m);
        b.nodes.items[@intFromEnum(n)].depth = depth;
        try b.enter(dir, name, n);
        return n;
    }

    /// Everything that `src` has. After an error the image may have the file, but not the name.
    pub fn addFile(b: *Builder, dir: Id, name: []const u8, m: Meta, src: *std.Io.Reader) Error!Id {
        try b.allowed(dir, name);
        const data = try b.contents(src);
        const n = try b.node(.file, m);
        b.nodes.items[@intFromEnum(n)].data = data;
        try b.enter(dir, name, n);
        return n;
    }

    pub fn addSymlink(b: *Builder, dir: Id, name: []const u8, m: Meta, target: []const u8) Error!Id {
        try b.allowed(dir, name);
        // Linux reads no more than a page of 4 KiB, with a zero behind it.
        if (target.len > 4095) return error.NameTooLong;
        if (target.len == 0 or std.mem.indexOfScalar(u8, target, 0) != null) return error.BadName;
        const kept = try b.arena.allocator().dupe(u8, target);
        const n = try b.node(.symlink, m);
        b.nodes.items[@intFromEnum(n)].target = kept;
        try b.enter(dir, name, n);
        return n;
    }

    /// A device, pipe or socket. `rdev` is for devices, as `Node.rdev` has it.
    pub fn addSpecial(b: *Builder, dir: Id, name: []const u8, m: Meta, kind: f.Kind, rdev: u32) Error!Id {
        try b.allowed(dir, name);
        switch (kind) {
            .block_device, .char_device, .fifo, .socket => {},
            .directory, .file, .symlink => return error.BadOption,
        }
        const n = try b.node(kind, m);
        b.nodes.items[@intFromEnum(n)].rdev = rdev;
        try b.enter(dir, name, n);
        return n;
    }

    /// Another name for something that is not a directory.
    pub fn addLink(b: *Builder, dir: Id, name: []const u8, to: Id) Error!void {
        try b.allowed(dir, name);
        if (b.nodes.items[@intFromEnum(to)].kind == .directory) return error.IsDirectory;
        try b.enter(dir, name, to);
    }

    // --- contents

    /// Write a block or a fragment. Returns its size as the image has it.
    fn block(b: *Builder, bytes: []const u8) Error!u32 {
        const n = try b.packer.pack(bytes, b.small[0 .. bytes.len - 1]) orelse {
            try b.out.put(bytes);
            return @intCast(bytes.len | f.plain_block);
        };
        try b.out.put(b.small[0..n]);
        return @intCast(n);
    }

    fn contents(b: *Builder, src: *std.Io.Reader) Error!Data {
        const bs = b.raw.len;
        const start = b.out.pos();
        const first = b.sizes.items.len;
        errdefer b.sizes.shrinkRetainingCapacity(first);
        var d: Data = .{ .start = start, .first = first };
        var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
        while (true) {
            const n = src.readSliceShort(b.raw) catch return error.ReadFailed;
            if (n == 0) break;
            const bytes = b.raw[0..n];
            hash.update(bytes);
            d.size += n;
            if (d.size == n and n < bs) return b.short(&d, hash.finalResult(), bytes);
            if (std.mem.allEqual(u8, bytes, 0)) {
                d.holes += n;
                try b.sizes.append(b.gpa, 0);
            } else try b.sizes.append(b.gpa, try b.block(bytes));
            if (n < bs) break;
        }
        if (d.size == 0) return .{};
        d.count = b.sizes.items.len - first;
        const same = try b.known.getOrPut(b.gpa, hash.finalResult());
        if (same.found_existing) {
            b.sizes.shrinkRetainingCapacity(first);
            try b.out.rewind(start);
        } else same.value_ptr.* = d;
        return same.value_ptr.*;
    }

    /// A file of less than a block shares one with others.
    fn short(b: *Builder, d: *Data, hash: [32]u8, bytes: []const u8) Error!Data {
        if (b.known.get(hash)) |x| return x;
        if (b.fragment_len + bytes.len > b.fragment.len) try b.endFragment();
        if (b.fragments.items.len == f.no_fragment) return error.TooBig;
        d.start = 0;
        d.fragment = @intCast(b.fragments.items.len);
        d.off = b.fragment_len;
        try b.known.put(b.gpa, hash, d.*);
        @memcpy(b.fragment[b.fragment_len..][0..bytes.len], bytes);
        b.fragment_len += @intCast(bytes.len);
        return d.*;
    }

    fn endFragment(b: *Builder) Error!void {
        if (b.fragment_len == 0) return;
        try b.fragments.ensureUnusedCapacity(b.gpa, 1);
        var e: [16]u8 = @splat(0);
        wr(u64, &e, 0, b.out.pos());
        wr(u32, &e, 8, try b.block(b.fragment[0..b.fragment_len]));
        b.fragments.appendAssumeCapacity(e); // zig-lens-ignore: ASSUME-CAPACITY reserved at the top
        b.fragment_len = 0;
    }

    // --- the end

    /// Write all that is left. The image is complete once this returns its size, which is padded
    /// to 4 KiB on the device. Nothing can be added afterwards, whether it succeeds or not.
    pub fn finish(b: *Builder) Error!u64 {
        try b.endFragment();
        const nodes = b.nodes.items;
        std.mem.sort(Entry, b.entries.items, {}, struct {
            fn less(_: void, x: Entry, y: Entry) bool {
                return if (x.dir != y.dir) x.dir < y.dir else std.mem.lessThan(u8, x.name, y.name);
            }
        }.less);
        for (b.entries.items, 0..) |e, i| {
            const d = &nodes[e.dir];
            if (d.count == 0) d.first = i;
            d.count += 1;
            if (nodes[e.node].kind == .directory) d.subdirs += 1;
            if (i != 0) {
                const last = b.entries.items[i - 1];
                if (last.dir == e.dir and std.mem.eql(u8, last.name, e.name)) return error.AlreadyExists;
            }
        }
        const order = try b.numbered();
        defer b.gpa.free(order);

        var inodes: Table = .{};
        defer inodes.out.deinit(b.gpa);
        var names: Table = .{};
        defer names.out.deinit(b.gpa);
        for (order) |i| try b.inode(&nodes[i], &inodes, &names);
        const root = nodes[0].ref;
        try inodes.end(b);
        try names.end(b);

        var s: f.Super = .{
            .inodes = @intCast(order.len),
            .time = b.options.time,
            .block_size = b.options.block_size,
            .fragments = @intCast(b.fragments.items.len),
            .compression = b.options.compression orelse .gzip,
            .flags = f.Flags.duplicates,
            .ids = @intCast(b.ids.items.len),
            .root = root,
            .used = 0,
            .id_table = 0,
            .xattr_table = f.none,
            .inode_table = b.out.pos(),
            .dir_table = 0,
            .fragment_table = f.none,
            .export_table = f.none,
        };
        try b.out.put(inodes.out.items);
        s.dir_table = b.out.pos();
        try b.out.put(names.out.items);
        if (s.fragments != 0) {
            s.fragment_table = try b.table("", std.mem.sliceAsBytes(b.fragments.items));
        } else s.flags |= f.Flags.no_fragments;
        if (b.options.exports) {
            s.flags |= f.Flags.exportable;
            const refs = try b.gpa.alloc([8]u8, order.len);
            defer b.gpa.free(refs);
            for (order, refs) |i, *r| wr(u64, r, 0, nodes[i].ref);
            s.export_table = try b.table("", std.mem.sliceAsBytes(refs));
        }
        const ids = try b.gpa.alloc([4]u8, b.ids.items.len);
        defer b.gpa.free(ids);
        for (b.ids.items, ids) |x, *e| wr(u32, e, 0, x);
        s.id_table = try b.table("", std.mem.sliceAsBytes(ids));
        if (b.xattrs.items.len != 0) s.xattr_table = try b.xattrTable();
        s.used = b.out.pos();

        try b.out.finish();
        var first: [512]u8 = undefined;
        try b.dev.read(0, &first);
        s.write(first[0..f.Super.len]);
        try b.dev.write(0, &first);
        try b.dev.flush();
        return s.used;
    }

    /// All nodes, what is in a directory before the directory itself, with numbers in this order.
    fn numbered(b: *Builder) Error![]u32 {
        const nodes = b.nodes.items;
        var order: std.ArrayList(u32) = .empty;
        errdefer order.deinit(b.gpa);
        try order.ensureTotalCapacityPrecise(b.gpa, nodes.len);
        const Step = struct { node: u32, next: usize = 0 };
        var stack: std.ArrayList(Step) = .empty;
        defer stack.deinit(b.gpa);
        try stack.append(b.gpa, .{ .node = 0 });
        while (stack.items.len != 0) {
            const top = &stack.items[stack.items.len - 1];
            const d = &nodes[top.node];
            if (top.next == d.count) {
                try order.append(b.gpa, top.node);
                d.number = @intCast(order.items.len);
                _ = stack.pop();
                continue;
            }
            const i = b.entries.items[d.first + top.next].node;
            top.next += 1;
            if (nodes[i].kind == .directory) {
                nodes[i].parent = top.node;
                try stack.append(b.gpa, .{ .node = i });
            } else if (nodes[i].number == 0) {
                try order.append(b.gpa, i);
                nodes[i].number = @intCast(order.items.len);
            }
        }
        // A node whose name could not be kept is in no directory, and not in the image.
        return order.toOwnedSlice(b.gpa);
    }

    const Index = struct { off: u32, block: u32, name: []const u8 };

    fn inode(b: *Builder, n: *Node, t: *Table, names: *Table) Error!void {
        const has_xattr = n.xattr != f.no_xattr;
        var h: [56]u8 = undefined;
        var len: usize = undefined;
        var long = has_xattr;
        var index: std.ArrayList(Index) = .empty;
        defer index.deinit(b.gpa);
        switch (n.kind) {
            .directory => {
                const at = names.ref();
                const size = try b.listing(n, names, &index) + 3;
                // The root is the last, and its parent one more than there are.
                const parent: u32 = if (n == &b.nodes.items[0]) n.number + 1 else b.nodes.items[n.parent].number;
                const links = std.math.add(u32, 2, n.subdirs) catch return error.TooBig;
                long = long or size > std.math.maxInt(u16) or index.items.len != 0;
                if (long) {
                    len = 40;
                    wr(u32, &h, 16, links);
                    wr(u32, &h, 20, size);
                    wr(u32, &h, 24, @intCast(at >> 16));
                    wr(u32, &h, 28, parent);
                    wr(u16, &h, 32, @intCast(index.items.len));
                    wr(u16, &h, 34, @truncate(at));
                    wr(u32, &h, 36, n.xattr);
                } else {
                    len = 32;
                    wr(u32, &h, 16, @intCast(at >> 16));
                    wr(u32, &h, 20, links);
                    wr(u16, &h, 24, @intCast(size));
                    wr(u16, &h, 26, @truncate(at));
                    wr(u32, &h, 28, parent);
                }
            },
            .file => {
                const d = &n.data;
                long = long or n.links != 1 or d.holes != 0 or d.size > std.math.maxInt(u32) or d.start > std.math.maxInt(u32);
                if (long) {
                    len = 56;
                    wr(u64, &h, 16, d.start);
                    wr(u64, &h, 24, d.size);
                    wr(u64, &h, 32, d.holes);
                    wr(u32, &h, 40, n.links);
                    wr(u32, &h, 44, d.fragment);
                    wr(u32, &h, 48, d.off);
                    wr(u32, &h, 52, n.xattr);
                } else {
                    len = 32;
                    wr(u32, &h, 16, @intCast(d.start));
                    wr(u32, &h, 20, d.fragment);
                    wr(u32, &h, 24, d.off);
                    wr(u32, &h, 28, @intCast(d.size));
                }
            },
            .symlink => {
                len = 24;
                wr(u32, &h, 16, n.links);
                wr(u32, &h, 20, @intCast(n.target.len));
            },
            .block_device, .char_device => {
                len = 24;
                wr(u32, &h, 16, n.links);
                wr(u32, &h, 20, n.rdev);
            },
            .fifo, .socket => {
                len = 20;
                wr(u32, &h, 16, n.links);
            },
        }
        wr(u16, &h, 0, @as(u16, @intFromEnum(n.kind)) + @as(u16, if (long) 7 else 0));
        wr(u16, &h, 2, n.mode);
        wr(u16, &h, 4, n.uid);
        wr(u16, &h, 6, n.gid);
        wr(u32, &h, 8, n.mtime);
        wr(u32, &h, 12, n.number);
        n.ref = t.ref();
        try t.add(b, h[0..len]);
        var four: [4]u8 = undefined;
        switch (n.kind) {
            .directory => for (index.items) |x| {
                var e: [12]u8 = undefined;
                wr(u32, &e, 0, x.off);
                wr(u32, &e, 4, x.block);
                wr(u32, &e, 8, @intCast(x.name.len - 1));
                try t.add(b, &e);
                try t.add(b, x.name);
            },
            .file => for (b.sizes.items[n.data.first..][0..n.data.count]) |x| {
                wr(u32, &four, 0, x);
                try t.add(b, &four);
            },
            .symlink => try t.add(b, n.target),
            else => {},
        }
        if (long and n.kind != .directory and n.kind != .file) {
            wr(u32, &four, 0, n.xattr);
            try t.add(b, &four);
        }
    }

    /// Returns how many bytes it takes.
    fn listing(b: *Builder, n: *const Node, t: *Table, index: *std.ArrayList(Index)) Error!u32 {
        const nodes = b.nodes.items;
        const list = b.entries.items[if (n.count == 0) 0 else n.first..][0..n.count];
        var size: u32 = 0;
        var place = t.out.items.len;
        var i: usize = 0;
        while (i < list.len) {
            // Linux finds a name by the first one in each block of 8 KiB.
            if (t.out.items.len != place) {
                place = t.out.items.len;
                if (index.items.len < std.math.maxInt(u16)) try index.append(b.gpa, .{ .off = size, .block = @intCast(place), .name = list[i].name });
            }
            // Entries under one header have their inodes in one block. There are at most 409 in
            // one, numbered in the order that they have there: the difference fits.
            const head = &nodes[list[i].node];
            var count: usize = 1;
            var bytes: usize = 12 + 8 + list[i].name.len;
            while (count < 256 and i + count < list.len) : (count += 1) {
                const x = &nodes[list[i + count].node];
                if (x.ref >> 16 != head.ref >> 16) break;
                // The next block has to begin with a header, to be found.
                if (t.len + bytes >= f.meta_size) break;
                bytes += 8 + list[i + count].name.len;
            }
            var h: [12]u8 = undefined;
            wr(u32, &h, 0, @intCast(count - 1));
            wr(u32, &h, 4, @intCast(head.ref >> 16));
            wr(u32, &h, 8, head.number);
            try t.add(b, &h);
            for (list[i..][0..count]) |e| {
                const x = &nodes[e.node];
                var d: [8]u8 = undefined;
                wr(u16, &d, 0, @truncate(x.ref));
                wr(u16, &d, 2, @truncate(x.number -% head.number));
                wr(u16, &d, 4, @intFromEnum(x.kind));
                wr(u16, &d, 6, @intCast(e.name.len - 1));
                try t.add(b, &d);
                try t.add(b, e.name);
            }
            size = std.math.add(u32, size, @intCast(bytes)) catch return error.TooBig;
            i += count;
        }
        // Three more are counted for "." and "..".
        if (size > std.math.maxInt(u32) - 3) return error.TooBig;
        return size;
    }

    /// Write a table in blocks of 8 KiB, and then `head` and the list of them. Returns where that is.
    fn table(b: *Builder, head: []const u8, bytes: []const u8) Error!u64 {
        var places: std.ArrayList(u8) = .empty;
        defer places.deinit(b.gpa);
        const start = b.out.pos();
        var t: Table = .{};
        defer t.out.deinit(b.gpa);
        var i: usize = 0;
        while (i < bytes.len) : (i += f.meta_size) {
            var p: [8]u8 = undefined;
            wr(u64, &p, 0, start + t.out.items.len);
            try places.appendSlice(b.gpa, &p);
            try t.add(b, bytes[i..@min(bytes.len, i + f.meta_size)]);
        }
        try t.end(b);
        try b.out.put(t.out.items);
        const at = b.out.pos();
        try b.out.put(head);
        try b.out.put(places.items);
        return at;
    }

    fn xattrTable(b: *Builder) Error!u64 {
        const start = b.out.pos();
        var t: Table = .{};
        defer t.out.deinit(b.gpa);
        const rows = try b.gpa.alloc([16]u8, b.xattrs.items.len);
        defer b.gpa.free(rows);
        for (b.xattrs.items, b.xattr_counts.items, rows) |bytes, count, *e| {
            wr(u64, e, 0, t.ref());
            wr(u32, e, 8, count);
            wr(u32, e, 12, std.math.cast(u32, bytes.len) orelse return error.TooBig);
            try t.add(b, bytes);
        }
        try t.end(b);
        try b.out.put(t.out.items);
        var h: [16]u8 = @splat(0);
        wr(u64, &h, 0, start);
        wr(u32, &h, 8, @intCast(rows.len));
        return b.table(&h, std.mem.sliceAsBytes(rows));
    }
};
