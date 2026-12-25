//! A file system in memory for the save and recovery tests. It knows what is durable and what
//! is not, can stop dead before (or in the middle of) any operation, and can then be turned
//! into any state a disk might be found in after a power cut. It can also fail operations.

const std = @import("std");
const fs_mod = @import("fs.zig");

const Allocator = std.mem.Allocator;
const Error = fs_mod.Error;

pub const Inode = struct {
    kind: fs_mod.Kind = .file,
    data: []const u8 = "",
    /// What a power cut is sure to leave of `data`.
    durable: []const u8 = "",
    link: []const u8 = "",
    mode: u16 = 0o644,
    uid: u32 = 1000,
    gid: u32 = 1000,
    nlink: u32 = 1,
    mtime: i96 = 0,
    attrs: []const u8 = "",
    /// The open file that holds the lock.
    lock: ?fs_mod.Handle = null,
};

/// A change to the names, not yet durable.
const NameOp = struct { remove: ?[]const u8 = null, set: ?[]const u8 = null, ino: u32 = 0 };

/// What the disk made of data that was never synced.
pub const Torn = enum { old, new, half, zeros };

pub const MemFs = struct {
    a: Allocator,
    inodes: std.ArrayListUnmanaged(Inode) = .empty,
    names: std.StringArrayHashMapUnmanaged(u32) = .empty,
    durable_names: std.StringArrayHashMapUnmanaged(u32) = .empty,
    unsynced: std.ArrayListUnmanaged(NameOp) = .empty,
    open_files: std.ArrayListUnmanaged(?u32) = .empty,
    clock: i96 = 1,
    /// Operations so far, reads left out: they change nothing.
    ops: usize = 0,
    /// Stop dead before this operation; a write is half done.
    crash_at: ?usize = null,
    crashed: bool = false,
    fail_at: ?usize = null,
    fail_with: Error = error.Io,
    /// Fail every operation from `fail_at` on, not just the one.
    fail_on: bool = false,
    readonly_dir: ?[]const u8 = null,
    chown_denied: bool = false,
    busy: ?[]const u8 = null,

    pub fn fs(m: *MemFs) fs_mod.Fs {
        return .{ .ctx = m, .vtable = &.{
            .open = open,
            .read = read,
            .write = write,
            .truncate = truncate,
            .sync = sync,
            .close = close,
            .statHandle = statHandle,
            .stat = stat,
            .readLink = readLink,
            .rename = rename,
            .unlink = unlink,
            .syncDir = syncDir,
            .chmod = chmod,
            .chown = chown,
            .copyAttributes = copyAttributes,
            .lock = lock,
        } };
    }

    /// A file already safely on disk.
    pub fn put(m: *MemFs, path: []const u8, node: Inode) !u32 {
        const i: u32 = @intCast(m.inodes.items.len);
        var n = node;
        n.durable = n.data;
        try m.inodes.append(m.a, n);
        try m.names.put(m.a, path, i);
        try m.durable_names.put(m.a, path, i);
        return i;
    }

    pub fn content(m: *MemFs, path: []const u8) ?[]const u8 {
        return m.inodes.items[m.names.get(path) orelse return null].data;
    }

    /// Name changes a power cut might or might not have kept.
    pub fn undecided(m: *const MemFs) usize {
        return m.unsynced.items.len;
    }

    /// The disk after a power cut: name change i survived when bit i of `kept` is set, and
    /// unsynced data came out as `torn`.
    pub fn afterCrash(m: *const MemFs, kept: usize, torn: Torn) !MemFs {
        var n: MemFs = .{ .a = m.a, .clock = m.clock + 1000 };
        n.durable_names = try m.durable_names.clone(m.a);
        for (m.unsynced.items, 0..) |op, i| {
            if (kept >> @intCast(i) & 1 == 0) continue;
            if (op.remove) |p| _ = n.durable_names.orderedRemove(p);
            if (op.set) |p| try n.durable_names.put(m.a, p, op.ino);
        }
        n.names = try n.durable_names.clone(m.a);
        for (m.inodes.items) |node| {
            var x = node;
            if (!std.mem.eql(u8, node.data, node.durable)) x.data = switch (torn) {
                .old => node.durable,
                .new => node.data,
                .half => try std.mem.concat(m.a, u8, &.{
                    node.data[0 .. node.data.len / 2],
                    if (node.durable.len > node.data.len / 2) node.durable[node.data.len / 2 ..] else "",
                }),
                .zeros => blk: {
                    const z = try m.a.alloc(u8, node.data.len);
                    @memset(z, 0);
                    // What was durable and has not been written since is still there.
                    for (z, node.data, 0..) |*b, v, k| {
                        if (k < node.durable.len and node.durable[k] == v) b.* = v;
                    }
                    break :blk z;
                },
            };
            x.durable = x.data;
            x.lock = null;
            try n.inodes.append(m.a, x);
        }
        return n;
    }

    // ---- the operations ----

    fn self(ctx: *anyopaque) *MemFs {
        return @ptrCast(@alignCast(ctx));
    }

    /// Every operation that changes something passes here.
    fn step(m: *MemFs) Error!void {
        if (m.crashed) return error.Io;
        const i = m.ops;
        m.ops += 1;
        if (m.crash_at == i) {
            m.crashed = true;
            return error.Io;
        }
        if (m.fail_at) |f| {
            if (i == f or (m.fail_on and i > f)) return m.fail_with;
        }
    }

    fn inode(m: *MemFs, h: fs_mod.Handle) *Inode {
        return &m.inodes.items[m.open_files.items[@intCast(h)].?];
    }

    fn follow(m: *MemFs, path: []const u8) Error!u32 {
        var p = path;
        for (0..40) |_| {
            const i = m.names.get(p) orelse return error.NotFound;
            const n = m.inodes.items[i];
            if (n.kind != .link) return i;
            p = if (n.link[0] == '/') n.link else (std.fmt.allocPrint(m.a, "{s}/{s}", .{ fs_mod.dirName(p), n.link }) catch return error.Io);
        }
        return error.Loop;
    }

    fn writable(m: *const MemFs, path: []const u8) Error!void {
        if (m.readonly_dir) |d| if (std.mem.eql(u8, d, fs_mod.dirName(path))) return error.AccessDenied;
    }

    fn open(ctx: *anyopaque, path: []const u8, mode: fs_mod.OpenMode, perm: u16) Error!fs_mod.Handle {
        const m = self(ctx);
        if (m.crashed) return error.Io;
        const found = m.names.get(path);
        const i = switch (mode) {
            .read => try m.follow(path),
            .write_existing => blk: {
                try m.step();
                const i = found orelse return error.NotFound;
                if (m.inodes.items[i].kind == .link) return error.Loop;
                break :blk i;
            },
            .create_new, .read_write => blk: {
                if (found) |i| {
                    if (mode == .create_new) return error.Exists;
                    if (m.inodes.items[i].kind == .link) return error.Loop;
                    break :blk i;
                }
                try m.step();
                try m.writable(path);
                const i: u32 = @intCast(m.inodes.items.len);
                const p = m.a.dupe(u8, path) catch return error.Io;
                m.inodes.append(m.a, .{ .mode = perm, .mtime = m.tick() }) catch return error.Io;
                m.names.put(m.a, p, i) catch return error.Io;
                m.unsynced.append(m.a, .{ .set = p, .ino = i }) catch return error.Io;
                break :blk i;
            },
        };
        m.open_files.append(m.a, i) catch return error.Io;
        return @intCast(m.open_files.items.len - 1);
    }

    fn tick(m: *MemFs) i96 {
        m.clock += 1;
        return m.clock;
    }

    fn read(ctx: *anyopaque, h: fs_mod.Handle, off: u64, buf: []u8) Error!usize {
        const m = self(ctx);
        if (m.crashed) return error.Io;
        const d = m.inode(h).data;
        if (off >= d.len) return 0;
        const n = @min(buf.len, d.len - @as(usize, @intCast(off)));
        @memcpy(buf[0..n], d[@intCast(off)..][0..n]);
        return n;
    }

    fn put_at(m: *MemFs, h: fs_mod.Handle, off: u64, bytes: []const u8) Error!void {
        const n = m.inode(h);
        const at: usize = @intCast(off);
        const d = m.a.alloc(u8, @max(n.data.len, at + bytes.len)) catch return error.Io;
        @memset(d, 0);
        @memcpy(d[0..n.data.len], n.data);
        @memcpy(d[at..][0..bytes.len], bytes);
        n.data = d;
        n.mtime = m.tick();
    }

    fn write(ctx: *anyopaque, h: fs_mod.Handle, off: u64, bytes: []const u8) Error!usize {
        const m = self(ctx);
        m.step() catch |e| {
            if (m.ops - 1 == m.crash_at orelse m.fail_at orelse std.math.maxInt(usize)) try m.put_at(h, off, bytes[0 .. bytes.len / 2]);
            return e;
        };
        try m.put_at(h, off, bytes);
        return bytes.len;
    }

    fn truncate(ctx: *anyopaque, h: fs_mod.Handle, size: u64) Error!void {
        const m = self(ctx);
        try m.step();
        const n = m.inode(h);
        if (size <= n.data.len) n.data = n.data[0..@intCast(size)] else return error.Io;
        n.mtime = m.tick();
    }

    fn sync(ctx: *anyopaque, h: fs_mod.Handle) Error!void {
        const m = self(ctx);
        try m.step();
        const n = m.inode(h);
        n.durable = n.data;
    }

    fn close(ctx: *anyopaque, h: fs_mod.Handle) Error!void {
        const m = self(ctx);
        if (m.crashed) return error.Io;
        if (m.inode(h).lock == h) m.inode(h).lock = null;
        m.open_files.items[@intCast(h)] = null;
    }

    fn describe(m: *const MemFs, i: u32) fs_mod.Stat {
        const n = m.inodes.items[i];
        return .{ .kind = n.kind, .mode = n.mode, .uid = n.uid, .gid = n.gid, .nlink = n.nlink, .size = n.data.len, .mtime_ns = n.mtime, .dev = 1, .ino = i };
    }

    fn statHandle(ctx: *anyopaque, h: fs_mod.Handle) Error!fs_mod.Stat {
        const m = self(ctx);
        if (m.crashed) return error.Io;
        return m.describe(m.open_files.items[@intCast(h)].?);
    }

    fn stat(ctx: *anyopaque, path: []const u8) Error!fs_mod.Stat {
        const m = self(ctx);
        if (m.crashed) return error.Io;
        return m.describe(try m.follow(path));
    }

    fn readLink(ctx: *anyopaque, path: []const u8, buf: []u8) Error![]u8 {
        const m = self(ctx);
        if (m.crashed) return error.Io;
        const n = m.inodes.items[m.names.get(path) orelse return error.NotFound];
        if (n.kind != .link) return error.Unsupported;
        @memcpy(buf[0..n.link.len], n.link);
        return buf[0..n.link.len];
    }

    fn rename(ctx: *anyopaque, from: []const u8, to: []const u8) Error!void {
        const m = self(ctx);
        try m.step();
        try m.writable(to);
        if (m.busy) |b| if (std.mem.eql(u8, b, to)) return error.Busy;
        const i = m.names.get(from) orelse return error.NotFound;
        const f = m.a.dupe(u8, from) catch return error.Io;
        const t = m.a.dupe(u8, to) catch return error.Io;
        _ = m.names.orderedRemove(from);
        m.names.put(m.a, t, i) catch return error.Io;
        m.unsynced.append(m.a, .{ .remove = f, .set = t, .ino = i }) catch return error.Io;
    }

    fn unlink(ctx: *anyopaque, path: []const u8) Error!void {
        const m = self(ctx);
        if (!m.names.contains(path)) return if (m.crashed) error.Io else error.NotFound;
        try m.step();
        try m.writable(path);
        const p = m.a.dupe(u8, path) catch return error.Io;
        _ = m.names.orderedRemove(path);
        m.unsynced.append(m.a, .{ .remove = p }) catch return error.Io;
    }

    fn syncDir(ctx: *anyopaque, path: []const u8) Error!void {
        const m = self(ctx);
        try m.step();
        var rest: std.ArrayListUnmanaged(NameOp) = .empty;
        for (m.unsynced.items) |op| {
            if (!std.mem.eql(u8, fs_mod.dirName(op.set orelse op.remove.?), path)) {
                rest.append(m.a, op) catch return error.Io;
                continue;
            }
            if (op.remove) |p| _ = m.durable_names.orderedRemove(p);
            if (op.set) |p| m.durable_names.put(m.a, p, op.ino) catch return error.Io;
        }
        m.unsynced = rest;
    }

    fn chmod(ctx: *anyopaque, h: fs_mod.Handle, mode: u16) Error!void {
        const m = self(ctx);
        try m.step();
        m.inode(h).mode = mode;
    }

    fn chown(ctx: *anyopaque, h: fs_mod.Handle, uid: u32, gid: u32) Error!void {
        const m = self(ctx);
        try m.step();
        if (m.chown_denied) return error.AccessDenied;
        const n = m.inode(h);
        n.uid = uid;
        n.gid = gid;
        n.mode &= 0o777;
    }

    fn copyAttributes(ctx: *anyopaque, path: []const u8, to: fs_mod.Handle) Error!void {
        const m = self(ctx);
        try m.step();
        m.inode(to).attrs = m.inodes.items[try m.follow(path)].attrs;
    }

    fn lock(ctx: *anyopaque, h: fs_mod.Handle) Error!void {
        const m = self(ctx);
        if (m.crashed) return error.Io;
        if (m.inode(h).lock != null) return error.Locked;
        m.inode(h).lock = h;
    }
};
