// `zigit diff [--cached|--staged] [COMMIT [COMMIT]] [--] [path...]`
//
// Default mode:           workdir vs index   (what `add` would stage)
// COMMIT:                 workdir vs that commit (HEAD: what `commit -a` would record)
// --cached / --staged:    index vs HEAD tree (what `commit` would record), or vs COMMIT
// COMMIT COMMIT, or COMMIT..COMMIT: the second vs the first
//
// We iterate every path that appears on at least one side, run Myers
// over the line slices, and emit a unified diff per file using the
// renderer in `diff/unified.zig`.
//
// A path argument names a file or a folder, from the top of the work
// tree. There are no globs. One that names nothing is refused, so that
// a mistake does not look like "no changes".

const std = @import("std");
const Io = std.Io;
const File = Io.File;
const Dir = Io.Dir;
const zigit = @import("zigit");
const args_mod = @import("args.zig");

pub fn run(allocator: std.mem.Allocator, io: Io, args: []const []const u8) !void {
    var cached = false;
    var pathspecs: std.ArrayListUnmanaged([]const u8) = .empty;
    defer pathspecs.deinit(allocator);

    // How many of `pathspecs` stand before `--`: the first of them may be commits.
    var maybe: ?usize = null;
    for (args) |a| {
        const options = maybe == null;
        if (options and std.mem.eql(u8, a, "--")) {
            maybe = pathspecs.items.len;
        } else if (options and (std.mem.eql(u8, a, "--cached") or std.mem.eql(u8, a, "--staged"))) {
            cached = true;
        } else if (options and a.len > 1 and a[0] == '-') {
            args_mod.refuse(io, "zigit diff: option '{s}' is not supported", .{a});
        } else try pathspecs.append(allocator, a);
    }

    var repo = try zigit.Repository.discover(allocator, io);
    defer repo.deinit();
    var store = repo.looseStore();

    var commits: [2]zigit.Oid = undefined;
    var named: usize = 0;
    var taken: usize = 0;
    while (taken < maybe orelse pathspecs.items.len and try commitsOf(allocator, io, &repo, &store, pathspecs.items[taken], &commits, &named)) {
        if (maybe == null) args_mod.onlyACommit(io, pathspecs.items[taken]);
        taken += 1;
    }
    if (cached and named > 1) args_mod.refuse(io, "zigit diff: '{s}' compares the index with one commit", .{"--cached"});
    const paths = pathspecs.items[taken..];
    for (paths) |*p| {
        const path = std.mem.trimEnd(u8, if (std.mem.startsWith(u8, p.*, "./")) p.*[2..] else p.*, "/");
        p.* = if (std.mem.eql(u8, path, ".")) "" else path;
    }

    // Subtle .gitmodules notice — submodules aren't supported in v1.
    // Same warning is emitted by `zigit status`.
    {
        var wr = openWorkRoot(io, &repo) catch null;
        if (wr) |*w| {
            defer w.close(io);
            if (w.access(io, ".gitmodules", .{})) {
                try File.stderr().writeStreamingAll(
                    io,
                    "warning: this repository contains submodules, which zigit currently ignores\n",
                );
            } else |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            }
        }
    }

    // The commit to compare with: HEAD's, if none is named. Before the first commit there is none.
    var first_map: std.StringHashMapUnmanaged(PathOid) = .empty;
    defer freePathOidMap(allocator, &first_map);
    if (if (named > 0) commits[0] else try zigit.refs.tryResolve(allocator, io, repo.git_dir, zigit.refs.head_path)) |c| first_map = try buildCommitMap(allocator, &store, c);
    var second_map: std.StringHashMapUnmanaged(PathOid) = .empty;
    defer freePathOidMap(allocator, &second_map);
    if (named > 1) second_map = try buildCommitMap(allocator, &store, commits[1]);

    var index = try zigit.Index.load(allocator, io, repo.git_dir);
    defer index.deinit();
    var index_map: std.StringHashMapUnmanaged(PathOid) = .empty;
    defer index_map.deinit(allocator);
    // Of an unmerged file our side is shown, against which the user is resolving it.
    for (index.entries.items) |e| if (e.stage() == 0 or e.stage() == 2) try index_map.put(allocator, e.path, .{ .mode = e.mode, .oid = e.oid });

    for (paths) |ps| {
        if (names(first_map, ps) or names(second_map, ps) or names(index_map, ps)) continue;
        args_mod.say(io, "fatal: '{s}' is neither a commit nor a tracked path", .{ps});
        std.process.exit(128);
    }

    if (cached) {
        // before = the commit's tree, after = index
        try renderDiffs(allocator, io, &store, first_map, index_map, null, null, true, paths);
    } else if (named > 1) {
        try renderDiffs(allocator, io, &store, first_map, second_map, null, null, true, paths);
    } else {
        // before = index or the commit's tree, after = workdir (read from disk)
        var work_root = try openWorkRoot(io, &repo);
        defer work_root.close(io);
        var empty_after: std.StringHashMapUnmanaged(PathOid) = .empty;
        defer empty_after.deinit(allocator);
        try renderDiffs(allocator, io, &store, if (named == 1) first_map else index_map, empty_after, index_map, work_root, try zigit.checkout.execBit(allocator, io, repo.git_dir), paths);
    }
}

/// Takes `a` for one commit, or two as A..B. False if it is none.
fn commitsOf(allocator: std.mem.Allocator, io: Io, repo: *zigit.Repository, store: *zigit.LooseStore, a: []const u8, commits: *[2]zigit.Oid, named: *usize) !bool {
    if (std.mem.indexOf(u8, a, "..")) |dots| if (named.* == 0 and a.len > 2) {
        const sides = [2][]const u8{ a[0..dots], a[dots + 2 ..] };
        for (sides, commits) |side, *c| c.* = zigit.revision.resolve(allocator, io, repo.git_dir, store, if (side.len == 0) "HEAD" else side) catch |e| switch (e) {
            error.ObjectNotFound => return false,
            else => return e,
        };
        named.* = 2;
        return true;
    };
    if (named.* == 2) return false;
    commits[named.*] = zigit.revision.resolve(allocator, io, repo.git_dir, store, a) catch |e| switch (e) {
        error.ObjectNotFound => return false,
        else => return e,
    };
    named.* += 1;
    return true;
}

/// Whether `path` is the file `spec`, or in the folder `spec`.
fn under(path: []const u8, spec: []const u8) bool {
    if (spec.len == 0) return true;
    return std.mem.startsWith(u8, path, spec) and (path.len == spec.len or path[spec.len] == '/');
}

fn names(map: std.StringHashMapUnmanaged(PathOid), spec: []const u8) bool {
    if (spec.len == 0) return true;
    var it = map.keyIterator();
    while (it.next()) |k| if (under(k.*, spec)) return true;
    return false;
}

const PathOid = struct { mode: u32, oid: zigit.Oid };

fn buildCommitMap(allocator: std.mem.Allocator, store: *zigit.LooseStore, commit_oid: zigit.Oid) !std.StringHashMapUnmanaged(PathOid) {
    var map: std.StringHashMapUnmanaged(PathOid) = .empty;
    errdefer freePathOidMap(allocator, &map);

    var commit_obj = try store.read(allocator, commit_oid);
    defer commit_obj.deinit(allocator);
    if (commit_obj.kind != .commit) return error.NotACommit;

    var parsed = try zigit.object.commit.parse(allocator, commit_obj.payload);
    defer parsed.deinit(allocator);

    const Reader = struct {
        s: *zigit.LooseStore,
        a: std.mem.Allocator,
        fn read(self: @This(), oid: zigit.Oid) ![]const u8 {
            const loaded = try self.s.read(self.a, oid);
            return loaded.payload;
        }
    };
    const leaves = try zigit.object.tree.walkRecursive(
        allocator,
        parsed.tree_oid,
        Reader{ .s = store, .a = allocator },
        Reader.read,
    );
    defer zigit.object.tree.freeLeaves(allocator, leaves);

    for (leaves) |l| {
        const owned_path = try allocator.dupe(u8, l.path);
        try map.put(allocator, owned_path, .{ .mode = l.mode, .oid = l.oid });
    }
    return map;
}

fn freePathOidMap(allocator: std.mem.Allocator, map: *std.StringHashMapUnmanaged(PathOid)) void {
    var it = map.keyIterator();
    while (it.next()) |k| allocator.free(k.*);
    map.deinit(allocator);
}

fn openWorkRoot(io: Io, repo: *zigit.Repository) !Dir {
    const work_root = std.fs.path.dirname(repo.git_dir_path) orelse return error.NoWorkTree;
    return try Dir.openDirAbsolute(io, work_root, .{});
}

fn lessStr(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn renderDiffs(
    allocator: std.mem.Allocator,
    io: Io,
    store: *zigit.LooseStore,
    before: std.StringHashMapUnmanaged(PathOid),
    after_map: std.StringHashMapUnmanaged(PathOid),
    /// What is tracked in the workdir.
    tracked: ?std.StringHashMapUnmanaged(PathOid),
    workdir_opt: ?Dir,
    exec_bit: bool,
    pathspecs: []const []const u8,
) !void {
    // Build the union of paths to consider.
    var paths_set: std.StringHashMapUnmanaged(void) = .empty;
    defer paths_set.deinit(allocator);

    var b_iter = before.iterator();
    while (b_iter.next()) |kv| try paths_set.put(allocator, kv.key_ptr.*, {});
    var a_iter = after_map.iterator();
    while (a_iter.next()) |kv| try paths_set.put(allocator, kv.key_ptr.*, {});
    if (tracked) |t| {
        var t_iter = t.keyIterator();
        while (t_iter.next()) |k| try paths_set.put(allocator, k.*, {});
    }

    var paths: std.ArrayListUnmanaged([]const u8) = .empty;
    defer paths.deinit(allocator);
    var ps_iter = paths_set.iterator();
    while (ps_iter.next()) |kv| try paths.append(allocator, kv.key_ptr.*);

    if (pathspecs.len > 0) {
        var filtered: std.ArrayListUnmanaged([]const u8) = .empty;
        defer filtered.deinit(allocator);
        for (paths.items) |p| {
            for (pathspecs) |ps| if (under(p, ps)) {
                try filtered.append(allocator, p);
                break;
            };
        }
        std.mem.swap(std.ArrayListUnmanaged([]const u8), &paths, &filtered);
    }

    std.mem.sort([]const u8, paths.items, {}, lessStr);

    var allocating: std.Io.Writer.Allocating = try .initCapacity(allocator, 4096);
    defer allocating.deinit();
    const out = File.stdout();

    for (paths.items) |path| {
        allocating.clearRetainingCapacity();
        try renderOnePath(
            allocator,
            io,
            &allocating.writer,
            store,
            before.get(path),
            after_map.get(path),
            workdir_opt,
            exec_bit,
            path,
        );
        if (allocating.written().len > 0) {
            try out.writeStreamingAll(io, allocating.written());
        }
    }
}

fn renderOnePath(
    allocator: std.mem.Allocator,
    io: Io,
    out: *std.Io.Writer,
    store: *zigit.LooseStore,
    before_opt: ?PathOid,
    after_map_opt: ?PathOid,
    workdir_opt: ?Dir,
    exec_bit: bool,
    path: []const u8,
) !void {
    const before_bytes: ?[]u8 = if (before_opt) |bp| try loadBlobBytes(allocator, store, bp.oid) else null;
    defer if (before_bytes) |b| allocator.free(b);

    var after_bytes: ?[]u8 = null;
    var after_oid_opt: ?zigit.Oid = null;
    var after_mode: u32 = 0o100644;

    if (after_map_opt) |ap| {
        after_bytes = try loadBlobBytes(allocator, store, ap.oid);
        after_oid_opt = ap.oid;
        after_mode = ap.mode;
    } else if (workdir_opt) |wd| {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        switch (try zigit.checkout.look(arena.allocator(), io, wd, path)) {
            .file => |f| {
                after_bytes = try allocator.dupe(u8, f.bytes);
                after_oid_opt = f.slot.oid;
                after_mode = if (before_opt) |bp| zigit.checkout.modeOnDisk(f.slot.mode, bp.mode, exec_bit) else f.slot.mode;
            },
            .nothing, .directory, .other => {},
        }
    }
    defer if (after_bytes) |b| allocator.free(b);

    // Identical → no diff.
    if (before_opt) |bp| {
        if (after_oid_opt) |a_oid| {
            if (bp.oid.eql(a_oid) and bp.mode == after_mode) return;
        }
    }
    // Both sides absent shouldn't happen (we wouldn't have queued the
    // path), but bail safely.
    if (before_opt == null and after_oid_opt == null) return;

    var before_hex: [40]u8 = undefined;
    var after_hex: [40]u8 = undefined;
    if (before_opt) |bp| bp.oid.toHex(&before_hex);
    if (after_oid_opt) |ao| ao.toHex(&after_hex);

    const a_lines = try zigit.diff.unified.splitLinesKeepingNewline(allocator, if (before_bytes) |b| b else "");
    defer allocator.free(a_lines);
    const b_lines = try zigit.diff.unified.splitLinesKeepingNewline(allocator, if (after_bytes) |b| b else "");
    defer allocator.free(b_lines);

    const edits = try zigit.diff.myers.diff(allocator, a_lines, b_lines);
    defer allocator.free(edits);

    try zigit.diff.unified.renderFile(
        allocator,
        out,
        .{
            .path = path,
            .old = if (before_opt) |bp| .{ .oid_hex = &before_hex, .mode = bp.mode } else null,
            .new = if (after_oid_opt != null) .{ .oid_hex = &after_hex, .mode = after_mode } else null,
            .binary = zigit.diff.unified.isBinary(before_bytes orelse "") or zigit.diff.unified.isBinary(after_bytes orelse ""),
        },
        a_lines,
        b_lines,
        edits,
        zigit.diff.unified.default_context,
    );
}

fn loadBlobBytes(
    allocator: std.mem.Allocator,
    store: *zigit.LooseStore,
    oid: zigit.Oid,
) ![]u8 {
    const loaded = try store.read(allocator, oid);
    if (loaded.kind != .blob) {
        allocator.free(loaded.payload);
        return error.NotABlob;
    }
    return loaded.payload;
}
