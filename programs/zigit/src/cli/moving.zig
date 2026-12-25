//! What merge, rebase, pull and stash have in common: opening the repository for a move of
//! the working tree, and telling the user what stands in the way or is left to decide.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;
const Allocator = std.mem.Allocator;
const zigit = @import("zigit");
const checkout = zigit.checkout;
const trees = zigit.merge.trees;

pub const Session = struct {
    arena: Allocator,
    io: Io,
    repo: zigit.Repository,
    store: zigit.LooseStore,
    index: zigit.Index,
    config: zigit.config.Config,
    root: Dir,

    pub fn open(s: *Session, arena: Allocator, io: Io) !void {
        s.arena = arena;
        s.io = io;
        s.repo = try zigit.Repository.discover(arena, io);
        s.store = s.repo.looseStore();
        s.index = try zigit.Index.load(arena, io, s.repo.git_dir);
        s.config = try zigit.config.load(arena, io, s.repo.git_dir);
        s.root = try Dir.openDirAbsolute(io, std.fs.path.dirname(s.repo.git_dir_path) orelse return error.NoWorkTree, .{ .iterate = true });
    }

    pub fn close(s: *Session) void {
        s.root.close(s.io);
        s.repo.deinit();
    }

    pub fn context(s: *Session) checkout.Context {
        return .{
            .arena = s.arena,
            .io = s.io,
            .root = s.root,
            .store = &s.store,
            .index = &s.index,
            .exec_bit = !isFalse(s.config.get("core.filemode")),
            .ignore_case = isTrue(s.config.get("core.ignorecase")),
        };
    }

    pub fn style(s: *Session) !zigit.merge.trees.Options {
        return .{ .theirs = "", .style = try trees.styleFromConfig(s.config.get("merge.conflictstyle")) };
    }

    /// Refuse to begin anything while a merge waits for the user.
    pub fn mustBeSettled(s: *Session, what: []const u8) !void {
        if (s.index.unmerged()) {
            try s.say("error: {s} is not possible because you have unmerged files.\nResolve them and `zigit add` each, then commit; or `zigit merge --abort`.\n", .{what});
            return error.WouldLoseChanges;
        }
        if (zigit.merge.state.under(s.io, s.repo.git_dir)) {
            try s.say("error: {s} is not possible: a merge is not finished.\n`zigit commit` finishes it, `zigit merge --abort` undoes it.\n", .{what});
            return error.WouldLoseChanges;
        }
    }

    /// Move to `to`, or say what stands in the way and change nothing.
    pub fn plan(s: *Session, from: trees.Map, to: trees.Merged, what: []const u8) !checkout.Move {
        const c = s.context();
        switch (try checkout.plan(&c, from, to)) {
            .move => |m| return m,
            .problems => |p| return s.refuse(p, what),
        }
    }

    pub fn refuse(s: *Session, problems: []const checkout.Problem, what: []const u8) error{ WouldLoseChanges, OutOfMemory, SayFailed } {
        for ([_]@FieldType(checkout.Problem, "kind"){ .changed, .untracked }) |kind| {
            var any = false;
            for (problems) |p| if (p.kind == kind) {
                if (!any) s.say("error: {s} would be overwritten by {s}:\n", .{
                    if (kind == .changed) "Your local changes to the following files" else "The following untracked files", what,
                }) catch return error.SayFailed;
                any = true;
                s.say("\t{s}\n", .{p.path}) catch return error.SayFailed;
            };
            if (any) s.say("{s}\n", .{if (kind == .changed) "Commit your changes or stash them first." else "Move or remove them first."}) catch return error.SayFailed;
        }
        s.say("Aborting: nothing was changed.\n", .{}) catch return error.SayFailed;
        return error.WouldLoseChanges;
    }

    /// To stderr.
    pub fn say(s: *Session, comptime fmt: []const u8, args: anytype) !void {
        try File.stderr().writeStreamingAll(s.io, try std.fmt.allocPrint(s.arena, fmt, args));
    }

    pub fn print(s: *Session, comptime fmt: []const u8, args: anytype) !void {
        try File.stdout().writeStreamingAll(s.io, try std.fmt.allocPrint(s.arena, fmt, args));
    }

    pub fn tellConflicts(s: *Session, conflicts: []const trees.Conflict, ours: []const u8, theirs: []const u8) !void {
        for (conflicts) |x| switch (x.kind) {
            .content => try s.print("CONFLICT (content): Merge conflict in {s}\n", .{x.path}),
            .added => try s.print("CONFLICT (add/add): Merge conflict in {s}\n", .{x.path}),
            .binary => try s.print("CONFLICT (content): {s} cannot be merged by lines; {s}'s version is left in the tree\n", .{ x.path, ours }),
            .kinds => try s.print("CONFLICT (distinct types): {s} is not the same kind of thing in {s} and {s}; {s}'s version is left in the tree\n", .{ x.path, ours, theirs, ours }),
            .permissions => try s.print("CONFLICT (mode): {s} was added with different permissions\n", .{x.path}),
            .deleted_by_them => try s.print("CONFLICT (modify/delete): {s} deleted in {s} and modified in {s}. Version {s} of {s} left in tree.\n", .{ x.path, theirs, ours, ours, x.path }),
            .deleted_by_us => try s.print("CONFLICT (modify/delete): {s} deleted in {s} and modified in {s}. Version {s} of {s} left in tree.\n", .{ x.path, ours, theirs, theirs, x.path }),
            .clash => try s.print("CONFLICT (file/directory): directory in the way of {s}; it is now {s}\n", .{ x.wanted, x.path }),
        };
    }

    /// For `git reset` and people who want to go back.
    pub fn keepOrigHead(s: *Session, oid: zigit.Oid) !void {
        try zigit.refs.update(s.io, s.repo.git_dir, "ORIG_HEAD", oid);
    }
};

/// The one best common ancestor of two commits, or all if there are several.
pub fn bases(s: *Session, ours: zigit.Oid, theirs: zigit.Oid) ![]const zigit.Oid {
    const found = try zigit.merge.base.best(s.arena, &s.store, &.{ours}, theirs);
    if (found.len == 0) return error.NoCommonAncestor;
    return found;
}

fn isTrue(v: ?[]const u8) bool {
    const x = v orelse return false;
    for ([_][]const u8{ "true", "yes", "on", "1", "" }) |t| if (std.ascii.eqlIgnoreCase(x, t)) return true;
    return false;
}

fn isFalse(v: ?[]const u8) bool {
    return v != null and !isTrue(v);
}
