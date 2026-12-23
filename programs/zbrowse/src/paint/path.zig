//! Outlines: straight and curved contours, strokes turned into outlines, and the share of
//! each pixel an outline covers. Coordinates are checked and bounded, so a hostile picture can
//! cost time only up to the limits here.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zr = @import("zraster");
const effects = @import("../css/effects.zig");
const Matrix = effects.Matrix;
const Rect = zr.Rect;

pub const Point = [2]f32;

pub const limits = struct {
    pub const max_points = 400_000;
    /// Coordinates past this are pulled in; no screen is so large.
    pub const far: f32 = 1e6;
};

pub const Rule = enum { non_zero, even_odd };
pub const Cap = enum { butt, round, square };
pub const Join = enum { miter, round, bevel };

/// A corner of the outline as written, with the ways the line comes in and goes out.
pub const Knot = struct { at: Point, in: ?Point = null, out: ?Point = null };

pub const Pen = struct {
    width: f32 = 1,
    cap: Cap = .butt,
    join: Join = .miter,
    miter_limit: f32 = 4,
    dash: []const f32 = &.{},
    dash_offset: f32 = 0,
};

pub const Path = struct {
    points: std.ArrayList(Point) = .empty,
    /// Where each contour ends in `points`, and whether it was closed.
    ends: std.ArrayList(End) = .empty,
    /// Largest distance between a curve and the lines drawn for it.
    tolerance: f32 = 0.1,
    start: Point = .{ 0, 0 },
    at: Point = .{ 0, 0 },
    open: bool = false,
    /// Corners, kept only when `track` is set.
    knots: std.ArrayList(Knot) = .empty,
    track: bool = false,
    first_knot: usize = 0,

    pub const End = struct { at: u32, closed: bool };

    pub fn deinit(p: *Path, gpa: Allocator) void {
        p.points.deinit(gpa);
        p.ends.deinit(gpa);
        p.knots.deinit(gpa);
    }

    pub fn clear(p: *Path) void {
        p.points.clearRetainingCapacity();
        p.ends.clearRetainingCapacity();
        p.knots.clearRetainingCapacity();
        p.open = false;
        p.start = .{ 0, 0 };
        p.at = .{ 0, 0 };
    }

    fn sane(q: Point) Point {
        var out: Point = undefined;
        for (&out, q) |*o, v| o.* = if (std.math.isNan(v)) 0 else std.math.clamp(v, -limits.far, limits.far);
        return out;
    }

    fn push(p: *Path, gpa: Allocator, q: Point) Allocator.Error!void {
        if (p.points.items.len >= limits.max_points) return;
        try p.points.append(gpa, sane(q));
    }

    pub fn moveTo(p: *Path, gpa: Allocator, q: Point) Allocator.Error!void {
        try p.finish(gpa, false);
        p.start = sane(q);
        p.at = p.start;
        if (p.track) {
            p.first_knot = p.knots.items.len;
            try p.knots.append(gpa, .{ .at = p.start });
        }
    }

    /// Note the corner at the end of a piece whose points start at `from`.
    fn corner(p: *Path, gpa: Allocator, from: usize) Allocator.Error!void {
        if (!p.track or from == 0 or from >= p.points.items.len) return;
        const q = p.points.items[from - 1 ..];
        var out: ?Point = null;
        for (q[1..]) |x| if (!near(x, q[0])) {
            out = .{ x[0] - q[0][0], x[1] - q[0][1] };
            break;
        };
        const last = q[q.len - 1];
        var in: ?Point = null;
        var i = q.len - 1;
        while (i > 0) {
            i -= 1;
            if (!near(q[i], last)) {
                in = .{ last[0] - q[i][0], last[1] - q[i][1] };
                break;
            }
        }
        if (p.knots.items.len > 0) p.knots.items[p.knots.items.len - 1].out = out;
        try p.knots.append(gpa, .{ .at = last, .in = in });
    }

    fn begin(p: *Path, gpa: Allocator) Allocator.Error!void {
        if (p.open) return;
        p.open = true;
        try p.push(gpa, p.at);
    }

    pub fn lineTo(p: *Path, gpa: Allocator, q: Point) Allocator.Error!void {
        try p.begin(gpa);
        const from = p.points.items.len;
        p.at = sane(q);
        try p.push(gpa, p.at);
        try p.corner(gpa, from);
    }

    pub fn quadTo(p: *Path, gpa: Allocator, c: Point, q: Point) Allocator.Error!void {
        const a = p.at;
        const k = 2.0 / 3.0;
        return p.cubicTo(gpa, .{ a[0] + (c[0] - a[0]) * k, a[1] + (c[1] - a[1]) * k }, .{ q[0] + (c[0] - q[0]) * k, q[1] + (c[1] - q[1]) * k }, q);
    }

    pub fn cubicTo(p: *Path, gpa: Allocator, c1_in: Point, c2_in: Point, q_in: Point) Allocator.Error!void {
        try p.begin(gpa);
        const from = p.points.items.len;
        const a = p.at;
        const c1 = sane(c1_in);
        const c2 = sane(c2_in);
        const q = sane(q_in);
        // Steps enough for the curve's sharpest bend (Wang's formula).
        const dx = @max(@abs(a[0] - 2 * c1[0] + c2[0]), @abs(c1[0] - 2 * c2[0] + q[0]));
        const dy = @max(@abs(a[1] - 2 * c1[1] + c2[1]), @abs(c1[1] - 2 * c2[1] + q[1]));
        const n: usize = @intFromFloat(std.math.clamp(@ceil(@sqrt(@sqrt(dx * dx + dy * dy) * 0.75 / @max(p.tolerance, 1e-6))), 1, 200));
        for (1..n) |i| {
            const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            const s = 1 - t;
            const w = [4]f32{ s * s * s, 3 * s * s * t, 3 * s * t * t, t * t * t };
            try p.push(gpa, .{ w[0] * a[0] + w[1] * c1[0] + w[2] * c2[0] + w[3] * q[0], w[0] * a[1] + w[1] * c1[1] + w[2] * c2[1] + w[3] * q[1] });
        }
        p.at = q;
        try p.push(gpa, q);
        try p.corner(gpa, from);
    }

    /// An elliptical arc as SVG paths write it (SVG 2, appendix B.2).
    pub fn arcTo(p: *Path, gpa: Allocator, rx_in: f32, ry_in: f32, turned: f32, large: bool, sweep: bool, q_in: Point) Allocator.Error!void {
        const a = p.at;
        const q = sane(q_in);
        var rx = @min(@abs(rx_in), limits.far);
        var ry = @min(@abs(ry_in), limits.far);
        if (a[0] == q[0] and a[1] == q[1]) return;
        if (!(rx > 1e-6) or !(ry > 1e-6)) return p.lineTo(gpa, q);
        const phi = @mod(turned, 360) * std.math.pi / 180;
        const cs = @cos(phi);
        const sn = @sin(phi);
        const hx = (a[0] - q[0]) / 2;
        const hy = (a[1] - q[1]) / 2;
        const x = cs * hx + sn * hy;
        const y = -sn * hx + cs * hy;
        const grow = (x / rx) * (x / rx) + (y / ry) * (y / ry);
        if (grow > 1) {
            rx *= @sqrt(grow);
            ry *= @sqrt(grow);
        }
        const u = (x / rx) * (x / rx) + (y / ry) * (y / ry);
        var k = @sqrt(@max(0, 1 / @max(u, 1e-12) - 1));
        if (large == sweep) k = -k;
        const cx1 = k * rx * y / ry;
        const cy1 = -k * ry * x / rx;
        const cx = cs * cx1 - sn * cy1 + (a[0] + q[0]) / 2;
        const cy = sn * cx1 + cs * cy1 + (a[1] + q[1]) / 2;
        const turn_from = std.math.atan2((y - cy1) / ry, (x - cx1) / rx);
        var sweep_angle = std.math.atan2((-y - cy1) / ry, (-x - cx1) / rx) - turn_from;
        if (sweep and sweep_angle < 0) sweep_angle += 2 * std.math.pi;
        if (!sweep and sweep_angle > 0) sweep_angle -= 2 * std.math.pi;
        try p.begin(gpa);
        const from = p.points.items.len;
        const n = steps(@max(rx, ry), @abs(sweep_angle), p.tolerance);
        for (1..n) |i| {
            const t = turn_from + sweep_angle * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            const ex = rx * @cos(t);
            const ey = ry * @sin(t);
            try p.push(gpa, .{ cx + cs * ex - sn * ey, cy + sn * ex + cs * ey });
        }
        p.at = q;
        try p.push(gpa, q);
        try p.corner(gpa, from);
    }

    pub fn close(p: *Path, gpa: Allocator) Allocator.Error!void {
        try p.begin(gpa);
        if (p.track and p.knots.items.len > p.first_knot) {
            const k = p.knots.items;
            const last = &k[k.len - 1];
            const first = &k[p.first_knot];
            // The closing line, or the way the last piece came in when it is already there.
            const way: ?Point = if (near(p.at, p.start)) last.in else .{ p.start[0] - p.at[0], p.start[1] - p.at[1] };
            if (!near(p.at, p.start)) last.out = way;
            first.in = way;
            try p.knots.append(gpa, .{ .at = p.start, .in = way, .out = k[p.first_knot].out });
        }
        try p.finish(gpa, true);
        p.at = p.start;
    }

    /// End the current contour, if any.
    pub fn finish(p: *Path, gpa: Allocator, closed: bool) Allocator.Error!void {
        if (!p.open) return;
        p.open = false;
        try p.ends.append(gpa, .{ .at = @intCast(p.points.items.len), .closed = closed });
    }

    /// A box with its corners rounded, clockwise from the top left.
    pub fn rounded(p: *Path, gpa: Allocator, x: f32, y: f32, w: f32, h: f32, radii: [4][2]f32) Allocator.Error!void {
        const r = radii;
        try p.moveTo(gpa, .{ x + r[0][0], y });
        try p.lineTo(gpa, .{ x + w - r[1][0], y });
        try p.arcTo(gpa, r[1][0], r[1][1], 0, false, true, .{ x + w, y + r[1][1] });
        try p.lineTo(gpa, .{ x + w, y + h - r[2][1] });
        try p.arcTo(gpa, r[2][0], r[2][1], 0, false, true, .{ x + w - r[2][0], y + h });
        try p.lineTo(gpa, .{ x + r[3][0], y + h });
        try p.arcTo(gpa, r[3][0], r[3][1], 0, false, true, .{ x, y + h - r[3][1] });
        try p.lineTo(gpa, .{ x, y + r[0][1] });
        try p.arcTo(gpa, r[0][0], r[0][1], 0, false, true, .{ x + r[0][0], y });
        try p.close(gpa);
    }

    pub fn ellipse(p: *Path, gpa: Allocator, cx: f32, cy: f32, rx: f32, ry: f32) Allocator.Error!void {
        if (!(rx > 0) or !(ry > 0)) return;
        try p.moveTo(gpa, .{ cx + rx, cy });
        for ([4]Point{ .{ cx, cy + ry }, .{ cx - rx, cy }, .{ cx, cy - ry }, .{ cx + rx, cy } }) |q| try p.arcTo(gpa, rx, ry, 0, false, true, q);
        try p.close(gpa);
    }

    pub fn transform(p: *Path, m: Matrix) void {
        for (p.points.items) |*q| q.* = sane(effects.point(m, q[0], q[1]));
    }

    /// Left, top, right, bottom. Null when there is nothing.
    pub fn bounds(p: *const Path) ?[4]f32 {
        if (p.points.items.len == 0) return null;
        var b: [4]f32 = .{ std.math.inf(f32), std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32) };
        for (p.points.items) |q| {
            b[0] = @min(b[0], q[0]);
            b[1] = @min(b[1], q[1]);
            b[2] = @max(b[2], q[0]);
            b[3] = @max(b[3], q[1]);
        }
        return b;
    }

    // ---- strokes -----------------------------------------------------------------------------

    /// Add to `out` the outline of `p` drawn with `pen`: a piece for each line, join and cap,
    /// all wound the same way so that overlaps count once.
    pub fn stroke(p: *Path, gpa: Allocator, pen: Pen, out: *Path) Allocator.Error!void {
        try p.finish(gpa, false);
        if (!(pen.width > 0)) return;
        var s: Stroker = .{ .gpa = gpa, .pen = pen, .half = @min(pen.width, limits.far) / 2, .out = out };
        var total: f32 = 0;
        var usable = pen.dash.len > 0;
        for (pen.dash) |d| {
            if (!(d >= 0)) usable = false;
            total += d;
        }
        usable = usable and total > pen.width * 0.01 and std.math.isFinite(total);
        var from: usize = 0;
        var clean: std.ArrayList(Point) = .empty;
        defer clean.deinit(gpa);
        for (p.ends.items) |e| {
            // Repeated points have no direction to draw in.
            clean.clearRetainingCapacity();
            for (p.points.items[from..e.at]) |q| {
                if (clean.items.len > 0 and near(clean.items[clean.items.len - 1], q)) continue;
                try clean.append(gpa, q);
            }
            from = e.at;
            if (e.closed and clean.items.len > 1 and near(clean.items[0], clean.items[clean.items.len - 1])) _ = clean.pop();
            if (clean.items.len == 0) continue;
            if (clean.items.len == 1) {
                try s.dot(clean.items[0]);
            } else if (usable) {
                if (e.closed) try clean.append(gpa, clean.items[0]);
                try s.dashes(clean.items, total);
            } else try s.line(clean.items, e.closed);
        }
    }
};

fn near(a: Point, b: Point) bool {
    return @abs(a[0] - b[0]) < 1e-5 and @abs(a[1] - b[1]) < 1e-5;
}

fn steps(r: f32, sweep: f32, tolerance: f32) usize {
    const each = 2 * std.math.acos(1 - @min(1, tolerance / @max(r, 1e-6)));
    return @intFromFloat(std.math.clamp(@ceil(sweep / @max(each, 1e-3)), 2, 256));
}

const Stroker = struct {
    gpa: Allocator,
    pen: Pen,
    half: f32,
    out: *Path,

    fn piece(s: *Stroker, points: []const Point) Allocator.Error!void {
        var area: f32 = 0;
        for (points, 0..) |a, i| {
            const b = points[(i + 1) % points.len];
            area += (a[0] - points[0][0]) * (b[1] - points[0][1]) - (b[0] - points[0][0]) * (a[1] - points[0][1]);
        }
        if (s.out.points.items.len + points.len > limits.max_points) return;
        for (0..points.len) |i| try s.out.push(s.gpa, points[if (area >= 0) i else points.len - 1 - i]);
        try s.out.ends.append(s.gpa, .{ .at = @intCast(s.out.points.items.len), .closed = true });
    }

    fn disc(s: *Stroker, c: Point) Allocator.Error!void {
        const n = steps(s.half, 2 * std.math.pi, s.out.tolerance);
        if (s.out.points.items.len + n > limits.max_points) return;
        for (0..n) |i| {
            const t = 2 * std.math.pi * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            try s.out.push(s.gpa, .{ c[0] + s.half * @cos(t), c[1] + s.half * @sin(t) });
        }
        try s.out.ends.append(s.gpa, .{ .at = @intCast(s.out.points.items.len), .closed = true });
    }

    /// A contour of one point shows only its caps.
    fn dot(s: *Stroker, c: Point) Allocator.Error!void {
        const h = s.half;
        switch (s.pen.cap) {
            .butt => {},
            .round => try s.disc(c),
            .square => try s.piece(&.{ .{ c[0] - h, c[1] - h }, .{ c[0] + h, c[1] - h }, .{ c[0] + h, c[1] + h }, .{ c[0] - h, c[1] + h } }),
        }
    }

    fn direction(a: Point, b: Point) Point {
        const dx = b[0] - a[0];
        const dy = b[1] - a[1];
        const l = @max(@sqrt(dx * dx + dy * dy), 1e-9);
        return .{ dx / l, dy / l };
    }

    fn line(s: *Stroker, q: []const Point, closed: bool) Allocator.Error!void {
        const n = if (closed) q.len else q.len - 1;
        for (0..n) |i| {
            var a = q[i];
            var b = q[(i + 1) % q.len];
            const d = direction(a, b);
            const h = s.half;
            if (!closed and s.pen.cap == .square) {
                if (i == 0) a = .{ a[0] - d[0] * h, a[1] - d[1] * h };
                if (i + 1 == n) b = .{ b[0] + d[0] * h, b[1] + d[1] * h };
            }
            const nx = -d[1] * h;
            const ny = d[0] * h;
            try s.piece(&.{ .{ a[0] + nx, a[1] + ny }, .{ b[0] + nx, b[1] + ny }, .{ b[0] - nx, b[1] - ny }, .{ a[0] - nx, a[1] - ny } });
            if (closed or i + 1 < n) try s.corner(q[i], q[(i + 1) % q.len], q[(i + 2) % q.len]);
        }
        if (!closed and s.pen.cap == .round) {
            try s.disc(q[0]);
            try s.disc(q[q.len - 1]);
        }
    }

    fn corner(s: *Stroker, a: Point, b: Point, c: Point) Allocator.Error!void {
        const d = direction(a, b);
        const e = direction(b, c);
        const cross = d[0] * e[1] - d[1] * e[0];
        const dot_ = d[0] * e[0] + d[1] * e[1];
        // Nearly straight on, as between the short lines of a curve: the gap is a hair.
        if (@abs(cross) < 1e-4 and dot_ > 0) return;
        if (s.pen.join == .round) return s.disc(b);
        // The gap opens on the outside of the turn.
        const h: f32 = if (cross > 0) -s.half else s.half;
        const p: Point = .{ b[0] - d[1] * h, b[1] + d[0] * h };
        const q: Point = .{ b[0] - e[1] * h, b[1] + e[0] * h };
        const half_cos = @sqrt(@max(0, (1 + dot_) / 2));
        if (s.pen.join == .miter and half_cos * s.pen.miter_limit >= 1) {
            const mx = (p[0] + q[0]) / 2 - b[0];
            const my = (p[1] + q[1]) / 2 - b[1];
            const k = 1 / @max(half_cos * half_cos, 1e-6);
            return s.piece(&.{ b, p, .{ b[0] + mx * k, b[1] + my * k }, q });
        }
        try s.piece(&.{ b, p, q });
    }

    fn dashes(s: *Stroker, q: []const Point, total: f32) Allocator.Error!void {
        const n = s.pen.dash.len;
        // An odd list is read twice over, so that dashes and gaps swap.
        const round_ = if (n % 2 == 1) total * 2 else total;
        var left = @mod(s.pen.dash_offset, round_);
        if (!std.math.isFinite(left)) left = 0;
        var i: usize = 0;
        // A dash of no length still shows its caps, so one at the very start is kept.
        while (left > 0 and left >= s.pen.dash[i % n]) : (i += 1) {
            left -= s.pen.dash[i % n];
            if (i > 4 * n) break;
        }
        var room = s.pen.dash[i % n] - left;
        var run: std.ArrayList(Point) = .empty;
        defer run.deinit(s.gpa);
        if (i % 2 == 0) try run.append(s.gpa, q[0]);
        var pieces: usize = 0;
        for (q[0 .. q.len - 1], q[1..]) |a, b| {
            const d = direction(a, b);
            const long = (b[0] - a[0]) * d[0] + (b[1] - a[1]) * d[1];
            var at: f32 = 0;
            while (long - at > room) {
                at += room;
                pieces += 1;
                if (pieces > 20_000) return;
                const cut: Point = .{ a[0] + d[0] * at, a[1] + d[1] * at };
                if (i % 2 == 0) {
                    try run.append(s.gpa, cut);
                    try s.run_(run.items);
                    run.clearRetainingCapacity();
                } else {
                    run.clearRetainingCapacity();
                    try run.append(s.gpa, cut);
                }
                i += 1;
                room = s.pen.dash[i % n];
            }
            room -= long - at;
            if (i % 2 == 0) try run.append(s.gpa, b);
        }
        if (i % 2 == 0) try s.run_(run.items);
    }

    fn run_(s: *Stroker, q: []const Point) Allocator.Error!void {
        var clean: std.ArrayList(Point) = .empty;
        defer clean.deinit(s.gpa);
        for (q) |x| if (clean.items.len == 0 or !near(clean.items[clean.items.len - 1], x)) try clean.append(s.gpa, x);
        if (clean.items.len == 1) return s.dot(clean.items[0]);
        if (clean.items.len > 1) try s.line(clean.items, false);
    }
};

// ---- coverage ------------------------------------------------------------------------------------

pub const Raster = struct {
    acc: std.ArrayList(f32) = .empty,
    cover: std.ArrayList(u8) = .empty,

    pub const Covered = struct {
        rect: Rect,
        mask: zr.Mask,
    };

    pub fn deinit(r: *Raster, gpa: Allocator) void {
        r.acc.deinit(gpa);
        r.cover.deinit(gpa);
    }

    /// How much of each pixel in `clip` the outline covers, 0 to 255. The mask is good until
    /// the next call. Null when nothing of it shows.
    pub fn fill(r: *Raster, gpa: Allocator, p: *Path, rule: Rule, clip: Rect) Allocator.Error!?Covered {
        try p.finish(gpa, true);
        const b = p.bounds() orelse return null;
        const box = Rect.fromEdges(@intFromFloat(@floor(b[0])), @intFromFloat(@floor(b[1])), @intFromFloat(@ceil(b[2])), @intFromFloat(@ceil(b[3]))).intersect(clip);
        if (box.isEmpty()) return null;
        const w: usize = @intCast(box.w);
        const h: usize = @intCast(box.h);
        // Each row holds the change in coverage from one pixel to the next.
        const stride = w + 2;
        try r.acc.resize(gpa, stride * h);
        try r.cover.resize(gpa, w * h);
        @memset(r.acc.items, 0);
        const ox: f32 = @floatFromInt(box.x);
        const oy: f32 = @floatFromInt(box.y);
        var from: usize = 0;
        for (p.ends.items) |e| {
            const q = p.points.items[from..e.at];
            from = e.at;
            if (q.len < 2) continue;
            var a = q[q.len - 1];
            for (q) |c| {
                r.edge(stride, h, .{ a[0] - ox, a[1] - oy }, .{ c[0] - ox, c[1] - oy });
                a = c;
            }
        }
        for (0..h) |y| {
            var sum: f32 = 0;
            for (r.acc.items[y * stride ..][0..w], r.cover.items[y * w ..][0..w]) |d, *o| {
                sum += d;
                var v = @abs(sum);
                if (rule == .even_odd) {
                    v = @mod(v, 2);
                    if (v > 1) v = 2 - v;
                }
                o.* = @intFromFloat(@min(v, 1) * 255 + 0.5);
            }
        }
        return .{ .rect = box, .mask = .{ .data = r.cover.items, .width = @intCast(w), .height = @intCast(h), .stride = @intCast(w) } };
    }

    /// Add one line, its parts to the left of the picture pressed against the left side.
    fn edge(r: *Raster, stride: usize, h: usize, a_in: Point, b_in: Point) void {
        if (a_in[1] == b_in[1]) return;
        const down = a_in[1] < b_in[1];
        const sign: f32 = if (down) 1 else -1;
        var a = if (down) a_in else b_in;
        var b = if (down) b_in else a_in;
        const slope = (b[0] - a[0]) / (b[1] - a[1]);
        const bottom: f32 = @floatFromInt(h);
        if (b[1] <= 0 or a[1] >= bottom) return;
        if (a[1] < 0) a = .{ a[0] - a[1] * slope, 0 };
        if (b[1] > bottom) b = .{ b[0] - (b[1] - bottom) * slope, bottom };
        const right: f32 = @floatFromInt(stride - 2);
        // Split where the line crosses either side.
        var cuts: [4]f32 = .{ a[1], b[1], b[1], b[1] };
        var n: usize = 1;
        if (@abs(slope) > 1e-9) {
            var ys = [2]f32{ a[1] - a[0] / slope, a[1] + (right - a[0]) / slope };
            if (ys[0] > ys[1]) std.mem.swap(f32, &ys[0], &ys[1]);
            for (ys) |y| if (y > cuts[n - 1] and y < b[1]) {
                cuts[n] = y;
                n += 1;
            };
        }
        cuts[n] = b[1];
        for (0..n) |i| {
            const y0 = cuts[i];
            const y1 = cuts[i + 1];
            if (y1 <= y0) continue;
            const x0 = std.math.clamp(a[0] + (y0 - a[1]) * slope, 0, right);
            const x1 = std.math.clamp(a[0] + (y1 - a[1]) * slope, 0, right);
            r.inside(stride, h, .{ x0, y0 }, .{ x1, y1 }, sign);
        }
    }

    fn inside(r: *Raster, stride: usize, h: usize, a: Point, b: Point, sign: f32) void {
        const slope = (b[0] - a[0]) / (b[1] - a[1]);
        const first: usize = @intFromFloat(@floor(a[1]));
        const last: usize = @min(h, @as(usize, @intFromFloat(@ceil(b[1]))));
        const right: f32 = @floatFromInt(stride - 2);
        var x = a[0];
        var y = a[1];
        for (first..last) |row| {
            const y_end = @min(b[1], @as(f32, @floatFromInt(row + 1)));
            const dy = y_end - y;
            if (dy <= 0) continue;
            const x_end = std.math.clamp(x + slope * dy, 0, right);
            const acc = r.acc.items[row * stride ..][0..stride];
            const d = dy * sign;
            const lo = @min(x, x_end);
            const hi = @max(x, x_end);
            const c: usize = @intFromFloat(@floor(lo));
            const c_end: usize = @intFromFloat(@ceil(hi));
            if (c_end <= c + 1) {
                // Within one pixel: its share is what lies to the right of the line.
                const mid = (lo + hi) / 2 - @as(f32, @floatFromInt(c));
                acc[c] += d * (1 - mid);
                acc[c + 1] += d * mid;
            } else {
                const per = 1 / (hi - lo);
                const f0 = 1 - (lo - @as(f32, @floatFromInt(c)));
                const a0 = 0.5 * per * f0 * f0;
                const f1 = hi - @as(f32, @floatFromInt(c_end - 1));
                const am = 0.5 * per * f1 * f1;
                acc[c] += d * a0;
                if (c_end == c + 2) {
                    acc[c + 1] += d * (1 - a0 - am);
                } else {
                    const a1 = per * (f0 + 0.5);
                    acc[c + 1] += d * (a1 - a0);
                    for (acc[c + 2 .. c_end - 1]) |*o| o.* += d * per;
                    const a2 = a1 + per * @as(f32, @floatFromInt(c_end - c - 3));
                    acc[c_end - 1] += d * (1 - a2 - am);
                }
                acc[c_end] += d * am;
            }
            x = x_end;
            y = y_end;
        }
    }
};

// ---- tests -------------------------------------------------------------------------------------------

const testing = std.testing;

fn areaOf(p: *Path, rule: Rule) !f64 {
    var r: Raster = .{};
    defer r.deinit(testing.allocator);
    const c = try r.fill(testing.allocator, p, rule, Rect.init(0, 0, 200, 200)) orelse return 0;
    var sum: f64 = 0;
    for (0..c.mask.height) |y| for (c.mask.row(@intCast(y))) |v| {
        sum += @as(f64, @floatFromInt(v)) / 255;
    };
    return sum;
}

test "covered areas agree with geometry" {
    const a = testing.allocator;
    var p: Path = .{ .tolerance = 0.01 };
    defer p.deinit(a);
    try p.ellipse(a, 60.3, 70.7, 40, 25);
    try testing.expectApproxEqRel(std.math.pi * 40.0 * 25.0, try areaOf(&p, .non_zero), 0.002);

    // A triangle at an awkward angle, half base times height.
    p.clear();
    try p.moveTo(a, .{ 10.25, 10.5 });
    try p.lineTo(a, .{ 150.75, 40.25 });
    try p.lineTo(a, .{ 60.5, 170.1 });
    try p.close(a);
    const want = @abs((150.75 - 10.25) * (170.1 - 10.5) - (60.5 - 10.25) * (40.25 - 10.5)) / 2.0;
    try testing.expectApproxEqRel(want, try areaOf(&p, .non_zero), 0.002);

    // Two squares wound the same way: once over where they overlap, or a hole.
    p.clear();
    for ([_]f32{ 10, 20 }) |o| {
        try p.moveTo(a, .{ o, o });
        try p.lineTo(a, .{ o + 40, o });
        try p.lineTo(a, .{ o + 40, o + 40 });
        try p.lineTo(a, .{ o, o + 40 });
        try p.close(a);
    }
    try testing.expectApproxEqAbs(2 * 1600.0 - 900.0, try areaOf(&p, .non_zero), 1);
    try testing.expectApproxEqAbs(2 * 1600.0 - 2 * 900.0, try areaOf(&p, .even_odd), 1);

    // Parts past every side of the picture count only for what they cover inside.
    p.clear();
    try p.moveTo(a, .{ -500, -500 });
    try p.lineTo(a, .{ 700, -500 });
    try p.lineTo(a, .{ 700, 100 });
    try p.lineTo(a, .{ -500, 100 });
    try testing.expectApproxEqAbs(200.0 * 100.0, try areaOf(&p, .non_zero), 1);
}

test "strokes: caps, joins and dashes" {
    const a = testing.allocator;
    var p: Path = .{};
    defer p.deinit(a);
    var o: Path = .{ .tolerance = 0.01 };
    defer o.deinit(a);
    const pens = .{
        .{ Pen{ .width = 10 }, 1000.0 },
        .{ Pen{ .width = 10, .cap = .square }, 1100.0 },
        .{ Pen{ .width = 10, .cap = .round }, 1000.0 + std.math.pi * 25.0 },
        .{ Pen{ .width = 10, .dash = &.{ 15, 10 } }, 600.0 },
        .{ Pen{ .width = 10, .dash = &.{10}, .dash_offset = 5 }, 500.0 },
    };
    inline for (pens) |c| {
        p.clear();
        o.clear();
        try p.moveTo(a, .{ 20, 50 });
        try p.lineTo(a, .{ 120, 50 });
        try p.stroke(a, c[0], &o);
        try testing.expectApproxEqAbs(@as(f64, c[1]), try areaOf(&o, .non_zero), 2);
    }
    // A square outline: mitred corners fill it out to 60 by 60, less the 40 by 40 inside.
    inline for (.{ .{ Join.miter, 2000.0 }, .{ Join.bevel, 2000.0 - 4 * 12.5 }, .{ Join.round, 2000.0 - 4 * (25.0 - std.math.pi * 25.0 / 4.0) } }) |c| {
        p.clear();
        o.clear();
        try p.moveTo(a, .{ 25, 25 });
        try p.lineTo(a, .{ 75, 25 });
        try p.lineTo(a, .{ 75, 75 });
        try p.lineTo(a, .{ 25, 75 });
        try p.close(a);
        try p.stroke(a, .{ .width = 10, .join = c[0] }, &o);
        try testing.expectApproxEqAbs(@as(f64, c[1]), try areaOf(&o, .non_zero), 2);
    }
}

test "hostile outlines cost no more than the limits" {
    const a = testing.allocator;
    var prng = std.Random.DefaultPrng.init(7);
    const rnd = prng.random();
    var r: Raster = .{};
    defer r.deinit(a);
    const odd = [_]f32{ 0, -0.0, 1, 1e-20, 1e20, -1e20, std.math.inf(f32), -std.math.inf(f32), std.math.nan(f32), 99.999, 200, 1e6 };
    for (0..400) |_| {
        var p: Path = .{};
        defer p.deinit(a);
        var o: Path = .{};
        defer o.deinit(a);
        const v = struct {
            fn f(q: std.Random) f32 {
                return if (q.uintLessThan(u8, 4) == 0) odd[q.uintLessThan(usize, odd.len)] else q.float(f32) * 240 - 20;
            }
        }.f;
        for (0..rnd.uintLessThan(usize, 12)) |_| switch (rnd.uintLessThan(u8, 6)) {
            0 => try p.moveTo(a, .{ v(rnd), v(rnd) }),
            1 => try p.lineTo(a, .{ v(rnd), v(rnd) }),
            2 => try p.cubicTo(a, .{ v(rnd), v(rnd) }, .{ v(rnd), v(rnd) }, .{ v(rnd), v(rnd) }),
            3 => try p.arcTo(a, v(rnd), v(rnd), v(rnd), rnd.boolean(), rnd.boolean(), .{ v(rnd), v(rnd) }),
            4 => try p.quadTo(a, .{ v(rnd), v(rnd) }, .{ v(rnd), v(rnd) }),
            else => try p.close(a),
        };
        try p.stroke(a, .{ .width = v(rnd), .cap = rnd.enumValue(Cap), .join = rnd.enumValue(Join), .miter_limit = v(rnd), .dash = &.{ @abs(v(rnd)), v(rnd) }, .dash_offset = v(rnd) }, &o);
        for ([_]*Path{ &p, &o }) |x| _ = try r.fill(a, x, rnd.enumValue(Rule), Rect.init(0, 0, 200, 200));
    }
}
