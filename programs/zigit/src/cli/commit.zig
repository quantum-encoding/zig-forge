// `zigit commit [-a] [-m <message>]... [--allow-empty] [-q]`
//
// -a stages every tracked file that differs, and every deletion, first. Each -m is a
// paragraph of the message.
//
// While a merge waits to be finished, the commit gets its other
// parents too, and -m can be left out: the merge has left a message.
// Refused as long as a file in the index is unmerged.
//
// The porcelain workflow on top of write-tree + commit-tree:
//
//   1. Resolve HEAD → branch ref name (e.g. "refs/heads/main").
//   2. Try to read that ref → previous commit oid, or null on the
//      first commit (an "unborn" branch).
//   3. Build a tree from the current index.
//   4. Build a commit object with the previous commit as the (sole)
//      parent, write it.
//   5. Atomically point the branch ref at the new commit.
//   6. Print "[branch (root-commit)? short-sha] subject".
//
// Identity resolution order, mirroring git's:
//   GIT_{AUTHOR,COMMITTER}_{NAME,EMAIL,DATE}  (env)
//   user.{name,email} of .git/config, then of ~/.gitconfig
//   "zigit" / "zigit@local"                   (last-resort default)
//
// Refuses to commit what HEAD has already, unless --allow-empty is given, and shows the
// status instead, as git does.
//
// We always emit "+0000" tz; correct local-tz handling is deferred
// to whenever we link the libc detour for `strftime`.

const std = @import("std");
const Io = std.Io;
const File = Io.File;
const zigit = @import("zigit");
const args_mod = @import("args.zig");
const add_cmd = @import("add.zig");
const status_cmd = @import("status.zig");

pub fn run(
    allocator: std.mem.Allocator,
    io: Io,
    environ: std.process.Environ,
    args: []const []const u8,
) !void {
    var message: ?[]u8 = null;
    defer if (message) |m| allocator.free(m);
    var all = false;
    var allow_empty = false;
    var quiet = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--message")) {
            i += 1;
            if (i >= args.len) return error.MissingMessageArg;
            try addParagraph(allocator, &message, args[i]);
        } else if (std.mem.startsWith(u8, a, "--message=")) {
            try addParagraph(allocator, &message, a["--message=".len..]);
        } else if (std.mem.eql(u8, a, "--all")) {
            all = true;
        } else if (std.mem.eql(u8, a, "--allow-empty")) {
            allow_empty = true;
        } else if (std.mem.eql(u8, a, "--quiet")) {
            quiet = true;
        } else if (a.len > 1 and a[0] == '-' and a[1] != '-') {
            // Short options can be in one word, and what follows an m is the message.
            for (a[1..], 1..) |ch, k| switch (ch) {
                'a' => all = true,
                'q' => quiet = true,
                'm' => {
                    if (k + 1 < a.len) {
                        try addParagraph(allocator, &message, a[k + 1 ..]);
                    } else {
                        i += 1;
                        if (i >= args.len) return error.MissingMessageArg;
                        try addParagraph(allocator, &message, args[i]);
                    }
                    break;
                },
                else => args_mod.refuse(io, "zigit commit: option '-{c}' is not supported", .{ch}),
            };
        } else if (a.len > 0 and a[0] == '-') {
            args_mod.refuse(io, "zigit commit: option '{s}' is not supported", .{a});
        } else {
            args_mod.refuse(io, "zigit commit: '{s}': paths are not supported; stage them with `zigit add` first", .{a});
        }
    }
    var repo = try zigit.Repository.discover(allocator, io);
    defer repo.deinit();
    var store = repo.looseStore();

    // A merge that is being finished: its other parents, and the message it left.
    const merged = try zigit.merge.state.heads(allocator, io, repo.git_dir);
    defer allocator.free(merged);
    const waiting = if (merged.len > 0) try zigit.merge.state.message(allocator, io, repo.git_dir) else null;
    defer if (waiting) |w| allocator.free(w);
    const msg = message orelse waiting orelse return error.MissingMessage;

    // 1. Which branch does HEAD point at?
    const branch_ref_name = try zigit.refs.resolveSymbolic(allocator, io, repo.git_dir, zigit.refs.head_path);
    defer allocator.free(branch_ref_name);

    // 2. What's currently at the tip of that branch?
    const parent_oid = try zigit.refs.tryResolve(allocator, io, repo.git_dir, branch_ref_name);
    const is_root = parent_oid == null;

    // 3. Build tree from the current index.
    var index = try zigit.Index.load(allocator, io, repo.git_dir);
    defer index.deinit();
    if (index.unmerged()) {
        try File.stderr().writeStreamingAll(io, "error: Committing is not possible because you have unmerged files:\n");
        var last: []const u8 = "";
        for (index.entries.items) |e| if (e.stage() != 0 and !std.mem.eql(u8, e.path, last)) {
            last = e.path;
            for ([_][]const u8{ "\t", e.path, "\n" }) |part| try File.stderr().writeStreamingAll(io, part);
        };
        try File.stderr().writeStreamingAll(io, "Fix them up in the work tree, and then `zigit add` each.\n");
        return error.Unmerged;
    }
    if (all) {
        try add_cmd.stageTracked(allocator, io, &repo, &store, &index);
        try index.save(io, repo.git_dir);
    }
    const tree_oid = try writeTreeFromIndex(allocator, &store, &index);
    if (merged.len == 0 and !allow_empty) {
        const old = if (parent_oid) |p| try treeOf(allocator, &store, p) else null;
        if (if (old) |o| o.eql(tree_oid) else index.entries.items.len == 0) {
            try status_cmd.run(allocator, io, &.{});
            return error.NothingToCommit;
        }
    }

    // 4. Identity + commit object.
    var cfg = try zigit.config.loadWithGlobal(allocator, io, environ, repo.git_dir);
    defer cfg.deinit();

    const author_name = try resolveString(allocator, environ, &cfg, "GIT_AUTHOR_NAME", "user.name", "zigit");
    defer allocator.free(author_name);
    const author_email = try resolveString(allocator, environ, &cfg, "GIT_AUTHOR_EMAIL", "user.email", "zigit@local");
    defer allocator.free(author_email);
    const committer_name = try resolveString(allocator, environ, &cfg, "GIT_COMMITTER_NAME", "user.name", author_name);
    defer allocator.free(committer_name);
    const committer_email = try resolveString(allocator, environ, &cfg, "GIT_COMMITTER_EMAIL", "user.email", author_email);
    defer allocator.free(committer_email);

    const author_when = try resolveUnixOrNow(io, environ, "GIT_AUTHOR_DATE");
    const committer_when = try resolveUnixOrFallback(environ, "GIT_COMMITTER_DATE", author_when);

    var parents_list: std.ArrayListUnmanaged(zigit.Oid) = .empty;
    defer parents_list.deinit(allocator);
    if (parent_oid) |p| try parents_list.append(allocator, p);
    try parents_list.appendSlice(allocator, merged);
    const parents = parents_list.items;

    const payload = try zigit.object.commit.serialize(allocator, .{
        .tree_oid = tree_oid,
        .parent_oids = parents,
        .author = .{ .name = author_name, .email = author_email, .when_unix = author_when },
        .committer = .{ .name = committer_name, .email = committer_email, .when_unix = committer_when },
        .message = msg,
    });
    defer allocator.free(payload);

    const commit_oid = zigit.object.computeOid(.commit, payload);
    try store.write(allocator, .commit, payload, commit_oid);

    // 5. Move the branch.
    try zigit.refs.update(io, repo.git_dir, branch_ref_name, commit_oid);
    if (merged.len > 0) try zigit.merge.state.end(io, repo.git_dir);

    // 5b. Reflog: this is "commit (initial): <subject>" for a root
    //     commit, "commit (merge): <subject>" for the end of a merge,
    //     otherwise "commit: <subject>". Mirrors what real
    //     git writes so `git reflog` reads our entries unchanged.
    const subject_end = std.mem.indexOfScalar(u8, msg, '\n') orelse msg.len;
    const subject = msg[0..subject_end];
    {
        var msg_buf: [1024]u8 = undefined;
        const reflog_msg = if (is_root)
            try std.fmt.bufPrint(&msg_buf, "commit (initial): {s}", .{subject})
        else if (merged.len > 0)
            try std.fmt.bufPrint(&msg_buf, "commit (merge): {s}", .{subject})
        else
            try std.fmt.bufPrint(&msg_buf, "commit: {s}", .{subject});
        try zigit.reflog.logUpdate(
            allocator,
            io,
            repo.git_dir,
            branch_ref_name,
            parent_oid,
            commit_oid,
            .{ .name = committer_name, .email = committer_email },
            committer_when,
            reflog_msg,
        );
    }

    // 6. Summary.
    if (quiet) return;
    var commit_hex: [40]u8 = undefined;
    commit_oid.toHex(&commit_hex);
    const branch_short = if (std.mem.startsWith(u8, branch_ref_name, "refs/heads/"))
        branch_ref_name[11..]
    else
        branch_ref_name;

    var line_buf: [1024]u8 = undefined;
    const line = if (is_root)
        try std.fmt.bufPrint(
            &line_buf,
            "[{s} (root-commit) {s}] {s}\n",
            .{ branch_short, commit_hex[0..7], subject },
        )
    else
        try std.fmt.bufPrint(
            &line_buf,
            "[{s} {s}] {s}\n",
            .{ branch_short, commit_hex[0..7], subject },
        );
    try File.stdout().writeStreamingAll(io, line);
}

fn addParagraph(allocator: std.mem.Allocator, message: *?[]u8, text: []const u8) !void {
    const old = message.* orelse {
        message.* = try allocator.dupe(u8, text);
        return;
    };
    message.* = try std.mem.concat(allocator, u8, &.{ std.mem.trimEnd(u8, old, "\n"), "\n\n", text });
    allocator.free(old);
}

fn treeOf(allocator: std.mem.Allocator, store: *zigit.LooseStore, commit: zigit.Oid) !zigit.Oid {
    var loaded = try store.read(allocator, commit);
    defer loaded.deinit(allocator);
    if (loaded.kind != .commit) return error.HeadNotACommit;
    var parsed = try zigit.object.commit.parse(allocator, loaded.payload);
    defer parsed.deinit(allocator);
    return parsed.tree_oid;
}

/// Same recursive bucket-by-component algorithm as `cli/write_tree.zig`,
/// scoped here to avoid the porcelain shelling out to itself.
fn writeTreeFromIndex(
    allocator: std.mem.Allocator,
    store: *zigit.LooseStore,
    index: *zigit.Index,
) !zigit.Oid {
    var staged: std.ArrayListUnmanaged(StagedFile) = .empty;
    defer staged.deinit(allocator);
    for (index.entries.items) |e| {
        try staged.append(allocator, .{ .path = e.path, .mode = e.mode, .oid = e.oid });
    }
    return try buildTree(allocator, store, staged.items);
}

const StagedFile = struct {
    path: []const u8,
    mode: u32,
    oid: zigit.Oid,
};

fn buildTree(
    allocator: std.mem.Allocator,
    store: *zigit.LooseStore,
    entries: []const StagedFile,
) !zigit.Oid {
    var subdirs: std.StringArrayHashMapUnmanaged(std.ArrayListUnmanaged(StagedFile)) = .empty;
    defer {
        var it = subdirs.iterator();
        while (it.next()) |kv| kv.value_ptr.deinit(allocator);
        subdirs.deinit(allocator);
    }

    var tree_entries: std.ArrayListUnmanaged(zigit.object.TreeEntry) = .empty;
    defer tree_entries.deinit(allocator);

    for (entries) |se| {
        if (std.mem.indexOfScalar(u8, se.path, '/')) |slash| {
            const component = se.path[0..slash];
            const remainder = se.path[slash + 1 ..];
            const gop = try subdirs.getOrPut(allocator, component);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(allocator, .{
                .path = remainder, .mode = se.mode, .oid = se.oid,
            });
        } else {
            try tree_entries.append(allocator, .{
                .mode = se.mode, .name = se.path, .oid = se.oid,
            });
        }
    }

    var it = subdirs.iterator();
    while (it.next()) |kv| {
        const sub_oid = try buildTree(allocator, store, kv.value_ptr.items);
        try tree_entries.append(allocator, .{
            .mode = zigit.object.tree.tree_mode_octal,
            .name = kv.key_ptr.*,
            .oid = sub_oid,
        });
    }

    std.mem.sort(zigit.object.TreeEntry, tree_entries.items, {}, zigit.object.tree.lessThanForTree);

    const payload = try zigit.object.tree.serialize(allocator, tree_entries.items);
    defer allocator.free(payload);

    const oid = zigit.object.computeOid(.tree, payload);
    try store.write(allocator, .tree, payload, oid);
    return oid;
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

fn resolveUnixOrFallback(environ: std.process.Environ, env_key: []const u8, fallback: i64) !i64 {
    if (environ.getPosix(env_key)) |v| return try std.fmt.parseInt(i64, v, 10);
    return fallback;
}
