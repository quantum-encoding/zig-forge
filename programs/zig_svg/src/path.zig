//! Outlines: building, measuring, flattening, dashing and stroking.
//!
//! A stroke becomes a set of simple convex pieces (one per segment, join and cap), all wound the
//! same way, which filled with the nonzero rule are the stroked area.

const std = @import("std");
const Allocator = std.mem.Allocator;
const geom = @import("geom.zig");
const Work = @import("work.zig").Work;
const Point = geom.Point;
const Box = geom.Box;
const Matrix = geom.Matrix;

pub const Verb = enum(u8) { move, line, cubic, close };

pub const Path = struct {
    verbs: std.ArrayList(Verb) = .empty,
    points: std.ArrayList(Point) = .empty,
    start: Point = .{ .x = 0, .y = 0 },
    at: Point = .{ .x = 0, .y = 0 },

    pub fn deinit(p: *Path, gpa: Allocator) void {
        p.verbs.deinit(gpa);
        p.points.deinit(gpa);
        p.* = .{};
    }

    pub fn move(p: *Path, gpa: Allocator, to: Point) !void {
        // Only the last of several moves counts.
        if (p.verbs.items.len > 0 and p.verbs.items[p.verbs.items.len - 1] == .move) {
            p.points.items[p.points.items.len - 1] = to;
        } else {
            try p.verbs.append(gpa, .move);
            try p.points.append(gpa, to);
        }
        p.start = to;
        p.at = to;
    }

    /// After a close, drawing goes on from where the closed subpath began.
    fn begin(p: *Path, gpa: Allocator) !void {
        if (p.verbs.items.len == 0 or p.verbs.items[p.verbs.items.len - 1] == .close) try p.move(gpa, p.at);
    }

    pub fn line(p: *Path, gpa: Allocator, to: Point) !void {
        try p.begin(gpa);
        try p.verbs.append(gpa, .line);
        try p.points.append(gpa, to);
        p.at = to;
    }

    pub fn cubic(p: *Path, gpa: Allocator, c1: Point, c2: Point, to: Point) !void {
        try p.begin(gpa);
        try p.verbs.append(gpa, .cubic);
        try p.points.appendSlice(gpa, &.{ c1, c2, to });
        p.at = to;
    }

    pub fn quad(p: *Path, gpa: Allocator, c: Point, to: Point) !void {
        return p.cubic(gpa, p.at.lerp(c, 2.0 / 3.0), to.lerp(c, 2.0 / 3.0), to);
    }

    pub fn close(p: *Path, gpa: Allocator) !void {
        if (p.verbs.items.len == 0 or p.verbs.items[p.verbs.items.len - 1] == .close) return;
        try p.verbs.append(gpa, .close);
        p.at = p.start;
    }

    pub fn rect(p: *Path, gpa: Allocator, b: Box) !void {
        const c = b.corners();
        try p.move(gpa, c[0]);
        for (c[1..]) |q| try p.line(gpa, q);
        try p.close(gpa);
    }

    pub fn ellipse(p: *Path, gpa: Allocator, center: Point, rx: f64, ry: f64) !void {
        try p.move(gpa, .{ .x = center.x + rx, .y = center.y });
        for (0..4) |i| try p.quarter(gpa, center, rx, ry, i);
        try p.close(gpa);
    }

    /// A quarter of an ellipse, clockwise on screen from quarter turn `i` on.
    fn quarter(p: *Path, gpa: Allocator, c: Point, rx: f64, ry: f64, i: usize) !void {
        const k = 0.5522847498307936;
        const unit = [_][2]f64{ .{ 1, 0 }, .{ 0, 1 }, .{ -1, 0 }, .{ 0, -1 } };
        const a = unit[i % 4];
        const b = unit[(i + 1) % 4];
        const on = struct {
            fn f(o: Point, x: f64, y: f64, s: [2]f64, t: [2]f64, m: f64, n: f64) Point {
                return .{ .x = o.x + x * (s[0] * m + t[0] * n), .y = o.y + y * (s[1] * m + t[1] * n) };
            }
        }.f;
        try p.cubic(gpa, on(c, rx, ry, a, b, 1, k), on(c, rx, ry, a, b, k, 1), on(c, rx, ry, a, b, 0, 1));
    }

    pub fn roundedRect(p: *Path, gpa: Allocator, b: Box, rx: f64, ry: f64) !void {
        try p.move(gpa, .{ .x = b.x0 + rx, .y = b.y0 });
        try p.line(gpa, .{ .x = b.x1 - rx, .y = b.y0 });
        try p.quarter(gpa, .{ .x = b.x1 - rx, .y = b.y0 + ry }, rx, ry, 3);
        try p.line(gpa, .{ .x = b.x1, .y = b.y1 - ry });
        try p.quarter(gpa, .{ .x = b.x1 - rx, .y = b.y1 - ry }, rx, ry, 0);
        try p.line(gpa, .{ .x = b.x0 + rx, .y = b.y1 });
        try p.quarter(gpa, .{ .x = b.x0 + rx, .y = b.y1 - ry }, rx, ry, 1);
        try p.line(gpa, .{ .x = b.x0, .y = b.y0 + ry });
        try p.quarter(gpa, .{ .x = b.x0 + rx, .y = b.y0 + ry }, rx, ry, 2);
        try p.close(gpa);
    }

    /// SVG's elliptical arc (implementation notes, B.2.4 and B.2.5).
    pub fn arc(p: *Path, gpa: Allocator, rx_in: f64, ry_in: f64, rotation: f64, large: bool, sweep: bool, to: Point) !void {
        const from = p.at;
        if (from.eql(to)) return;
        var rx = @abs(rx_in);
        var ry = @abs(ry_in);
        if (rx < 1e-12 or ry < 1e-12) return p.line(gpa, to);
        const turn: Matrix = .rotate(rotation);
        const back: Matrix = .rotate(-rotation);
        const m = back.apply(from.sub(to).mul(0.5));
        const lambda = (m.x / rx) * (m.x / rx) + (m.y / ry) * (m.y / ry);
        if (lambda > 1) {
            rx *= @sqrt(lambda);
            ry *= @sqrt(lambda);
        }
        const n = (rx * m.y) * (rx * m.y) + (ry * m.x) * (ry * m.x);
        var k = @sqrt(@max(0, ((rx * ry) * (rx * ry) - n) / n));
        if (large == sweep) k = -k;
        const c: Point = .{ .x = k * rx * m.y / ry, .y = -k * ry * m.x / rx };
        const center = turn.apply(c).add(from.lerp(to, 0.5));
        const a0 = std.math.atan2((m.y - c.y) / ry, (m.x - c.x) / rx);
        const a1 = std.math.atan2((-m.y - c.y) / ry, (-m.x - c.x) / rx);
        var span = a1 - a0;
        if (sweep and span < 0) span += 2 * std.math.pi;
        if (!sweep and span > 0) span -= 2 * std.math.pi;
        if (!center.finite() or !std.math.isFinite(span) or !std.math.isFinite(a0)) return p.line(gpa, to);
        const parts: usize = @intFromFloat(@max(1, @ceil(@abs(span) / (std.math.pi / 2.0) - 1e-9)));
        const step = span / @as(f64, @floatFromInt(parts));
        const h = 4.0 / 3.0 * @tan(step / 4);
        const placed: Matrix = Matrix.translate(center.x, center.y).mul(turn).mul(.scale(rx, ry));
        for (0..parts) |i| {
            const t0 = a0 + step * @as(f64, @floatFromInt(i));
            const t1 = t0 + step;
            const c1: Point = .{ .x = @cos(t0) - h * @sin(t0), .y = @sin(t0) + h * @cos(t0) };
            const c2: Point = .{ .x = @cos(t1) + h * @sin(t1), .y = @sin(t1) - h * @cos(t1) };
            const end = if (i + 1 == parts) to else placed.apply(.{ .x = @cos(t1), .y = @sin(t1) });
            try p.cubic(gpa, placed.apply(c1), placed.apply(c2), end);
        }
    }

    /// The smallest box around the outline once `m` has been applied; curves by their extremes.
    pub fn bounds(p: *const Path, m: Matrix) Box {
        var b: Box = .{};
        var it = p.segments();
        var from: Point = undefined;
        while (it.next()) |s| {
            switch (s.verb) {
                .move => {
                    // A move that nothing follows draws nothing.
                    if (it.v < p.verbs.items.len and p.verbs.items[it.v] != .move) b.addPoint(m.apply(s.to));
                    from = m.apply(s.to);
                    continue;
                },
                .line => b.addPoint(m.apply(s.to)),
                .cubic => cubicBounds(&b, from, m.apply(s.c1), m.apply(s.c2), m.apply(s.to)),
                .close => {},
            }
            from = m.apply(s.to);
        }
        return b;
    }

    pub const Segment = struct { verb: Verb, from: Point, c1: Point = undefined, c2: Point = undefined, to: Point };

    pub fn segments(p: *const Path) Segments {
        return .{ .p = p };
    }

    pub const Segments = struct {
        p: *const Path,
        v: usize = 0,
        n: usize = 0,
        at: Point = .{ .x = 0, .y = 0 },
        start: Point = .{ .x = 0, .y = 0 },

        pub fn next(it: *Segments) ?Segment {
            if (it.v >= it.p.verbs.items.len) return null;
            const verb = it.p.verbs.items[it.v];
            it.v += 1;
            const q = it.p.points.items[it.n..];
            const from = it.at;
            switch (verb) {
                .move, .line => {
                    it.n += 1;
                    it.at = q[0];
                    if (verb == .move) it.start = q[0];
                    return .{ .verb = verb, .from = from, .to = q[0] };
                },
                .cubic => {
                    it.n += 3;
                    it.at = q[2];
                    return .{ .verb = .cubic, .from = from, .c1 = q[0], .c2 = q[1], .to = q[2] };
                },
                .close => {
                    it.at = it.start;
                    return .{ .verb = .close, .from = from, .to = it.start };
                },
            }
        }
    };
};

fn cubicAt(a: Point, b: Point, c: Point, d: Point, t: f64) Point {
    const u = 1 - t;
    const k0 = u * u * u;
    const k1 = 3 * u * u * t;
    const k2 = 3 * u * t * t;
    const k3 = t * t * t;
    return .{ .x = k0 * a.x + k1 * b.x + k2 * c.x + k3 * d.x, .y = k0 * a.y + k1 * b.y + k2 * c.y + k3 * d.y };
}

fn cubicBounds(box: *Box, a: Point, b: Point, c: Point, d: Point) void {
    box.addPoint(a);
    box.addPoint(d);
    inline for (.{ "x", "y" }) |axis| {
        const p0 = @field(a, axis);
        const p1 = @field(b, axis);
        const p2 = @field(c, axis);
        const p3 = @field(d, axis);
        // Where the derivative qa·t² + qb·t + qc is zero.
        const qa = p3 - 3 * p2 + 3 * p1 - p0;
        const qb = 2 * (p2 - 2 * p1 + p0);
        const qc = p1 - p0;
        var roots = [2]f64{ -1, -1 };
        if (@abs(qa) < 1e-12 * (@abs(qb) + @abs(qc))) {
            if (qb != 0) roots[0] = -qc / qb;
        } else {
            const disc = qb * qb - 4 * qa * qc;
            if (disc >= 0) {
                roots[0] = (-qb + @sqrt(disc)) / (2 * qa);
                roots[1] = (-qb - @sqrt(disc)) / (2 * qa);
            }
        }
        for (roots) |t| if (t > 0 and t < 1) box.addPoint(cubicAt(a, b, c, d, t));
    }
}

// ---- polylines --------------------------------------------------------------------------------

/// Most points in one set of lines.
const max_points = 1 << 22;

/// Subpaths made of straight lines.
pub const Lines = struct {
    /// Pays for each point: one curve makes up to `max_steps`, a round join more.
    work: *Work,
    points: std.ArrayList(Point) = .empty,
    /// Whether the point is on a curve's inside, where a stroke turns without a join.
    smooth: std.ArrayList(bool) = .empty,
    subpaths: std.ArrayList(Sub) = .empty,

    pub const Sub = struct { from: usize, to: usize, closed: bool };

    pub fn deinit(l: *Lines, gpa: Allocator) void {
        l.points.deinit(gpa);
        l.smooth.deinit(gpa);
        l.subpaths.deinit(gpa);
        l.* = .{ .work = l.work };
    }

    pub fn clear(l: *Lines) void {
        l.points.clearRetainingCapacity();
        l.smooth.clearRetainingCapacity();
        l.subpaths.clearRetainingCapacity();
    }

    pub fn add(l: *Lines, gpa: Allocator, p: Point, smooth: bool) !void {
        try l.work.spend(20);
        if (l.points.items.len == max_points) return error.TooComplex;
        try l.points.append(gpa, p);
        try l.smooth.append(gpa, smooth);
    }

    /// End the subpath that began at `from`. One without a point is dropped.
    pub fn end(l: *Lines, gpa: Allocator, from: usize, closed: bool) !void {
        if (l.points.items.len > from) try l.subpaths.append(gpa, .{ .from = from, .to = l.points.items.len, .closed = closed });
    }
};

/// Most lines one curve becomes.
const max_steps = 1024;

/// Curves become lines that stray from them by at most about `tolerance`. Points that are not
/// finite are left out.
pub fn flatten(gpa: Allocator, p: *const Path, m: Matrix, tolerance: f64, out: *Lines) !void {
    var it = p.segments();
    var from = out.points.items.len;
    while (it.next()) |s| {
        const to = m.apply(s.to);
        switch (s.verb) {
            .move => {
                try out.end(gpa, from, false);
                from = out.points.items.len;
                // A lone move draws nothing, not even a cap.
                if (it.v >= p.verbs.items.len or p.verbs.items[it.v] == .move) continue;
                if (to.finite()) try out.add(gpa, to, false);
            },
            .line => if (to.finite()) try out.add(gpa, to, false),
            .cubic => {
                const a = m.apply(s.from);
                const b = m.apply(s.c1);
                const c = m.apply(s.c2);
                if (!a.finite() or !b.finite() or !c.finite() or !to.finite()) continue;
                // The distance between curve and chord is at most h²/8 times the second derivative.
                const d1 = a.sub(b.mul(2)).add(c).length();
                const d2 = b.sub(c.mul(2)).add(to).length();
                const n = @ceil(@sqrt(@max(d1, d2) * 6 / (8 * tolerance)));
                const steps: usize = if (n >= 1 and n < max_steps) @intFromFloat(n) else if (n >= max_steps) max_steps else 1;
                for (1..steps) |i| {
                    try out.add(gpa, cubicAt(a, b, c, to, @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(steps))), true);
                }
                try out.add(gpa, to, false);
            },
            .close => {
                try out.end(gpa, from, true);
                from = out.points.items.len;
            },
        }
    }
    try out.end(gpa, from, false);
}

/// The length of an outline.
pub fn measure(l: *const Lines) f64 {
    var sum: f64 = 0;
    for (l.subpaths.items) |s| {
        const q = l.points.items[s.from..s.to];
        for (q[1..], q[0 .. q.len - 1]) |b, a| sum += b.sub(a).length();
        if (s.closed) sum += q[0].sub(q[q.len - 1]).length();
    }
    return sum;
}

/// Cut into dashes. `pattern` has an even number of lengths, none negative, not all zero.
pub fn dash(gpa: Allocator, l: *const Lines, pattern: []const f64, offset: f64, out: *Lines) !void {
    var total: f64 = 0;
    for (pattern) |d| total += d;
    if (!(total > 0) or !std.math.isFinite(total)) return copy(gpa, l, out);
    var first: usize = 0;
    var left = @mod(offset, total);
    if (!std.math.isFinite(left)) left = 0;
    while (left > 0 and left >= pattern[first]) {
        left -= pattern[first];
        first += 1;
        if (first == pattern.len) {
            first = 0;
            left = 0;
            break;
        }
    }
    for (l.subpaths.items) |s| {
        const q = l.points.items[s.from..s.to];
        const smooth = l.smooth.items[s.from..s.to];
        var k = first;
        var remaining = pattern[k] - left;
        var from = out.points.items.len;
        const first_sub = out.subpaths.items.len;
        const starts_on = k % 2 == 0;
        if (starts_on) try out.add(gpa, q[0], false);
        const n = if (s.closed) q.len else q.len - 1;
        for (0..n) |i| {
            const a = q[i];
            const j = (i + 1) % q.len;
            const b = q[j];
            const len = b.sub(a).length();
            var done: f64 = 0;
            // What ends within a rounding error of a corner ends there, and does not turn it.
            const slack = 1e-9 * (1 + len);
            if (@abs(remaining) < slack) remaining = 0;
            while (len - done > remaining + slack) {
                done += remaining;
                const p = a.lerp(b, done / len);
                if (k % 2 == 0) {
                    // A dash without length still has caps, which need its direction.
                    const last = out.points.items[out.points.items.len - 1];
                    const nudge = 1e-7 * (1 + @max(@abs(p.x), @abs(p.y)));
                    if (!p.eql(last)) {
                        try out.add(gpa, p, false);
                    } else if (out.points.items.len == from + 1) {
                        try out.add(gpa, p.add(direction(a, b).mul(nudge)), false);
                    }
                    try out.end(gpa, from, false);
                } else {
                    from = out.points.items.len;
                    try out.add(gpa, p, false);
                }
                k = (k + 1) % pattern.len;
                remaining = pattern[k];
            }
            remaining -= len - done;
            if (k % 2 == 0) try out.add(gpa, b, smooth[j]);
        }
        if (k % 2 == 0) {
            const whole = out.subpaths.items.len == first_sub;
            if (s.closed and starts_on and whole) {
                // Never interrupted: still closed.
                try out.end(gpa, from, true);
            } else if (s.closed and starts_on) {
                // The last dash runs on into the first.
                const f = out.subpaths.items[first_sub];
                for (f.from + 1..f.to) |i| try out.add(gpa, out.points.items[i], out.smooth.items[i]);
                out.subpaths.items[first_sub].to = f.from;
                try out.end(gpa, from, false);
            } else try out.end(gpa, from, false);
        }
    }
}

fn copy(gpa: Allocator, l: *const Lines, out: *Lines) !void {
    const base = out.points.items.len;
    try out.points.appendSlice(gpa, l.points.items);
    try out.smooth.appendSlice(gpa, l.smooth.items);
    for (l.subpaths.items) |s| try out.subpaths.append(gpa, .{ .from = s.from + base, .to = s.to + base, .closed = s.closed });
}

pub const Cap = enum { butt, round, square };
pub const Join = enum { miter, miter_clip, round, bevel, arcs };

pub const Stroke = struct {
    width: f64,
    cap: Cap = .butt,
    join: Join = .miter,
    miter_limit: f64 = 4,
    /// How far a round join or cap may stray from a circle.
    tolerance: f64 = 0.05,
};

/// Radians. Bounds the corners of a round join, whatever the width.
const min_step = 1.0 / 512.0;

/// Everything the stroke of `l` covers, as pieces for the nonzero rule.
pub fn stroke(gpa: Allocator, l: *const Lines, s: Stroke, out: *Lines) !void {
    const r = s.width / 2;
    if (!(r > 0) or !std.math.isFinite(r)) return;
    var pen: Pen = .{ .gpa = gpa, .out = out, .s = s, .r = r, .step = @max(min_step, 2 * std.math.acos(@max(0.5, 1 - s.tolerance / r))) };
    var corners: std.ArrayList(Point) = .empty;
    defer corners.deinit(gpa);
    var smooth: std.ArrayList(bool) = .empty;
    defer smooth.deinit(gpa);
    for (l.subpaths.items) |sub| {
        if (sub.to == sub.from) continue;
        corners.clearRetainingCapacity();
        smooth.clearRetainingCapacity();
        for (l.points.items[sub.from..sub.to], l.smooth.items[sub.from..sub.to]) |p, soft| {
            if (corners.items.len > 0 and near(corners.items[corners.items.len - 1], p)) {
                // A corner stays one even if a curve's point falls on it.
                if (!soft) smooth.items[smooth.items.len - 1] = false;
                continue;
            }
            try corners.append(gpa, p);
            try smooth.append(gpa, soft);
        }
        if (sub.closed and corners.items.len > 1 and near(corners.items[0], corners.items[corners.items.len - 1])) {
            _ = corners.pop();
            _ = smooth.pop();
        }
        const q = corners.items;
        if (q.len == 1) {
            // A subpath without length is only its caps.
            switch (s.cap) {
                .butt => {},
                .round => try pen.circle(q[0]),
                .square => try pen.piece(&.{ .{ .x = q[0].x - r, .y = q[0].y - r }, .{ .x = q[0].x + r, .y = q[0].y - r }, .{ .x = q[0].x + r, .y = q[0].y + r }, .{ .x = q[0].x - r, .y = q[0].y + r } }),
            }
            continue;
        }
        const n = if (sub.closed) q.len else q.len - 1;
        for (0..n) |i| {
            const a = q[i];
            const b = q[(i + 1) % q.len];
            const u = direction(a, b);
            const w: Point = .{ .x = -u.y * r, .y = u.x * r };
            try pen.piece(&.{ a.sub(w), b.sub(w), b.add(w), a.add(w) });
            if (i + 1 < n or sub.closed) {
                const j = (i + 1) % q.len;
                try pen.join(b, u, direction(b, q[(j + 1) % q.len]), smooth.items[j]);
            }
        }
        if (!sub.closed) {
            try pen.cap(q[0], direction(q[1], q[0]));
            try pen.cap(q[q.len - 1], direction(q[q.len - 2], q[q.len - 1]));
        }
    }
}

fn near(a: Point, b: Point) bool {
    const d = @max(@abs(a.x - b.x), @abs(a.y - b.y));
    return d <= 1e-9 * (1 + @max(@abs(a.x), @abs(a.y))) or d < 1e-9;
}

fn direction(a: Point, b: Point) Point {
    const d = b.sub(a);
    return d.mul(1 / d.length());
}

const Pen = struct {
    gpa: Allocator,
    out: *Lines,
    s: Stroke,
    r: f64,
    /// Angle between the points of a round join.
    step: f64,

    /// A convex polygon, turned so that all pieces wind the same way.
    fn piece(pen: *Pen, q: []const Point) !void {
        var area: f64 = 0;
        for (q, 0..) |a, i| area += a.sub(q[0]).cross(q[(i + 1) % q.len].sub(q[0]));
        for (q) |a| if (!a.finite()) return;
        const from = pen.out.points.items.len;
        for (0..q.len) |i| try pen.out.add(pen.gpa, if (area >= 0) q[i] else q[q.len - 1 - i], false);
        try pen.out.end(pen.gpa, from, true);
    }

    fn circle(pen: *Pen, c: Point) !void {
        const from = pen.out.points.items.len;
        const n = @ceil(2 * std.math.pi / pen.step);
        for (0..@intFromFloat(n)) |i| {
            const a = 2 * std.math.pi * @as(f64, @floatFromInt(i)) / n;
            try pen.out.add(pen.gpa, .{ .x = c.x + pen.r * @cos(a), .y = c.y + pen.r * @sin(a) }, false);
        }
        try pen.out.end(pen.gpa, from, true);
    }

    /// The part of a circle around `c` between two offsets from it, `turn` apart, and `c`.
    fn wedge(pen: *Pen, c: Point, w: Point, turn: f64) !void {
        const from = pen.out.points.items.len;
        const n = @max(1, @ceil(@abs(turn) / pen.step));
        if (turn < 0) try pen.out.add(pen.gpa, c, false);
        var i: f64 = 0;
        while (i <= n) : (i += 1) {
            // Backwards for a turn to the left, so that the piece winds like the others.
            const a = turn * (if (turn < 0) n - i else i) / n;
            try pen.out.add(pen.gpa, .{ .x = c.x + w.x * @cos(a) - w.y * @sin(a), .y = c.y + w.x * @sin(a) + w.y * @cos(a) }, false);
        }
        if (turn >= 0) try pen.out.add(pen.gpa, c, false);
        try pen.out.end(pen.gpa, from, true);
    }

    fn cap(pen: *Pen, p: Point, u: Point) !void {
        const w: Point = .{ .x = -u.y * pen.r, .y = u.x * pen.r };
        switch (pen.s.cap) {
            .butt => {},
            .round => try pen.wedge(p, w.mul(-1), std.math.pi),
            .square => {
                const e = u.mul(pen.r);
                try pen.piece(&.{ p.sub(w), p.sub(w).add(e), p.add(w).add(e), p.add(w) });
            },
        }
    }

    fn join(pen: *Pen, p: Point, u: Point, v: Point, soft: bool) !void {
        const sin = u.cross(v);
        const cos = u.dot(v);
        if (@abs(sin) < 1e-12 and cos > 0) return;
        const turn = std.math.atan2(sin, cos);
        // The offsets on the outer side of the turn.
        const side: f64 = if (turn > 0) 1 else -1;
        const a: Point = .{ .x = u.y * pen.r * side, .y = -u.x * pen.r * side };
        const b: Point = .{ .x = v.y * pen.r * side, .y = -v.x * pen.r * side };
        const kind: Join = if (soft) .round else pen.s.join;
        switch (kind) {
            .round => return pen.wedge(p, a, turn),
            .bevel => {},
            .miter, .miter_clip, .arcs => {
                // Half the angle between the segments; the miter is 1/sin of it times the width.
                const half = @sqrt(@max(0, (1 + cos) / 2));
                const ratio = 1 / half;
                if (ratio <= pen.s.miter_limit) {
                    const tip = a.add(b).mul(0.5 / (half * half));
                    return pen.piece(&.{ p, p.add(a), p.add(tip), p.add(b) });
                }
                if (kind == .miter_clip) {
                    // Cut square to the bisector, half the limit times the width away.
                    var out = a.add(b);
                    out = if (half > 1e-9) out.mul(1 / out.length()) else u;
                    const reach = pen.s.miter_limit * pen.r;
                    const along = a.dot(out);
                    if (reach > along) {
                        // From `a` along the first edge until the cut.
                        const ku = (reach - along) / @max(1e-12, u.dot(out));
                        const kv = (reach - along) / @max(1e-12, -v.dot(out));
                        return pen.piece(&.{ p, p.add(a), p.add(a).add(u.mul(ku)), p.add(b).sub(v.mul(kv)), p.add(b) });
                    }
                }
            },
        }
        try pen.piece(&.{ p, p.add(a), p.add(b) });
    }
};

test "dash: ends on a circle are where the arc length puts them" {
    const gpa = std.testing.allocator;
    var p: Path = .{};
    defer p.deinit(gpa);
    try p.ellipse(gpa, .{ .x = 100, .y = 100 }, 60, 60);
    var work: Work = .{ .left = 1_000_000 };
    var lines: Lines = .{ .work = &work };
    defer lines.deinit(gpa);
    try flatten(gpa, &p, .identity, 0.1 / 1.5, &lines);
    try std.testing.expectApproxEqAbs(2 * std.math.pi * 60.0, measure(&lines), 0.2);
    var out: Lines = .{ .work = &work };
    defer out.deinit(gpa);
    try dash(gpa, &lines, &.{ 10, 20 }, 0, &out);
    for (out.subpaths.items, 0..) |s, i| {
        const q = out.points.items[s.from];
        const want = @as(f64, @floatFromInt(i)) * 30 / 60.0;
        try std.testing.expectApproxEqAbs(100 + 60 * @cos(want), q.x, 0.2);
        try std.testing.expectApproxEqAbs(100 + 60 * @sin(want), q.y, 0.2);
    }
}
