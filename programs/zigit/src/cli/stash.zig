// `zigit stash <push|list|pop|drop> [args]`
//
// Save the current work-tree state to a stack so you can come back
// to it after switching branches or experimenting with `reset`.
//
// Storage shape:
//   * Each stash is a commit object:
//       tree      = snapshot of the work tree (every indexed path's
//                   current on-disk content)
//       parents   = HEAD when stashed (so `pop` knows the base for
//                   the three-way merge that re-applies the stash),
//                   and a commit of what was staged
//       message   = "stash on <branch>: <user-msg-or-head-subject>"
//   * The stack lives in .git/zigit-stash-list, one oid per line,
//     newest first. (Real git uses the reflog of refs/stash for this;
//     switching to that storage is a follow-up.)
//
// Subcommands:
//   push [-m MSG]   Capture work-tree, push to stack, reset workdir
//                   + index to HEAD. Refuses if HEAD is unborn or
//                   there are no local changes.
//   list            Print one line per stash: `stash@{N}: <subject>`
//   pop             Merge the top stash into the index and the work
//                   tree, then drop it. As with git, what it changes
//                   is left unstaged. With conflicts, both are left
//                   as after a merge, and the stash is kept. Refuses
//                   if it would overwrite something.
//   drop            Just remove the top stash without applying.

const std = @import("std");
const Io = std.Io;
const File = Io.File;
const Dir = Io.Dir;
const zigit = @import("zigit");
const Session = @import("moving.zig").Session;
const trees = zigit.merge.trees;

const stash_list_file = "zigit-stash-list";

pub fn run(
    allocator: std.mem.Allocator,
    io: Io,
    environ: std.process.Environ,
    args: []const []const u8,
) !void {
    if (args.len == 0) {
        // `zigit stash` with no args = `zigit stash push`.
        return try cmdPush(allocator, io, environ, &.{});
    }

    const sub = args[0];
    const rest = args[1..];

    if (std.mem.eql(u8, sub, "push")) return try cmdPush(allocator, io, environ, rest);
    if (std.mem.eql(u8, sub, "list")) return try cmdList(allocator, io);
    if (std.mem.eql(u8, sub, "pop")) return try cmdPop(allocator, io);
    if (std.mem.eql(u8, sub, "drop")) return try cmdDrop(allocator, io);
    return error.UnknownStashSubcommand;
}

// ── push ──────────────────────────────────────────────────────────────────────

fn cmdPush(
    gpa: std.mem.Allocator,
    io: Io,
    environ: std.process.Environ,
    args: []const []const u8,
) !void {
    var msg_arg: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "-m") or std.mem.eql(u8, args[i], "--message")) {
            i += 1;
            if (i >= args.len) return error.MissingMessageArg;
            msg_arg = args[i];
        } else {
            return error.UnknownArgument;
        }
    }

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    var s: Session = undefined;
    try s.open(allocator, io);
    defer s.close();
    try s.mustBeSettled("Stashing");
    const repo = &s.repo;
    const store = &s.store;

    const head_oid = (try zigit.refs.tryResolve(allocator, io, repo.git_dir, zigit.refs.head_path)) orelse
        return error.UnbornBranch;
    const head = try trees.loadCommit(allocator, store, head_oid);

    // Every indexed path as it is on disk. Untracked files are not stashed.
    var now: trees.Map = .empty;
    for (s.index.entries.items) |e| {
        if (e.mode == trees.mode_module) {
            try now.put(allocator, e.path, .{ .mode = e.mode, .oid = e.oid });
            continue;
        }
        switch (try zigit.checkout.look(allocator, io, s.root, e.path)) {
            .file => |f| {
                try store.write(allocator, .blob, f.bytes, f.slot.oid);
                var slot = f.slot;
                if (!s.context().exec_bit and slot.mode != 0o120000 and e.mode != 0o120000) slot.mode = e.mode;
                try now.put(allocator, e.path, slot);
            },
            .nothing => {},
            // Something else has taken its place, which a stash cannot hold.
            .directory, .other => return s.refuse(&.{.{ .path = e.path, .kind = .changed }}, "stash"),
        }
    }
    const workdir_tree = try trees.write(allocator, store, now);

    if (workdir_tree.eql(try trees.treeOf(allocator, store, head_oid))) {
        try File.stdout().writeStreamingAll(io, "No local changes to save\n");
        return;
    }

    // Back to HEAD. All that goes is in the stash; files that were only in the index go, too.
    const staged_map = try zigit.checkout.indexMap(allocator, &s.index);
    var index: zigit.Index = .empty(allocator);
    var it = now.iterator();
    while (it.next()) |kv| try index.append(.without(kv.key_ptr.*, kv.value_ptr.mode, kv.value_ptr.oid, 0));
    index.sort();
    s.index = index;
    const c = s.context();
    const move = try s.plan(now, .{ .clean = head, .conflicts = &.{} }, "stash");

    // Author + commit.
    var cfg = try zigit.config.loadWithGlobal(allocator, io, environ, repo.git_dir);
    defer cfg.deinit();
    const author_name = try resolveString(allocator, environ, &cfg, "GIT_AUTHOR_NAME", "user.name", "zigit");
    defer allocator.free(author_name);
    const author_email = try resolveString(allocator, environ, &cfg, "GIT_AUTHOR_EMAIL", "user.email", "zigit@local");
    defer allocator.free(author_email);
    const when_unix = try resolveUnixOrNow(io, environ, "GIT_AUTHOR_DATE");

    const branch_short = try shortBranchName(allocator, io, repo.git_dir);
    defer allocator.free(branch_short);

    var head_obj = try store.read(allocator, head_oid);
    defer head_obj.deinit(allocator);
    var head_parsed = try zigit.object.commit.parse(allocator, head_obj.payload);
    defer head_parsed.deinit(allocator);
    const head_subject_end = std.mem.indexOfScalar(u8, head_parsed.message, '\n') orelse head_parsed.message.len;
    const head_subject = head_parsed.message[0..head_subject_end];

    const message: []const u8 = if (msg_arg) |m|
        try std.fmt.allocPrint(allocator, "stash on {s}: {s}\n", .{ branch_short, m })
    else
        try std.fmt.allocPrint(allocator, "stash on {s}: {s}\n", .{ branch_short, head_subject });
    defer allocator.free(message);

    const author: zigit.object.commit.Author = .{ .name = author_name, .email = author_email, .when_unix = when_unix };
    // What was staged is a commit of its own, as in git's stashes. `pop` does not use it.
    const staged = try zigit.object.commit.serialize(allocator, .{
        .tree_oid = try trees.write(allocator, store, staged_map),
        .parent_oids = &.{head_oid},
        .author = author,
        .committer = author,
        .message = try std.fmt.allocPrint(allocator, "index on {s}: {s}\n", .{ branch_short, head_subject }),
    });
    const staged_oid = zigit.object.computeOid(.commit, staged);
    try store.write(allocator, .commit, staged, staged_oid);

    const payload = try zigit.object.commit.serialize(allocator, .{
        .tree_oid = workdir_tree,
        .parent_oids = &.{ head_oid, staged_oid },
        .author = author,
        .committer = author,
        .message = message,
    });
    defer allocator.free(payload);

    const stash_oid = zigit.object.computeOid(.commit, payload);
    try store.write(allocator, .commit, payload, stash_oid);

    // Push onto the stack.
    try pushStashOnto(allocator, io, repo.git_dir, stash_oid);

    try zigit.checkout.carryOut(&c, repo.git_dir, move, false);

    var hex: [40]u8 = undefined;
    stash_oid.toHex(&hex);
    var buf: [256]u8 = undefined;
    const out_msg = try std.fmt.bufPrint(&buf, "Saved working directory and index state at {s}\n", .{hex[0..7]});
    try File.stdout().writeStreamingAll(io, out_msg);
}

// ── list ──────────────────────────────────────────────────────────────────────

fn cmdList(allocator: std.mem.Allocator, io: Io) !void {
    var repo = try zigit.Repository.discover(allocator, io);
    defer repo.deinit();
    var store = repo.looseStore();

    const oids = try readStashList(allocator, io, repo.git_dir);
    defer allocator.free(oids);

    const out = File.stdout();
    var buf: [512]u8 = undefined;
    for (oids, 0..) |oid, i| {
        var commit_obj = try store.read(allocator, oid);
        defer commit_obj.deinit(allocator);
        var parsed = try zigit.object.commit.parse(allocator, commit_obj.payload);
        defer parsed.deinit(allocator);

        const subject_end = std.mem.indexOfScalar(u8, parsed.message, '\n') orelse parsed.message.len;
        const subject = parsed.message[0..subject_end];
        const line = try std.fmt.bufPrint(&buf, "stash@{{{d}}}: {s}\n", .{ i, subject });
        try out.writeStreamingAll(io, line);
    }
}

// ── pop ───────────────────────────────────────────────────────────────────────

fn cmdPop(gpa: std.mem.Allocator, io: Io) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var s: Session = undefined;
    try s.open(arena.allocator(), io);
    defer s.close();
    try s.mustBeSettled("Applying a stash");

    const oids = try readStashList(s.arena, io, s.repo.git_dir);
    if (oids.len == 0) return error.StashIsEmpty;
    const stash = try s.store.read(s.arena, oids[0]);
    const parsed = try zigit.object.commit.parse(s.arena, stash.payload);
    if (parsed.parent_oids.len == 0) return error.MalformedStash;

    // As git does: on top of the index, and what comes back is left unstaged.
    const c = s.context();
    const ours = try zigit.checkout.indexMap(s.arena, &s.index);
    var options = try s.style();
    options.ours = "Updated upstream";
    options.theirs = "Stashed changes";
    options.base = "Stash base";
    const merged = try trees.merge(s.arena, &s.store, try trees.loadCommit(s.arena, &s.store, parsed.parent_oids[0]), ours, try trees.load(s.arena, &s.store, parsed.tree_oid), options);
    const move = try s.plan(ours, merged, "stash pop");
    try zigit.checkout.carryOut(&c, s.repo.git_dir, move, true);
    if (merged.conflicts.len > 0) {
        try s.tellConflicts(merged.conflicts, options.ours, options.theirs);
        try s.say("The stash is kept in case you need it again.\n", .{});
        return error.StashConflict;
    }
    try writeStashList(s.arena, io, s.repo.git_dir, oids[1..]);
    var hex: [40]u8 = undefined;
    oids[0].toHex(&hex);
    try s.print("Dropped stash@{{0}} ({s})\n", .{hex[0..7]});
}

// ── drop ──────────────────────────────────────────────────────────────────────

fn cmdDrop(allocator: std.mem.Allocator, io: Io) !void {
    var repo = try zigit.Repository.discover(allocator, io);
    defer repo.deinit();
    const oids = try readStashList(allocator, io, repo.git_dir);
    defer allocator.free(oids);
    if (oids.len == 0) return error.StashIsEmpty;

    try writeStashList(allocator, io, repo.git_dir, oids[1..]);

    var hex: [40]u8 = undefined;
    oids[0].toHex(&hex);
    var buf: [256]u8 = undefined;
    const msg = try std.fmt.bufPrint(&buf, "Dropped stash@{{0}} ({s})\n", .{hex[0..7]});
    try File.stdout().writeStreamingAll(io, msg);
}

// ── helpers ──────────────────────────────────────────────────────────────────

fn pushStashOnto(allocator: std.mem.Allocator, io: Io, git_dir: Dir, new_oid: zigit.Oid) !void {
    const existing = try readStashList(allocator, io, git_dir);
    defer allocator.free(existing);
    var combined: std.ArrayListUnmanaged(zigit.Oid) = .empty;
    defer combined.deinit(allocator);
    try combined.append(allocator, new_oid);
    try combined.appendSlice(allocator, existing);
    try writeStashList(allocator, io, git_dir, combined.items);
}

fn readStashList(allocator: std.mem.Allocator, io: Io, git_dir: Dir) ![]zigit.Oid {
    const bytes = git_dir.readFileAlloc(io, stash_list_file, allocator, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return try allocator.alloc(zigit.Oid, 0),
        else => return err,
    };
    defer allocator.free(bytes);

    var oids: std.ArrayListUnmanaged(zigit.Oid) = .empty;
    errdefer oids.deinit(allocator);

    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |line| {
        if (line.len != 40) continue;
        try oids.append(allocator, try zigit.Oid.fromHex(line));
    }
    return try oids.toOwnedSlice(allocator);
}

fn writeStashList(allocator: std.mem.Allocator, io: Io, git_dir: Dir, oids: []const zigit.Oid) !void {
    var allocating: std.Io.Writer.Allocating = try .initCapacity(allocator, oids.len * 41);
    defer allocating.deinit();
    var hex: [40]u8 = undefined;
    for (oids) |o| {
        o.toHex(&hex);
        try allocating.writer.writeAll(&hex);
        try allocating.writer.writeAll("\n");
    }
    if (oids.len == 0) {
        // Empty file is fine — keeps the slot for next push.
        try git_dir.writeFile(io, .{ .sub_path = stash_list_file, .data = "" });
    } else {
        try git_dir.writeFile(io, .{ .sub_path = stash_list_file, .data = allocating.written() });
    }
}

fn shortBranchName(allocator: std.mem.Allocator, io: Io, git_dir: Dir) ![]u8 {
    const full = try zigit.refs.resolveSymbolic(allocator, io, git_dir, zigit.refs.head_path);
    defer allocator.free(full);
    const short = if (std.mem.startsWith(u8, full, "refs/heads/")) full[11..] else full;
    return try allocator.dupe(u8, short);
}

fn resolveString(
    allocator: std.mem.Allocator,
    environ: std.process.Environ,
    cfg: *const zigit.config.Config,
    env_key: []const u8,
    config_key: []const u8,
    fallback: []const u8,
) ![]u8 {
    if (environ.getPosix(env_key)) |v| return try allocator.dupe(u8, v);
    if (cfg.get(config_key)) |v| return try allocator.dupe(u8, v);
    return try allocator.dupe(u8, fallback);
}

fn resolveUnixOrNow(io: Io, environ: std.process.Environ, env_key: []const u8) !i64 {
    if (environ.getPosix(env_key)) |v| return try std.fmt.parseInt(i64, v, 10);
    const now: std.Io.Timestamp = .now(io, .real);
    return @intCast(@divFloor(now.nanoseconds, std.time.ns_per_s));
}
