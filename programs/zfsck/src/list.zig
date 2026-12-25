//! Print a filesystem's tree, one line per name, in a fixed form that tests compare with
//! what debugfs says about the same image.

const std = @import("std");
const f = @import("format.zig");
const reader = @import("fs.zig");
const bytes = @import("bytes.zig");
const Allocator = std.mem.Allocator;

pub const Options = struct {
    /// Read every regular file and print the SHA-256 of its contents.
    digest: bool = false,
    xattrs: bool = false,
};

pub const Error = reader.Error || std.Io.Writer.Error;

const max_depth = 512;
/// A sparse file can claim terabytes of zeros; nobody wants to wait for their hash.
const max_digest = 1 << 30;

/// Write the tree below the root to `w`:
///
///     <type><mode> <uid> <gid> <links> <size> <mtime> <ino> <path>[ -> <target>][ sha256=<hex>]
///
/// Names are escaped so that every entry is one line. Entries come sorted by name.
pub fn tree(gpa: Allocator, fs: *const reader.Fs, opt: Options, w: *std.Io.Writer) Error!void {
    var l: Lister = .{ .gpa = gpa, .fs = fs, .opt = opt, .w = w };
    defer l.path.deinit(gpa);
    defer l.seen.deinit(gpa);
    try l.one(f.Ino.root, 0);
}

const Child = struct {
    ino: u32,
    name: []const u8,

    fn less(_: void, a: Child, b: Child) bool {
        return std.mem.lessThan(u8, a.name, b.name);
    }
};

const Lister = struct {
    gpa: Allocator,
    fs: *const reader.Fs,
    opt: Options,
    w: *std.Io.Writer,
    path: std.ArrayList(u8) = .empty,
    /// Directories already entered; a corrupt tree may contain itself.
    seen: std.AutoHashMapUnmanaged(u32, void) = .empty,

    fn one(l: *Lister, ino: u32, depth: u32) Error!void {
        const gpa = l.gpa;
        const buf = try gpa.alloc(u8, l.fs.geo.inode_size);
        defer gpa.free(buf);
        const n = try l.fs.readInode(ino, buf);
        const letter: u8 = switch (n.kind()) {
            f.Mode.reg => '-',
            f.Mode.dir => 'd',
            f.Mode.lnk => 'l',
            f.Mode.chr => 'c',
            f.Mode.blk => 'b',
            f.Mode.fifo => 'p',
            f.Mode.sock => 's',
            else => '?',
        };
        try l.w.print("{c}{o:0>4} {d} {d} {d} {d} {d} {d} ", .{ letter, n.mode() & 0o7777, n.uid(), n.gid(), n.links(), n.size(), n.get(u32, f.I.mtime), ino });
        try escape(l.w, if (l.path.items.len == 0) "/" else l.path.items);
        if (letter == 'c' or letter == 'b') {
            const d = deviceNumber(n);
            try l.w.print(" {d},{d}", .{ d[0], d[1] });
        }
        if (letter == 'l') {
            const t = try gpa.alloc(u8, f.max_block_size);
            defer gpa.free(t);
            try l.w.writeAll(" -> ");
            try escape(l.w, try l.fs.readLink(n, t));
        }
        if (letter == '-' and l.opt.digest and n.size() > max_digest) {
            try l.w.writeAll(" sha256=too-large");
        } else if (letter == '-' and l.opt.digest) {
            var h: std.crypto.hash.sha2.Sha256 = .init(.{});
            const chunk = try gpa.alloc(u8, 65536);
            defer gpa.free(chunk);
            var off: u64 = 0;
            while (true) {
                const got = try l.fs.read(n, off, chunk);
                if (got == 0) break;
                h.update(chunk[0..got]);
                off += got;
            }
            var sum: [32]u8 = undefined;
            h.final(&sum);
            try l.w.print(" sha256={x}", .{&sum});
        }
        try l.w.writeByte('\n');
        if (l.opt.xattrs) try l.attrs(n);
        if (letter == 'd') try l.children(n, depth);
    }

    fn attrs(l: *Lister, n: f.Inode) Error!void {
        if (reader.inodeAttrs(n)) |it| try l.attrList(it);
        const acl = n.fileAcl(&l.fs.geo);
        if (acl == 0) return;
        const buf = try l.fs.allocBlock();
        defer l.gpa.free(buf);
        try l.fs.readBlock(acl, buf);
        try l.attrList(try reader.blockAttrs(buf));
    }

    fn attrList(l: *Lister, it0: reader.AttrIterator) Error!void {
        var it = it0;
        while (try it.next()) |a| {
            if (a.index == 7 and std.mem.eql(u8, a.name, "data")) continue; // file contents
            try l.w.print("    @{s}", .{reader.attrPrefix(a.index)});
            try escape(l.w, a.name);
            if (a.value_ino != 0) try l.w.print(" in inode {d}\n", .{a.value_ino}) else try l.w.print("={x}\n", .{try it.value(a)});
        }
    }

    fn children(l: *Lister, n: f.Inode, depth: u32) Error!void {
        if (depth >= max_depth) return error.Corrupt;
        if ((try l.seen.getOrPut(l.gpa, n.ino)).found_existing) return error.Corrupt;
        var arena_state: std.heap.ArenaAllocator = .init(l.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var list: std.ArrayList(Child) = .empty;
        var it = try l.fs.iterate(n);
        defer it.deinit();
        while (try it.next()) |e| {
            if (std.mem.eql(u8, e.name, ".") or std.mem.eql(u8, e.name, "..")) continue;
            try list.append(arena, .{ .ino = e.ino, .name = try arena.dupe(u8, e.name) });
        }
        std.mem.sort(Child, list.items, {}, Child.less);
        for (list.items) |c| {
            const at = l.path.items.len;
            try l.path.append(l.gpa, '/');
            try l.path.appendSlice(l.gpa, c.name);
            try l.one(c.ino, depth + 1);
            l.path.shrinkRetainingCapacity(at);
        }
    }
};

/// Major and minor of a device inode: the old 8+8 bit form in the first word, else the wide
/// form in the second.
pub fn deviceNumber(n: f.Inode) [2]u32 {
    const old = bytes.rd(u32, n.blockArea(), 0);
    if (old != 0) return .{ old >> 8 & 0xff, old & 0xff };
    const new = bytes.rd(u32, n.blockArea(), 4);
    return .{ new >> 8 & 0xfff, (new & 0xff) | (new >> 12 & 0xfff00) };
}

pub fn escape(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    for (s) |c| {
        if (c <= ' ' or c == '\\' or c >= 0x7f) try w.print("\\x{x:0>2}", .{c}) else try w.writeByte(c);
    }
}
