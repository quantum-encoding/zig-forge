//! From a paragraph to runs that can be shaped, and back to visual order.
const std = @import("std");
const bidi = @import("bidi.zig");
const script = @import("script.zig");

/// A stretch of text with one embedding level and one script.
pub const Item = struct {
    start: usize,
    end: usize,
    level: u8,
    script: script.Script,

    pub fn rtl(i: Item) bool {
        return i.level & 1 == 1;
    }
};

pub const Items = struct {
    /// In logical order.
    items: []Item,
    /// Level of the paragraph: 0 left to right, 1 right to left.
    level: u8,

    pub fn deinit(i: *Items, gpa: std.mem.Allocator) void {
        gpa.free(i.items);
        i.* = undefined;
    }

    /// Put the items of one line in the order they are drawn, left to right (UAX #9 L2).
    pub fn toVisual(items: []Item) void {
        bidi.reorder(Item, items, struct {
            fn level(i: Item) u8 {
                return i.level;
            }
        }.level);
    }
};

/// Cut one paragraph (bidi.paragraphEnd finds its end) into items, with levels as for a single
/// line. For text that wraps, shape and measure the items first; then, for each line, apply
/// bidi.finishLine to its levels and Items.toVisual to its items.
pub fn itemize(gpa: std.mem.Allocator, cps: []const u32, direction: bidi.Direction) bidi.Error!Items {
    const levels = try gpa.alloc(u8, cps.len);
    defer gpa.free(levels);
    const para = try bidi.resolve(gpa, cps, direction, levels);
    var list: std.ArrayList(Item) = .empty;
    errdefer list.deinit(gpa);
    var runs: script.Runs = .{ .text = cps };
    while (runs.next()) |r| {
        var start = r.start;
        for (r.start..r.end) |i| {
            if (i + 1 < r.end and levels[i + 1] == levels[start]) continue;
            try list.append(gpa, .{ .start = start, .end = i + 1, .level = levels[start], .script = r.script });
            start = i + 1;
        }
    }
    return .{ .items = try list.toOwnedSlice(gpa), .level = para };
}

test "items split at level and script changes, and come back in visual order" {
    const gpa = std.testing.allocator;
    // abc אבג 12, right to left.
    const cps = [_]u32{ 'a', 'b', 'c', ' ', 0x5D0, 0x5D1, 0x5D2, ' ', '1', '2' };
    var it = try itemize(gpa, &cps, .rtl);
    defer it.deinit(gpa);
    try std.testing.expectEqual(1, it.level);
    try std.testing.expectEqual(4, it.items.len);
    try std.testing.expectEqual(Item{ .start = 0, .end = 3, .level = 2, .script = .latn }, it.items[0]);
    try std.testing.expectEqual(Item{ .start = 3, .end = 4, .level = 1, .script = .latn }, it.items[1]);
    try std.testing.expectEqual(Item{ .start = 4, .end = 8, .level = 1, .script = .hebr }, it.items[2]);
    try std.testing.expectEqual(Item{ .start = 8, .end = 10, .level = 2, .script = .hebr }, it.items[3]);
    Items.toVisual(it.items);
    try std.testing.expectEqual(8, it.items[0].start);
    try std.testing.expectEqual(4, it.items[1].start);
    try std.testing.expectEqual(3, it.items[2].start);
    try std.testing.expectEqual(0, it.items[3].start);
}
