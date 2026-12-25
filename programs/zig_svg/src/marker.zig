//! Markers at the corners of an outline.

const std = @import("std");
const geom = @import("geom.zig");
const doc = @import("doc.zig");
const values = @import("values.zig");
const path = @import("path.zig");
const render = @import("render.zig");
const Point = geom.Point;
const Matrix = geom.Matrix;
const Renderer = render.Renderer;
const Error = render.Error;

pub fn draw(r: *Renderer, p: *const path.Path, st: render.State, space: render.Space, t: render.Target) Error!void {
    var fill = r.ink(st.style.fill, st);
    var stroke = r.ink(st.style.stroke, st);
    for ([_]*render.Ink{ &fill, &stroke }) |k| if (k.* == .server and k.server.space == null) {
        k.server.space = space;
    };
    const context: render.Context = .{ .fill = fill, .stroke = stroke };
    var corners: std.ArrayList(Corner) = .empty;
    defer corners.deinit(r.gpa);
    try cornersOf(r.gpa, p, &corners);
    try r.work.spend(corners.items.len * 20);
    const n = corners.items.len;
    if (n == 0) return;
    for (st.style.markers, 0..) |link, i| {
        const id = link orelse continue;
        if (r.d.tags[id] != .marker) continue;
        // A marker inside itself is not drawn.
        if (!try r.enter(id)) continue;
        defer r.leave();
        switch (i) {
            0 => try one(r, id, corners.items[0], true, st, &context, t),
            1 => for (corners.items[@min(1, n)..@max(1, n - 1)]) |c| try one(r, id, c, false, st, &context, t),
            else => try one(r, id, corners.items[n - 1], false, st, &context, t),
        }
    }
}

noinline fn one(r: *Renderer, id: doc.Id, c: Corner, start: bool, st: render.State, context: *const render.Context, t: render.Target) Error!void {
    const d = r.d;
    const depth = (try r.below(st)).depth;
    try r.visit(id);
    const style = try r.styleAt(id, st.viewport);
    var inner: render.State = .{ .style = style, .m = st.m, .viewport = st.viewport, .context = context, .depth = depth };
    const w = r.length(id, .markerWidth, inner) orelse 3;
    const h = r.length(id, .markerHeight, inner) orelse 3;
    if (!(w > 0 and h > 0)) return;
    const user = std.mem.eql(u8, d.get(id, .markerUnits) orelse "", "userSpaceOnUse");
    const k = if (user) 1 else st.style.stroke_width;
    if (!(k > 0)) return;
    const orient = values.trim(d.get(id, .orient) orelse "0");
    const reverse = std.mem.eql(u8, orient, "auto-start-reverse");
    const angle = if (reverse or std.mem.eql(u8, orient, "auto")) c.angle + @as(f64, if (reverse and start) 180 else 0) else values.angle(orient) orelse 0;
    var m = st.m.mul(.translate(c.at.x, c.at.y));
    if (angle != 0) m = m.mul(.rotate(angle));
    m = m.mul(.scale(k, k));
    // Place the reference point, given in the marker's content, on the corner.
    var fit: Matrix = .identity;
    if (values.viewBox(d.get(id, .viewBox) orelse "")) |view| {
        const aspect = values.aspect(d.get(id, .preserveAspectRatio) orelse "") orelse values.Aspect{};
        fit = aspect.fit(view, w, h);
        inner.viewport = .{ view.width(), view.height() };
    }
    const reference = fit.apply(.{ .x = r.length(id, .refX, inner) orelse 0, .y = r.length(id, .refY, inner) orelse 0 });
    m = m.mul(.translate(-reference.x, -reference.y));
    inner.m = m.mul(fit);
    if (!inner.m.finite()) return;
    const overflow = d.get(id, .overflow) orelse if (d.raw(id, .overflow) == null) "hidden" else "visible";
    const cut = std.mem.eql(u8, overflow, "hidden") or std.mem.eql(u8, overflow, "scroll");
    try r.within(id, .marker, inner, if (cut) .{ .m = m, .box = .xywh(0, 0, w, h) } else null, t);
}

const Corner = struct { at: Point, angle: f64 };

/// Every point where a segment ends, with the direction of the outline there: the bisector of
/// the way in and the way out.
noinline fn cornersOf(gpa: std.mem.Allocator, p: *const path.Path, out: *std.ArrayList(Corner)) Error!void {
    var segments: std.ArrayList(path.Path.Segment) = .empty;
    defer segments.deinit(gpa);
    var it = p.segments();
    while (it.next()) |s| try segments.append(gpa, s);
    const list = segments.items;
    var from: usize = 0;
    while (from < list.len) {
        var to = from + 1;
        while (to < list.len and list[to].verb != .move) to += 1;
        const sub = list[from..to];
        const base = out.items.len;
        const closed = sub[sub.len - 1].verb == .close;
        for (sub) |s| try out.append(gpa, .{ .at = s.to, .angle = 0 });
        const corners = out.items[base..];
        // Directions at each end of each segment. One without length starts in the direction
        // before it and ends in the one after it, or takes whichever there is.
        const ways = try gpa.alloc([2]?Point, sub.len);
        defer gpa.free(ways);
        ways[0] = .{ null, null };
        for (ways[1..], sub[1..]) |*w, s| w.* = tangents(s);
        const own = try gpa.dupe([2]?Point, ways);
        defer gpa.free(own);
        var last: ?Point = null;
        for (ways[1..]) |*w| {
            if (w[0] == null) w[0] = last;
            last = w[1] orelse last;
        }
        var next: ?Point = null;
        var i = ways.len;
        while (i > 1) {
            i -= 1;
            const w = &ways[i];
            if (w[1] == null) w[1] = next orelse w[0];
            if (w[0] == null) w[0] = next;
            next = own[i][0] orelse next;
        }
        for (corners, 0..) |*c, j| {
            var in: ?Point = if (j > 0) ways[j][1] else null;
            var on: ?Point = if (j + 1 < ways.len) ways[j + 1][0] else null;
            if (closed and (j == 0 or j + 1 == ways.len) and ways.len > 1) {
                in = ways[ways.len - 1][1];
                on = ways[1][0];
            }
            c.angle = bisector(in orelse on, on orelse in);
        }
        from = to;
    }
}

fn tangents(s: path.Path.Segment) [2]?Point {
    if (s.verb != .cubic) {
        const w = way(s.from, s.to);
        return .{ w, w };
    }
    return .{
        way(s.from, s.c1) orelse way(s.from, s.c2) orelse way(s.from, s.to),
        way(s.c2, s.to) orelse way(s.c1, s.to) orelse way(s.from, s.to),
    };
}

fn way(a: Point, b: Point) ?Point {
    const d = b.sub(a);
    return if (@abs(d.x) + @abs(d.y) <= 1e-7 * (@abs(a.x) + @abs(a.y))) null else d;
}

fn bisector(in: ?Point, on: ?Point) f64 {
    const a = in orelse return 0;
    const b = on orelse return 0;
    const full = 2 * std.math.pi;
    const from = @mod(std.math.atan2(a.y, a.x), full);
    const to = @mod(std.math.atan2(b.y, b.x), full);
    // Halfway along the shorter turn.
    const v = ((from + to) / 2 + @as(f64, if (@abs(to - from) > std.math.pi) std.math.pi else 0)) * (180.0 / std.math.pi);
    return if (std.math.isFinite(v)) v else 0;
}
