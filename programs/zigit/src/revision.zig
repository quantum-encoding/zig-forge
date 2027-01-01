//! What a user may write for a commit: HEAD, a branch, a tag, a remote's branch, a full ref,
//! an oid or the beginning of one; and behind it ~N (N first parents up) or ^N (the Nth parent).

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Oid = @import("object/oid.zig").Oid;
const refs = @import("refs/mod.zig");
const commit = @import("object/commit.zig");
const LooseStore = @import("object/loose_store.zig").LooseStore;

/// The commit. `error.ObjectNotFound` if nothing has that name.
pub fn resolve(gpa: Allocator, io: Io, git_dir: Io.Dir, store: *LooseStore, text: []const u8) !Oid {
    const end = std.mem.indexOfAny(u8, text, "~^") orelse text.len;
    var at = try peeled(gpa, store, try named(gpa, io, git_dir, store, text[0..end]));
    var rest = text[end..];
    while (rest.len > 0) {
        const up = rest[0] == '~';
        if (!up and rest[0] != '^') return error.ObjectNotFound;
        var digits: usize = 1;
        while (digits < rest.len and std.ascii.isDigit(rest[digits])) digits += 1;
        const n = if (digits == 1) 1 else std.fmt.parseInt(usize, rest[1..digits], 10) catch return error.ObjectNotFound;
        rest = rest[digits..];
        if (up) {
            for (0..n) |_| at = try parent(gpa, store, at, 1);
        } else if (n > 0) at = try parent(gpa, store, at, n);
    }
    return at;
}

fn named(gpa: Allocator, io: Io, git_dir: Io.Dir, store: *LooseStore, name: []const u8) !Oid {
    if (std.mem.eql(u8, name, "HEAD") or std.mem.eql(u8, name, "@"))
        return (try refs.tryResolve(gpa, io, git_dir, refs.head_path)) orelse error.ObjectNotFound;
    // A name that leads out of refs/ is none.
    var parts = std.mem.splitScalar(u8, name, '/');
    while (parts.next()) |p| if (p.len == 0 or p[0] == '.') return error.ObjectNotFound;
    for ([_][]const u8{ "", "refs/heads/", "refs/tags/", "refs/remotes/" }) |before| {
        if (before.len == 0 and !std.mem.startsWith(u8, name, "refs/") and !std.mem.eql(u8, name, "ORIG_HEAD")) continue;
        const full = try std.fmt.allocPrint(gpa, "{s}{s}", .{ before, name });
        defer gpa.free(full);
        if (refs.tryResolve(gpa, io, git_dir, full) catch null) |oid| return oid;
    }
    if (name.len == 40) return Oid.fromHex(name) catch error.ObjectNotFound;
    for (name) |c| if (!std.ascii.isHex(c)) return error.ObjectNotFound;
    if (name.len < 4) return error.ObjectNotFound;
    return store.resolvePrefix(name);
}

/// The commit that an annotated tag is about; a commit is itself.
fn peeled(gpa: Allocator, store: *LooseStore, oid: Oid) !Oid {
    var at = oid;
    for (0..8) |_| {
        var o = try store.read(gpa, at);
        defer o.deinit(gpa);
        if (o.kind == .commit) return at;
        if (o.kind != .tag or !std.mem.startsWith(u8, o.payload, "object ") or o.payload.len < 47) return error.NotACommit;
        at = try Oid.fromHex(o.payload[7..47]);
    }
    return error.NotACommit;
}

fn parent(gpa: Allocator, store: *LooseStore, oid: Oid, n: usize) !Oid {
    var o = try store.read(gpa, oid);
    defer o.deinit(gpa);
    if (o.kind != .commit) return error.NotACommit;
    var c = try commit.parse(gpa, o.payload);
    defer c.deinit(gpa);
    return if (n <= c.parent_oids.len) c.parent_oids[n - 1] else error.ObjectNotFound;
}

test "HEAD, a branch with a slash, a tag, an oid's beginning, and ancestors of them" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "objects", "refs/heads/task", "refs/tags" }) |d| try tmp.dir.createDirPath(io, d);
    var objects = try tmp.dir.openDir(io, "objects", .{});
    defer objects.close(io);
    var store = LooseStore.init(objects, io);

    const computeOid = @import("object/mod.zig").computeOid;
    const tree = computeOid(.tree, "");
    try store.write(gpa, .tree, "", tree);
    var c: [3]Oid = undefined;
    for (&c, 0..) |*oid, n| {
        const who: commit.Author = .{ .name = "a", .email = "a@b", .when_unix = @intCast(n) };
        // The third is a merge of the other two.
        const payload = try commit.serialize(gpa, .{ .tree_oid = tree, .parent_oids = c[n - @min(n, 1) ..][0..@min(n, 1)], .author = who, .committer = who, .message = "m\n" });
        defer gpa.free(payload);
        const two = if (n == 2) try commit.serialize(gpa, .{ .tree_oid = tree, .parent_oids = &.{ c[1], c[0] }, .author = who, .committer = who, .message = "m\n" }) else try gpa.dupe(u8, payload);
        defer gpa.free(two);
        oid.* = computeOid(.commit, two);
        try store.write(gpa, .commit, two, oid.*);
    }
    var hex: [40]u8 = undefined;
    c[2].toHex(&hex);
    const tag = try std.fmt.allocPrint(gpa, "object {s}\ntype commit\ntag v1\ntagger a <a@b> 1 +0000\n\nx\n", .{hex});
    defer gpa.free(tag);
    try store.write(gpa, .tag, tag, computeOid(.tag, tag));
    try refs.update(io, tmp.dir, "refs/heads/task/one", c[2]);
    try refs.update(io, tmp.dir, "refs/tags/v1", computeOid(.tag, tag));
    try tmp.dir.writeFile(io, .{ .sub_path = "HEAD", .data = "ref: refs/heads/task/one\n" });

    for ([_]struct { []const u8, usize }{
        .{ "HEAD", 2 },   .{ "@", 2 },     .{ "task/one", 2 }, .{ "refs/heads/task/one", 2 }, .{ "v1", 2 },
        .{ hex[0..7], 2 }, .{ &hex, 2 },   .{ "HEAD~", 1 },    .{ "HEAD~2", 0 },              .{ "v1^", 1 },
        .{ "HEAD^2", 0 }, .{ "HEAD^^", 0 }, .{ "HEAD^0", 2 },  .{ "HEAD~1^1", 0 },
    }) |want| {
        errdefer std.debug.print("{s}\n", .{want[0]});
        try testing.expectEqual(c[want[1]], try resolve(gpa, io, tmp.dir, &store, want[0]));
    }
    for ([_][]const u8{ "", "~", "HEAD~3", "HEAD^3", "HEAD^2^", "HEAD~x", "nobody", "task", "../HEAD", "refs/heads/../../HEAD", "abc", "refs/heads/task/" }) |none| {
        errdefer std.debug.print("{s}\n", .{none});
        try testing.expectError(error.ObjectNotFound, resolve(gpa, io, tmp.dir, &store, none));
    }
}
