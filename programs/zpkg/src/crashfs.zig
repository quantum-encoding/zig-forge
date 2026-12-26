//! A filesystem in memory for tests, which can be cut off at any write and then shows what a disk
//! might hold.
//!
//! Every change is logged. `sync` settles the data written to one file, `syncDir` the names in one
//! directory, and nothing else settles anything. After a cut, settled changes are there; of the rest,
//! depending on the model,
//!   .ordered     everything before the cut is there (Zigix: writes go to the disk in order)
//!   .unordered   any subset is there, in order, and writes may be torn (a disk with a cache, a
//!                filesystem that makes no promise beyond POSIX)

const std = @import("std");
const vfs = @import("vfs.zig");
const Error = vfs.Error;
const Allocator = std.mem.Allocator;

/// `sectors` is `unordered`, and a write that is torn is so between two sectors of the file, as on a disk.
pub const Model = enum { ordered, unordered, sectors };

const Node = struct {
    kind: vfs.Kind,
    mode: u16 = 0o755,
    data: std.ArrayList(u8) = .empty,
    target: []const u8 = "",
    names: std.array_hash_map.String(u32) = .empty,
};

const Op = struct {
    settled: bool = false,
    what: union(enum) {
        add: struct { dir: u32, name: []const u8, ino: u32, kind: vfs.Kind, mode: u16, target: []const u8 },
        remove: struct { dir: u32, name: []const u8 },
        write: struct { ino: u32, offset: u64, bytes: []const u8 },
        set_len: struct { ino: u32, len: u64 },
    },
};

pub const CrashFs = struct {
    arena: Allocator,
    nodes: std.ArrayList(Node) = .empty,
    log: std.ArrayList(Op) = .empty,
    /// Changes, and flushes that have something to do, that still succeed; then every operation fails.
    budget: usize = std.math.maxInt(usize),
    cut: bool = false,
    /// Bytes left on the disk; a name takes `name_room`. Not known to `settle` and `afterCut`.
    room: usize = std.math.maxInt(usize),
    /// What changes now is in /run, in memory, and takes nothing of the disk.
    in_memory: bool = false,
    /// Names that can still be made, on a disk that runs out of inodes.
    names: usize = std.math.maxInt(usize),
    /// Flushes fail for want of room, as where blocks are given out late.
    sync_full: bool = false,
    /// Nothing but /run can be changed.
    read_only: bool = false,

    pub fn init(arena: Allocator) !CrashFs {
        var self: CrashFs = .{ .arena = arena };
        try self.nodes.append(arena, .{ .kind = .dir });
        return self;
    }

    pub fn fs(self: *CrashFs) vfs.Fs {
        return .{ .ctx = self, .vtable = &.{
            .mkdir = mkdir,
            .createNew = createNew,
            .openWrite = openWrite,
            .openRead = openAny,
            .read = read,
            .write = write,
            .setLen = setLen,
            .sync = sync,
            .close = close,
            .symlink = symlink,
            .readLink = readLink,
            .replaceLink = replaceLink,
            .lstat = lstat,
            .list = list,
            .unlink = unlink,
            .rmdir = rmdir,
            .syncDir = syncDir,
            .syncAll = syncAll,
            .mkdirOwn = mkdirOwn,
            .ownAs = ownAs,
        } };
    }

    /// The disk after the power came back, in a filesystem of its own. `/run` starts empty.
    pub fn afterCut(self: *CrashFs, arena: Allocator, model: Model, random: std.Random) !CrashFs {
        var out = try CrashFs.init(arena);
        while (out.nodes.items.len < self.nodes.items.len) try out.nodes.append(arena, .{ .kind = .other });
        for (self.log.items) |op| {
            var torn = false;
            if (!op.settled and model != .ordered) switch (random.uintLessThan(u8, 4)) {
                0, 1 => continue,
                2 => torn = true,
                else => {},
            };
            switch (op.what) {
                .write => |w| if (torn) {
                    var some = random.uintAtMost(usize, w.bytes.len);
                    if (model == .sectors) some = (@as(usize, @intCast(w.offset)) + some) / 512 * 512 -| @as(usize, @intCast(w.offset));
                    try out.apply(.{ .write = .{ .ino = w.ino, .offset = w.offset, .bytes = w.bytes[0..some] } });
                    continue;
                },
                else => {},
            }
            try out.apply(op.what);
        }
        for (out.nodes.items) |*n| if (n.kind == .other) {
            n.kind = .file;
        };
        if (out.nodes.items[0].names.get("run")) |run| out.nodes.items[run].names = .empty;
        return out.settle(arena);
    }

    /// Forget the history: the present content is the disk's.
    pub fn settle(self: *CrashFs, arena: Allocator) !CrashFs {
        var out: CrashFs = .{ .arena = arena };
        for (self.nodes.items) |n| {
            var names: std.array_hash_map.String(u32) = .empty;
            for (n.names.keys(), n.names.values()) |k, v| try names.put(arena, try arena.dupe(u8, k), v);
            var data: std.ArrayList(u8) = .empty;
            try data.appendSlice(arena, n.data.items);
            try out.nodes.append(arena, .{ .kind = n.kind, .mode = n.mode, .data = data, .target = try arena.dupe(u8, n.target), .names = names });
        }
        for (out.nodes.items, 0..) |n, i| {
            for (n.names.keys(), n.names.values()) |name, ino| {
                const c = out.nodes.items[ino];
                try out.log.append(arena, .{ .settled = true, .what = .{ .add = .{ .dir = @intCast(i), .name = name, .ino = ino, .kind = c.kind, .mode = c.mode, .target = c.target } } });
            }
            if (n.data.items.len != 0)
                try out.log.append(arena, .{ .settled = true, .what = .{ .write = .{ .ino = @intCast(i), .offset = 0, .bytes = try arena.dupe(u8, n.data.items) } } });
        }
        return out;
    }

    fn apply(self: *CrashFs, what: @FieldType(Op, "what")) !void {
        const a = self.arena;
        switch (what) {
            .add => |o| {
                const n = &self.nodes.items[o.ino];
                if (n.kind == .other) {
                    n.kind = o.kind;
                    n.mode = o.mode;
                    n.target = o.target;
                }
                try self.nodes.items[o.dir].names.put(a, o.name, o.ino);
            },
            .remove => |o| _ = self.nodes.items[o.dir].names.orderedRemove(o.name),
            .write => |o| {
                const n = &self.nodes.items[o.ino];
                const end: usize = @intCast(o.offset + o.bytes.len);
                if (n.data.items.len < end) {
                    const from = n.data.items.len;
                    try n.data.resize(a, end);
                    @memset(n.data.items[from..], 0);
                }
                @memcpy(n.data.items[@intCast(o.offset)..end], o.bytes);
            },
            .set_len => |o| {
                const n = &self.nodes.items[o.ino];
                const from = n.data.items.len;
                try n.data.resize(a, @intCast(o.len));
                if (o.len > from) @memset(n.data.items[from..], 0);
            },
        }
    }

    fn change(self: *CrashFs, what: @FieldType(Op, "what")) Error!void {
        if (self.budget == 0) self.cut = true;
        if (self.cut) return error.IoFailed;
        self.takeRoom(what) catch |e| {
            // As much of a write as there is room for is there.
            if (what == .write and self.room != 0) {
                const w = what.write;
                const has = self.nodes.items[w.ino].data.items.len + self.room;
                if (has > w.offset) try self.change(.{ .write = .{ .ino = w.ino, .offset = w.offset, .bytes = w.bytes[0..@intCast(has - w.offset)] } });
            }
            return e;
        };
        self.budget -= 1;
        try self.log.append(self.arena, .{ .what = what });
        try self.apply(what);
    }

    /// Of what `dir` (or everything, for null) has in names, and the file `ino` in content. The power may
    /// fail before it as before any change.
    fn flush(self: *CrashFs, names: bool, of_node: ?u32) Error!void {
        if (self.cut) return error.IoFailed;
        var counted = false;
        for (self.log.items) |*op| {
            const node: u32 = switch (op.what) {
                .add => |o| if (names) o.dir else continue,
                .remove => |o| if (names) o.dir else continue,
                .write => |o| if (!names) o.ino else continue,
                .set_len => |o| if (!names) o.ino else continue,
            };
            if (op.settled or (of_node != null and node != of_node.?)) continue;
            if (!counted) {
                if (self.budget == 0) {
                    self.cut = true;
                    return error.IoFailed;
                }
                self.budget -= 1;
                counted = true;
            }
            op.settled = true;
        }
    }

    const name_room = 64;

    fn takeRoom(self: *CrashFs, what: @FieldType(Op, "what")) Error!void {
        if (self.in_memory) return;
        const nodes = self.nodes.items;
        if (what == .add and self.names == 0) return error.NoSpaceLeft;
        const needs: usize, const gives: usize = switch (what) {
            .add => .{ name_room, 0 },
            .remove => |o| .{ 0, name_room + nodes[nodes[o.dir].names.get(o.name).?].data.items.len },
            .write => |o| .{ @as(usize, @intCast(o.offset + o.bytes.len)) -| nodes[o.ino].data.items.len, 0 },
            .set_len => |o| .{ @as(usize, @intCast(o.len)) -| nodes[o.ino].data.items.len, nodes[o.ino].data.items.len -| @as(usize, @intCast(o.len)) },
        };
        if (needs > self.room) return error.NoSpaceLeft;
        self.room = self.room - needs +| gives;
        if (what == .add) self.names -= 1;
        if (what == .remove) self.names +|= 1;
    }

    fn walk(self: *CrashFs, path: []const u8, follow_last: bool, depth: usize) Error!?u32 {
        if (depth > 16) return error.IoFailed;
        var at: u32 = 0;
        var it = std.mem.tokenizeScalar(u8, path, '/');
        while (it.next()) |part| {
            if (self.nodes.items[at].kind != .dir) return null;
            const next = self.nodes.items[at].names.get(part) orelse return null;
            const n = self.nodes.items[next];
            if (n.kind == .link and (follow_last or it.peek() != null)) {
                const here = path[0 .. @intFromPtr(part.ptr) - @intFromPtr(path.ptr)];
                const base = if (std.mem.startsWith(u8, n.target, "/")) "" else here;
                const whole = try std.fmt.allocPrint(self.arena, "{s}/{s}/{s}", .{ base, n.target, it.rest() });
                return self.walk(try self.lexical(whole), follow_last, depth + 1);
            }
            at = next;
        }
        return at;
    }

    fn lexical(self: *CrashFs, path: []const u8) Error![]const u8 {
        var parts: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeScalar(u8, path, '/');
        while (it.next()) |p| {
            if (std.mem.eql(u8, p, ".")) continue;
            if (std.mem.eql(u8, p, "..")) {
                _ = parts.pop();
            } else try parts.append(self.arena, p);
        }
        return std.mem.join(self.arena, "/", parts.items);
    }

    fn of(ctx: *anyopaque) *CrashFs {
        return @ptrCast(@alignCast(ctx));
    }

    fn add(self: *CrashFs, path: []const u8, kind: vfs.Kind, mode: u16, target: []const u8) Error!u32 {
        if (self.cut) return error.IoFailed;
        try self.writable(path);
        const dir = try self.walk(vfs.parentOf(path), true, 0) orelse return error.FileNotFound;
        if (self.nodes.items[dir].kind != .dir) return error.NotDir;
        const name = path[if (std.mem.lastIndexOfScalar(u8, path, '/')) |s| s + 1 else 0..];
        if (self.nodes.items[dir].names.contains(name)) return error.PathAlreadyExists;
        const ino: u32 = @intCast(self.nodes.items.len);
        try self.nodes.append(self.arena, .{ .kind = .other });
        const a = self.arena;
        self.in_memory = inMemory(path);
        defer self.in_memory = false;
        try self.change(.{ .add = .{ .dir = dir, .name = try a.dupe(u8, name), .ino = ino, .kind = kind, .mode = mode, .target = try a.dupe(u8, target) } });
        return ino;
    }

    fn inMemory(path: []const u8) bool {
        return std.mem.startsWith(u8, path, "run/");
    }

    fn mkdir(ctx: *anyopaque, path: []const u8) Error!void {
        _ = try of(ctx).add(path, .dir, 0o755, "");
    }
    fn mkdirOwn(ctx: *anyopaque, path: []const u8) Error!void {
        _ = try of(ctx).add(path, .dir, 0o700, "");
    }
    /// Not a change that a cut can undo: nothing here asks for the mode afterwards but the tests.
    fn ownAs(ctx: *anyopaque, from: vfs.Handle, to: vfs.Handle) Error!void {
        const nodes = of(ctx).nodes.items;
        // Never after something is in it: it may be nobody else's business.
        if (nodes[@intCast(to)].data.items.len != 0 or nodes[@intCast(to)].mode != 0o600) return error.IoFailed;
        nodes[@intCast(to)].mode = nodes[@intCast(from)].mode;
    }
    fn createNew(ctx: *anyopaque, path: []const u8, mode: u16) Error!vfs.Handle {
        return try of(ctx).add(path, .file, mode, "");
    }
    fn writable(self: *CrashFs, path: []const u8) Error!void {
        if (self.read_only and !std.mem.startsWith(u8, path, "run/")) return error.ReadOnly;
    }
    fn openWrite(ctx: *anyopaque, path: []const u8) Error!vfs.Handle {
        try of(ctx).writable(path);
        return openAny(ctx, path);
    }
    fn openAny(ctx: *anyopaque, path: []const u8) Error!vfs.Handle {
        const self = of(ctx);
        if (self.cut) return error.IoFailed;
        const ino = try self.walk(path, false, 0) orelse return error.FileNotFound;
        return if (self.nodes.items[ino].kind == .file) ino else error.FileNotFound;
    }
    fn read(ctx: *anyopaque, h: vfs.Handle, offset: u64, buf: []u8) Error!usize {
        const data = of(ctx).nodes.items[@intCast(h)].data.items;
        if (offset >= data.len) return 0;
        const n = @min(buf.len, data.len - @as(usize, @intCast(offset)));
        @memcpy(buf[0..n], data[@intCast(offset)..][0..n]);
        return n;
    }
    fn write(ctx: *anyopaque, h: vfs.Handle, offset: u64, bytes: []const u8) Error!void {
        const self = of(ctx);
        return self.change(.{ .write = .{ .ino = @intCast(h), .offset = offset, .bytes = try self.arena.dupe(u8, bytes) } });
    }
    fn setLen(ctx: *anyopaque, h: vfs.Handle, len: u64) Error!void {
        return of(ctx).change(.{ .set_len = .{ .ino = @intCast(h), .len = len } });
    }
    fn sync(ctx: *anyopaque, h: vfs.Handle) Error!void {
        const self = of(ctx);
        if (self.cut) return error.IoFailed;
        if (self.sync_full) return error.NoSpaceLeft;
        return self.flush(false, @intCast(h));
    }
    fn close(_: *anyopaque, _: vfs.Handle) void {}
    fn symlink(ctx: *anyopaque, target: []const u8, path: []const u8) Error!void {
        _ = try of(ctx).add(path, .link, 0o777, target);
    }
    fn readLink(ctx: *anyopaque, a: Allocator, path: []const u8) Error![]const u8 {
        const self = of(ctx);
        const ino = try self.walk(path, false, 0) orelse return error.FileNotFound;
        if (self.nodes.items[ino].kind != .link) return error.FileNotFound;
        return a.dupe(u8, self.nodes.items[ino].target);
    }
    fn replaceLink(ctx: *anyopaque, target: []const u8, path: []const u8) Error!void {
        const self = of(ctx);
        if (try self.walk(path, false, 0) != null) try unlink(ctx, path);
        try symlink(ctx, target, path);
    }
    fn lstat(ctx: *anyopaque, path: []const u8) Error!?vfs.Stat {
        const self = of(ctx);
        if (self.cut) return error.IoFailed;
        const ino = try self.walk(path, false, 0) orelse return null;
        const n = self.nodes.items[ino];
        return .{ .kind = n.kind, .size = n.data.items.len, .mode = n.mode };
    }
    fn list(ctx: *anyopaque, a: Allocator, path: []const u8) Error![]vfs.Entry {
        const self = of(ctx);
        const ino = try self.walk(path, true, 0) orelse return error.FileNotFound;
        const n = self.nodes.items[ino];
        if (n.kind != .dir) return error.NotDir;
        const out = try a.alloc(vfs.Entry, n.names.count());
        for (n.names.keys(), n.names.values(), out) |name, child, *e|
            e.* = .{ .name = try a.dupe(u8, name), .kind = self.nodes.items[child].kind };
        return out;
    }
    fn removeName(self: *CrashFs, path: []const u8, dir_wanted: bool) Error!void {
        if (self.cut) return error.IoFailed;
        try self.writable(path);
        const dir = try self.walk(vfs.parentOf(path), true, 0) orelse return error.FileNotFound;
        const name = path[if (std.mem.lastIndexOfScalar(u8, path, '/')) |s| s + 1 else 0..];
        const ino = self.nodes.items[dir].names.get(name) orelse return error.FileNotFound;
        const n = self.nodes.items[ino];
        if (dir_wanted and n.kind != .dir) return error.NotDir;
        if (!dir_wanted and n.kind == .dir) return error.IsDir;
        if (dir_wanted and n.names.count() != 0) return error.DirNotEmpty;
        self.in_memory = inMemory(path);
        defer self.in_memory = false;
        try self.change(.{ .remove = .{ .dir = dir, .name = try self.arena.dupe(u8, name) } });
    }
    fn unlink(ctx: *anyopaque, path: []const u8) Error!void {
        return of(ctx).removeName(path, false);
    }
    fn rmdir(ctx: *anyopaque, path: []const u8) Error!void {
        return of(ctx).removeName(path, true);
    }
    fn syncDir(ctx: *anyopaque, path: []const u8) Error!void {
        const self = of(ctx);
        if (self.cut) return error.IoFailed;
        const ino = try self.walk(path, true, 0) orelse return error.FileNotFound;
        return self.flush(true, ino);
    }
    /// Not what is in files: nothing may count on that.
    fn syncAll(ctx: *anyopaque, _: []const []const u8) Error!void {
        const self = of(ctx);
        if (self.cut) return error.IoFailed;
        return self.flush(true, null);
    }
};
