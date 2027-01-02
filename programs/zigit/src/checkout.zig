//! Moves the working tree and the index from one set of files to another, as merge, rebase
//! and stash need it. Everything the user has changed is looked for first; if anything
//! would be overwritten, nothing is written at all.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;
const Allocator = std.mem.Allocator;
const LooseStore = @import("object/loose_store.zig").LooseStore;
const computeOid = @import("object/mod.zig").computeOid;
const index_mod = @import("index/mod.zig");
const Index = index_mod.Index;
const trees = @import("merge/trees.zig");
const Slot = trees.Slot;
const Map = trees.Map;

const mode_file = 0o100644;
const mode_exec = 0o100755;
const mode_link = 0o120000;

pub const Problem = struct {
    path: []const u8,
    kind: enum {
        /// Changed in the index, the working tree, or both.
        changed,
        /// In the way, and not tracked.
        untracked,
    },
};

pub const Context = struct {
    /// Holds everything that is made here.
    arena: Allocator,
    io: Io,
    root: Dir,
    store: *LooseStore,
    index: *Index,
    /// Whether the executable bit means something (`core.filemode`).
    exec_bit: bool = true,
    /// Whether names that differ only in case are one file (`core.ignorecase`).
    ignore_case: bool = false,
};

/// What is on disk at a path. Links are not followed.
pub const OnDisk = union(enum) {
    nothing,
    directory,
    /// Neither a file nor a link nor a directory.
    other,
    file: struct { slot: Slot, bytes: []const u8, stat: File.Stat },
};

pub fn look(arena: Allocator, io: Io, root: Dir, path: []const u8) !OnDisk {
    if (!try parentsAreDirs(io, root, path)) return .nothing;
    const st = root.statFile(io, path, .{ .follow_symlinks = false }) catch |e| switch (e) {
        error.FileNotFound, error.NotDir => return .nothing,
        else => return e,
    };
    var mode: u32 = mode_file;
    const bytes = switch (st.kind) {
        .directory => return .directory,
        .sym_link => blk: {
            mode = mode_link;
            var buf: [Dir.max_path_bytes]u8 = undefined;
            break :blk try arena.dupe(u8, buf[0..try root.readLink(io, path, &buf)]);
        },
        .file => blk: {
            if (@TypeOf(st.permissions).has_executable_bit and st.permissions.toMode() & 0o100 != 0) mode = mode_exec;
            break :blk try root.readFileAlloc(io, path, arena, .unlimited);
        },
        else => return .other,
    };
    return .{ .file = .{ .slot = .{ .mode = mode, .oid = computeOid(.blob, bytes) }, .bytes = bytes, .stat = st } };
}

/// Whether the executable bit means something in this repository (`core.filemode`).
pub fn execBit(gpa: Allocator, io: Io, git_dir: Dir) !bool {
    var cfg = try @import("config.zig").load(gpa, io, git_dir);
    defer cfg.deinit();
    return !std.ascii.eqlIgnoreCase(cfg.get("core.filemode") orelse "true", "false");
}

/// The mode that a file has for git: where the executable bit means nothing, the tracked one.
pub fn modeOnDisk(mode: u32, tracked: u32, exec_bit: bool) u32 {
    const plain = mode != mode_link and (tracked == mode_file or tracked == mode_exec);
    return if (plain and !exec_bit) tracked else mode;
}

fn parentsAreDirs(io: Io, root: Dir, path: []const u8) !bool {
    return (try notADir(io, root, path)) == null;
}

/// The first parent of `path` that is something else than a directory.
fn notADir(io: Io, root: Dir, path: []const u8) !?[]const u8 {
    var from: usize = 0;
    while (std.mem.indexOfScalarPos(u8, path, from, '/')) |slash| : (from = slash + 1) {
        const st = root.statFile(io, path[0..slash], .{ .follow_symlinks = false }) catch |e| switch (e) {
            error.FileNotFound => return null,
            else => return e,
        };
        if (st.kind != .directory) return path[0..slash];
    }
    return null;
}

fn same(a: ?Slot, b: ?Slot) bool {
    const x = a orelse return b == null;
    const y = b orelse return false;
    return x.mode == y.mode and x.oid.eql(y.oid);
}

fn onDiskIs(c: *const Context, d: Slot, want: ?Slot) bool {
    const w = want orelse return false;
    if (!d.oid.eql(w.oid)) return false;
    if (d.mode == mode_link or w.mode == mode_link) return d.mode == w.mode;
    return !c.exec_bit or (d.mode == mode_exec) == (w.mode == mode_exec);
}

pub fn indexMap(arena: Allocator, index: *const Index) !Map {
    var map: Map = .empty;
    for (index.entries.items) |e| if (e.stage() == 0) try map.put(arena, e.path, .{ .mode = e.mode, .oid = e.oid });
    return map;
}

/// Tracked files that are not as in `head`, in the index or on disk.
pub fn localChanges(c: *const Context, head: Map) ![]const Problem {
    var out: Problems = .{ .arena = c.arena };
    const staged = try indexMap(c.arena, c.index);
    var it = head.iterator();
    while (it.next()) |kv| if (!same(staged.get(kv.key_ptr.*), kv.value_ptr.*)) try out.add(kv.key_ptr.*, .changed);
    it = staged.iterator();
    while (it.next()) |kv| {
        const path = kv.key_ptr.*;
        if (!same(head.get(path), kv.value_ptr.*)) try out.add(path, .changed);
        if (kv.value_ptr.mode == trees.mode_module) continue;
        var scratch: std.heap.ArenaAllocator = .init(c.arena);
        defer scratch.deinit();
        switch (try look(scratch.allocator(), c.io, c.root, path)) {
            .file => |f| if (!onDiskIs(c, f.slot, kv.value_ptr.*)) try out.add(path, .changed),
            else => try out.add(path, .changed),
        }
    }
    return out.sorted();
}

/// Paths where the index is not as `head`.
pub fn stagedChanges(c: *const Context, head: Map) ![]const Problem {
    var out: Problems = .{ .arena = c.arena };
    const staged = try indexMap(c.arena, c.index);
    var it = head.iterator();
    while (it.next()) |kv| if (!same(staged.get(kv.key_ptr.*), kv.value_ptr.*)) try out.add(kv.key_ptr.*, .changed);
    it = staged.iterator();
    while (it.next()) |kv| if (!same(head.get(kv.key_ptr.*), kv.value_ptr.*)) try out.add(kv.key_ptr.*, .changed);
    return out.sorted();
}

const Problems = struct {
    arena: Allocator,
    set: std.StringArrayHashMapUnmanaged(Problem) = .empty,

    fn add(p: *Problems, path: []const u8, kind: @FieldType(Problem, "kind")) !void {
        const g = try p.set.getOrPut(p.arena, path);
        if (!g.found_existing) g.value_ptr.* = .{ .path = path, .kind = kind };
    }

    fn sorted(p: *Problems) []const Problem {
        std.mem.sort(Problem, p.set.values(), {}, struct {
            fn lt(_: void, a: Problem, b: Problem) bool {
                return std.mem.lessThan(u8, a.path, b.path);
            }
        }.lt);
        return p.set.values();
    }
};

const Change = struct {
    path: []const u8,
    from: ?Slot,
    /// What the working tree gets.
    to: ?Slot,
    /// Whether the index gets the same as the working tree; if not, `Move.conflicts` says what.
    plain: bool,
    /// What the working tree holds is already right.
    keep: bool = false,
};

/// A move that was found to lose nothing.
pub const Move = struct {
    changes: []Change,
    conflicts: []const trees.Conflict,
};

/// How to get from `from`, which the index should hold, to `to`.
pub fn plan(c: *const Context, from: Map, to: trees.Merged) !union(enum) { move: Move, problems: []const Problem } {
    const arena = c.arena;
    var changes: std.StringArrayHashMapUnmanaged(Change) = .empty;
    for (to.conflicts) |x| try changes.put(arena, x.path, .{ .path = x.path, .from = from.get(x.path), .to = x.file, .plain = false });
    var it = to.clean.iterator();
    while (it.next()) |kv| {
        const old = from.get(kv.key_ptr.*);
        if (!same(old, kv.value_ptr.*)) try changes.put(arena, kv.key_ptr.*, .{ .path = kv.key_ptr.*, .from = old, .to = kv.value_ptr.*, .plain = true });
    }
    var going: std.StringHashMapUnmanaged(void) = .empty;
    it = from.iterator();
    while (it.next()) |kv| if (!to.clean.contains(kv.key_ptr.*)) {
        const g = try changes.getOrPut(arena, kv.key_ptr.*);
        if (!g.found_existing) g.value_ptr.* = .{ .path = kv.key_ptr.*, .from = kv.value_ptr.*, .to = null, .plain = true };
        if (g.value_ptr.to == null) {
            try going.put(arena, kv.key_ptr.*, {});
            if (c.ignore_case) try going.put(arena, try std.ascii.allocLowerString(arena, kv.key_ptr.*), {});
        }
    };

    const staged = try indexMap(arena, c.index);
    var out: Problems = .{ .arena = arena };
    for (changes.values()) |*x| {
        const in_index = staged.get(x.path);
        // The user may have done already what the move would do.
        if (!same(in_index, x.from) and !(x.plain and same(in_index, x.to))) {
            try out.add(x.path, .changed);
            continue;
        }
        if (isModule(x.from) or isModule(x.to)) {
            x.keep = true;
            continue;
        }
        if (same(x.from, x.to)) {
            // A conflict that leaves our file as it is. A change in it would get lost later,
            // when the user settles the conflict or goes back.
            x.keep = true;
            var scratch: std.heap.ArenaAllocator = .init(arena);
            defer scratch.deinit();
            const as_is = switch (try look(scratch.allocator(), c.io, c.root, x.path)) {
                .file => |f| onDiskIs(c, f.slot, in_index),
                else => false,
            };
            if (!as_is) try out.add(x.path, .changed);
            continue;
        }
        if (x.to != null) if (try notADir(c.io, c.root, x.path)) |parent| {
            // Nothing below a file or link can be on disk. It has to go, and is checked itself.
            if (!going.contains(parent)) try out.add(parent, .untracked);
            continue;
        };
        var scratch: std.heap.ArenaAllocator = .init(arena);
        defer scratch.deinit();
        switch (try look(scratch.allocator(), c.io, c.root, x.path)) {
            .nothing => x.keep = x.to == null,
            .file => |f| {
                // Under another case this is a file that goes away, and is checked as that.
                if (x.from == null and c.ignore_case and going.contains(try std.ascii.allocLowerString(scratch.allocator(), x.path))) continue;
                if (onDiskIs(c, f.slot, x.to)) {
                    x.keep = true;
                } else if (x.from == null) {
                    try out.add(x.path, .untracked);
                } else if (!onDiskIs(c, f.slot, in_index)) {
                    try out.add(x.path, .changed);
                }
            },
            .directory => if (x.to == null) {
                x.keep = true;
            } else if (try foreign(c, going, x.path)) |p| try out.add(p, .untracked),
            .other => try out.add(x.path, if (x.from == null) .untracked else .changed),
        }
    }
    if (out.set.count() > 0) return .{ .problems = out.sorted() };

    // Nothing is written until all that has to be written can be read.
    for (changes.values()) |x| if (!x.keep and x.to != null) {
        var o = try c.store.read(arena, x.to.?.oid);
        defer o.deinit(arena);
        if (o.kind != .blob) return error.NotABlob;
    };
    return .{ .move = .{ .changes = changes.values(), .conflicts = to.conflicts } };
}

fn isModule(s: ?Slot) bool {
    return s != null and s.?.mode == trees.mode_module;
}

/// A file below `path` that does not go away by itself.
fn foreign(c: *const Context, going: std.StringHashMapUnmanaged(void), path: []const u8) !?[]const u8 {
    var dir = try c.root.openDir(c.io, path, .{ .iterate = true });
    defer dir.close(c.io);
    var it = dir.iterate();
    while (try it.next(c.io)) |e| {
        const name = try std.fmt.allocPrint(c.arena, "{s}/{s}", .{ path, e.name });
        if (e.kind == .directory) {
            if (try foreign(c, going, name)) |p| return p;
        } else if (!going.contains(name)) return name;
    }
    return null;
}

/// Carry out what `plan` found to be safe, and save the index to `git_dir`. With
/// `leave_unstaged`, what was tracked stays in the index as it is, unless there are conflicts.
pub fn carryOut(c: *const Context, git_dir: Dir, m: Move, leave_unstaged: bool) !void {
    for (m.changes) |x| if (x.to == null and !x.keep) try remove(c, x.path);
    // Links come last, so that nothing is ever written through one.
    for ([_]bool{ false, true }) |links| for (m.changes) |x| if (!x.keep) if (x.to) |to| if ((to.mode == mode_link) == links) try put(c, x.path, to);

    const old = c.index;
    var new: Index = .empty(c.arena);
    var changed: std.StringHashMapUnmanaged(void) = .empty;
    const unstaged = leave_unstaged and m.conflicts.len == 0;
    for (m.changes) |x| if (!(unstaged and x.from != null)) try changed.put(c.arena, x.path, {});
    for (old.entries.items) |e| if (!changed.contains(e.path)) try new.append(e);
    for (m.changes) |x| if (x.plain and changed.contains(x.path)) if (x.to) |to| try new.append(try entry(c, x.path, to, 0));
    for (m.conflicts) |x| for (x.stages, 1..) |s, stage| if (s) |slot| try new.append(index_mod.Entry.without(x.path, slot.mode, slot.oid, @intCast(stage)));
    try new.save(c.io, git_dir);
}

fn remove(c: *const Context, path: []const u8) !void {
    c.root.deleteFile(c.io, path) catch |e| switch (e) {
        error.FileNotFound => {},
        else => return e,
    };
    var p = path;
    while (std.fs.path.dirnamePosix(p)) |d| : (p = d) c.root.deleteDir(c.io, d) catch return;
}

fn put(c: *const Context, path: []const u8, to: Slot) !void {
    const o = try c.store.read(c.arena, to.oid);
    defer c.arena.free(o.payload);
    if (std.fs.path.dirnamePosix(path)) |d| try c.root.createDirPath(c.io, d);
    c.root.deleteFile(c.io, path) catch |e| switch (e) {
        error.FileNotFound => {},
        // Macs say PermissionDenied for a directory. It has nothing in it but directories.
        error.IsDir, error.PermissionDenied, error.AccessDenied => try removeEmpty(c, path),
        else => return e,
    };
    if (to.mode == mode_link) {
        if (c.root.symLink(c.io, o.payload, path, .{})) return else |e| switch (e) {
            // Windows allows links only to some users. Git writes a file with the target, too.
            error.AccessDenied, error.PermissionDenied => {},
            else => return e,
        }
    }
    var f = try c.root.createFile(c.io, path, .{
        .exclusive = true,
        .permissions = if (to.mode == mode_exec) .executable_file else .default_file,
    });
    defer f.close(c.io);
    try f.writeStreamingAll(c.io, o.payload);
}

fn removeEmpty(c: *const Context, path: []const u8) !void {
    {
        var dir = try c.root.openDir(c.io, path, .{ .iterate = true });
        defer dir.close(c.io);
        var it = dir.iterate();
        while (try it.next(c.io)) |e| try removeEmpty(c, try std.fmt.allocPrint(c.arena, "{s}/{s}", .{ path, e.name }));
    }
    try c.root.deleteDir(c.io, path);
}

/// An index entry with the times and size of the file on disk, so that git need not read it.
fn entry(c: *const Context, path: []const u8, slot: Slot, stage: u2) !index_mod.Entry {
    var e: index_mod.Entry = .without(path, slot.mode, slot.oid, stage);
    if (slot.mode == trees.mode_module) return e;
    const st = c.root.statFile(c.io, path, .{ .follow_symlinks = false }) catch return e;
    e.takeStat(st);
    return e;
}
