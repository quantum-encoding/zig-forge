//! Paint servers: from a gradient or pattern element to a shader.

const std = @import("std");
const zr = @import("zraster");
const geom = @import("geom.zig");
const doc = @import("doc.zig");
const values = @import("values.zig");
const shader = @import("shader.zig");
const render = @import("render.zig");
const Id = doc.Id;
const Attr = doc.Attr;
const Box = geom.Box;
const Matrix = geom.Matrix;
const Renderer = render.Renderer;
const Error = render.Error;

pub const Painted = struct {
    shader: shader.Shader,
    stops: []shader.Stop = &.{},
    tile: ?render.Canvas = null,

    pub fn deinit(p: *Painted, r: *Renderer) void {
        r.gpa.free(p.stops);
        if (p.tile) |*t| r.drop(t);
    }
};

pub fn instead(f: values.Paint.Fallback, current: values.Color) render.Ink {
    return switch (f) {
        .missing, .none => .none,
        .current => .{ .color = current },
        .color => |c| .{ .color = c },
    };
}

/// Null when there is nothing to paint.
pub fn shaderFor(r: *Renderer, ink: render.Ink, opacity: f64, own: render.Space, st: render.State) Error!?Painted {
    switch (ink) {
        .none => return null,
        .color => |c| {
            const p = shader.solid(c, opacity);
            return if (p == 0) null else .{ .shader = .{ .solid = p } };
        },
        .server => |s| {
            const space = s.space orelse own;
            const made = switch (r.d.tags[s.id]) {
                .linearGradient, .radialGradient => try gradient(r, s.id, opacity, space, st),
                else => try pattern(r, s.id, opacity, space, st),
            };
            switch (made) {
                .painted => |p| return p,
                .nothing => return null,
                .unusable => {},
            }
            return switch (instead(s.fallback, s.current)) {
                .color => |c| .{ .shader = .{ .solid = shader.solid(c, opacity) } },
                else => null,
            };
        },
    }
}

const Made = union(enum) { painted: Painted, nothing, unusable };

/// The element and those it takes missing attributes from.
pub const Chain = struct {
    r: *Renderer,
    at: ?Id,
    left: usize = 64,

    pub fn next(c: *Chain) error{TooComplex}!?Id {
        const id = c.at orelse return null;
        if (c.left == 0) return null;
        c.left -= 1;
        try c.r.work.spend(20 + @as(u64, c.r.d.ranges[id].count) * 2);
        if (c.r.d.get(id, .href)) |v| try c.r.work.spend(v.len);
        c.at = c.r.d.target(id);
        return id;
    }
};

fn family(t: doc.Tag) u2 {
    return switch (t) {
        .linearGradient, .radialGradient => 1,
        .pattern => 2,
        .filter => 3,
        else => 0,
    };
}

/// The first element in the chain whose attribute `good` accepts. Coordinates come only from
/// the same kind of gradient.
pub fn holder(r: *Renderer, id: Id, name: Attr, good: *const fn ([]const u8) bool) Error!?Id {
    const d = r.d;
    var c: Chain = .{ .r = r, .at = id };
    while (try c.next()) |at| {
        if (family(d.tags[at]) != family(d.tags[id])) return null;
        const shared = switch (name) {
            .gradientUnits, .spreadMethod, .gradientTransform => true,
            else => d.tags[at] == d.tags[id],
        };
        if (!shared) return null;
        const v = d.get(at, name) orelse continue;
        // Read here, and once more by who asked.
        try r.work.spend(@as(u64, v.len) * 8);
        if (good(v)) return at;
    }
    return null;
}

fn isLength(v: []const u8) bool {
    return values.length(v) != null;
}
fn isUnits(v: []const u8) bool {
    return std.mem.eql(u8, v, "userSpaceOnUse") or std.mem.eql(u8, v, "objectBoundingBox");
}
fn isSpread(v: []const u8) bool {
    return std.meta.stringToEnum(shader.Spread, v) != null;
}
/// One that cannot be undone counts as none, and `none` as not given.
fn isTransform(v: []const u8) bool {
    const m = values.transform(v) orelse return false;
    return m.invert() != null and !std.mem.eql(u8, values.trim(v), "none");
}
fn isView(v: []const u8) bool {
    return values.viewBox(v) != null;
}
fn isAspect(v: []const u8) bool {
    return values.aspect(v) != null;
}

pub fn byBox(r: *Renderer, id: Id, name: Attr, without: bool) Error!bool {
    const at = try holder(r, id, name, isUnits) orelse return without;
    return std.mem.eql(u8, r.d.get(at, name).?, "objectBoundingBox");
}

pub fn coordinate(r: *Renderer, id: Id, name: Attr, by_box: bool, st: render.State, without: ?values.Length) Error!?f64 {
    const at = try holder(r, id, name, isLength);
    if (at) |a| if (!by_box) return r.length(a, name, st);
    const l = if (at) |a| r.d.length(a, name).? else without orelse return null;
    if (by_box) return l.resolve(1, st.style.font_size);
    const horizontal = name == .x or name == .x1 or name == .x2 or name == .cx or name == .width;
    const vertical = name == .y or name == .y1 or name == .y2 or name == .cy or name == .height;
    const diagonal = @sqrt((st.viewport[0] * st.viewport[0] + st.viewport[1] * st.viewport[1]) / 2);
    return l.resolve(if (horizontal) st.viewport[0] else if (vertical) st.viewport[1] else diagonal, st.style.font_size);
}

fn stopsOf(r: *Renderer, id: Id, opacity: f64, st: render.State, out: *std.ArrayList(shader.Stop)) Error!void {
    var c: Chain = .{ .r = r, .at = id };
    while (try c.next()) |at| {
        if (family(r.d.tags[at]) != 1) return;
        var it = r.d.children(at);
        var previous: f64 = 0;
        while (it.next()) |s| {
            try r.visit(s);
            if (r.d.tags[s] != .stop) continue;
            if (r.d.length(s, .offset)) |l| switch (l.unit) {
                .none => previous = @max(previous, std.math.clamp(l.v, 0, 1)),
                .percent => previous = @max(previous, std.math.clamp(l.v / 100, 0, 1)),
                else => {},
            };
            const text = r.d.get(s, .@"stop-color") orelse "black";
            const color = if (std.ascii.eqlIgnoreCase(text, "currentColor")) (try r.styleAt(s, st.viewport)).color else values.color(text) orelse values.Color.black;
            const own = values.opacity(r.d.get(s, .@"stop-opacity") orelse "1") orelse 1;
            const k = 1.0 / 255.0;
            try out.append(r.gpa, .{ .at = @floatCast(previous), .c = .{
                @as(f32, @floatFromInt(color.r)) * k, @as(f32, @floatFromInt(color.g)) * k,
                @as(f32, @floatFromInt(color.b)) * k, @floatCast(color.a * own * opacity),
            } });
        }
        if (out.items.len > 0) return;
    }
}

noinline fn gradient(r: *Renderer, id: Id, opacity: f64, space: render.Space, st_in: render.State) Error!Made {
    const d = r.d;
    try r.work.spend(1000);
    var st = st_in;
    st.viewport = space.viewport;
    var stops: std.ArrayList(shader.Stop) = .empty;
    defer stops.deinit(r.gpa);
    try stopsOf(r, id, opacity, st, &stops);
    if (stops.items.len == 0) return .unusable;
    if (stops.items.len == 1) return flat(stops.items[0]);
    const by_box = try byBox(r, id, .gradientUnits, true);
    if (by_box and !space.box.solid()) return .unusable;
    var m = space.m;
    if (by_box) m = m.mul(.onto(space.box));
    if (try holder(r, id, .gradientTransform, isTransform)) |at| {
        m = m.mul(r.transform(at, .gradientTransform, st.viewport, st.style.font_size) orelse return .nothing);
    }
    const spread: shader.Spread = if (try holder(r, id, .spreadMethod, isSpread)) |at| std.meta.stringToEnum(shader.Spread, d.get(at, .spreadMethod).?).? else .pad;
    const last = stops.items[stops.items.len - 1];
    var made: shader.Shader = undefined;
    const zero: values.Length = .{ .v = 0 };
    const half: values.Length = .{ .v = 50, .unit = .percent };
    if (d.tags[id] == .linearGradient) {
        const x1 = (try coordinate(r, id, .x1, by_box, st, zero)).?;
        const y1 = (try coordinate(r, id, .y1, by_box, st, zero)).?;
        const dx = (try coordinate(r, id, .x2, by_box, st, .{ .v = 100, .unit = .percent })).? - x1;
        const dy = (try coordinate(r, id, .y2, by_box, st, zero)).? - y1;
        if (dx == 0 and dy == 0) return flat(last);
        const back = m.mul(.{ .a = dx, .b = dy, .c = -dy, .d = dx, .e = x1, .f = y1 }).invert() orelse return .nothing;
        made = .{ .linear = .{ .back = back, .ramp = undefined } };
    } else {
        const cx = (try coordinate(r, id, .cx, by_box, st, half)).?;
        const cy = (try coordinate(r, id, .cy, by_box, st, half)).?;
        const radius = (try coordinate(r, id, .r, by_box, st, half)).?;
        if (!(radius > 0)) return flat(last);
        const fx = try coordinate(r, id, .fx, by_box, st, null) orelse cx;
        const fy = try coordinate(r, id, .fy, by_box, st, null) orelse cy;
        var fr = @max(0, (try coordinate(r, id, .fr, by_box, st, zero)).?);
        if (fx == cx and fy == cy and fr == radius) {
            // Two equal circles: one step at their edge.
            if (spread != .pad) return .nothing;
            const start = stops.items[0].c;
            stops.clearRetainingCapacity();
            try stops.appendSlice(r.gpa, &.{ .{ .at = 0, .c = start }, .{ .at = 1, .c = start }, .{ .at = 1, .c = last.c } });
            fr = 0;
        }
        const back = m.invert() orelse return .nothing;
        made = .{ .radial = .{ .back = back, .ramp = undefined, .fx = fx, .fy = fy, .fr = fr, .dx = cx - fx, .dy = cy - fy, .dr = radius - fr } };
    }
    if ((try r.styleAt(id, st.viewport)).linear) try throughLinear(r, &stops);
    const kept = try stops.toOwnedSlice(r.gpa);
    const ramp: shader.Ramp = .{ .stops = kept, .spread = spread };
    switch (made) {
        .linear => |*g| g.ramp = ramp,
        .radial => |*g| g.ramp = ramp,
        else => unreachable,
    }
    return .{ .painted = .{ .shader = made, .stops = kept } };
}

fn flat(s: shader.Stop) Made {
    const b = struct {
        fn f(v: f32) u8 {
            return values.byte(v * 255);
        }
    }.f;
    return .{ .painted = .{ .shader = .{ .solid = shader.solid(.{ .r = b(s.c[0]), .g = b(s.c[1]), .b = b(s.c[2]) }, s.c[3]) } } };
}

pub fn toLinear(v: f32) f32 {
    return if (v <= 0.04045) v / 12.92 else std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
}

pub fn fromLinear(v: f32) f32 {
    return if (v <= 0.0031308) v * 12.92 else 1.055 * std.math.pow(f32, v, 1.0 / 2.4) - 0.055;
}

/// More stops, so that straight lines between them follow a mixture of linear light.
fn throughLinear(r: *Renderer, stops: *std.ArrayList(shader.Stop)) Error!void {
    const steps = 32;
    try r.work.spend(stops.items.len * steps * 100);
    var out: std.ArrayList(shader.Stop) = .empty;
    defer out.deinit(r.gpa);
    for (stops.items[0 .. stops.items.len - 1], stops.items[1..]) |a, b| {
        try out.append(r.gpa, a);
        if (a.at == b.at) continue;
        for (1..steps) |i| {
            const k = @as(f32, @floatFromInt(i)) / steps;
            var s: shader.Stop = .{ .at = a.at + (b.at - a.at) * k, .c = undefined };
            for (0..3) |j| s.c[j] = fromLinear(toLinear(a.c[j]) * (1 - k) + toLinear(b.c[j]) * k);
            s.c[3] = a.c[3] * (1 - k) + b.c[3] * k;
            try out.append(r.gpa, s);
        }
    }
    try out.append(r.gpa, stops.items[stops.items.len - 1]);
    std.mem.swap(std.ArrayList(shader.Stop), stops, &out);
}

/// Most pixels along a side of a pattern's tile. A larger one is drawn coarser.
const max_tile = 2048;

noinline fn pattern(r: *Renderer, id: Id, opacity: f64, space: render.Space, up: render.State) Error!Made {
    const d = r.d;
    const st_in = try r.below(up);
    // The children come from the first in the chain that has any.
    var c: Chain = .{ .r = r, .at = id };
    const source = while (try c.next()) |at| {
        if (d.tags[at] != .pattern) return .unusable;
        var it = d.children(at);
        if (it.next() != null) break at;
    } else return .unusable;
    var st = st_in;
    st.viewport = space.viewport;
    const by_box = try byBox(r, id, .patternUnits, true);
    const zero: values.Length = .{ .v = 0 };
    var b: Box = .xywh(
        (try coordinate(r, id, .x, by_box, st, zero)).?,
        (try coordinate(r, id, .y, by_box, st, zero)).?,
        (try coordinate(r, id, .width, by_box, st, zero)).?,
        (try coordinate(r, id, .height, by_box, st, zero)).?,
    );
    if (!b.solid()) return .unusable;
    if (by_box) {
        if (!space.box.solid()) return .unusable;
        b = Matrix.onto(space.box).box(b);
        if (!b.solid()) return .unusable;
    }
    var m = space.m;
    if (try holder(r, id, .patternTransform, isTransform)) |at| {
        m = m.mul(r.transform(at, .patternTransform, st.viewport, st.style.font_size) orelse return .nothing);
    }
    const scales = m.scales();
    const w = @round(b.width() * scales[0]);
    const h = @round(b.height() * scales[1]);
    if (!(w >= 1 and h >= 1)) return .nothing;
    const tw = @min(w, max_tile);
    const th = @min(h, max_tile);
    // From the user space of the tile to its pixels.
    const to_pixels: Matrix = .scale(tw / b.width(), th / b.height());
    var inner: Matrix = to_pixels;
    const view = if (try holder(r, id, .viewBox, isView)) |at| values.viewBox(d.get(at, .viewBox).?) else null;
    if (view) |v| {
        const fit = if (try holder(r, id, .preserveAspectRatio, isAspect)) |at| values.aspect(d.get(at, .preserveAspectRatio).?).? else values.Aspect{};
        inner = inner.mul(fit.fit(v, b.width(), b.height()));
    } else {
        // The origin of the content is the corner of the tile.
        if (try byBox(r, id, .patternContentUnits, false)) {
            if (!space.box.solid()) return .unusable;
            inner = inner.mul(.scale(space.box.width(), space.box.height()));
        }
    }
    const back = m.mul(.translate(b.x0, b.y0)).mul(to_pixels.invert() orelse return .nothing).invert() orelse return .nothing;
    // Tiles that are only shifted stay sharp.
    const shifted = back.a == 1 and back.d == 1 and back.b == 0 and back.c == 0;
    if (!try r.enter(source)) return .nothing;
    defer r.leave();
    var tile = try r.layer(.{ .x0 = 0, .y0 = 0, .x1 = @intFromFloat(tw), .y1 = @intFromFloat(th) });
    errdefer r.drop(&tile);
    const style = try r.styleAt(source, st.viewport);
    try r.children(source, .{ .style = style, .m = inner, .viewport = st.viewport, .depth = st_in.depth }, .{ .draw = &tile });
    return .{ .painted = .{ .tile = tile, .shader = .{ .bitmap = .{
        .back = back,
        .pixels = tile.surface.pixels,
        .w = tile.surface.width,
        .h = tile.surface.height,
        .repeat = true,
        .filter = if (shifted) .nearest else .bicubic,
        .alpha = @floatCast(opacity),
    } } } };
}
