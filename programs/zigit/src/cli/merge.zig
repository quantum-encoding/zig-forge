// `zigit merge BRANCH`, `zigit merge --abort`
//
// BRANCH is a short branch name, or a full ref that begins with "refs/", which is how
// `zigit pull` names what it fetched.
//
//   * HEAD has it already: nothing to do.
//   * HEAD is an ancestor of it: fast-forward.
//   * Otherwise the two are merged from their best common ancestor. Without conflicts that
//     becomes a commit with two parents. With conflicts the working tree, the index and
//     .git/MERGE_HEAD are left as git leaves them, for `zigit add` and `zigit commit`.
//
// What the user has changed and not committed is never overwritten: if it is in the way,
// nothing happens at all.

const std = @import("std");
const Io = std.Io;
const zigit = @import("zigit");
const moving = @import("moving.zig");
const Session = moving.Session;
const trees = zigit.merge.trees;
const state = zigit.merge.state;

pub fn run(gpa: std.mem.Allocator, io: Io, environ: std.process.Environ, args: []const []const u8) !void {
    if (args.len != 1) return error.UsageMergeOneBranch;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var s: Session = undefined;
    try s.open(arena.allocator(), io);
    defer s.close();
    if (std.mem.eql(u8, args[0], "--abort")) return abort(&s);
    if (args[0].len > 0 and args[0][0] == '-') return error.UnknownFlag;

    const current = try zigit.refs.resolveSymbolic(s.arena, io, s.repo.git_dir, zigit.refs.head_path);
    if (!std.mem.startsWith(u8, current, "refs/heads/")) return error.HeadIsDetached;
    const ours = (try zigit.refs.tryResolve(s.arena, io, s.repo.git_dir, current)) orelse return error.UnbornBranch;

    const full = if (std.mem.startsWith(u8, args[0], "refs/")) args[0] else try std.fmt.allocPrint(s.arena, "refs/heads/{s}", .{args[0]});
    const theirs = (try zigit.refs.tryResolve(s.arena, io, s.repo.git_dir, full)) orelse return error.BranchNotFound;
    const remote = std.mem.cutPrefix(u8, full, "refs/remotes/");
    const name = remote orelse std.mem.cutPrefix(u8, full, "refs/heads/") orelse full;

    try s.mustBeSettled("Merging");
    const bases = if (ours.eql(theirs)) &.{ours} else try moving.bases(&s, ours, theirs);
    if (bases[0].eql(theirs)) return s.print("Already up to date.\n", .{});

    const id = try zigit.reflog.identityFromEnviron(s.arena, io, environ, s.repo.git_dir);
    const when = try zigit.reflog.timestampFromEnviron(io, environ);
    const head = try trees.loadCommit(s.arena, &s.store, ours);
    const c = s.context();

    if (bases[0].eql(ours)) {
        const move = try s.plan(head, .{ .clean = try trees.loadCommit(s.arena, &s.store, theirs), .conflicts = &.{} }, "merge");
        try s.keepOrigHead(ours);
        try zigit.checkout.carryOut(&c, s.repo.git_dir, move, false);
        try zigit.refs.update(io, s.repo.git_dir, current, theirs);
        try zigit.reflog.logUpdate(s.arena, io, s.repo.git_dir, current, ours, theirs, id, when, try std.fmt.allocPrint(s.arena, "merge {s}: Fast-forward", .{name}));
        return s.print("Fast-forward to {s}\n", .{short(theirs)});
    }

    // The index becomes the merge commit, so nothing else may be in it.
    const staged = try zigit.checkout.stagedChanges(&c, head);
    if (staged.len > 0) return s.refuse(staged, "merge");

    const base = trees.baseTree(s.arena, &s.store, bases) catch |e| switch (e) {
        error.SeveralMergeBases => {
            try s.say("error: the branches have {d} merge bases that conflict with each other, which zigit cannot merge.\nUse `git merge {s}`. Nothing was changed.\n", .{ bases.len, name });
            return error.MergeConflict;
        },
        else => return e,
    };
    var options = try s.style();
    options.theirs = name;
    options.base = if (bases.len > 1) "merged common ancestors" else &short(bases[0]);
    const merged = try trees.merge(s.arena, &s.store, base, head, try trees.loadCommit(s.arena, &s.store, theirs), options);

    var message: std.ArrayList(u8) = .empty;
    try message.print(s.arena, "Merge {s}branch '{s}'", .{ if (remote != null) "remote-tracking " else "", name });
    const branch = current["refs/heads/".len..];
    if (!std.mem.eql(u8, branch, "main") and !std.mem.eql(u8, branch, "master")) try message.print(s.arena, " into {s}", .{branch});
    try message.append(s.arena, '\n');

    const move = try s.plan(head, merged, "merge");
    try s.keepOrigHead(ours);
    if (merged.conflicts.len > 0) {
        try message.appendSlice(s.arena, "\n# Conflicts:\n");
        for (merged.conflicts) |x| try message.print(s.arena, "#\t{s}\n", .{x.path});
        // Before the working tree: a commit made after a crash must still be a merge.
        try state.begin(io, s.repo.git_dir, theirs, message.items);
        try zigit.checkout.carryOut(&c, s.repo.git_dir, move, false);
        try s.tellConflicts(merged.conflicts, "HEAD", name);
        try s.print("Automatic merge failed; fix conflicts and then `zigit add` and `zigit commit` the result, or `zigit merge --abort`.\n", .{});
        return error.MergeConflict;
    }

    const author: zigit.object.commit.Author = .{ .name = id.name, .email = id.email, .when_unix = when };
    const payload = try zigit.object.commit.serialize(s.arena, .{
        .tree_oid = try trees.write(s.arena, &s.store, merged.clean),
        .parent_oids = &.{ ours, theirs },
        .author = author,
        .committer = author,
        .message = message.items,
    });
    const commit = zigit.object.computeOid(.commit, payload);
    try s.store.write(s.arena, .commit, payload, commit);
    try zigit.checkout.carryOut(&c, s.repo.git_dir, move, false);
    try zigit.refs.update(io, s.repo.git_dir, current, commit);
    try zigit.reflog.logUpdate(s.arena, io, s.repo.git_dir, current, ours, commit, id, when, try std.fmt.allocPrint(s.arena, "merge {s}: Merge made by zigit.", .{name}));
    try s.print("Merge made {s} ({d} files)\n", .{ short(commit), merged.clean.count() });
}

/// Back to HEAD, as `git merge --abort`. Changes that were there before the merge stay.
fn abort(s: *Session) !void {
    if (!state.under(s.io, s.repo.git_dir)) return error.NoMergeToAbort;
    const head = try trees.loadCommit(s.arena, &s.store, try zigit.refs.resolve(s.arena, s.io, s.repo.git_dir, zigit.refs.head_path));
    const c = s.context();

    // What the merge put into the index is what goes. A conflict is the merge's own work,
    // however far the user got with it; a clean file changed since is not.
    var from: trees.Map = .empty;
    var index: zigit.Index = .empty(s.arena);
    for (s.index.entries.items) |e| if (e.stage() == 0) {
        try from.put(s.arena, e.path, .{ .mode = e.mode, .oid = e.oid });
        try index.append(e);
    };
    for (s.index.entries.items) |e| if (e.stage() != 0 and !from.contains(e.path)) {
        const slot: trees.Slot = switch (try zigit.checkout.look(s.arena, s.io, s.root, e.path)) {
            .file => |f| f.slot,
            else => .{ .mode = e.mode, .oid = e.oid },
        };
        try from.put(s.arena, e.path, slot);
        try index.append(.without(e.path, slot.mode, slot.oid, 0));
    };
    index.sort();
    s.index = index;
    const move = try s.plan(from, .{ .clean = head, .conflicts = &.{} }, "going back");
    try zigit.checkout.carryOut(&c, s.repo.git_dir, move, false);
    try state.end(s.io, s.repo.git_dir);
}

fn short(oid: zigit.Oid) [7]u8 {
    var hex: [40]u8 = undefined;
    oid.toHex(&hex);
    return hex[0..7].*;
}
