//! Values of the properties that paint rather than place: gradients, transforms, filters and
//! clip shapes. Lengths here resolve while parsing, against the viewport and a 16 px font;
//! percentages stay open until the box's size is known.

const std = @import("std");
const Allocator = std.mem.Allocator;
const tk = @import("tokenizer.zig");
const values = @import("values.zig");
const props = @import("props.zig");
const Token = tk.Token;
const Reader = values.Reader;
const Length = values.Length;
const Context = props.Context;
const Error = Allocator.Error;

pub const limits = struct {
    pub const max_stops = 32;
    pub const max_ops = 16;
    pub const max_points = 256;
};

pub const Gradient = struct {
    pub const Kind = enum { linear, radial, conic };
    pub const Extent = enum { closest_side, farthest_side, closest_corner, farthest_corner };
    /// `at` is along the gradient line; for a conic one, a fraction of the turn.
    pub const Stop = struct { color: values.ColorValue, at: ?Length = null };

    kind: Kind = .linear,
    repeating: bool = false,
    /// Colours between stops are mixed in Oklab rather than sRGB.
    oklab: bool = false,
    /// Degrees clockwise from up: a linear gradient's direction, a conic one's start.
    angle: f32 = 180,
    /// `to top right`: the direction depends on the box's shape.
    corner: ?[2]f32 = null,
    circle: bool = false,
    extent: Extent = .farthest_corner,
    size: ?[2]Length = null,
    pos: [2]Length = .{ .{ .pct = 0.5 }, .{ .pct = 0.5 } },
    stops: []const Stop,
};

/// A column-major 2D matrix as CSS writes it: x' = a·x + c·y + e, y' = b·x + d·y + f.
pub const Matrix = [6]f32;
pub const identity: Matrix = .{ 1, 0, 0, 1, 0, 0 };

/// `a` applied after `b`.
pub fn multiply(a: Matrix, b: Matrix) Matrix {
    return .{
        a[0] * b[0] + a[2] * b[1],        a[1] * b[0] + a[3] * b[1],
        a[0] * b[2] + a[2] * b[3],        a[1] * b[2] + a[3] * b[3],
        a[0] * b[4] + a[2] * b[5] + a[4], a[1] * b[4] + a[3] * b[5] + a[5],
    };
}

/// Null for a matrix that flattens everything to a line.
pub fn invert(m: Matrix) ?Matrix {
    const det = m[0] * m[3] - m[1] * m[2];
    if (!std.math.isFinite(det) or @abs(det) < 1e-9) return null;
    const a = m[3] / det;
    const b = -m[1] / det;
    const c = -m[2] / det;
    const d = m[0] / det;
    return .{ a, b, c, d, -(a * m[4] + c * m[5]), -(b * m[4] + d * m[5]) };
}

pub fn point(m: Matrix, x: f32, y: f32) [2]f32 {
    return .{ m[0] * x + m[2] * y + m[4], m[1] * x + m[3] * y + m[5] };
}

pub const Op = union(enum) { move: [2]Length, matrix: Matrix };

/// How a layer's colours mix with those below (Compositing 1).
pub const Blend = enum {
    normal, multiply, screen, overlay, darken, lighten, @"color-dodge", @"color-burn", @"hard-light", @"soft-light",
    difference, exclusion, hue, saturation, color, luminosity, @"plus-lighter",

    pub fn of(name: []const u8) ?Blend {
        inline for (comptime std.enums.values(Blend)) |b| if (std.ascii.eqlIgnoreCase(name, @tagName(b))) return b;
        return null;
    }
};

pub const Filter = union(enum) {
    blur: f32,
    /// Three rows of red, green, blue and offset weights on straight colours from 0 to 1.
    color: [12]f32,
    opacity: f32,
    shadow: struct { x: f32, y: f32, blur: f32, color: values.ColorValue },
};

pub const Shape = union(enum) {
    inset: struct { sides: [4]Length, radius: Length },
    /// Null radii reach the nearest side.
    ellipse: struct { rx: ?Length, ry: ?Length, pos: [2]Length },
    polygon: struct { points: []const [2]Length, even_odd: bool },
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

fn length(c: Context, r: *Reader) Error!?Length {
    const v = try props.length(c, r, .{ .neg = true }) orelse return null;
    return switch (v) {
        .dim => |d| values.dimToLength(d, c.lengths),
        .expr => |e| values.evalLength(e, c.lengths),
        else => null,
    };
}

fn degrees(t: Token) ?f64 {
    if (eq(t.text, "deg")) return t.num;
    if (eq(t.text, "turn")) return t.num * 360;
    if (eq(t.text, "rad")) return t.num * 180 / std.math.pi;
    if (eq(t.text, "grad")) return t.num * 0.9;
    return null;
}

/// An angle in degrees: a dimension, a bare zero, or a calc() of angles.
fn angle(c: Context, r: *Reader) Error!?f32 {
    const start = r.i;
    const t = r.next() orelse return null;
    switch (t.kind) {
        .number => if (t.num == 0) return 0,
        .dimension => if (degrees(t)) |d| return @floatCast(d),
        .function => if (values.isMathFunction(t.text)) {
            // Degrees stand in for plain numbers.
            const toks = try c.arena.dupe(Token, r.args());
            for (toks) |*x| if (x.kind == .dimension) {
                x.num = degrees(x.*) orelse return null;
                x.kind = .number;
            };
            if (try values.parseMath(c.arena, t.text, toks, 0)) |e| if (values.numberOf(e)) |n| return n;
        },
        else => {},
    }
    r.i = start;
    return null;
}

/// A number, or a percentage as a fraction.
fn amount(c: Context, r: *Reader) Error!?f32 {
    const start = r.i;
    const t = r.next() orelse return null;
    switch (t.kind) {
        .number => return @floatCast(t.num),
        .percentage => return @floatCast(t.num / 100),
        .function => if (values.isMathFunction(t.text)) {
            if (try values.parseMath(c.arena, t.text, r.args(), 0)) |e| {
                if (values.numberOf(e)) |n| return n;
                return values.evalLength(e, c.lengths).pct;
            }
        },
        else => {},
    }
    r.i = start;
    return null;
}

fn place(c: Context, r: *Reader) Error!?[2]Length {
    const v = try props.position(c, r) orelse return null;
    var out: [2]Length = undefined;
    for (&out, v) |*o, x| o.* = switch (x) {
        .dim => |d| values.dimToLength(d, c.lengths),
        .expr => |e| values.evalLength(e, c.lengths),
        else => return null,
    };
    return out;
}

// ---- gradients ---------------------------------------------------------------------------------

/// The gradient written as `name(args)`; the name ends in `gradient`.
pub fn gradient(c: Context, name: []const u8, args: []const Token) Error!?*const Gradient {
    const has = std.ascii.findIgnoreCase;
    var g: Gradient = .{ .stops = &.{} };
    g.kind = if (has(name, "linear") != null) .linear else if (has(name, "radial") != null) .radial else if (has(name, "conic") != null) .conic else return null;
    g.repeating = has(name, "repeating") != null;
    if (g.kind == .conic) g.angle = 0;
    // The prefixed form names the side it starts from.
    const old = name[0] == '-';
    var stops: std.ArrayList(Gradient.Stop) = .empty;
    var hint: ?Length = null;
    var space_given = false;
    var r: Reader = .{ .toks = args };
    var first = true;
    while (r.untilComma()) |piece| {
        defer first = false;
        if (stops.items.len + 3 > limits.max_stops) break;
        var p: Reader = .{ .toks = piece };
        for (piece) |t| if (t.kind == .function and !space_given) {
            inline for (.{ "oklch", "oklab", "lab", "lch", "color" }) |n| if (eq(t.text, n)) {
                g.oklab = true;
            };
        };
        const color = values.parseColor(&p, c.dark, 0) orelse {
            p.i = 0;
            if (first) {
                if (!try setup(c, &p, &g, old, &space_given)) return null;
                continue;
            }
            // Between two colours, a place alone moves the point where they are mixed evenly.
            hint = try along(c, &p, g.kind) orelse return null;
            if (!p.done()) return null;
            continue;
        };
        const at = try along(c, &p, g.kind);
        const second = if (at != null) try along(c, &p, g.kind) else null;
        if (!p.done()) return null;
        if (hint) |h| {
            if (stops.items.len == 0) return null;
            if (middle(stops.items[stops.items.len - 1].color, color)) |m| try stops.append(c.arena, .{ .color = m, .at = h });
            hint = null;
        }
        try stops.append(c.arena, .{ .color = color, .at = at });
        if (second != null) try stops.append(c.arena, .{ .color = color, .at = second });
    }
    if (stops.items.len == 0) return null;
    g.stops = stops.items;
    const out = try c.arena.create(Gradient);
    out.* = g;
    return out;
}

fn middle(a: values.ColorValue, b: values.ColorValue) ?values.ColorValue {
    if (a != .rgba or b != .rgba) return null;
    const x = a.rgba;
    const y = b.rgba;
    const half = struct {
        fn f(p: u8, q: u8) u8 {
            return @intCast((@as(u16, p) + q) / 2);
        }
    }.f;
    return .{ .rgba = .{ .r = half(x.r, y.r), .g = half(x.g, y.g), .b = half(x.b, y.b), .a = half(x.a, y.a) } };
}

fn along(c: Context, r: *Reader, kind: Gradient.Kind) Error!?Length {
    if (kind == .conic) if (try angle(c, r)) |d| return .{ .pct = d / 360 };
    return length(c, r);
}

/// The part before the first colour: direction, shape, size, centre and colour space.
fn setup(c: Context, p: *Reader, g: *Gradient, old: bool, space_given: *bool) Error!bool {
    var sizes: [2]Length = undefined;
    var n: usize = 0;
    while (p.peek()) |t| {
        if (t.isIdent("in")) {
            p.i += 1;
            const s = p.next() orelse return false;
            if (s.kind != .ident) return false;
            // Every perceptual space is mixed as Oklab.
            g.oklab = !std.ascii.startsWithIgnoreCase(s.text, "srgb") and !eq(s.text, "hsl") and !eq(s.text, "hwb");
            space_given.* = true;
            if (p.peek()) |h| if (h.isIdent("longer") or h.isIdent("shorter") or h.isIdent("increasing") or h.isIdent("decreasing")) {
                p.i += 2;
            };
        } else if (t.isIdent("at")) {
            p.i += 1;
            g.pos = try place(c, p) orelse return false;
        } else if (g.kind == .conic and t.isIdent("from")) {
            p.i += 1;
            g.angle = try angle(c, p) orelse return false;
        } else if (g.kind == .linear and t.kind == .ident) {
            if (t.isIdent("to")) p.i += 1 else if (!old) return false;
            var x: f32 = 0;
            var y: f32 = 0;
            while (p.peek()) |s| {
                if (s.isIdent("left")) x = -1 else if (s.isIdent("right")) x = 1 else if (s.isIdent("top")) y = -1 else if (s.isIdent("bottom")) y = 1 else break;
                p.i += 1;
            }
            if (x == 0 and y == 0) return false;
            if (old and !t.isIdent("to")) {
                x = -x;
                y = -y;
            }
            if (x != 0 and y != 0) g.corner = .{ x, y } else g.angle = if (y < 0) 0 else if (x > 0) 90 else if (y > 0) 180 else 270;
        } else if (g.kind == .linear) {
            g.angle = try angle(c, p) orelse return false;
            if (old) g.angle = 90 - g.angle;
        } else if (g.kind == .radial and t.kind == .ident) {
            p.i += 1;
            if (eq(t.text, "circle")) g.circle = true else if (eq(t.text, "ellipse")) {} else if (eq(t.text, "closest-side")) g.extent = .closest_side else if (eq(t.text, "farthest-side")) g.extent = .farthest_side else if (eq(t.text, "closest-corner")) g.extent = .closest_corner else if (eq(t.text, "farthest-corner")) g.extent = .farthest_corner else return false;
        } else if (g.kind == .radial and n < 2) {
            sizes[n] = try length(c, p) orelse return false;
            n += 1;
        } else return false;
    }
    if (n > 0) {
        if (n == 1) {
            sizes[1] = sizes[0];
            g.circle = true;
        }
        g.size = sizes;
    }
    return true;
}

// ---- transforms ----------------------------------------------------------------------------------

fn turn(deg: f32) Matrix {
    const a = @mod(deg, 360) * std.math.pi / 180;
    const s = @sin(a);
    const k = @cos(a);
    return .{ k, s, -s, k, 0, 0 };
}

/// `transform`. Turns about the x and y axes are drawn flat, without perspective.
pub fn transform(c: Context, r: *Reader) Error!?[]const Op {
    if (r.peek()) |t| if (t.isIdent("none")) {
        r.i += 1;
        return &.{};
    };
    var out: std.ArrayList(Op) = .empty;
    while (r.next()) |t| {
        if (t.kind != .function or out.items.len >= limits.max_ops) return null;
        var in: Reader = .{ .toks = r.args() };
        const op = try transformOp(c, t.text, &in) orelse return null;
        if (!in.done()) return null;
        if (op) |o| try out.append(c.arena, o);
    }
    return out.items;
}

/// Null for a function not understood; an inner null for one that changes nothing in 2D.
fn transformOp(c: Context, name: []const u8, in: *Reader) Error!??Op {
    const none: ??Op = @as(?Op, null);
    if (eq(name, "translatex")) return .{ .move = .{ try length(c, in) orelse return null, .zero } };
    if (eq(name, "translatey")) return .{ .move = .{ .zero, try length(c, in) orelse return null } };
    if (eq(name, "translate") or eq(name, "translate3d")) {
        const x = try length(c, in) orelse return null;
        var y: Length = .zero;
        if (in.eat(.comma)) y = try length(c, in) orelse return null;
        if (in.eat(.comma)) _ = try length(c, in) orelse return null;
        return .{ .move = .{ x, y } };
    }
    if (eq(name, "translatez") or eq(name, "perspective")) {
        in.i = in.toks.len;
        return none;
    }
    var n: [16]f32 = undefined;
    var count: usize = 0;
    const angular = std.ascii.startsWithIgnoreCase(name, "rotate") or std.ascii.startsWithIgnoreCase(name, "skew");
    const spatial = eq(name, "rotate3d");
    while (!in.done()) {
        if (count == n.len) return null;
        n[count] = (if (angular and (!spatial or count == 3)) try angle(c, in) else try amount(c, in)) orelse return null;
        count += 1;
        if (!in.eat(.comma) and !in.done()) return null;
    }
    if (count == 0) return null;
    const flat = @cos(@mod(n[0], 360) * std.math.pi / 180);
    if (eq(name, "scale")) return .{ .matrix = .{ n[0], 0, 0, if (count > 1) n[1] else n[0], 0, 0 } };
    if (eq(name, "scale3d")) return if (count == 3) .{ .matrix = .{ n[0], 0, 0, n[1], 0, 0 } } else null;
    if (eq(name, "scalex")) return .{ .matrix = .{ n[0], 0, 0, 1, 0, 0 } };
    if (eq(name, "scaley")) return .{ .matrix = .{ 1, 0, 0, n[0], 0, 0 } };
    if (eq(name, "scalez")) return none;
    if (eq(name, "rotate") or eq(name, "rotatez")) return .{ .matrix = turn(n[0]) };
    if (eq(name, "rotatex")) return .{ .matrix = .{ 1, 0, 0, flat, 0, 0 } };
    if (eq(name, "rotatey")) return .{ .matrix = .{ flat, 0, 0, 1, 0, 0 } };
    if (spatial) return if (count == 4) .{ .matrix = about(n[0], n[1], n[2], n[3]) } else null;
    const tan = struct {
        fn f(d: f32) f32 {
            return @tan(std.math.clamp(@rem(d, 180), -89.9, 89.9) * std.math.pi / 180);
        }
    }.f;
    if (eq(name, "skew")) return .{ .matrix = .{ 1, if (count > 1) tan(n[1]) else 0, tan(n[0]), 1, 0, 0 } };
    if (eq(name, "skewx")) return .{ .matrix = .{ 1, 0, tan(n[0]), 1, 0, 0 } };
    if (eq(name, "skewy")) return .{ .matrix = .{ 1, tan(n[0]), 0, 1, 0, 0 } };
    if (eq(name, "matrix")) return if (count == 6) .{ .matrix = n[0..6].* } else null;
    if (eq(name, "matrix3d")) return if (count == 16) .{ .matrix = .{ n[0], n[1], n[4], n[5], n[12], n[13] } } else null;
    return null;
}

/// A turn about an axis, seen flat.
fn about(x: f32, y: f32, z: f32, deg: f32) Matrix {
    if (@abs(x) + @abs(y) == 0) return turn(if (z < 0) -deg else deg);
    const flat = @cos(@mod(deg, 360) * std.math.pi / 180);
    return if (@abs(x) >= @abs(y)) .{ 1, 0, 0, flat, 0, 0 } else .{ flat, 0, 0, 1, 0, 0 };
}

/// The `translate`, `scale` and `rotate` properties.
pub fn moveProperty(c: Context, r: *Reader) Error!?[]const Op {
    if (r.peek()) |t| if (t.isIdent("none")) {
        r.i += 1;
        return &.{};
    };
    const x = try length(c, r) orelse return null;
    const y = if (r.done()) Length.zero else try length(c, r) orelse return null;
    if (!r.done()) _ = try length(c, r) orelse return null;
    return try c.arena.dupe(Op, &.{.{ .move = .{ x, y } }});
}

pub fn scaleProperty(c: Context, r: *Reader) Error!?[]const Op {
    if (r.peek()) |t| if (t.isIdent("none")) {
        r.i += 1;
        return &.{};
    };
    const x = try amount(c, r) orelse return null;
    const y = if (r.done()) x else try amount(c, r) orelse return null;
    if (!r.done()) _ = try amount(c, r) orelse return null;
    return try c.arena.dupe(Op, &.{.{ .matrix = .{ x, 0, 0, y, 0, 0 } }});
}

pub fn rotateProperty(c: Context, r: *Reader) Error!?[]const Op {
    if (r.peek()) |t| if (t.isIdent("none")) {
        r.i += 1;
        return &.{};
    };
    var axis: [3]f32 = .{ 0, 0, 1 };
    if (r.peek()) |t| if (t.kind == .ident) {
        r.i += 1;
        axis = if (eq(t.text, "x")) .{ 1, 0, 0 } else if (eq(t.text, "y")) .{ 0, 1, 0 } else if (eq(t.text, "z")) .{ 0, 0, 1 } else return null;
    } else if (t.kind == .number and (t.num != 0 or r.toks.len > 2)) {
        for (&axis) |*a| a.* = try amount(c, r) orelse return null;
    };
    const d = try angle(c, r) orelse return null;
    return try c.arena.dupe(Op, &.{.{ .matrix = about(axis[0], axis[1], axis[2], d) }});
}

// ---- filters ---------------------------------------------------------------------------------------

/// `filter` and `backdrop-filter`.
pub fn filters(c: Context, r: *Reader) Error!?[]const Filter {
    if (r.peek()) |t| if (t.isIdent("none")) {
        r.i += 1;
        return &.{};
    };
    var out: std.ArrayList(Filter) = .empty;
    while (r.next()) |t| {
        if (t.kind != .function or out.items.len >= limits.max_ops) return null;
        var in: Reader = .{ .toks = r.args() };
        try out.append(c.arena, try filter(c, t.text, &in) orelse return null);
        if (!in.done()) return null;
    }
    return out.items;
}

fn filter(c: Context, name: []const u8, in: *Reader) Error!?Filter {
    if (eq(name, "blur")) {
        if (in.done()) return .{ .blur = 0 };
        const l = try length(c, in) orelse return null;
        return if (l.px >= 0) .{ .blur = l.px } else null;
    }
    if (eq(name, "drop-shadow")) {
        var d: [3]f32 = .{ 0, 0, 0 };
        var n: usize = 0;
        var color: values.ColorValue = .current;
        while (!in.done()) {
            if (n < 3) if (try length(c, in)) |l| {
                d[n] = l.px;
                n += 1;
                continue;
            };
            color = values.parseColor(in, c.dark, 0) orelse return null;
        }
        return if (n >= 2 and d[2] >= 0) .{ .shadow = .{ .x = d[0], .y = d[1], .blur = d[2], .color = color } } else null;
    }
    if (eq(name, "hue-rotate")) {
        const a = (if (in.done()) @as(f32, 0) else try angle(c, in) orelse return null) * std.math.pi / 180;
        const k = @cos(a);
        const s = @sin(a);
        return .{ .color = .{
            0.213 + k * 0.787 - s * 0.213, 0.715 - k * 0.715 - s * 0.715, 0.072 - k * 0.072 + s * 0.928, 0,
            0.213 - k * 0.213 + s * 0.143, 0.715 + k * 0.285 + s * 0.140, 0.072 - k * 0.072 - s * 0.283, 0,
            0.213 - k * 0.213 - s * 0.787, 0.715 - k * 0.715 + s * 0.715, 0.072 + k * 0.928 + s * 0.072, 0,
        } };
    }
    const v = if (in.done()) @as(f32, 1) else try amount(c, in) orelse return null;
    if (v < 0) return null;
    const one = @min(v, 1);
    if (eq(name, "opacity")) return .{ .opacity = one };
    if (eq(name, "brightness")) return .{ .color = .{ v, 0, 0, 0, 0, v, 0, 0, 0, 0, v, 0 } };
    if (eq(name, "contrast")) {
        const o = 0.5 - 0.5 * v;
        return .{ .color = .{ v, 0, 0, o, 0, v, 0, o, 0, 0, v, o } };
    }
    if (eq(name, "invert")) {
        const k = 1 - 2 * one;
        return .{ .color = .{ k, 0, 0, one, 0, k, 0, one, 0, 0, k, one } };
    }
    if (eq(name, "saturate")) return .{ .color = saturate(v) };
    if (eq(name, "grayscale")) {
        // Weights from Filter Effects 1, which differ slightly from those of saturate().
        const s = 1 - one;
        return .{ .color = .{
            0.2126 + 0.7874 * s, 0.7152 - 0.7152 * s, 0.0722 - 0.0722 * s, 0,
            0.2126 - 0.2126 * s, 0.7152 + 0.2848 * s, 0.0722 - 0.0722 * s, 0,
            0.2126 - 0.2126 * s, 0.7152 - 0.7152 * s, 0.0722 + 0.9278 * s, 0,
        } };
    }
    if (eq(name, "sepia")) {
        const s = 1 - one;
        return .{ .color = .{
            0.393 + 0.607 * s, 0.769 - 0.769 * s, 0.189 - 0.189 * s, 0,
            0.349 - 0.349 * s, 0.686 + 0.314 * s, 0.168 - 0.168 * s, 0,
            0.272 - 0.272 * s, 0.534 - 0.534 * s, 0.131 + 0.869 * s, 0,
        } };
    }
    return null;
}

fn saturate(s: f32) [12]f32 {
    return .{
        0.213 + 0.787 * s, 0.715 - 0.715 * s, 0.072 - 0.072 * s, 0,
        0.213 - 0.213 * s, 0.715 + 0.285 * s, 0.072 - 0.072 * s, 0,
        0.213 - 0.213 * s, 0.715 - 0.715 * s, 0.072 + 0.928 * s, 0,
    };
}

// ---- clip shapes --------------------------------------------------------------------------------------

/// `clip-path` given as a basic shape.
pub fn shape(c: Context, r: *Reader) Error!?Shape {
    const t = r.next() orelse return null;
    if (t.kind != .function) return null;
    var in: Reader = .{ .toks = r.args() };
    if (eq(t.text, "inset")) {
        var s: [4]Length = undefined;
        var n: usize = 0;
        while (n < 4) : (n += 1) s[n] = try length(c, &in) orelse break;
        if (n == 0) return null;
        if (n < 2) s[1] = s[0];
        if (n < 3) s[2] = s[0];
        if (n < 4) s[3] = s[1];
        var radius: Length = .zero;
        if (in.peek()) |x| {
            if (!x.isIdent("round")) return null;
            in.i += 1;
            radius = try length(c, &in) orelse return null;
        }
        return .{ .inset = .{ .sides = s, .radius = radius } };
    }
    if (eq(t.text, "circle") or eq(t.text, "ellipse")) {
        var e: @FieldType(Shape, "ellipse") = .{ .rx = null, .ry = null, .pos = .{ .{ .pct = 0.5 }, .{ .pct = 0.5 } } };
        if (try length(c, &in)) |x| {
            e.rx = x;
            e.ry = if (eq(t.text, "circle")) x else try length(c, &in) orelse return null;
        }
        if (in.peek()) |x| {
            if (!x.isIdent("at")) return null;
            in.i += 1;
            e.pos = try place(c, &in) orelse return null;
        }
        return if (in.done()) .{ .ellipse = e } else null;
    }
    if (eq(t.text, "polygon")) {
        var points: std.ArrayList([2]Length) = .empty;
        var even_odd = false;
        while (in.untilComma()) |piece| {
            var p: Reader = .{ .toks = piece };
            if (p.peek()) |x| if (x.kind == .ident) {
                even_odd = x.isIdent("evenodd");
                continue;
            };
            if (points.items.len >= limits.max_points) return null;
            const x = try length(c, &p) orelse return null;
            const y = try length(c, &p) orelse return null;
            try points.append(c.arena, .{ x, y });
        }
        return if (points.items.len >= 3) .{ .polygon = .{ .points = points.items, .even_odd = even_odd } } else null;
    }
    return null;
}

// ---- tests ------------------------------------------------------------------------------------------------

const testing = std.testing;

test "transform functions give the matrices CSS Transforms 1 defines" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // rotate(a) is matrix(cos a, sin a, -sin a, cos a, 0, 0); skewX(a) puts tan a in c.
    const cases = .{
        .{ "rotate(90deg)", Matrix{ 0, 1, -1, 0, 0, 0 } },
        .{ "rotate(calc(0.25turn * -1))", Matrix{ 0, -1, 1, 0, 0, 0 } },
        .{ "skewX(45deg)", Matrix{ 1, 0, 1, 1, 0, 0 } },
        .{ "scale(150%, 0.5)", Matrix{ 1.5, 0, 0, 0.5, 0, 0 } },
        .{ "matrix(1, 2, 3, 4, 5, 6)", Matrix{ 1, 2, 3, 4, 5, 6 } },
        .{ "rotateX(60deg)", Matrix{ 1, 0, 0, 0.5, 0, 0 } },
        .{ "rotate3d(0, 0, 1, 90deg)", Matrix{ 0, 1, -1, 0, 0, 0 } },
    };
    inline for (cases) |x| {
        var r: Reader = .{ .toks = try tk.tokenize(a, x[0]) };
        const ops = (try transform(.{ .arena = a }, &r)).?;
        for (ops[0].matrix, x[1]) |got, want| try testing.expectApproxEqAbs(want, got, 1e-5);
    }
    for ([_][]const u8{ "rotate(1px)", "scale()", "matrix(1,2,3)", "spin(4deg)", "translate(1px 2px)", "rotate(4deg" ++ " 5deg)" }) |s| {
        var r: Reader = .{ .toks = try tk.tokenize(a, s) };
        try testing.expect(try transform(.{ .arena = a }, &r) == null);
    }
    const m: Matrix = .{ 2, 1, -1, 3, 10, 20 };
    const p = point(multiply(invert(m).?, m), 7, -4);
    try testing.expectApproxEqAbs(@as(f32, 7), p[0], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, -4), p[1], 1e-4);
    try testing.expect(invert(.{ 1, 2, 2, 4, 0, 0 }) == null);
}

test "gradients: directions, spaces, two-place stops and hints" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const read = struct {
        fn f(al: Allocator, s: []const u8) !?*const Gradient {
            var r: Reader = .{ .toks = try tk.tokenize(al, s) };
            const t = r.next().?;
            return gradient(.{ .arena = al }, t.text, r.args());
        }
    }.f;
    const g = (try read(a, "linear-gradient(to right in oklab, red 0%, blue 100%)")).?;
    try testing.expectEqual(@as(f32, 90), g.angle);
    try testing.expect(g.oklab);
    try testing.expectEqual(@as(usize, 2), g.stops.len);
    try testing.expect((try read(a, "linear-gradient(oklch(50% 0.1 20), blue)")).?.oklab);
    try testing.expect(!(try read(a, "linear-gradient(in srgb, oklch(50% 0.1 20), blue)")).?.oklab);
    try testing.expectEqual(@as(f32, 180), (try read(a, "-webkit-linear-gradient(top, red, blue)")).?.angle);
    try testing.expectEqual(@as(usize, 3), (try read(a, "repeating-linear-gradient(45deg, red 0 10px, blue 10px)")).?.stops.len);
    try testing.expectEqual(@as(usize, 3), (try read(a, "linear-gradient(red, 30%, blue)")).?.stops.len);
    const rad = (try read(a, "radial-gradient(circle at top left, red, transparent 40%)")).?;
    try testing.expect(rad.circle and rad.pos[0].pct == 0 and rad.stops[1].at.?.pct == 0.4);
    try testing.expectEqual(@as(f32, 0.25), (try read(a, "conic-gradient(from 45deg, red 90deg, blue)")).?.stops[0].at.?.pct);
    for ([_][]const u8{ "linear-gradient(top, red, blue)", "linear-gradient(red 1 2 3)", "radial-gradient(blob, red)", "linear-gradient()" }) |s| try testing.expect(try read(a, s) == null);
}
