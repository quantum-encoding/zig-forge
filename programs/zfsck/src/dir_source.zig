//! Turns a directory on the host into the tree `mkfs` writes, and applies a spec file that
//! overrides owners and modes or adds device nodes, so that an image with root's files and a
//! /dev can be built without being root. Reads through raw Linux calls: std.Io has no owner,
//! device number or attribute access.

const std = @import("std");
const builtin = @import("builtin");
const zfsck = @import("zfsck");
const mkfs = zfsck.mkfs;
const Mode = zfsck.format.Mode;
const linux = std.os.linux;

pub const Error = error{
    OutOfMemory,
    /// Reading the tree needs Linux.
    Unsupported,
    /// Something could not be read; `Tree.problem` says what.
    Unreadable,
    /// The spec file has a line that makes no sense; `Tree.problem` has it.
    BadSpec,
};

const max_depth = 256;

pub const Tree = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    root: mkfs.Node = .{ .mode = Mode.dir | 0o755, .mtime = .{ .sec = 0 } },
    /// Every file with more than one name that has been seen once.
    seen: std.AutoHashMapUnmanaged([3]u64, *mkfs.Node) = .empty,
    /// The one file kept open between reads.
    open_path: []const u8 = "",
    open_file: ?std.Io.File = null,
    problem: []const u8 = "",

    pub fn deinit(t: *Tree) void {
        if (t.open_file) |x| x.close(t.io);
    }

    fn fail(t: *Tree, comptime what: []const u8, path: []const u8) Error {
        t.problem = std.fmt.allocPrint(t.arena, what ++ ": {s}", .{path}) catch path;
        return error.Unreadable;
    }

    pub fn load(t: *Tree, path: []const u8) Error!void {
        if (builtin.os.tag != .linux) return error.Unsupported;
        try t.node(&t.root, path, 0);
        if (t.root.mode & Mode.fmt != Mode.dir) return t.fail("not a directory", path);
        t.root.name = "";
    }

    fn node(t: *Tree, n: *mkfs.Node, path: []const u8, depth: u32) Error!void {
        if (depth > max_depth) return t.fail("too deep", path);
        const z = try t.arena.dupeSentinel(u8, path, 0);
        var st: linux.Statx = undefined;
        const mask: linux.STATX = .{ .TYPE = true, .MODE = true, .NLINK = true, .UID = true, .GID = true, .MTIME = true, .INO = true, .SIZE = true };
        const no_follow = 0x100; // AT_SYMLINK_NOFOLLOW
        if (linux.errno(linux.statx(linux.AT.FDCWD, z, if (depth == 0) 0 else no_follow, mask, &st)) != .SUCCESS)
            return t.fail("cannot stat", path);
        n.* = .{
            .name = n.name,
            .mode = st.mode,
            .uid = st.uid,
            .gid = st.gid,
            .mtime = .{ .sec = st.mtime.sec, .nsec = st.mtime.nsec },
        };
        const kind = st.mode & Mode.fmt;
        if (kind != Mode.dir and st.nlink > 1) {
            const slot = try t.seen.getOrPut(t.arena, .{ st.dev_major, st.dev_minor, st.ino });
            if (slot.found_existing) {
                n.link_to = slot.value_ptr.*;
                return;
            }
            slot.value_ptr.* = n;
        }
        n.attrs = try t.attributes(z);
        switch (kind) {
            Mode.reg => {
                n.size = st.size;
                const file = try t.arena.create(File);
                file.* = .{ .tree = t, .path = z };
                n.content = .{ .ptr = file, .readFn = File.read };
            },
            Mode.lnk => {
                const buf = try t.arena.alloc(u8, 65536);
                const len = std.Io.Dir.cwd().readLink(t.io, path, buf) catch return t.fail("cannot read link", path);
                n.target = try t.arena.dupe(u8, buf[0..len]);
            },
            Mode.chr, Mode.blk => n.device = .{ st.rdev_major, st.rdev_minor },
            Mode.dir => {
                var dir = std.Io.Dir.cwd().openDir(t.io, path, .{ .iterate = true }) catch return t.fail("cannot open", path);
                defer dir.close(t.io);
                var names: std.ArrayList([]const u8) = .empty;
                var it = dir.iterate();
                while (it.next(t.io) catch return t.fail("cannot read", path)) |e| try names.append(t.arena, try t.arena.dupe(u8, e.name));
                // Which name of a hard-linked file comes first must not depend on the host.
                std.mem.sort([]const u8, names.items, {}, struct {
                    fn less(_: void, a: []const u8, b: []const u8) bool {
                        return std.mem.lessThan(u8, a, b);
                    }
                }.less);
                n.children = try t.arena.alloc(mkfs.Node, names.items.len);
                for (n.children, names.items) |*c, name| {
                    c.* = .{ .name = name, .mode = 0, .mtime = .{ .sec = 0 } };
                    try t.node(c, try std.fs.path.join(t.arena, &.{ path, name }), depth + 1);
                }
            },
            else => {},
        }
    }

    const File = struct {
        tree: *Tree,
        path: []const u8,

        fn read(ptr: *anyopaque, off: u64, buf: []u8) zfsck.device.Error!void {
            const f: *File = @ptrCast(@alignCast(ptr));
            const t = f.tree;
            if (t.open_file == null or t.open_path.ptr != f.path.ptr) {
                if (t.open_file) |x| x.close(t.io);
                t.open_file = null;
                t.open_file = std.Io.Dir.cwd().openFile(t.io, f.path, .{}) catch {
                    t.problem = f.path;
                    return error.InputOutput;
                };
                t.open_path = f.path;
            }
            const n = t.open_file.?.readPositionalAll(t.io, buf, off) catch 0;
            // A file that shrank while being read must not turn into zeros.
            if (n != buf.len) {
                t.problem = f.path;
                return error.InputOutput;
            }
        }
    };

    fn attributes(t: *Tree, path: [:0]const u8) Error![]const mkfs.Attr {
        const names = try t.arena.alloc(u8, 65536);
        const r = linux.llistxattr(path, names.ptr, names.len);
        switch (linux.errno(r)) {
            .SUCCESS => {},
            .OPNOTSUPP => return &.{},
            else => return t.fail("cannot list attributes", path),
        }
        var out: std.ArrayList(mkfs.Attr) = .empty;
        var it = std.mem.tokenizeScalar(u8, names[0..r], 0);
        while (it.next()) |full| {
            const value = try t.arena.alloc(u8, 65536);
            const name_z = try t.arena.dupeSentinel(u8, full, 0);
            const len = linux.lgetxattr(path, name_z, value.ptr, value.len);
            switch (linux.errno(len)) {
                .SUCCESS => {},
                .NODATA => continue,
                else => return t.fail("cannot read attribute", full),
            }
            const v = value[0..len];
            if (std.mem.eql(u8, full, "system.posix_acl_access") or std.mem.eql(u8, full, "system.posix_acl_default")) {
                const acl = try diskAcl(t.arena, v) orelse return t.fail("unknown ACL format", path);
                try out.append(t.arena, .{ .index = if (full.len == 23) 2 else 3, .name = "", .value = acl });
                continue;
            }
            const prefixes = [_]struct { []const u8, u8 }{ .{ "user.", 1 }, .{ "trusted.", 4 }, .{ "security.", 6 } };
            for (prefixes) |p| if (std.mem.startsWith(u8, full, p[0])) {
                try out.append(t.arena, .{ .index = p[1], .name = try t.arena.dupe(u8, full[p[0].len..]), .value = v });
                break;
            };
        }
        return out.items;
    }

    /// Apply a spec. One entry per line; blank lines and lines starting with '#' are skipped:
    ///
    ///     PATH - MODE UID GID            change something that exists
    ///     PATH d MODE UID GID            a directory (or change one)
    ///     PATH p MODE UID GID            a fifo
    ///     PATH c MODE UID GID MAJOR MINOR
    ///     PATH b MODE UID GID MAJOR MINOR
    ///
    /// MODE is octal. Parents must exist by then.
    pub fn spec(t: *Tree, text: []const u8) Error!void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            var it = std.mem.tokenizeAny(u8, line, " \t\r");
            const path = it.next() orelse continue;
            if (path[0] == '#') continue;
            t.specLine(path, &it) catch |e| {
                t.problem = line;
                return if (e == error.OutOfMemory) error.OutOfMemory else error.BadSpec;
            };
        }
    }

    fn specLine(t: *Tree, path: []const u8, it: *std.mem.TokenIterator(u8, .any)) !void {
        const kind = it.next() orelse return error.BadSpec;
        const mode = try std.fmt.parseInt(u16, it.next() orelse return error.BadSpec, 8);
        const uid = try std.fmt.parseInt(u32, it.next() orelse return error.BadSpec, 10);
        const gid = try std.fmt.parseInt(u32, it.next() orelse return error.BadSpec, 10);
        if (mode > 0o7777 or kind.len != 1) return error.BadSpec;
        const bits: u16 = switch (kind[0]) {
            '-' => 0,
            'd' => Mode.dir,
            'p' => Mode.fifo,
            'c' => Mode.chr,
            'b' => Mode.blk,
            else => return error.BadSpec,
        };
        var device: [2]u32 = .{ 0, 0 };
        if (bits == Mode.chr or bits == Mode.blk) for (&device) |*d| {
            d.* = try std.fmt.parseInt(u32, it.next() orelse return error.BadSpec, 10);
        };
        if (it.next() != null) return error.BadSpec;
        var dir: *mkfs.Node = &t.root;
        var parts = std.mem.tokenizeScalar(u8, path, '/');
        var target: ?*mkfs.Node = &t.root;
        while (parts.next()) |part| {
            target = null;
            for (dir.children) |*c| if (std.mem.eql(u8, c.name, part)) {
                target = c;
            };
            if (parts.peek() != null) {
                dir = target orelse return error.BadSpec;
                continue;
            }
            if (target != null) break;
            if (bits == 0 or dir.mode & Mode.fmt != Mode.dir) return error.BadSpec;
            // Siblings stay sorted, so the later ones move, and hard links to them follow.
            const old = dir.children;
            var pos: usize = 0;
            while (pos < old.len and std.mem.lessThan(u8, old[pos].name, part)) pos += 1;
            const grown = try t.arena.alloc(mkfs.Node, old.len + 1);
            @memcpy(grown[0..pos], old[0..pos]);
            @memcpy(grown[pos + 1 ..], old[pos..]);
            grown[pos] = .{ .name = try t.arena.dupe(u8, part), .mode = bits | mode, .mtime = t.root.mtime };
            dir.children = grown;
            repoint(&t.root, old, grown, pos);
            target = &grown[pos];
        }
        var n = target orelse return error.BadSpec;
        if (n.link_to) |real| n = real;
        if (bits != 0 and n.mode & Mode.fmt != bits) return error.BadSpec;
        n.mode = n.mode & Mode.fmt | mode;
        n.uid = uid;
        n.gid = gid;
        n.device = if (bits == Mode.chr or bits == Mode.blk) device else n.device;
    }

    /// `old` became `new` with one node inserted at `pos`.
    fn repoint(n: *mkfs.Node, old: []mkfs.Node, new: []mkfs.Node, pos: usize) void {
        for (n.children) |*c| {
            if (c.link_to) |to| for (old, 0..) |*o, i| if (o == to) {
                c.link_to = &new[i + @intFromBool(i >= pos)];
            };
            repoint(c, old, new, pos);
        }
    }

    /// Change every owner in the tree.
    pub fn chown(n: *mkfs.Node, uid: u32, gid: u32) void {
        n.uid = uid;
        n.gid = gid;
        for (n.children) |*c| chown(c, uid, gid);
    }

    /// No file newer than the filesystem that holds it.
    pub fn clampTimes(n: *mkfs.Node, max: i64) void {
        if (n.mtime.sec >= max) n.mtime = .{ .sec = max };
        for (n.children) |*c| clampTimes(c, max);
    }
};

/// The kernel hands ACLs out as version 2 with an id in every entry; ext4 stores version 1,
/// which leaves the id out where it means nothing.
fn diskAcl(arena: std.mem.Allocator, v: []const u8) error{OutOfMemory}!?[]const u8 {
    if (v.len < 4 or (v.len - 4) % 8 != 0 or std.mem.readInt(u32, v[0..4], .little) != 2) return null;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, &.{ 1, 0, 0, 0 });
    var at: usize = 4;
    while (at < v.len) : (at += 8) {
        const tag = std.mem.readInt(u16, v[at..][0..2], .little);
        const named = tag == 0x02 or tag == 0x08; // ACL_USER, ACL_GROUP
        try out.appendSlice(arena, v[at..][0..if (named) 8 else 4]);
    }
    return out.items;
}
