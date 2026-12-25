//! Three-way merge of whole trees: what each path becomes, what its lines become, and what
//! the working tree and the index hold where nobody but the user can decide.
//!
//! `three_way.zig` settles the paths that only one side changed. Lines are merged by
//! zig_delta, whose rules are those of `git merge-file`. Renames are not looked for: a file
//! that one side moved and the other changed is a conflict, never a guess.

const std = @import("std");
const delta = @import("zig_delta");
const Allocator = std.mem.Allocator;
const Oid = @import("../object/oid.zig").Oid;
const tree_mod = @import("../object/tree.zig");
const commit_mod = @import("../object/commit.zig");
const loose = @import("../object/loose_store.zig");
const LooseStore = loose.LooseStore;
const three_way = @import("three_way.zig");
const attributes = @import("attributes.zig");

pub const Slot = three_way.Slot;
/// Path to what is there. Both belong to an arena.
pub const Map = three_way.Map;

const mode_kind: u32 = 0o170000;
const mode_link: u32 = 0o120000;
/// A submodule: the oid is a commit of another repository.
pub const mode_module: u32 = 0o160000;

pub const Conflict = struct {
    /// Where it stands in the index and the working tree.
    path: []const u8,
    kind: Kind,
    /// Base, ours, theirs, as the index holds them.
    stages: [3]?Slot,
    /// What the working tree gets. Null for nothing.
    file: ?Slot,
    /// For `clash`: the path that the other side has made a directory.
    wanted: []const u8 = "",

    pub const Kind = enum {
        /// Both sides changed the same lines. The file has conflict markers.
        content,
        /// Both sides added the file.
        added,
        /// Both sides changed what cannot be merged by lines. The file is ours.
        binary,
        /// The two sides are not the same kind of thing: file, link or submodule.
        kinds,
        /// Both added it with the same content, but not with the same permissions.
        permissions,
        deleted_by_them,
        deleted_by_us,
        /// A file on one side, a directory on the other. The file stands beside it.
        clash,
    };
};

pub const Merged = struct {
    clean: Map,
    /// Sorted by path.
    conflicts: []Conflict,
};

pub const Options = struct {
    /// They stand behind the markers and in the names of files that had to move.
    ours: []const u8 = "HEAD",
    theirs: []const u8,
    base: []const u8 = "base",
    style: delta.text.Style = .merge,
};

pub fn styleFromConfig(value: ?[]const u8) !delta.text.Style {
    const v = value orelse return .merge;
    return std.meta.stringToEnum(delta.text.Style, v) orelse error.UnknownConflictStyle;
}

/// Everything in the result belongs to `arena`. Merged files and files with conflict markers
/// are written to `store`.
pub fn merge(arena: Allocator, store: *LooseStore, base: Map, ours: Map, theirs: Map, o: Options) !Merged {
    const paths = try three_way.merge(arena, base, ours, theirs);
    var clean: Map = .empty;
    try clean.ensureTotalCapacity(arena, @intCast(paths.merged.len));
    for (paths.merged) |r| clean.putAssumeCapacity(r.path, .{ .mode = r.mode, .oid = r.oid });

    var conflicts: std.ArrayList(Conflict) = .empty;
    var rules: attributes.Rules = .{ .arena = arena, .store = store, .tree = ours };
    for (paths.conflicts) |c| {
        const b = base.get(c.path);
        switch (c.reason) {
            .modify_delete => try conflicts.append(arena, .{ .path = c.path, .kind = .deleted_by_them, .stages = .{ b, ours.get(c.path), null }, .file = ours.get(c.path) }),
            .delete_modify => try conflicts.append(arena, .{ .path = c.path, .kind = .deleted_by_us, .stages = .{ b, null, theirs.get(c.path) }, .file = theirs.get(c.path) }),
            .modify_modify, .add_add => switch (try both(arena, store, &rules, c.path, b, ours.get(c.path).?, theirs.get(c.path).?, o)) {
                .clean => |s| try clean.put(arena, c.path, s),
                .conflict => |x| try conflicts.append(arena, x),
            },
        }
    }
    try moveAside(arena, &clean, &conflicts, ours, theirs, o);
    std.mem.sort(Conflict, conflicts.items, {}, struct {
        fn lt(_: void, x: Conflict, y: Conflict) bool {
            return std.mem.lessThan(u8, x.path, y.path);
        }
    }.lt);
    return .{ .clean = clean, .conflicts = conflicts.items };
}

/// A path that both sides have and neither left alone.
fn both(arena: Allocator, store: *LooseStore, rules: *attributes.Rules, path: []const u8, base: ?Slot, ours: Slot, theirs: Slot, o: Options) !union(enum) { clean: Slot, conflict: Conflict } {
    var c: Conflict = .{ .path = path, .kind = .kinds, .stages = .{ base, ours, theirs }, .file = ours };
    const kind = ours.mode & mode_kind;
    if (kind != theirs.mode & mode_kind) return .{ .conflict = c };

    // Each side can have changed the permissions, the content, or both.
    const b: ?Slot = if (base) |b| (if (b.mode & mode_kind == kind) b else null) else null;
    var slot = ours;
    if (b != null and ours.mode == b.?.mode) slot.mode = theirs.mode;
    const mode_clean = ours.mode == theirs.mode or b != null and (ours.mode == b.?.mode or theirs.mode == b.?.mode);

    if (ours.oid.eql(theirs.oid) or b != null and theirs.oid.eql(b.?.oid)) {
        // Ours it is.
    } else if (b != null and ours.oid.eql(b.?.oid)) {
        slot.oid = theirs.oid;
    } else {
        c.kind = .binary;
        c.file = slot;
        if (kind == mode_link or kind == mode_module) return .{ .conflict = c };
        const rule = try rules.of(path);
        if (rule.merge == .never) return .{ .conflict = c };
        const r = delta.text.merge(
            arena,
            if (b) |x| try blob(arena, store, x.oid) else "",
            try blob(arena, store, ours.oid),
            try blob(arena, store, theirs.oid),
            .{
                .style = o.style,
                .favor = if (rule.merge == .both) .both else .none,
                .marker_size = rule.marker_size,
                .ours = o.ours,
                .base = o.base,
                .theirs = o.theirs,
            },
        ) catch |e| switch (e) {
            error.Binary => return .{ .conflict = c },
            else => return e,
        };
        slot.oid = @import("../object/mod.zig").computeOid(.blob, r.text);
        try store.write(arena, .blob, r.text, slot.oid);
        if (r.conflicts > 0) {
            c.kind = if (base == null) .added else .content;
            c.file = slot;
            return .{ .conflict = c };
        }
    }
    if (mode_clean) return .{ .clean = slot };
    c.kind = .permissions;
    c.file = slot;
    return .{ .conflict = c };
}

/// Where a file has the name of a directory with something in it, the directory keeps the
/// name and the file gets one with the name of its side behind it.
fn moveAside(arena: Allocator, clean: *Map, conflicts: *std.ArrayList(Conflict), ours: Map, theirs: Map, o: Options) !void {
    var dirs: std.StringHashMapUnmanaged(void) = .empty;
    var it = clean.keyIterator();
    while (it.next()) |k| try addParents(arena, &dirs, k.*);
    for (conflicts.items) |c| try addParents(arena, &dirs, c.path);

    for (conflicts.items) |*c| if (dirs.contains(c.path)) {
        c.wanted = c.path;
        c.path = try freeName(arena, clean.*, conflicts.items, dirs, c.path, if (c.stages[1] != null) o.ours else o.theirs);
        c.kind = .clash;
    };
    var names: std.ArrayList([]const u8) = .empty;
    it = clean.keyIterator();
    while (it.next()) |k| if (dirs.contains(k.*)) try names.append(arena, k.*);
    for (names.items) |name| {
        const slot = clean.fetchRemove(name).?.value;
        // Both sides cannot have the file, or neither would have the directory.
        const mine = ours.contains(name);
        std.debug.assert(mine != theirs.contains(name));
        try conflicts.append(arena, .{
            .path = try freeName(arena, clean.*, conflicts.items, dirs, name, if (mine) o.ours else o.theirs),
            .kind = .clash,
            .stages = .{ null, if (mine) slot else null, if (mine) null else slot },
            .file = slot,
            .wanted = name,
        });
    }
}

fn addParents(arena: Allocator, dirs: *std.StringHashMapUnmanaged(void), path: []const u8) !void {
    var p = path;
    while (std.fs.path.dirnamePosix(p)) |d| : (p = d) if ((try dirs.getOrPut(arena, d)).found_existing) return;
}

fn freeName(arena: Allocator, clean: Map, conflicts: []const Conflict, dirs: std.StringHashMapUnmanaged(void), path: []const u8, side: []const u8) ![]const u8 {
    const flat = try arena.dupe(u8, side);
    std.mem.replaceScalar(u8, flat, '/', '_');
    const first = try std.fmt.allocPrint(arena, "{s}~{s}", .{ path, flat });
    var name = first;
    var n: usize = 0;
    again: while (true) : (n += 1) {
        if (n > 0) name = try std.fmt.allocPrint(arena, "{s}_{d}", .{ first, n - 1 });
        if (clean.contains(name) or dirs.contains(name)) continue;
        for (conflicts) |c| if (std.mem.eql(u8, c.path, name)) continue :again;
        return name;
    }
}

fn blob(arena: Allocator, store: *LooseStore, oid: Oid) ![]const u8 {
    const x = try store.read(arena, oid);
    if (x.kind != .blob) return error.NotABlob;
    return x.payload;
}

pub fn treeOf(gpa: Allocator, store: *LooseStore, commit: Oid) !Oid {
    var x = try store.read(gpa, commit);
    defer x.deinit(gpa);
    if (x.kind != .commit) return error.NotACommit;
    var parsed = try commit_mod.parse(gpa, x.payload);
    defer parsed.deinit(gpa);
    return parsed.tree_oid;
}

/// All files of a tree.
pub fn load(arena: Allocator, store: *LooseStore, tree: Oid) !Map {
    const Reader = struct {
        s: *LooseStore,
        a: Allocator,
        fn read(r: @This(), oid: Oid) ![]const u8 {
            const x = try r.s.read(r.a, oid);
            if (x.kind != .tree) return error.NotATree;
            return x.payload;
        }
    };
    const leaves = try tree_mod.walkRecursive(arena, tree, Reader{ .s = store, .a = arena }, Reader.read);
    var map: Map = .empty;
    try map.ensureTotalCapacity(arena, @intCast(leaves.len));
    for (leaves) |l| map.putAssumeCapacity(l.path, .{ .mode = l.mode, .oid = l.oid });
    return map;
}

pub fn loadCommit(arena: Allocator, store: *LooseStore, commit: Oid) !Map {
    return load(arena, store, try treeOf(arena, store, commit));
}

/// The base for a merge of two commits. Where they have more than one best common ancestor,
/// it is the merge of those; if that has conflicts there is no base to go by, and guessing
/// one could bring back what was taken out.
pub fn baseTree(arena: Allocator, store: *LooseStore, bases: []const Oid) !Map {
    var all = try loadCommit(arena, store, bases[0]);
    for (bases[1..], 1..) |other, i| {
        var common: Map = .empty;
        const find = @import("base.zig").best;
        // What the next one has in common with those merged so far.
        const shared = try find(arena, store, bases[0..i], other);
        if (shared.len > 0) common = try baseTree(arena, store, shared);
        const m = try merge(arena, store, common, all, try loadCommit(arena, store, other), .{ .theirs = "base" });
        if (m.conflicts.len > 0) return error.SeveralMergeBases;
        all = m.clean;
    }
    return all;
}

/// Write the tree with these files, and all trees in it.
pub fn write(arena: Allocator, store: *LooseStore, files: Map) !Oid {
    var rows: std.ArrayList(Row) = .empty;
    try rows.ensureTotalCapacity(arena, files.count());
    var it = files.iterator();
    while (it.next()) |kv| try rows.append(arena, .{ .path = kv.key_ptr.*, .slot = kv.value_ptr.* });
    std.mem.sort(Row, rows.items, {}, struct {
        fn lt(_: void, a: Row, b: Row) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.lt);
    return writeLevel(arena, store, rows.items, 0);
}

const Row = struct { path: []const u8, slot: Slot };

/// `rows` are sorted and have their first `skip` bytes in common.
fn writeLevel(arena: Allocator, store: *LooseStore, rows: []const Row, skip: usize) !Oid {
    var entries: std.ArrayList(tree_mod.Entry) = .empty;
    var i: usize = 0;
    while (i < rows.len) {
        const rest = rows[i].path[skip..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse {
            try entries.append(arena, .{ .mode = rows[i].slot.mode, .name = rest, .oid = rows[i].slot.oid });
            i += 1;
            continue;
        };
        const start = i;
        while (i < rows.len and std.mem.startsWith(u8, rows[i].path[skip..], rest[0 .. slash + 1])) i += 1;
        try entries.append(arena, .{
            .mode = tree_mod.tree_mode_octal,
            .name = rest[0..slash],
            .oid = try writeLevel(arena, store, rows[start..i], skip + slash + 1),
        });
    }
    std.mem.sort(tree_mod.Entry, entries.items, {}, tree_mod.lessThanForTree);
    const payload = try tree_mod.serialize(arena, entries.items);
    const oid = @import("../object/mod.zig").computeOid(.tree, payload);
    try store.write(arena, .tree, payload, oid);
    return oid;
}

const testing = std.testing;

/// Files of one side, as pairs of path and content. A path that ends in `*` is executable.
const Side = []const [2][]const u8;

fn testMerge(arena: Allocator, store: *LooseStore, sides: [3]Side, o: Options) !Merged {
    var maps: [3]Map = @splat(.empty);
    for (sides, &maps) |side, *m| for (side) |f| {
        const oid = @import("../object/mod.zig").computeOid(.blob, f[1]);
        try store.write(arena, .blob, f[1], oid);
        const exec = std.mem.endsWith(u8, f[0], "*");
        try m.put(arena, if (exec) f[0][0 .. f[0].len - 1] else f[0], .{ .mode = if (exec) 0o100755 else 0o100644, .oid = oid });
    };
    return merge(arena, store, maps[0], maps[1], maps[2], o);
}

const Case = struct {
    sides: [3]Side,
    /// Path and content of the files without a conflict.
    clean: Side = &.{},
    conflict: ?struct { path: []const u8, kind: Conflict.Kind, text: []const u8 } = null,
};

test "what one side deleted and the other changed is a conflict, and nothing is dropped unsaid" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store: LooseStore = .init(tmp.dir, io);

    const cases = [_]Case{
        // One side deletes the line that the other changes.
        .{
            .sides = .{ &.{.{ "f", "a\nb\nc\n" }}, &.{.{ "f", "a\nB\nc\n" }}, &.{.{ "f", "a\nc\n" }} },
            .conflict = .{ .path = "f", .kind = .content, .text = "a\n<<<<<<< HEAD\nB\n=======\n>>>>>>> topic\nc\n" },
        },
        .{
            .sides = .{ &.{.{ "f", "a\nb\nc\n" }}, &.{.{ "f", "a\nc\n" }}, &.{.{ "f", "a\nB\nc\n" }} },
            .conflict = .{ .path = "f", .kind = .content, .text = "a\n<<<<<<< HEAD\n=======\nB\n>>>>>>> topic\nc\n" },
        },
        // Changes in different places, permissions included; no newline at the end stays so.
        .{
            .sides = .{ &.{.{ "f", "1\n2\n3\n4\n5" }}, &.{.{ "f", "one\n2\n3\n4\n5" }}, &.{.{ "f*", "1\n2\n3\n4\nfive" }} },
            .clean = &.{.{ "f*", "one\n2\n3\n4\nfive" }},
        },
        // Not for merging by lines.
        .{
            .sides = .{ &.{.{ "f", "\x00\n1\n2\n3\n" }}, &.{.{ "f", "\x00\nA\n2\n3\n" }}, &.{.{ "f", "\x00\n1\n2\nB\n" }} },
            .conflict = .{ .path = "f", .kind = .binary, .text = "\x00\nA\n2\n3\n" },
        },
        .{
            .sides = .{
                &.{ .{ ".gitattributes", "*.lock -merge\n" }, .{ "x.lock", "1\n2\n3\n" } },
                &.{ .{ ".gitattributes", "*.lock -merge\n" }, .{ "x.lock", "A\n2\n3\n" } },
                &.{ .{ ".gitattributes", "*.lock -merge\n" }, .{ "x.lock", "1\n2\nB\n" } },
            },
            .clean = &.{.{ ".gitattributes", "*.lock -merge\n" }},
            .conflict = .{ .path = "x.lock", .kind = .binary, .text = "A\n2\n3\n" },
        },
        .{
            .sides = .{ &.{}, &.{.{ "d", "file\n" }}, &.{.{ "d/x", "in it\n" }} },
            .clean = &.{.{ "d/x", "in it\n" }},
            .conflict = .{ .path = "d~HEAD", .kind = .clash, .text = "file\n" },
        },
        .{
            .sides = .{ &.{.{ "f", "1\n" }}, &.{}, &.{.{ "f*", "1\n" }} },
            .conflict = .{ .path = "f", .kind = .deleted_by_us, .text = "1\n" },
        },
        .{
            .sides = .{ &.{}, &.{.{ "f", "1\n" }}, &.{.{ "f*", "1\n" }} },
            .conflict = .{ .path = "f", .kind = .permissions, .text = "1\n" },
        },
    };
    for (cases) |c| {
        const m = try testMerge(arena, &store, c.sides, .{ .theirs = "topic" });
        try testing.expectEqual(c.clean.len, m.clean.count());
        for (c.clean) |f| {
            const exec = std.mem.endsWith(u8, f[0], "*");
            const s = m.clean.get(if (exec) f[0][0 .. f[0].len - 1] else f[0]).?;
            try testing.expectEqual(exec, s.mode == 0o100755);
            try testing.expectEqualStrings(f[1], try blob(arena, &store, s.oid));
        }
        try testing.expectEqual(@intFromBool(c.conflict != null), m.conflicts.len);
        if (c.conflict) |x| {
            try testing.expectEqualStrings(x.path, m.conflicts[0].path);
            try testing.expectEqual(x.kind, m.conflicts[0].kind);
            try testing.expectEqualStrings(x.text, try blob(arena, &store, m.conflicts[0].file.?.oid));
        }
    }
}

test "of several common ancestors only the best count" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store: LooseStore = .init(tmp.dir, io);
    const Make = struct {
        fn commit(a: Allocator, s: *LooseStore, name: []const u8, ps: []const Oid) !Oid {
            return at(a, s, name, ps, 1);
        }

        fn at(a: Allocator, s: *LooseStore, name: []const u8, ps: []const Oid, when: i64) !Oid {
            const who: commit_mod.Author = .{ .name = "a", .email = "a", .when_unix = when };
            const p = try commit_mod.serialize(a, .{ .tree_oid = .{ .bytes = @splat(0) }, .parent_oids = ps, .author = who, .committer = who, .message = name });
            const oid = @import("../object/mod.zig").computeOid(.commit, p);
            try s.write(a, .commit, p, oid);
            return oid;
        }
    };
    const best = @import("base.zig").best;
    const root = try Make.commit(arena, &store, "root", &.{});
    const b = try Make.commit(arena, &store, "b", &.{root});
    const side = try Make.commit(arena, &store, "side", &.{root});
    // `root` is nearer to both by way of `side`, but `b` is what they have in common last.
    const c = try Make.commit(arena, &store, "c", &.{b});
    const ours = try Make.commit(arena, &store, "ours", &.{ side, c });
    const theirs = try Make.commit(arena, &store, "theirs", &.{b});
    try testing.expectEqualSlices(Oid, &.{b}, try best(arena, &store, &.{ours}, theirs));
    // Each merged the other: two bases, the older one first from either side.
    const late = try Make.at(arena, &store, "late", &.{root}, 9);
    const early = try Make.at(arena, &store, "early", &.{root}, 5);
    const l = try Make.commit(arena, &store, "l", &.{ late, early });
    const e = try Make.commit(arena, &store, "e", &.{ early, late });
    try testing.expectEqualSlices(Oid, &.{ early, late }, try best(arena, &store, &.{l}, e));
    try testing.expectEqualSlices(Oid, &.{ early, late }, try best(arena, &store, &.{e}, l));
    const x = try Make.commit(arena, &store, "x", &.{ ours, theirs });
    const y = try Make.commit(arena, &store, "y", &.{ theirs, ours });
    try testing.expectEqual(2, (try best(arena, &store, &.{x}, y)).len);
    try testing.expectEqual(0, (try best(arena, &store, &.{try Make.commit(arena, &store, "alone", &.{})}, x)).len);
}
