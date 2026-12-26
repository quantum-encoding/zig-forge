//! A damage region: a bounded set of rectangles whose union covers everything added.
//!
//! Invariants, whatever is added:
//! - every pixel of every added rectangle is covered, if it is within 2^30 of the origin (see
//!   `Rect.fromEdges`);
//! - no stored rectangle reaches outside the bounding box of what was added;
//! - at most `capacity` rectangles, so a frame's present list is bounded.
//! Rectangles may overlap. Repainting a region recomposes each pixel from scratch, so painting
//! an overlap twice gives the same result.

const std = @import("std");
const Rect = @import("geom.zig").Rect;

pub const Region = struct {
    rects: [capacity]Rect = undefined,
    len: usize = 0,

    pub const capacity = 32;

    pub fn slice(self: *const Region) []const Rect {
        return self.rects[0..self.len];
    }

    pub fn isEmpty(self: *const Region) bool {
        return self.len == 0;
    }

    pub fn clear(self: *Region) void {
        self.len = 0;
    }

    pub fn fromRect(r: Rect) Region {
        var g: Region = .{};
        g.add(r);
        return g;
    }

    /// Union in `r`, merging where that adds no area and coalescing when full.
    pub fn add(self: *Region, r: Rect) void {
        if (r.isEmpty()) return;
        var cur = r;
        restart: while (true) {
            var i: usize = 0;
            while (i < self.len) {
                const e = self.rects[i];
                if (e.containsRect(cur)) return;
                if (cur.containsRect(e) or exactUnion(e, cur)) {
                    cur = cur.unionBounds(e);
                    self.removeAt(i);
                    continue :restart;
                }
                i += 1;
            }
            break;
        }
        if (self.len == capacity) self.coalesceOnce();
        self.rects[self.len] = cur;
        self.len += 1;
    }

    fn removeAt(self: *Region, i: usize) void {
        self.rects[i] = self.rects[self.len - 1];
        self.len -= 1;
    }

    /// Merge the pair whose bounding box wastes the least area.
    fn coalesceOnce(self: *Region) void {
        var best_i: usize = 0;
        var best_j: usize = 1;
        var best: u128 = std.math.maxInt(u128);
        for (0..self.len) |i| {
            for (i + 1..self.len) |j| {
                const w = waste(self.rects[i], self.rects[j]);
                if (w < best) {
                    best = w;
                    best_i = i;
                    best_j = j;
                }
            }
        }
        self.rects[best_i] = self.rects[best_i].unionBounds(self.rects[best_j]);
        self.removeAt(best_j);
    }

    pub fn addRegion(self: *Region, other: *const Region) void {
        for (other.slice()) |r| self.add(r);
    }

    /// Intersect with `to`.
    pub fn clip(self: *Region, to: Rect) void {
        var n: usize = 0;
        for (self.rects[0..self.len]) |r| {
            const c = r.intersect(to);
            if (c.isEmpty()) continue;
            self.rects[n] = c;
            n += 1;
        }
        self.len = n;
    }

    pub fn contains(self: *const Region, x: i32, y: i32) bool {
        for (self.slice()) |r| if (r.contains(x, y)) return true;
        return false;
    }

    pub fn bounds(self: *const Region) Rect {
        var b = Rect.empty;
        for (self.slice()) |r| b = b.unionBounds(r);
        return b;
    }

    /// Logical to device pixels.
    pub fn scaled(self: *const Region, s: u16) Region {
        var g: Region = .{};
        for (self.slice()) |r| g.add(r.scaled(s));
        return g;
    }

    pub fn translated(self: *const Region, dx: i32, dy: i32) Region {
        var g: Region = .{};
        for (self.slice()) |r| g.add(r.translate(dx, dy));
        return g;
    }
};

/// Area of the bounding box not covered by `a` or `b`, neither of them empty. Of the whole box,
/// though its sides may not fit a `Rect`.
fn waste(a: Rect, b: Rect) u128 {
    const w: u128 = @intCast(@max(a.right(), b.right()) - @min(a.x, b.x));
    const h: u128 = @intCast(@max(a.bottom(), b.bottom()) - @min(a.y, b.y));
    return w * h + a.intersect(b).area() - a.area() - b.area();
}

/// The union of `a` and `b` is itself a rectangle.
fn exactUnion(a: Rect, b: Rect) bool {
    return waste(a, b) == 0 and a.unionBounds(b).containsRect(a) and a.unionBounds(b).containsRect(b);
}

const testing = std.testing;

fn covered(g: *const Region, r: Rect) bool {
    var y = r.y;
    while (y < r.bottom()) : (y += 1) {
        var x = r.x;
        while (x < r.right()) : (x += 1) if (!g.contains(x, y)) return false;
    }
    return true;
}

test "adjacent rectangles of one height merge into one" {
    var g: Region = .{};
    g.add(Rect.init(0, 0, 10, 5));
    g.add(Rect.init(10, 0, 6, 5));
    try testing.expectEqual(@as(usize, 1), g.len);
    try testing.expect(g.rects[0].eql(Rect.init(0, 0, 16, 5)));
    g.add(Rect.init(0, 5, 16, 2));
    try testing.expectEqual(@as(usize, 1), g.len);
    try testing.expect(g.rects[0].eql(Rect.init(0, 0, 16, 7)));
}

test "a contained rectangle adds nothing; a container replaces what it holds" {
    var g: Region = .{};
    g.add(Rect.init(0, 0, 10, 10));
    g.add(Rect.init(2, 2, 3, 3));
    try testing.expectEqual(@as(usize, 1), g.len);
    g.add(Rect.init(50, 50, 2, 2));
    g.add(Rect.init(60, 0, 2, 2));
    try testing.expectEqual(@as(usize, 3), g.len);
    g.add(Rect.init(40, -5, 30, 70));
    try testing.expectEqual(@as(usize, 2), g.len);
    try testing.expect(covered(&g, Rect.init(0, 0, 10, 10)));
    try testing.expect(covered(&g, Rect.init(40, -5, 30, 70)));
}

test "disjoint rectangles stay separate, empty ones are dropped" {
    var g: Region = .{};
    g.add(Rect.init(0, 0, 4, 4));
    g.add(Rect.init(10, 10, 4, 4));
    g.add(Rect.init(3, 3, 0, 9));
    try testing.expectEqual(@as(usize, 2), g.len);
    try testing.expect(!g.contains(5, 5));
}

test "past capacity it coalesces: still covering, still inside the bounding box" {
    var g: Region = .{};
    var all = Rect.empty;
    var i: i32 = 0;
    while (i < 100) : (i += 1) {
        const r = Rect.init(@mod(i * 37, 300), @mod(i * 53, 200), 3, 2);
        g.add(r);
        all = all.unionBounds(r);
        try testing.expect(g.len <= Region.capacity);
    }
    i = 0;
    while (i < 100) : (i += 1) try testing.expect(covered(&g, Rect.init(@mod(i * 37, 300), @mod(i * 53, 200), 3, 2)));
    for (g.slice()) |r| try testing.expect(all.containsRect(r));
}

test "clip intersects every rectangle and drops what falls outside" {
    var g: Region = .{};
    g.add(Rect.init(-10, -10, 20, 20));
    g.add(Rect.init(100, 100, 5, 5));
    g.clip(Rect.init(0, 0, 50, 50));
    try testing.expectEqual(@as(usize, 1), g.len);
    try testing.expect(g.rects[0].eql(Rect.init(0, 0, 10, 10)));
}

test "a rectangle far away does not take what is near with it" {
    const mn = std.math.minInt(i32);
    const mx = std.math.maxInt(i32);
    var g: Region = .{};
    g.add(Rect.init(-1, 0, 100, 10));
    g.add(Rect.init(mn, 0, mx, 10));
    try testing.expect(covered(&g, Rect.init(-1, 0, 100, 10)));
    try testing.expect(g.contains(mn, 5));
    // The same when the region is full and merges what wastes least.
    g.clear();
    for (0..100) |i| {
        const k: i32 = @intCast(i);
        g.add(Rect.init(mn + k, mn + 2 * k, 1, 1));
        g.add(Rect.init(20 * k, 7 * k, 3, 3));
    }
    for (0..100) |i| try testing.expect(covered(&g, Rect.init(20 * @as(i32, @intCast(i)), 7 * @as(i32, @intCast(i)), 3, 3)));
}

test "hostile rectangles saturate instead of overflowing" {
    var g: Region = .{};
    const mx = std.math.maxInt(i32);
    g.add(Rect.init(mx - 1, mx - 1, mx, mx));
    g.add(Rect.init(-mx, -mx, mx, mx));
    g.clip(Rect.init(0, 0, 640, 480));
    try testing.expect(g.isEmpty());
    g.add(Rect.init(-5, -5, mx, mx));
    g.clip(Rect.init(0, 0, 640, 480));
    try testing.expect(g.rects[0].eql(Rect.init(0, 0, 640, 480)));
}
