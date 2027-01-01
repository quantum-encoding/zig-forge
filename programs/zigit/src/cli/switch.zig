// `zigit switch [-c] NAME`
//
// Move HEAD to a different branch + update workdir + index.
//
// Args:
//   -c        Create branch NAME at HEAD before switching to it.
//   NAME      A branch name (relative to refs/heads/).
//
// What the user has changed and not committed goes along, in the index as in the work tree.
// If a file would have to be overwritten for it, nothing is changed at all: `checkout.zig`
// looks first, and writes only the files that differ between the two commits.

const std = @import("std");
const Io = std.Io;
const File = Io.File;
const Dir = Io.Dir;
const zigit = @import("zigit");
const moving = @import("moving.zig");

const heads_dir = "refs/heads";

pub fn run(allocator: std.mem.Allocator, io: Io, environ: std.process.Environ, args: []const []const u8) !void {
    var create = false;
    var name_opt: ?[]const u8 = null;

    for (args) |a| {
        if (std.mem.eql(u8, a, "-c") or std.mem.eql(u8, a, "--create")) {
            create = true;
        } else if (name_opt == null) {
            name_opt = a;
        } else {
            return error.TooManyArguments;
        }
    }
    const name = name_opt orelse return error.MissingBranchName;

    var repo = try zigit.Repository.discover(allocator, io);
    defer repo.deinit();

    if (create) try createBranchAtHead(allocator, io, &repo, name);

    try doSwitch(allocator, io, environ, &repo, name);
}

fn createBranchAtHead(
    allocator: std.mem.Allocator,
    io: Io,
    repo: *zigit.Repository,
    name: []const u8,
) !void {
    var path_buf: [Dir.max_path_bytes]u8 = undefined;
    const ref_path = try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ heads_dir, name });

    if (repo.git_dir.access(io, ref_path, .{})) {
        return error.BranchAlreadyExists;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    const head_oid = (try zigit.refs.tryResolve(allocator, io, repo.git_dir, zigit.refs.head_path)) orelse
        return error.NoCommitsToBranchFrom;
    try zigit.refs.update(io, repo.git_dir, ref_path, head_oid);
}

fn doSwitch(
    allocator: std.mem.Allocator,
    io: Io,
    environ: std.process.Environ,
    repo: *zigit.Repository,
    name: []const u8,
) !void {
    var path_buf: [Dir.max_path_bytes]u8 = undefined;
    const target_ref = try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ heads_dir, name });

    const target_commit_opt = try zigit.refs.tryResolve(allocator, io, repo.git_dir, target_ref);
    const target_commit = target_commit_opt orelse return error.BranchNotFound;

    // Snapshot the current HEAD's branch + commit before we move it,
    // so we can record the reflog "moving from X to Y" entry below.
    const old_head_target = try zigit.reflog.headSymrefTarget(allocator, io, repo.git_dir);
    defer if (old_head_target) |t| allocator.free(t);
    const old_head_oid = try zigit.refs.tryResolve(allocator, io, repo.git_dir, zigit.refs.head_path);

    const new_head = try std.fmt.allocPrint(allocator, "ref: {s}\n", .{target_ref});
    defer allocator.free(new_head);

    try applyCommit(allocator, io, target_commit, new_head);

    if (old_head_oid) |old_oid| {
        const from_branch = if (old_head_target) |t|
            (if (std.mem.startsWith(u8, t, "refs/heads/")) t[11..] else t)
        else
            "HEAD";
        const id = try zigit.reflog.identityFromEnviron(allocator, io, environ, repo.git_dir);
        defer zigit.reflog.deinitIdentity(allocator, id);
        const ts = try zigit.reflog.timestampFromEnviron(io, environ);
        try zigit.reflog.logHeadCheckout(
            allocator,
            io,
            repo.git_dir,
            old_oid,
            target_commit,
            from_branch,
            name,
            id,
            ts,
        );
    }

    var msg_buf: [256]u8 = undefined;
    const msg = try std.fmt.bufPrint(&msg_buf, "Switched to branch '{s}'\n", .{name});
    try File.stdout().writeStreamingAll(io, msg);
}

/// Moves the work tree and the index to a commit, then writes HEAD: a raw oid for a detached
/// one, "ref: ..." for a branch.
pub fn applyCommit(gpa: std.mem.Allocator, io: Io, target: zigit.Oid, new_head_payload: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var s: moving.Session = undefined;
    try s.open(arena.allocator(), io);
    defer s.close();
    try s.mustBeSettled("Switching");

    const trees = zigit.merge.trees;
    const head = try zigit.refs.tryResolve(s.arena, io, s.repo.git_dir, zigit.refs.head_path);
    const from: trees.Map = if (head) |h| try trees.loadCommit(s.arena, &s.store, h) else .empty;
    const move = try s.plan(from, .{ .clean = try trees.loadCommit(s.arena, &s.store, target), .conflicts = &.{} }, "switch");
    const c = s.context();
    try zigit.checkout.carryOut(&c, s.repo.git_dir, move, false);

    // Atomic: HEAD is the old one or the new one.
    try s.repo.git_dir.writeFile(io, .{ .sub_path = "HEAD.tmp", .data = new_head_payload });
    try s.repo.git_dir.rename("HEAD.tmp", s.repo.git_dir, "HEAD", io);
}
