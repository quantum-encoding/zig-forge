// `zigit rebase ONTO`
//
// Replay the commits of the current branch since its merge base with ONTO on top of ONTO.
// Each is merged with its own parent as the base, its changes being "theirs". Merge commits
// are replayed as what they changed against their first parent.
//
// Everything is made as objects first. The working tree, the index and the branch move once,
// at the end; a conflict before that ends the rebase and changes nothing. There is no
// interactive rebase and no going on after a conflict.

const std = @import("std");
const Io = std.Io;
const zigit = @import("zigit");
const moving = @import("moving.zig");
const Session = moving.Session;
const trees = zigit.merge.trees;

pub fn run(gpa: std.mem.Allocator, io: Io, environ: std.process.Environ, args: []const []const u8) !void {
    if (args.len != 1) return error.UsageRebaseOneOnto;
    const name = args[0];
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var s: Session = undefined;
    try s.open(arena.allocator(), io);
    defer s.close();

    const current = try zigit.refs.resolveSymbolic(s.arena, io, s.repo.git_dir, zigit.refs.head_path);
    if (!std.mem.startsWith(u8, current, "refs/heads/")) return error.HeadIsDetached;
    const tip = (try zigit.refs.tryResolve(s.arena, io, s.repo.git_dir, current)) orelse return error.UnbornBranch;
    const onto = (try zigit.refs.tryResolve(s.arena, io, s.repo.git_dir, try std.fmt.allocPrint(s.arena, "refs/heads/{s}", .{name}))) orelse return error.OntoNotFound;

    if (tip.eql(onto)) return s.print("Current branch already at onto.\n", .{});
    try s.mustBeSettled("Rebasing");
    const bases = try moving.bases(&s, tip, onto);
    if (bases.len > 1) {
        try s.say("error: {s} was merged into this branch, or the other way round, more than once; zigit cannot rebase that. Nothing was changed.\n", .{name});
        return error.MergeConflict;
    }
    if (bases[0].eql(onto)) return s.print("Onto is an ancestor of current branch — nothing to rebase.\n", .{});

    const head = try trees.loadCommit(s.arena, &s.store, tip);
    const c = s.context();
    const local = try zigit.checkout.localChanges(&c, head);
    if (local.len > 0) return s.refuse(local, "rebase");

    var new_tip = onto;
    if (bases[0].eql(tip)) {
        try s.print("Current branch is already an ancestor of onto — fast-forwarding.\n", .{});
    } else {
        var replay: std.ArrayList(zigit.Oid) = .empty;
        var at = tip;
        while (!at.eql(bases[0])) {
            try replay.append(s.arena, at);
            const parents = (try parse(&s, at)).parent_oids;
            if (parents.len == 0) return error.WalkedPastBase;
            at = parents[0];
        }
        std.mem.reverse(zigit.Oid, replay.items);
        try s.print("Rebasing {d} commits onto {s}\n", .{ replay.items.len, name });
        const committer = try zigit.reflog.identityFromEnviron(s.arena, io, environ, s.repo.git_dir);
        const when = try zigit.reflog.timestampFromEnviron(io, environ);
        for (replay.items, 1..) |commit, i| new_tip = replayOne(&s, new_tip, commit, name, .{ .name = committer.name, .email = committer.email, .when_unix = when }) catch |e| {
            if (e == error.MergeConflict) try s.say("rebase: conflict at commit {d}/{d} ({s}). Nothing was changed.\n", .{ i, replay.items.len, hexOf(commit)[0..7] });
            return e;
        };
    }

    const move = try s.plan(head, .{ .clean = try trees.loadCommit(s.arena, &s.store, new_tip), .conflicts = &.{} }, "rebase");
    try s.keepOrigHead(tip);
    try zigit.checkout.carryOut(&c, s.repo.git_dir, move, false);
    try zigit.refs.update(io, s.repo.git_dir, current, new_tip);
    const id = try zigit.reflog.identityFromEnviron(s.arena, io, environ, s.repo.git_dir);
    const ts = try zigit.reflog.timestampFromEnviron(io, environ);
    try zigit.reflog.logUpdate(s.arena, io, s.repo.git_dir, current, tip, new_tip, id, ts, try std.fmt.allocPrint(s.arena, "rebase finished: returning to {s}", .{name}));
    if (!bases[0].eql(tip)) try s.print("Rebased to {s}\n", .{hexOf(new_tip)[0..7]});
}

/// Put `commit` on top of `onto`, with its author and message.
fn replayOne(s: *Session, onto: zigit.Oid, commit: zigit.Oid, onto_name: []const u8, committer: zigit.object.commit.Author) !zigit.Oid {
    const old = try parse(s, commit);
    const parent = try trees.loadCommit(s.arena, &s.store, old.parent_oids[0]);
    const ours = try trees.loadCommit(s.arena, &s.store, onto);
    const theirs = try trees.load(s.arena, &s.store, old.tree_oid);
    var options = try s.style();
    options.ours = onto_name;
    options.theirs = hexOf(commit)[0..7];
    const m = try trees.merge(s.arena, &s.store, parent, ours, theirs, options);
    if (m.conflicts.len > 0) {
        try s.tellConflicts(m.conflicts, options.ours, options.theirs);
        return error.MergeConflict;
    }
    const tree = try trees.write(s.arena, &s.store, m.clean);
    const parent_tree = try trees.treeOf(s.arena, &s.store, old.parent_oids[0]);
    // ONTO has all of it already.
    if (tree.eql(try trees.treeOf(s.arena, &s.store, onto)) and !parent_tree.eql(old.tree_oid)) return onto;

    const payload = try zigit.object.commit.serialize(s.arena, .{
        .tree_oid = tree,
        .parent_oids = &.{onto},
        .author = try zigit.object.commit.parseIdent(old.author_line),
        .committer = committer,
        .message = old.message,
    });
    const oid = zigit.object.computeOid(.commit, payload);
    try s.store.write(s.arena, .commit, payload, oid);
    return oid;
}

fn parse(s: *Session, commit: zigit.Oid) !zigit.object.commit.Parsed {
    const x = try s.store.read(s.arena, commit);
    if (x.kind != .commit) return error.NotACommit;
    return zigit.object.commit.parse(s.arena, x.payload);
}

fn hexOf(oid: zigit.Oid) [40]u8 {
    var hex: [40]u8 = undefined;
    oid.toHex(&hex);
    return hex;
}
