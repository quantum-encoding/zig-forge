//! Where a window goes when it is maximised or put in a half of the screen, and which one Alt+Tab
//! is on. Rectangles and lists: no system calls, no drawing.

const std = @import("std");
const zr = @import("zraster");
const Rect = zr.Rect;

pub const Tile = enum { none, full, left, right };

/// The part of `area` that a window with its border and title takes.
pub fn part(area: Rect, tile: Tile) Rect {
    const half = @divTrunc(area.w, 2);
    return switch (tile) {
        .none, .full => area,
        .left => Rect.init(area.x, area.y, half, area.h),
        // The odd pixel is here, so that the halves leave none between them.
        .right => Rect.init(area.x + half, area.y, area.w - half, area.h),
    };
}

/// What a window dragged by its title is put in when it is let go with the pointer at (`x`, `y`).
pub fn atEdge(screen: Rect, x: i32, y: i32) Tile {
    if (y <= screen.y) return .full;
    if (x <= screen.x) return .left;
    if (x >= screen.right() - 1) return .right;
    return .none;
}

/// The windows Alt+Tab goes through, by number: the last used first.
pub const Switch = struct {
    list: [max]u32 = undefined,
    n: usize = 0,
    at: usize = 0,

    pub const max = 16;

    pub fn add(s: *Switch, number: u32) void {
        if (s.n == max) return;
        s.list[s.n] = number;
        s.n += 1;
    }

    pub fn move(s: *Switch, back: bool) void {
        if (s.n == 0) return;
        s.at = (s.at + if (back) s.n - 1 else 1) % s.n;
    }

    pub fn remove(s: *Switch, number: u32) void {
        const i = std.mem.indexOfScalar(u32, s.list[0..s.n], number) orelse return;
        std.mem.copyForwards(u32, s.list[i .. s.n - 1], s.list[i + 1 .. s.n]);
        s.n -= 1;
        if (s.at > i or s.at == s.n) s.at -|= 1;
    }

    pub fn chosen(s: *const Switch) ?u32 {
        return if (s.at < s.n) s.list[s.at] else null;
    }
};

const testing = std.testing;

test "halves: they fill the area, whatever its width, and leave nothing between" {
    for ([_]i32{ 1, 2, 799, 800, 1921 }) |w| {
        const a = Rect.init(3, 5, w, 600);
        const l = part(a, .left);
        const r = part(a, .right);
        try testing.expectEqual(a.x, l.x);
        try testing.expectEqual(l.right(), r.x);
        try testing.expectEqual(a.right(), r.right());
        try testing.expectEqual(a, part(a, .full));
    }
}

test "edges: the top is all of it, the sides are halves, and near them is nothing" {
    const s = Rect.init(0, 0, 800, 600);
    const Case = struct { i32, i32, Tile };
    for ([_]Case{ .{ 400, 0, .full }, .{ 0, 0, .full }, .{ 799, 0, .full }, .{ 0, 300, .left }, .{ 799, 300, .right }, .{ 1, 1, .none }, .{ 798, 599, .none } }) |c| {
        try testing.expectEqual(c[2], atEdge(s, c[0], c[1]));
    }
}

test "switch: it goes round both ways, and a window that goes does not move the choice to another" {
    var s: Switch = .{};
    s.move(false);
    try testing.expectEqual(null, s.chosen());
    for (1..20) |i| s.add(@intCast(i));
    try testing.expectEqual(@as(usize, Switch.max), s.n);
    s.move(true);
    try testing.expectEqual(16, s.chosen().?);
    s.move(false);
    s.move(false);
    try testing.expectEqual(2, s.chosen().?);
    s.remove(1);
    try testing.expectEqual(2, s.chosen().?);
    s.remove(9);
    s.remove(99);
    try testing.expectEqual(2, s.chosen().?);
    s.move(true);
    try testing.expectEqual(16, s.chosen().?);
    // The last of them goes: the one before it is chosen.
    s.remove(16);
    try testing.expectEqual(15, s.chosen().?);
    while (s.chosen()) |c| s.remove(c);
    try testing.expectEqual(@as(usize, 0), s.n);
}
