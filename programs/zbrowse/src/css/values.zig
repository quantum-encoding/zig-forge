//! CSS value types: lengths with units and calc(), colours, and the resolved forms layout uses.

const std = @import("std");
const Allocator = std.mem.Allocator;
const tk = @import("tokenizer.zig");
const Token = tk.Token;

pub const Unit = enum(u8) { px, pct, em, rem, ex, ch, lh, rlh, vw, vh, vmin, vmax, cqw, cqh, cqmin, cqmax };

pub const Dim = struct {
    v: f32,
    unit: Unit = .px,
};

/// A calc() expression. `num` is a plain number.
pub const Expr = union(enum) {
    dim: Dim,
    num: f32,
    add: [2]*const Expr,
    sub: [2]*const Expr,
    mul: [2]*const Expr,
    div: [2]*const Expr,
    min: []const *const Expr,
    max: []const *const Expr,
};

/// What relative units resolve against.
pub const LengthContext = struct {
    em: f32 = 16,
    rem: f32 = 16,
    line_height: f32 = 19.2,
    /// Width of a zero and height of an x, in ems.
    zero: f32 = 0.5,
    x_height: f32 = 0.5,
    vw: f32 = 1000,
    vh: f32 = 800,
    /// Size of the containers around the element; without one, the window's.
    cqw: ?f32 = null,
    cqh: ?f32 = null,
};

/// A resolved length: `clamp(lo, px + pct · base, hi)`, where only layout knows the base.
pub const Length = struct {
    pub const Kind = enum(u8) { len, auto, none, min_content, max_content, fit_content };

    kind: Kind = .len,
    px: f32 = 0,
    /// A fraction: 1 is 100 %.
    pct: f32 = 0,
    lo: f32 = -inf,
    hi: f32 = inf,

    const inf = std.math.inf(f32);
    pub const auto: Length = .{ .kind = .auto };
    pub const none: Length = .{ .kind = .none };
    pub const zero: Length = .{};

    pub fn fromPx(v: f32) Length {
        return .{ .px = v };
    }

    pub fn resolve(l: Length, base: f32) f32 {
        return limit(@max(l.lo, @min(l.hi, l.px + l.pct * base)));
    }

    /// The value, or null for `auto` and the other keywords.
    pub fn get(l: Length, base: f32) ?f32 {
        return if (l.kind == .len) l.resolve(base) else null;
    }

    pub fn isAuto(l: Length) bool {
        return l.kind == .auto;
    }

    pub fn hasPct(l: Length) bool {
        return l.kind == .len and l.pct != 0;
    }

    fn isPx(l: Length) bool {
        return l.pct == 0;
    }

    fn add(a: Length, b: Length) Length {
        if (b.isPx()) {
            const v = b.resolve(0);
            return .{ .px = a.px + v, .pct = a.pct, .lo = a.lo + v, .hi = a.hi + v };
        }
        if (a.isPx()) return b.add(a);
        // Two clamped percentages have no single clamp; the bounds go.
        return .{ .px = a.px + b.px, .pct = a.pct + b.pct };
    }

    fn scale(a: Length, k: f32) Length {
        const lo = if (a.lo == -inf) (if (k < 0) inf else -inf) else a.lo * k;
        const hi = if (a.hi == inf) (if (k < 0) -inf else inf) else a.hi * k;
        return .{ .px = a.px * k, .pct = a.pct * k, .lo = @min(lo, hi), .hi = @max(lo, hi) };
    }

    fn min2(a: Length, b: Length) Length {
        if (b.isPx()) {
            const v = b.resolve(0);
            if (a.isPx()) return fromPx(@min(a.resolve(0), v));
            return .{ .px = a.px, .pct = a.pct, .lo = @min(a.lo, v), .hi = @min(a.hi, v) };
        }
        if (a.isPx()) return b.min2(a);
        return if (a.resolve(nominal) <= b.resolve(nominal)) a else b;
    }

    fn max2(a: Length, b: Length) Length {
        if (b.isPx()) {
            const v = b.resolve(0);
            if (a.isPx()) return fromPx(@max(a.resolve(0), v));
            return .{ .px = a.px, .pct = a.pct, .lo = @max(a.lo, v), .hi = @max(a.hi, v) };
        }
        if (a.isPx()) return b.max2(a);
        return if (a.resolve(nominal) >= b.resolve(nominal)) a else b;
    }

    /// Stands in for the base when two percentages must be compared before layout.
    const nominal: f32 = 1000;
};

/// Lengths are held to ±16 million px, so sums of them stay finite.
pub fn limit(v: f32) f32 {
    if (std.math.isNan(v)) return 0;
    return std.math.clamp(v, -1.6e7, 1.6e7);
}

pub fn dimToPx(d: Dim, c: LengthContext) f32 {
    return limit(switch (d.unit) {
        .px => d.v,
        .pct => 0,
        .em => d.v * c.em,
        .rem => d.v * c.rem,
        .ex => d.v * c.em * c.x_height,
        .ch => d.v * c.em * c.zero,
        .lh, .rlh => d.v * c.line_height,
        .vw => d.v * c.vw / 100,
        .vh => d.v * c.vh / 100,
        .vmin => d.v * @min(c.vw, c.vh) / 100,
        .vmax => d.v * @max(c.vw, c.vh) / 100,
        .cqw => d.v * (c.cqw orelse c.vw) / 100,
        .cqh => d.v * (c.cqh orelse c.vh) / 100,
        .cqmin => d.v * @min(c.cqw orelse c.vw, c.cqh orelse c.vh) / 100,
        .cqmax => d.v * @max(c.cqw orelse c.vw, c.cqh orelse c.vh) / 100,
    });
}

pub fn dimToLength(d: Dim, c: LengthContext) Length {
    if (d.unit == .pct) return .{ .pct = d.v / 100 };
    return Length.fromPx(dimToPx(d, c));
}

const Evaluated = union(enum) { num: f32, len: Length };

pub fn evalLength(e: *const Expr, c: LengthContext) Length {
    return switch (eval(e, c)) {
        .len => |l| l,
        .num => |n| Length.fromPx(limit(n)),
    };
}

pub fn evalNumber(e: *const Expr) f32 {
    return switch (eval(e, .{})) {
        .num => |n| n,
        .len => 0,
    };
}

/// The value of an expression made of plain numbers; null for one that is a length.
pub fn numberOf(e: *const Expr) ?f32 {
    return switch (eval(e, .{})) {
        .num => |n| if (std.math.isNan(n)) 0 else n,
        .len => null,
    };
}

fn eval(e: *const Expr, c: LengthContext) Evaluated {
    switch (e.*) {
        .dim => |d| return .{ .len = dimToLength(d, c) },
        .num => |n| return .{ .num = n },
        .add, .sub => |p| {
            const a = eval(p[0], c);
            const b = eval(p[1], c);
            const k: f32 = if (e.* == .add) 1 else -1;
            if (a == .num and b == .num) return .{ .num = a.num + k * b.num };
            return .{ .len = asLen(a).add(asLen(b).scale(k)) };
        },
        .mul => |p| {
            const a = eval(p[0], c);
            const b = eval(p[1], c);
            if (a == .num and b == .num) return .{ .num = a.num * b.num };
            return .{ .len = if (a == .num) asLen(b).scale(a.num) else asLen(a).scale(if (b == .num) b.num else 0) };
        },
        .div => |p| {
            const a = eval(p[0], c);
            const b = eval(p[1], c);
            const d = if (b == .num) b.num else 0;
            if (d == 0) return if (a == .num) .{ .num = 0 } else .{ .len = Length.zero };
            return if (a == .num) .{ .num = a.num / d } else .{ .len = asLen(a).scale(1 / d) };
        },
        .min, .max => |list| {
            var acc = eval(list[0], c);
            for (list[1..]) |x| {
                const b = eval(x, c);
                if (acc == .num and b == .num) {
                    acc = .{ .num = if (e.* == .min) @min(acc.num, b.num) else @max(acc.num, b.num) };
                } else {
                    // Out of `acc` first: writing its tag comes before reading its payload.
                    const l = asLen(acc);
                    acc = .{ .len = if (e.* == .min) l.min2(asLen(b)) else l.max2(asLen(b)) };
                }
            }
            return acc;
        },
    }
}

fn asLen(v: Evaluated) Length {
    return switch (v) {
        .len => |l| l,
        .num => |n| Length.fromPx(limit(n)),
    };
}

pub fn unitOf(name: []const u8) ?struct { Unit, f32 } {
    const map = .{
        .{ "px", Unit.px, 1.0 },                      .{ "em", Unit.em, 1.0 },               .{ "rem", Unit.rem, 1.0 },
        .{ "pt", Unit.px, 96.0 / 72.0 },              .{ "ex", Unit.ex, 1.0 },               .{ "ch", Unit.ch, 1.0 },
        .{ "vw", Unit.vw, 1.0 },                      .{ "vh", Unit.vh, 1.0 },               .{ "vmin", Unit.vmin, 1.0 },
        .{ "vmax", Unit.vmax, 1.0 },                  .{ "pc", Unit.px, 16.0 },              .{ "in", Unit.px, 96.0 },
        .{ "cm", Unit.px, 96.0 / 2.54 },              .{ "mm", Unit.px, 96.0 / 25.4 },       .{ "q", Unit.px, 96.0 / 101.6 },
        .{ "lh", Unit.lh, 1.0 },                      .{ "rlh", Unit.rlh, 1.0 },             .{ "svh", Unit.vh, 1.0 },
        .{ "lvh", Unit.vh, 1.0 },                     .{ "dvh", Unit.vh, 1.0 },              .{ "svw", Unit.vw, 1.0 },
        .{ "lvw", Unit.vw, 1.0 },                     .{ "dvw", Unit.vw, 1.0 },              .{ "cqw", Unit.cqw, 1.0 },
        .{ "cqi", Unit.cqw, 1.0 },                    .{ "vi", Unit.vw, 1.0 },               .{ "vb", Unit.vh, 1.0 },
        .{ "cqh", Unit.cqh, 1.0 },                    .{ "cqb", Unit.cqh, 1.0 },             .{ "cqmin", Unit.cqmin, 1.0 },
        .{ "cqmax", Unit.cqmax, 1.0 },
        .{ "cap", Unit.em, 0.7 },                     .{ "ic", Unit.em, 1.0 },
    };
    inline for (map) |m| if (std.ascii.eqlIgnoreCase(name, m[0])) return .{ m[1], m[2] };
    return null;
}

/// Tokens of one value, read left to right with spaces skipped.
pub const Reader = struct {
    toks: []const Token,
    i: usize = 0,

    pub fn skipSpace(r: *Reader) void {
        while (r.i < r.toks.len and r.toks[r.i].kind == .whitespace) r.i += 1;
    }

    pub fn peek(r: *Reader) ?Token {
        r.skipSpace();
        return if (r.i < r.toks.len) r.toks[r.i] else null;
    }

    pub fn next(r: *Reader) ?Token {
        const t = r.peek() orelse return null;
        r.i += 1;
        return t;
    }

    pub fn done(r: *Reader) bool {
        return r.peek() == null;
    }

    pub fn eat(r: *Reader, k: tk.Kind) bool {
        const t = r.peek() orelse return false;
        if (t.kind != k) return false;
        r.i += 1;
        return true;
    }

    pub fn eatDelim(r: *Reader, c: u8) bool {
        const t = r.peek() orelse return false;
        if (!t.isDelim(c)) return false;
        r.i += 1;
        return true;
    }

    /// After a function or opening bracket: the tokens up to its close, which is consumed.
    pub fn args(r: *Reader) []const Token {
        const b = r.i;
        var depth: usize = 1;
        while (r.i < r.toks.len) : (r.i += 1) switch (r.toks[r.i].kind) {
            .function, .open_paren, .open_square, .open_curly => depth += 1,
            .close_paren, .close_square, .close_curly => {
                depth -= 1;
                if (depth == 0) {
                    r.i += 1;
                    return r.toks[b .. r.i - 1];
                }
            },
            else => {},
        };
        return r.toks[b..];
    }

    /// The tokens up to the next comma outside brackets; the comma is consumed. Null at the end.
    pub fn untilComma(r: *Reader) ?[]const Token {
        r.skipSpace();
        if (r.i >= r.toks.len) return null;
        const b = r.i;
        var depth: usize = 0;
        while (r.i < r.toks.len) : (r.i += 1) switch (r.toks[r.i].kind) {
            .function, .open_paren, .open_square, .open_curly => depth += 1,
            .close_paren, .close_square, .close_curly => depth -|= 1,
            .comma => if (depth == 0) {
                r.i += 1;
                return r.toks[b .. r.i - 1];
            },
            else => {},
        };
        return r.toks[b..];
    }
};

pub const max_calc_depth = 24;

pub fn isMathFunction(name: []const u8) bool {
    inline for (.{ "calc", "min", "max", "clamp", "-webkit-calc" }) |n| if (std.ascii.eqlIgnoreCase(name, n)) return true;
    return false;
}

/// Parse a math function whose name token was just read.
pub fn parseMath(a: Allocator, name: []const u8, args_toks: []const Token, depth: usize) Allocator.Error!?*const Expr {
    if (depth > max_calc_depth) return null;
    var r: Reader = .{ .toks = args_toks };
    if (std.ascii.eqlIgnoreCase(name, "calc") or std.ascii.eqlIgnoreCase(name, "-webkit-calc")) {
        const e = try sum(a, &r, depth + 1) orelse return null;
        return if (r.done()) e else null;
    }
    var list: std.ArrayList(*const Expr) = .empty;
    while (r.untilComma()) |part| {
        if (list.items.len >= 64) return null;
        var p: Reader = .{ .toks = part };
        const e = try sum(a, &p, depth + 1) orelse return null;
        if (!p.done()) return null;
        try list.append(a, e);
    }
    if (list.items.len == 0) return null;
    if (std.ascii.eqlIgnoreCase(name, "clamp")) {
        if (list.items.len != 3) return null;
        const l = list.items;
        const upper = try make(a, .{ .min = try a.dupe(*const Expr, l[1..3]) });
        return try make(a, .{ .max = try a.dupe(*const Expr, &.{ l[0], upper }) });
    }
    return try make(a, if (std.ascii.eqlIgnoreCase(name, "min")) .{ .min = list.items } else .{ .max = list.items });
}

fn make(a: Allocator, e: Expr) Allocator.Error!*const Expr {
    const p = try a.create(Expr);
    p.* = e;
    return p;
}

fn sum(a: Allocator, r: *Reader, depth: usize) Allocator.Error!?*const Expr {
    var left = try product(a, r, depth) orelse return null;
    // Evaluation recurses down the left side, so its length is a depth too.
    var terms: usize = 0;
    while (r.peek()) |t| {
        const plus = t.isDelim('+');
        if (!plus and !t.isDelim('-')) break;
        terms += 1;
        if (terms > 64) return null;
        r.i += 1;
        const right = try product(a, r, depth) orelse return null;
        left = try make(a, if (plus) .{ .add = .{ left, right } } else .{ .sub = .{ left, right } });
    }
    return left;
}

fn product(a: Allocator, r: *Reader, depth: usize) Allocator.Error!?*const Expr {
    var left = try term(a, r, depth) orelse return null;
    var terms: usize = 0;
    while (r.peek()) |t| {
        const times = t.isDelim('*');
        if (!times and !t.isDelim('/')) break;
        terms += 1;
        if (terms > 64) return null;
        r.i += 1;
        const right = try term(a, r, depth) orelse return null;
        left = try make(a, if (times) .{ .mul = .{ left, right } } else .{ .div = .{ left, right } });
    }
    return left;
}

fn term(a: Allocator, r: *Reader, depth: usize) Allocator.Error!?*const Expr {
    const t = r.next() orelse return null;
    switch (t.kind) {
        .number => return try make(a, .{ .num = @floatCast(t.num) }),
        .percentage => return try make(a, .{ .dim = .{ .v = @floatCast(t.num), .unit = .pct } }),
        .dimension => {
            const u = unitOf(t.text) orelse return null;
            return try make(a, .{ .dim = .{ .v = @as(f32, @floatCast(t.num)) * u[1], .unit = u[0] } });
        },
        .ident => {
            // Large, not infinite, so that zero times it is still zero.
            const v: f32 = if (t.isIdent("infinity")) 1e9 else if (t.isIdent("-infinity")) -1e9 else if (t.isIdent("pi")) std.math.pi else if (t.isIdent("e")) std.math.e else return null;
            return try make(a, .{ .num = v });
        },
        .open_paren => {
            if (depth > max_calc_depth) return null;
            var in: Reader = .{ .toks = r.args() };
            const e = try sum(a, &in, depth + 1) orelse return null;
            return if (in.done()) e else null;
        },
        .function => {
            if (!isMathFunction(t.text)) return null;
            return parseMath(a, t.text, r.args(), depth + 1);
        },
        else => return null,
    }
}

// ---- colours ---------------------------------------------------------------------------------------

/// Straight alpha, sRGB.
pub const Color = struct {
    r: u8 = 0,
    g: u8 = 0,
    b: u8 = 0,
    a: u8 = 255,

    pub const black: Color = .{};
    pub const white: Color = .{ .r = 255, .g = 255, .b = 255 };
    pub const transparent: Color = .{ .a = 0 };

    pub fn hex(v: u24) Color {
        return .{ .r = @truncate(v >> 16), .g = @truncate(v >> 8), .b = @truncate(v) };
    }

    pub fn eql(x: Color, y: Color) bool {
        return x.r == y.r and x.g == y.g and x.b == y.b and x.a == y.a;
    }

    /// Relative luminance (WCAG), 0 to 1, ignoring alpha.
    pub fn luminance(c: Color) f32 {
        return 0.2126 * toLinear(c.r) + 0.7152 * toLinear(c.g) + 0.0722 * toLinear(c.b);
    }

    fn toLinear(v: u8) f32 {
        return srgbToLinear(@as(f32, @floatFromInt(v)) / 255);
    }
};

const names = blk: {
    @setEvalBranchQuota(20000);
    const list = @import("color_names.zig").list;
    var kvs: [list.len]struct { []const u8, u24 } = undefined;
    for (list, 0..) |e, i| kvs[i] = .{ e[0], e[1] };
    const final = kvs;
    break :blk std.StaticStringMap(u24).initComptime(final);
};

pub fn namedColor(name: []const u8) ?Color {
    var b: [24]u8 = undefined;
    if (name.len > b.len) return null;
    const lower = std.ascii.lowerString(&b, name);
    if (std.mem.eql(u8, lower, "transparent")) return Color.transparent;
    return if (names.get(lower)) |v| Color.hex(v) else null;
}

pub fn hexColor(s: []const u8) ?Color {
    var d: [8]u8 = undefined;
    if (s.len > 8) return null;
    for (s, 0..) |c, i| d[i] = std.fmt.charToDigit(c, 16) catch return null;
    return switch (s.len) {
        3, 4 => .{ .r = d[0] * 17, .g = d[1] * 17, .b = d[2] * 17, .a = if (s.len == 4) d[3] * 17 else 255 },
        6, 8 => .{ .r = d[0] * 16 + d[1], .g = d[2] * 16 + d[3], .b = d[4] * 16 + d[5], .a = if (s.len == 8) d[6] * 16 + d[7] else 255 },
        else => null,
    };
}

pub const ColorValue = union(enum) { rgba: Color, current };

/// Read one colour. `dark` picks the side of `light-dark()`.
pub fn parseColor(r: *Reader, dark: bool, depth: usize) ?ColorValue {
    const t = r.next() orelse return null;
    switch (t.kind) {
        .hash => return .{ .rgba = hexColor(t.text) orelse return null },
        .ident => {
            if (std.ascii.eqlIgnoreCase(t.text, "currentcolor")) return .current;
            if (systemColor(t.text, dark)) |c| return .{ .rgba = c };
            return .{ .rgba = namedColor(t.text) orelse return null };
        },
        .function => {
            if (depth > 8) return null;
            const args = r.args();
            return colorFunction(t.text, args, dark, depth + 1);
        },
        else => return null,
    }
}

fn systemColor(name: []const u8, dark: bool) ?Color {
    const map = .{
        .{ "canvas", 0xffffff, 0x1c1b22 },     .{ "canvastext", 0x000000, 0xf0f0f4 }, .{ "linktext", 0x0645ad, 0x8ab4f8 },
        .{ "buttonface", 0xefefef, 0x3a3944 }, .{ "buttontext", 0x000000, 0xf0f0f4 }, .{ "field", 0xffffff, 0x2b2a33 },
        .{ "fieldtext", 0x000000, 0xf0f0f4 },  .{ "graytext", 0x808080, 0x9a9aa4 },   .{ "highlight", 0xb4d5fe, 0x2a5a9a },
        .{ "highlighttext", 0x000000, 0xffffff }, .{ "visitedtext", 0x551a8b, 0xc58af9 }, .{ "buttonborder", 0x767676, 0x8f8f9d },
    };
    inline for (map) |m| if (std.ascii.eqlIgnoreCase(name, m[0])) return Color.hex(if (dark) m[2] else m[1]);
    return null;
}

const Component = struct {
    v: f64 = 0,
    unit: enum { number, percent, angle, none } = .number,
};

fn colorFunction(name: []const u8, args: []const Token, dark: bool, depth: usize) ?ColorValue {
    const eq = std.ascii.eqlIgnoreCase;
    if (eq(name, "light-dark")) {
        var r: Reader = .{ .toks = args };
        const light = r.untilComma() orelse return null;
        const night = r.untilComma() orelse return null;
        var pick: Reader = .{ .toks = if (dark) night else light };
        return parseColor(&pick, dark, depth);
    }
    if (eq(name, "color-mix")) return colorMix(args, dark, depth);

    // Up to three components and an alpha, separated by commas or by spaces and a slash.
    var r: Reader = .{ .toks = args };
    var space: []const u8 = "";
    if (eq(name, "color")) {
        const t = r.next() orelse return null;
        if (t.kind != .ident) return null;
        space = t.text;
    }
    var comps: [4]Component = undefined;
    var n: usize = 0;
    var commas: usize = 0;
    var alpha_slash = false;
    while (r.next()) |t| {
        if (n == 4) return null;
        if (t.kind == .comma) {
            if (n != commas + 1) return null;
            commas += 1;
            continue;
        }
        if (t.isDelim('/')) {
            if (n != 3 or commas > 0) return null;
            alpha_slash = true;
            continue;
        }
        if (commas > 0 and n != commas) return null;
        comps[n] = component(t, &r) orelse return null;
        n += 1;
    }
    if (n < 3 or (n == 4 and commas == 0 and !alpha_slash) or (alpha_slash and n != 4)) return null;
    if (commas > 0 and commas != n - 1) return null;
    var alpha: f64 = 1;
    if (n == 4) alpha = switch (comps[3].unit) {
        .percent => comps[3].v / 100,
        .angle => return null,
        else => comps[3].v,
    };
    const c = comps[0..3];
    if (eq(name, "rgb") or eq(name, "rgba")) {
        var out: [3]f64 = undefined;
        for (c, 0..) |x, i| {
            if (x.unit == .angle) return null;
            out[i] = if (x.unit == .percent) x.v / 100 else x.v / 255;
        }
        return rgba(out, alpha);
    }
    if (eq(name, "hsl") or eq(name, "hsla")) {
        if (c[0].unit == .percent or c[1].unit == .angle or c[2].unit == .angle) return null;
        return rgba(hslToRgb(c[0].v, c[1].v / 100, c[2].v / 100), alpha);
    }
    if (eq(name, "hwb")) {
        if (c[0].unit == .percent or commas > 0) return null;
        const w = @max(0, c[1].v / 100);
        const b = @max(0, c[2].v / 100);
        if (w + b >= 1) return rgba(@splat(w / (w + b)), alpha);
        var out = hslToRgb(c[0].v, 1, 0.5);
        for (&out) |*x| x.* = x.* * (1 - w - b) + w;
        return rgba(out, alpha);
    }
    if (commas > 0) return null;
    if (eq(name, "oklab") or eq(name, "oklch")) {
        const l = scaled(c[0], 1);
        const lch = eq(name, "oklch");
        const p = scaled(c[1], 0.4);
        const q = if (lch) c[2].v else scaled(c[2], 0.4);
        return rgba(oklabToRgb(l, if (lch) @max(0, p) * cosDeg(q) else p, if (lch) @max(0, p) * sinDeg(q) else q), alpha);
    }
    if (eq(name, "lab") or eq(name, "lch")) {
        const l = scaled(c[0], 100);
        const lch = eq(name, "lch");
        const p = scaled(c[1], if (lch) 150 else 125);
        const q = if (lch) c[2].v else scaled(c[2], 125);
        return rgba(labToRgb(l, if (lch) @max(0, p) * cosDeg(q) else p, if (lch) @max(0, p) * sinDeg(q) else q), alpha);
    }
    if (eq(name, "color")) {
        var v: [3]f64 = .{ scaled(c[0], 1), scaled(c[1], 1), scaled(c[2], 1) };
        if (eq(space, "srgb")) return rgba(v, alpha);
        if (eq(space, "srgb-linear")) {
            for (&v) |*x| x.* = linearToSrgb(x.*);
            return rgba(v, alpha);
        }
        if (eq(space, "display-p3")) {
            for (&v) |*x| x.* = srgbToLinear64(x.*);
            const m: [3]f64 = .{
                1.2249401763 * v[0] - 0.2249401763 * v[1],
                -0.0420569547 * v[0] + 1.0420569547 * v[1],
                -0.0196375546 * v[0] - 0.0786360656 * v[1] + 1.0982736202 * v[2],
            };
            return rgba(.{ linearToSrgb(m[0]), linearToSrgb(m[1]), linearToSrgb(m[2]) }, alpha);
        }
    }
    return null;
}

fn component(t: Token, r: *Reader) ?Component {
    switch (t.kind) {
        .number => return .{ .v = t.num },
        .percentage => return .{ .v = t.num, .unit = .percent },
        .dimension => {
            const k: f64 = if (std.ascii.eqlIgnoreCase(t.text, "deg")) 1 else if (std.ascii.eqlIgnoreCase(t.text, "turn")) 360 else if (std.ascii.eqlIgnoreCase(t.text, "rad")) 180.0 / std.math.pi else if (std.ascii.eqlIgnoreCase(t.text, "grad")) 0.9 else return null;
            return .{ .v = t.num * k, .unit = .angle };
        },
        .ident => return if (std.ascii.eqlIgnoreCase(t.text, "none")) .{ .unit = .none } else null,
        .function => {
            // calc() of plain numbers or percentages.
            if (!isMathFunction(t.text)) return null;
            var buf: [2048]u8 = undefined;
            var fba = std.heap.FixedBufferAllocator.init(&buf);
            const e = (parseMath(fba.allocator(), t.text, r.args(), 0) catch return null) orelse return null;
            const v = eval(e, .{});
            return switch (v) {
                .num => |x| .{ .v = x },
                .len => |l| if (l.pct != 0) .{ .v = l.pct * 100, .unit = .percent } else null,
            };
        },
        else => return null,
    }
}

fn scaled(c: Component, full: f64) f64 {
    return if (c.unit == .percent) c.v / 100 * full else c.v;
}

fn cosDeg(d: f64) f64 {
    return @cos(d * std.math.pi / 180);
}

fn sinDeg(d: f64) f64 {
    return @sin(d * std.math.pi / 180);
}

fn rgba(c: [3]f64, alpha: f64) ColorValue {
    return .{ .rgba = .{ .r = byte(c[0]), .g = byte(c[1]), .b = byte(c[2]), .a = byte(alpha) } };
}

fn byte(v: f64) u8 {
    if (std.math.isNan(v)) return 0;
    // Products such as 0.3333 · 255 · 3 fall a hair under a half; the nudge rounds them up as
    // exact arithmetic would.
    return @intFromFloat(@floor(std.math.clamp(v, 0, 1) * 255 + 0.5 + 1e-9));
}

fn hslToRgb(h_in: f64, s_in: f64, l: f64) [3]f64 {
    const h = @mod(h_in, 360);
    const s = @max(0, s_in);
    var out: [3]f64 = undefined;
    for (&out, [3]f64{ 0, 8, 4 }) |*o, n| {
        const k = @mod(n + h / 30, 12);
        const a = s * @min(l, 1 - l);
        o.* = l - a * @max(-1, @min(k - 3, @min(9 - k, 1)));
    }
    return out;
}

pub fn srgbToLinear(v: f32) f32 {
    return if (v <= 0.04045) v / 12.92 else std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
}

fn srgbToLinear64(v: f64) f64 {
    const a = @abs(v);
    const r = if (a <= 0.04045) a / 12.92 else std.math.pow(f64, (a + 0.055) / 1.055, 2.4);
    return std.math.copysign(r, v);
}

fn linearToSrgb(v: f64) f64 {
    const a = @abs(v);
    const r = if (a <= 0.0031308) a * 12.92 else 1.055 * std.math.pow(f64, a, 1.0 / 2.4) - 0.055;
    return std.math.copysign(r, v);
}

fn cube(x: f64) f64 {
    return x * x * x;
}

pub fn oklabToRgb(l: f64, a: f64, b: f64) [3]f64 {
    const x = cube(l + 0.3963377774 * a + 0.2158037573 * b);
    const y = cube(l - 0.1055613458 * a - 0.0638541728 * b);
    const z = cube(l - 0.0894841775 * a - 1.2914855480 * b);
    return .{
        linearToSrgb(4.0767416621 * x - 3.3077115913 * y + 0.2309699292 * z),
        linearToSrgb(-1.2684380046 * x + 2.6097574011 * y - 0.3413193965 * z),
        linearToSrgb(-0.0041960863 * x - 0.7034186147 * y + 1.7076147010 * z),
    };
}

pub fn rgbToOklab(c: Color) [3]f64 {
    const r = srgbToLinear64(@as(f64, @floatFromInt(c.r)) / 255);
    const g = srgbToLinear64(@as(f64, @floatFromInt(c.g)) / 255);
    const b = srgbToLinear64(@as(f64, @floatFromInt(c.b)) / 255);
    const x = std.math.cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b);
    const y = std.math.cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b);
    const z = std.math.cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b);
    return .{
        0.2104542553 * x + 0.7936177850 * y - 0.0040720468 * z,
        1.9779984951 * x - 2.4285922050 * y + 0.4505937099 * z,
        0.0259040371 * x + 0.7827717662 * y - 0.8086757660 * z,
    };
}

fn labToRgb(l: f64, a: f64, b: f64) [3]f64 {
    const kappa = 24389.0 / 27.0;
    const eps = 216.0 / 24389.0;
    const fy = (l + 16) / 116;
    const fx = a / 500 + fy;
    const fz = fy - b / 200;
    const x = (if (cube(fx) > eps) cube(fx) else (116 * fx - 16) / kappa) * 0.9642956764;
    const y = if (l > kappa * eps) cube(fy) else l / kappa;
    const z = (if (cube(fz) > eps) cube(fz) else (116 * fz - 16) / kappa) * 0.8251046025;
    // D50 XYZ straight to linear sRGB (Bradford adaptation folded in).
    return .{
        linearToSrgb(3.1341358529 * x - 1.6173863321 * y - 0.4906619460 * z),
        linearToSrgb(-0.9787954765 * x + 1.9162543774 * y + 0.0334427340 * z),
        linearToSrgb(0.0719553925 * x - 0.2289767821 * y + 1.4053860351 * z),
    };
}

/// color-mix(): in sRGB when asked, otherwise in Oklab whatever the named space.
fn colorMix(args: []const Token, dark: bool, depth: usize) ?ColorValue {
    var r: Reader = .{ .toks = args };
    const how = r.untilComma() orelse return null;
    var in_srgb = false;
    for (how) |t| if (t.isIdent("srgb")) {
        in_srgb = true;
    };
    var colors: [2]Color = undefined;
    var weights: [2]?f64 = .{ null, null };
    for (0..2) |i| {
        var p: Reader = .{ .toks = r.untilComma() orelse return null };
        if (p.peek()) |t| if (t.kind == .percentage) {
            weights[i] = t.num / 100;
            p.i += 1;
        };
        switch (parseColor(&p, dark, depth) orelse return null) {
            .rgba => |c| colors[i] = c,
            .current => return .current,
        }
        if (p.peek()) |t| if (t.kind == .percentage) {
            weights[i] = t.num / 100;
        };
    }
    const w0 = weights[0] orelse (if (weights[1]) |w| 1 - w else 0.5);
    const w1 = weights[1] orelse 1 - w0;
    const total = w0 + w1;
    if (total <= 0) return null;
    const k = w0 / total;
    const a0 = @as(f64, @floatFromInt(colors[0].a)) / 255;
    const a1 = @as(f64, @floatFromInt(colors[1].a)) / 255;
    const alpha = a0 * k + a1 * (1 - k);
    if (alpha <= 0) return .{ .rgba = Color.transparent };
    var p0: [3]f64 = undefined;
    var p1: [3]f64 = undefined;
    if (in_srgb) {
        p0 = .{ @floatFromInt(colors[0].r), @floatFromInt(colors[0].g), @floatFromInt(colors[0].b) };
        p1 = .{ @floatFromInt(colors[1].r), @floatFromInt(colors[1].g), @floatFromInt(colors[1].b) };
    } else {
        p0 = rgbToOklab(colors[0]);
        p1 = rgbToOklab(colors[1]);
    }
    var out: [3]f64 = undefined;
    for (&out, p0, p1) |*o, x, y| o.* = (x * a0 * k + y * a1 * (1 - k)) / alpha;
    const mixed: [3]f64 = if (in_srgb) .{ out[0] / 255, out[1] / 255, out[2] / 255 } else oklabToRgb(out[0], out[1], out[2]);
    return rgba(mixed, alpha * @min(1, total));
}

// ---- tests -------------------------------------------------------------------------------------------

const testing = std.testing;

fn runColorFile(comptime name: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const json = try std.Io.Dir.cwd().readFileAlloc(testing.io, "testdata/css-parsing-tests/" ++ name, a, .limited(1 << 20));
    const root = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    const items = root.array.items;
    var failed: usize = 0;
    var i: usize = 0;
    while (i < items.len) : (i += 2) {
        const toks = try tk.tokenize(a, items[i].string);
        var r: Reader = .{ .toks = toks };
        var got: ?ColorValue = parseColor(&r, false, 0);
        if (!r.done()) got = null;
        const want = items[i + 1];
        const ok = if (want == .null) got == null else if (got) |g| switch (g) {
            .current => std.mem.eql(u8, want.string, "currentcolor"),
            .rgba => |c| blk: {
                var wr: Reader = .{ .toks = try tk.tokenize(a, want.string) };
                const w = (parseColor(&wr, false, 0) orelse return error.BadExpectation).rgba;
                break :blk near(c.r, w.r) and near(c.g, w.g) and near(c.b, w.b) and near(c.a, w.a);
            },
        } else false;
        if (!ok) {
            failed += 1;
            if (failed < 10) std.debug.print("{s}: {s} want {s} got {?}\n", .{ name, items[i].string, try std.json.Stringify.valueAlloc(a, want, .{}), got });
        }
    }
    std.debug.print("css-parsing-tests {s}: {d} run, {d} failed\n", .{ name, items.len / 2, failed });
    try testing.expectEqual(@as(usize, 0), failed);
}

fn near(a: u8, b: u8) bool {
    return @max(a, b) - @min(a, b) <= 1;
}

test "css-parsing-tests colours: names" {
    try runColorFile("color_keywords_3.json");
}
test "css-parsing-tests colours: hexadecimal" {
    try runColorFile("color_hexadecimal_4.json");
}
test "css-parsing-tests colours: hsl" {
    try runColorFile("color_hsl_4.json");
}

test "colour spaces against the examples in CSS Color 4" {
    // Sample values from the specification's own swatches: lab(46.2775% -47.5621 48.5837),
    // lch(52.2345% 72.2 56.2), oklab(59.686% 0.1009 0.1192), oklch(59.686% 0.15619 49.77).
    const cases = .{
        .{ "lab(46.2775% -47.5621 48.5837)", Color.hex(0x008000) },
        .{ "oklab(40.101% 0.1147 0.0453)", Color.hex(0x7d2329) },
        .{ "oklch(40.101% 0.12332 21.555)", Color.hex(0x7d2329) },
        .{ "rgb(100% 0% 0% / 50%)", Color{ .r = 255, .a = 128 } },
        .{ "color(srgb 0 0.5 1)", Color.hex(0x0080ff) },
    };
    inline for (cases) |c| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        var r: Reader = .{ .toks = try tk.tokenize(arena_state.allocator(), c[0]) };
        const got = (parseColor(&r, false, 0) orelse return error.Unparsed).rgba;
        const ok = near(got.r, c[1].r) and near(got.g, c[1].g) and near(got.b, c[1].b) and near(got.a, c[1].a);
        if (!ok) {
            std.debug.print("{s}: got {any}\n", .{ c[0], got });
            return error.WrongColor;
        }
    }
}

test "calc, min, max and clamp" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const ctx: LengthContext = .{ .em = 20, .rem = 10, .vw = 1000, .vh = 500 };
    const cases = .{
        .{ "calc(100% - 2em)", 300.0, 260.0 },
        .{ "calc((1px + 2px) * 3)", 0.0, 9.0 },
        .{ "calc(2 * (3rem + 10%) / 4)", 200.0, 25.0 },
        .{ "min(100%, 60px)", 300.0, 60.0 },
        .{ "min(100%, 60px)", 30.0, 30.0 },
        .{ "clamp(1rem, 2vw, 3rem)", 0.0, 20.0 },
        .{ "clamp(50px, 10%, 80px)", 200.0, 50.0 },
        .{ "calc(100% - min(10px, 5px))", 100.0, 95.0 },
        .{ "max(10px, 5vh)", 0.0, 25.0 },
        .{ "calc(infinity * 1px)", 0.0, 1.6e7 },
        .{ "calc(0px * infinity)", 0.0, 0.0 },
    };
    inline for (cases) |c| {
        const toks = try tk.tokenize(a, c[0]);
        var r: Reader = .{ .toks = toks };
        const f = r.next().?;
        const e = (try parseMath(a, f.text, r.args(), 0)).?;
        try testing.expectApproxEqAbs(@as(f32, c[2]), evalLength(e, ctx).resolve(c[1]), 0.01);
    }
    for ([_][]const u8{ "calc(1px +)", "calc()", "calc(1px 2px)", "min()", "clamp(1px, 2px)" }) |s| {
        const toks = try tk.tokenize(a, s);
        var r: Reader = .{ .toks = toks };
        const f = r.next().?;
        try testing.expect(try parseMath(a, f.text, r.args(), 0) == null);
    }
}
