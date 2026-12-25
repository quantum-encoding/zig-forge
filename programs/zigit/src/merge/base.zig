//! The best common ancestors of commits: those that no other common ancestor descends from.
//! There can be several, after branches were merged into each other.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Oid = @import("../object/oid.zig").Oid;
const commit_mod = @import("../object/commit.zig");
const LooseStore = @import("../object/loose_store.zig").LooseStore;

const Seen = std.AutoArrayHashMapUnmanaged([20]u8, bool);

/// The best common ancestors of `b` and any of `as`, the oldest first, which is the order git
/// merges them in. Empty if they share no history. The caller owns the result.
pub fn best(gpa: Allocator, store: *LooseStore, as: []const Oid, b: Oid) ![]Oid {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Every ancestor, and whether both sides have it.
    var seen: Seen = .empty;
    var parents: std.AutoHashMapUnmanaged([20]u8, []const Oid) = .empty;
    for (as) |a| try seen.put(arena, a.bytes, false);
    var i: usize = 0;
    while (i < seen.count()) : (i += 1) for (try parentsOf(arena, gpa, store, &parents, seen.keys()[i])) |p| {
        const g = try seen.getOrPut(arena, p.bytes);
        if (!g.found_existing) g.value_ptr.* = false;
    };
    var mine: Seen = .empty;
    try mine.put(arena, b.bytes, false);
    i = 0;
    while (i < mine.count()) : (i += 1) {
        const x = mine.keys()[i];
        if (seen.getPtr(x)) |common| common.* = true;
        for (try parentsOf(arena, gpa, store, &parents, x)) |p| _ = try mine.getOrPutValue(arena, p.bytes, false);
    }

    // The ancestors of a common ancestor are common, too. So one that another descends from
    // is the parent of one.
    var covered: std.AutoHashMapUnmanaged([20]u8, void) = .empty;
    for (seen.keys(), seen.values()) |x, common| if (common) {
        for (parents.get(x).?) |p| try covered.put(arena, p.bytes, {});
    };
    var out: std.ArrayList(Oid) = .empty;
    errdefer out.deinit(gpa);
    for (seen.keys(), seen.values()) |x, common| {
        if (common and !covered.contains(x)) try out.append(gpa, .{ .bytes = x });
    }
    if (out.items.len > 1) {
        const dates = try arena.alloc(i64, out.items.len);
        for (out.items, dates) |x, *d| d.* = try dateOf(gpa, store, x);
        // Few enough for this, and those of one second keep their order.
        for (1..dates.len) |n| {
            var k = n;
            while (k > 0 and dates[k - 1] > dates[k]) : (k -= 1) {
                std.mem.swap(i64, &dates[k - 1], &dates[k]);
                std.mem.swap(Oid, &out.items[k - 1], &out.items[k]);
            }
        }
    }
    return out.toOwnedSlice(gpa);
}

fn dateOf(gpa: Allocator, store: *LooseStore, commit: Oid) !i64 {
    var x = try store.read(gpa, commit);
    defer x.deinit(gpa);
    var parsed = try commit_mod.parse(gpa, x.payload);
    defer parsed.deinit(gpa);
    return (try commit_mod.parseIdent(parsed.committer_line)).when_unix;
}

fn parentsOf(arena: Allocator, gpa: Allocator, store: *LooseStore, known: *std.AutoHashMapUnmanaged([20]u8, []const Oid), commit: [20]u8) ![]const Oid {
    if (known.get(commit)) |p| return p;
    var x = try store.read(gpa, .{ .bytes = commit });
    defer x.deinit(gpa);
    if (x.kind != .commit) return error.NotACommit;
    const parsed = try commit_mod.parse(arena, x.payload);
    try known.put(arena, commit, parsed.parent_oids);
    return parsed.parent_oids;
}
