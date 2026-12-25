//! Filling polygons with anti-aliased edges.
//!
//! Each pixel row is cut into `sub` lines. On each the crossings with the edges are sorted, and
//! the covered stretches are added up with their exact horizontal extent, so a pixel's value is
//! the covered area up to 1/`sub` of a pixel vertically, whatever overlaps.

const std = @import("std");
const Allocator = std.mem.Allocator;
const geom = @import("geom.zig");
const Lines = @import("path.zig").Lines;
const Work = @import("work.zig").Work;

pub const sub = 16;

pub const Rule = enum { nonzero, evenodd };

const Edge = struct {
    /// First and past-the-last sub-line it crosses, from the top of the clip.
    from: u32,
    to: u32,
    x: f64,
    dx: f64,
    dir: i32,
};
const Crossing = struct { x: f64, edge: u32 };

/// Whole pixels, x1 and y1 past the end.
pub const Clip = struct {
    x0: i32,
    y0: i32,
    x1: i32,
    y1: i32,

    pub fn width(c: Clip) u32 {
        return if (c.x1 > c.x0) @intCast(@as(i64, c.x1) - c.x0) else 0;
    }
    pub fn height(c: Clip) u32 {
        return if (c.y1 > c.y0) @intCast(@as(i64, c.y1) - c.y0) else 0;
    }
    pub fn isEmpty(c: Clip) bool {
        return c.x1 <= c.x0 or c.y1 <= c.y0;
    }
    pub fn intersect(a: Clip, b: Clip) Clip {
        return .{ .x0 = @max(a.x0, b.x0), .y0 = @max(a.y0, b.y0), .x1 = @min(a.x1, b.x1), .y1 = @min(a.y1, b.y1) };
    }
    /// All pixels the box touches.
    pub fn around(b: geom.Box) Clip {
        if (b.isEmpty()) return .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 };
        return .{ .x0 = whole(@floor(b.x0)), .y0 = whole(@floor(b.y0)), .x1 = whole(@ceil(b.x1)), .y1 = whole(@ceil(b.y1)) };
    }
    pub fn box(c: Clip) geom.Box {
        return .{ .x0 = @floatFromInt(c.x0), .y0 = @floatFromInt(c.y0), .x1 = @floatFromInt(c.x1), .y1 = @floatFromInt(c.y1) };
    }
    fn whole(v: f64) i32 {
        // Far outside any picture, and safe to subtract.
        return @intFromFloat(std.math.clamp(v, -(1 << 29), 1 << 29));
    }
};

/// Calls `sink.row(y, x, coverage)` for every row with something in it, top to bottom.
/// Without `smooth` a pixel is covered or not, by its centre; one exactly on a left or top edge
/// is not.
pub fn fill(gpa: Allocator, work: *Work, lines: *const Lines, rule: Rule, clip_in: Clip, smooth: bool, sink: anytype) !void {
    var bounds: geom.Box = .{};
    for (lines.subpaths.items) |s| for (lines.points.items[s.from..s.to]) |p| bounds.addPoint(p);
    try work.spend(lines.points.items.len);
    // A point's breadth of room, so that rounding cannot lose an edge.
    const clip = clip_in.intersect(.around(bounds));
    if (clip.isEmpty()) return;
    const w = clip.width();
    const rows = clip.height();

    var edges: std.ArrayList(Edge) = .empty;
    defer edges.deinit(gpa);
    const n: f64 = if (smooth) sub else 1;
    const total: f64 = @as(f64, @floatFromInt(rows)) * n;
    const left: f64 = @floatFromInt(clip.x0);
    const top: f64 = @floatFromInt(clip.y0);
    for (lines.subpaths.items) |s| {
        const q = lines.points.items[s.from..s.to];
        for (q, 0..) |a, i| {
            const b = q[if (i + 1 == q.len) 0 else i + 1];
            const down = a.y < b.y;
            const hi = if (down) a else b;
            const lo = if (down) b else a;
            // Sub-line k is sampled at its middle.
            const y0 = (hi.y - top) * n - 0.5;
            const y1 = (lo.y - top) * n - 0.5;
            const from = @max(0, if (smooth) @ceil(y0) else @floor(y0 + 1));
            const to = @min(total, if (smooth) @ceil(y1) else @floor(y1 + 1));
            if (!(from < to)) continue;
            const slope = (lo.x - hi.x) / (y1 - y0);
            const x = hi.x - left + (from - y0) * slope;
            if (!std.math.isFinite(x) or !std.math.isFinite(slope)) continue;
            try edges.append(gpa, .{ .from = @intFromFloat(from), .to = @intFromFloat(to), .x = x, .dx = slope, .dir = if (down) 1 else -1 });
        }
    }
    if (edges.items.len == 0) return;
    if (edges.items.len > std.math.maxInt(u32)) return error.TooComplex;
    try work.spend(edges.items.len * 8);
    std.mem.sortUnstable(Edge, edges.items, {}, struct {
        fn less(_: void, a: Edge, b: Edge) bool {
            return a.from < b.from;
        }
    }.less);

    // Differences between neighbours: a covered stretch touches only its ends.
    const acc = try gpa.alloc(f32, @as(usize, w) + 2);
    defer gpa.free(acc);
    @memset(acc, 0);
    const coverage = try gpa.alloc(u8, w);
    defer gpa.free(coverage);
    var active: std.ArrayList(Crossing) = .empty;
    defer active.deinit(gpa);
    var next: usize = 0;
    const per: u32 = if (smooth) sub else 1;
    var row: u32 = edges.items[0].from / per;
    while (row < rows) : (row += 1) {
        if (active.items.len == 0) {
            if (next >= edges.items.len) break;
            row = @max(row, edges.items[next].from / per);
        }
        var lo: u32 = w;
        var hi: u32 = 0;
        for (row * per..(row + 1) * per) |line_at| {
            const line: u32 = @intCast(line_at);
            var kept: usize = 0;
            for (active.items) |c| {
                const e = edges.items[c.edge];
                if (e.to <= line) continue;
                active.items[kept] = .{ .edge = c.edge, .x = e.x + e.dx * @as(f64, @floatFromInt(line - e.from)) };
                kept += 1;
            }
            active.shrinkRetainingCapacity(kept);
            while (next < edges.items.len and edges.items[next].from <= line) : (next += 1) {
                try active.append(gpa, .{ .x = edges.items[next].x, .edge = @intCast(next) });
            }
            try work.spend(active.items.len * 8);
            if (!sort(active.items)) try work.spend(active.items.len * 40);
            var winding: i32 = 0;
            var start: f64 = 0;
            for (active.items) |c| {
                const before = winding;
                winding = if (rule == .nonzero) winding + edges.items[c.edge].dir else winding ^ 1;
                if (before == 0 and winding != 0) start = c.x;
                if (before != 0 and winding == 0) {
                    const width: f64 = @floatFromInt(w);
                    if (smooth) {
                        span(acc, std.math.clamp(start, 0, width), std.math.clamp(c.x, 0, width), &lo, &hi);
                    } else {
                        const a = std.math.clamp(@floor(start + 0.5), 0, width);
                        const b = std.math.clamp(@floor(c.x + 0.5), 0, width);
                        if (b > a) span(acc, a, b, &lo, &hi);
                    }
                }
            }
        }
        if (lo >= hi) continue;
        hi = @min(hi, w);
        var sum: f32 = 0;
        const k: f32 = 255.0 / @as(f32, @floatFromInt(per));
        for (coverage[lo..hi], acc[lo..hi]) |*c, d| {
            sum += d;
            c.* = @intFromFloat(@min(255, @max(0, sum * k + 0.5)));
        }
        @memset(acc[lo..@min(acc.len, hi + 2)], 0);
        try work.spend(hi - lo);
        try sink.row(clip.y0 + @as(i32, @intCast(row)), clip.x0 + @as(i32, @intCast(lo)), coverage[lo..hi]);
    }
}

/// Mostly in order already, since edges keep their order from line to line.
/// False if it took a full sort.
fn sort(c: []Crossing) bool {
    var moves: usize = 0;
    for (1..@max(1, c.len)) |i| {
        const v = c[i];
        var j = i;
        while (j > 0 and c[j - 1].x > v.x) : (j -= 1) c[j] = c[j - 1];
        c[j] = v;
        moves += i - j;
        if (moves > 8 * c.len) {
            std.mem.sortUnstable(Crossing, c, {}, struct {
                fn less(_: void, a: Crossing, b: Crossing) bool {
                    return a.x < b.x;
                }
            }.less);
            return false;
        }
    }
    return true;
}

/// Add the stretch from `a` to `b`, 0 ≤ a ≤ b ≤ width.
fn span(acc: []f32, a: f64, b: f64, lo: *u32, hi: *u32) void {
    if (!(b > a)) return;
    const ia: u32 = @intFromFloat(a);
    const ib: u32 = @intFromFloat(b);
    const fa: f32 = @floatCast(a - @floor(a));
    const fb: f32 = @floatCast(b - @floor(b));
    // Coverage rises over the pixel where the stretch starts and falls where it ends.
    acc[ia] += 1 - fa;
    acc[ia + 1] += fa;
    acc[ib] -= 1 - fb;
    acc[ib + 1] -= fb;
    lo.* = @min(lo.*, ia);
    hi.* = @max(hi.*, ib + 1);
}
