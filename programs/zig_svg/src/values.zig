//! What attributes and properties hold: numbers, lengths, colours, paints, transforms, path data.
//! Each reader takes text and gives null, or stops, where the text is not what it should be.

const std = @import("std");
const Allocator = std.mem.Allocator;
const geom = @import("geom.zig");
const Path = @import("path.zig").Path;
const named = @import("colors.zig").named;
const Matrix = geom.Matrix;
const Point = geom.Point;

/// No coordinate goes past this, so that products stay finite.
pub const huge = 1e15;

fn isSpace(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\n', '\r', '\x0c' => true,
        else => false,
    };
}

pub fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\n\r\x0c");
}

pub const Scanner = struct {
    s: []const u8,
    i: usize = 0,

    pub fn space(n: *Scanner) void {
        while (n.i < n.s.len and isSpace(n.s[n.i])) n.i += 1;
    }

    /// Spaces and at most one comma. Whether there was a comma.
    pub fn separator(n: *Scanner) bool {
        n.space();
        if (n.i >= n.s.len or n.s[n.i] != ',') return false;
        n.i += 1;
        n.space();
        return true;
    }

    pub fn done(n: *Scanner) bool {
        n.space();
        return n.i >= n.s.len;
    }

    pub fn peek(n: *const Scanner) u8 {
        return if (n.i < n.s.len) n.s[n.i] else 0;
    }

    pub fn take(n: *Scanner, c: u8) bool {
        if (n.peek() != c or n.i >= n.s.len) return false;
        n.i += 1;
        return true;
    }

    /// A number where the scanner stands, which moves only if there is one.
    pub fn number(n: *Scanner) ?f64 {
        const s = n.s;
        var i = n.i;
        const from = i;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
        const negative = i > from and s[from] == '-';
        var mantissa: u64 = 0;
        var digits: usize = 0;
        var exponent: i64 = 0;
        var any = false;
        var exact = true;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
            any = true;
            if (digits < 18) mantissa = mantissa * 10 + (s[i] - '0') else {
                exponent += 1;
                exact = false;
            }
            if (mantissa > 0) digits += 1;
        }
        if (i + 1 < s.len and s[i] == '.' and std.ascii.isDigit(s[i + 1])) {
            i += 1;
            while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
                any = true;
                if (digits >= 18) {
                    exact = false;
                    continue;
                }
                mantissa = mantissa * 10 + (s[i] - '0');
                exponent -= 1;
                if (mantissa > 0) digits += 1;
            }
        }
        if (!any) return null;
        // An `e` counts only with digits after it: "1em" is a length.
        if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
            var k = i + 1;
            if (k < s.len and (s[k] == '+' or s[k] == '-')) k += 1;
            if (k < s.len and std.ascii.isDigit(s[k])) {
                const minus = s[k - 1] == '-';
                var e: i64 = 0;
                while (k < s.len and std.ascii.isDigit(s[k])) : (k += 1) e = @min(e * 10 + (s[k] - '0'), 100_000);
                exponent += if (minus) -e else e;
                i = k;
            }
        }
        n.i = i;
        var v: f64 = @floatFromInt(mantissa);
        if (mantissa != 0) {
            // Exact for up to 15 digits and powers up to 22; a unit in the last place otherwise.
            if (exponent < 0) {
                v = if (exponent < -330) 0 else if (exponent < -300) v / std.math.pow(f64, 10, 300) / power(-exponent - 300) else v / power(-exponent);
            } else v = if (exponent > 40) huge else v * power(exponent);
        }
        v = @min(v, huge);
        return if (negative) -v else v;
    }

    fn power(e: i64) f64 {
        const table = [_]f64{ 1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22 };
        return if (e < table.len) table[@intCast(e)] else std.math.pow(f64, 10, @floatFromInt(e));
    }

    pub fn word(n: *Scanner) []const u8 {
        const from = n.i;
        while (n.i < n.s.len and (std.ascii.isAlphanumeric(n.s[n.i]) or n.s[n.i] == '-' or n.s[n.i] == '_')) n.i += 1;
        return n.s[from..n.i];
    }

    pub fn length(n: *Scanner) ?Length {
        const v = n.number() orelse return null;
        if (n.take('%')) return .{ .v = v, .unit = .percent };
        const at = n.i;
        const u = n.word();
        if (u.len == 0) return .{ .v = v };
        const units = std.StaticStringMapWithEql(Length.Unit, std.static_string_map.eqlAsciiIgnoreCase).initComptime(.{
            .{ "px", .none }, .{ "em", .em }, .{ "ex", .ex }, .{ "in", .in }, .{ "cm", .cm }, .{ "mm", .mm }, .{ "pt", .pt }, .{ "pc", .pc }, .{ "q", .q }, .{ "rem", .rem },
        });
        if (units.get(u)) |unit| return .{ .v = v, .unit = unit };
        n.i = at;
        return null;
    }
};

pub const Length = struct {
    v: f64,
    unit: Unit = .none,

    pub const Unit = enum { none, percent, em, ex, rem, in, cm, mm, q, pt, pc };

    /// In user units; `percent` is what 100 % stands for.
    pub fn resolve(l: Length, percent: f64, font_size: f64) f64 {
        const r = switch (l.unit) {
            .none => l.v,
            .percent => l.v * percent / 100,
            .em => l.v * font_size,
            .ex => l.v * font_size / 2,
            .rem => l.v * 16,
            .in => l.v * 96,
            .cm => l.v * 96 / 2.54,
            .mm => l.v * 96 / 25.4,
            .q => l.v * 96 / 101.6,
            .pt => l.v * 96 / 72.0,
            .pc => l.v * 16,
        };
        return std.math.clamp(r, -huge, huge);
    }
};

pub fn length(s: []const u8) ?Length {
    var n: Scanner = .{ .s = trim(s) };
    const l = n.length() orelse return null;
    return if (n.done()) l else null;
}

pub fn number(s: []const u8) ?f64 {
    var n: Scanner = .{ .s = trim(s) };
    const v = n.number() orelse return null;
    return if (n.done()) v else null;
}

/// A number or a percentage, from 0 to 1.
pub fn opacity(s: []const u8) ?f64 {
    const l = length(s) orelse return null;
    return switch (l.unit) {
        .none => std.math.clamp(l.v, 0, 1),
        .percent => std.math.clamp(l.v / 100, 0, 1),
        else => null,
    };
}

pub fn angle(s: []const u8) ?f64 {
    var n: Scanner = .{ .s = trim(s) };
    const v = degrees(&n) orelse return null;
    return if (n.done()) v else null;
}

fn degrees(n: *Scanner) ?f64 {
    const v = n.number() orelse return null;
    const at = n.i;
    const u = n.word();
    if (u.len == 0 or eq(u, "deg")) return v;
    if (eq(u, "grad")) return v * 0.9;
    if (eq(u, "rad")) return v * (180.0 / std.math.pi);
    if (eq(u, "turn")) return v * 360;
    n.i = at;
    return null;
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

// ---- colours ------------------------------------------------------------------------------------

pub const Color = struct {
    r: u8 = 0,
    g: u8 = 0,
    b: u8 = 0,
    /// 0 to 1.
    a: f64 = 1,

    pub const black: Color = .{};
    pub const white: Color = .{ .r = 255, .g = 255, .b = 255 };
};

pub fn color(s: []const u8) ?Color {
    var n: Scanner = .{ .s = trim(s) };
    const c = scanColor(&n) orelse return null;
    return if (n.done()) c else null;
}

pub fn scanColor(n: *Scanner) ?Color {
    if (n.take('#')) return hex(n);
    const w = n.word();
    if (!n.take('(')) {
        if (eq(w, "transparent")) return .{ .a = 0 };
        const v = named.get(w) orelse return null;
        return .{ .r = @truncate(v >> 16), .g = @truncate(v >> 8), .b = @truncate(v) };
    }
    const hsl = eq(w, "hsl") or eq(w, "hsla");
    if (!hsl and !eq(w, "rgb") and !eq(w, "rgba")) return null;
    var v: [4]f64 = .{ 0, 0, 0, 1 };
    var percent: [4]bool = @splat(false);
    var count: usize = 0;
    while (true) {
        n.space();
        if (n.take(')')) break;
        if (count > 0) {
            if (!n.separator()) _ = n.take('/');
            n.space();
        }
        if (count == 4) return null;
        if (hsl and count == 0) {
            v[0] = degrees(n) orelse return null;
        } else {
            v[count] = n.number() orelse return null;
            percent[count] = n.take('%');
        }
        count += 1;
    }
    if (count < 3) return null;
    const a = std.math.clamp(if (percent[3]) v[3] / 100 else v[3], 0, 1);
    if (hsl) {
        const h = @mod(v[0], 360) / 60;
        const sat = std.math.clamp(v[1] / 100, 0, 1);
        const light = std.math.clamp(v[2] / 100, 0, 1);
        const t2 = if (light <= 0.5) light * (sat + 1) else light + sat - light * sat;
        const t1 = light * 2 - t2;
        return .{ .r = byte(hue(t1, t2, h + 2) * 255), .g = byte(hue(t1, t2, h) * 255), .b = byte(hue(t1, t2, h - 2) * 255), .a = a };
    }
    for (v[0..3], percent[0..3]) |*x, p| if (p) {
        x.* *= 2.55;
    };
    return .{ .r = byte(v[0]), .g = byte(v[1]), .b = byte(v[2]), .a = a };
}

fn hue(t1: f64, t2: f64, h_in: f64) f64 {
    const h = if (h_in < 0) h_in + 6 else if (h_in >= 6) h_in - 6 else h_in;
    if (h < 1) return (t2 - t1) * h + t1;
    if (h < 3) return t2;
    if (h < 4) return (t2 - t1) * (4 - h) + t1;
    return t1;
}

pub fn byte(v: f64) u8 {
    return @intFromFloat(std.math.clamp(@round(v), 0, 255));
}

fn hex(n: *Scanner) ?Color {
    const from = n.i;
    var v: u32 = 0;
    while (n.i < n.s.len and n.i - from < 9) : (n.i += 1) {
        v = (v << 4) | (std.fmt.charToDigit(n.s[n.i], 16) catch break);
    }
    const d = struct {
        fn f(x: u32, shift: u5) u8 {
            return @as(u8, @truncate((x >> shift) & 15)) * 17;
        }
    }.f;
    return switch (n.i - from) {
        3 => .{ .r = d(v, 8), .g = d(v, 4), .b = d(v, 0) },
        4 => .{ .r = d(v, 12), .g = d(v, 8), .b = d(v, 4), .a = @as(f64, @floatFromInt(d(v, 0))) / 255 },
        6 => .{ .r = @truncate(v >> 16), .g = @truncate(v >> 8), .b = @truncate(v) },
        8 => .{ .r = @truncate(v >> 24), .g = @truncate(v >> 16), .b = @truncate(v >> 8), .a = @as(f64, @floatFromInt(v & 255)) / 255 },
        else => null,
    };
}

pub const Paint = union(enum) {
    none,
    current,
    context_fill,
    context_stroke,
    color: Color,
    /// An element by its id, and what to do without it.
    server: struct { id: []const u8, fallback: Fallback },

    pub const Fallback = union(enum) { missing, none, current, color: Color };
};

pub fn paint(text: []const u8) ?Paint {
    const s = trim(text);
    if (eq(s, "none")) return .none;
    if (eq(s, "currentColor")) return .current;
    if (eq(s, "context-fill")) return .context_fill;
    if (eq(s, "context-stroke")) return .context_stroke;
    if (std.ascii.startsWithIgnoreCase(s, "url(")) {
        const end = std.mem.indexOfScalar(u8, s, ')') orelse return null;
        const id = url(s[0 .. end + 1]) orelse return null;
        const rest = trim(s[end + 1 ..]);
        const fallback: Paint.Fallback = if (rest.len == 0) .missing else if (eq(rest, "none")) .none else if (eq(rest, "currentColor")) .current else if (firstColor(rest)) |c| .{ .color = c } else .missing;
        return .{ .server = .{ .id = id, .fallback = fallback } };
    }
    return if (firstColor(s)) |c| .{ .color = c } else null;
}

/// SVG 1.1 lets an ICC colour follow; it is passed over.
fn firstColor(s: []const u8) ?Color {
    var n: Scanner = .{ .s = s };
    const c = scanColor(&n) orelse return null;
    n.space();
    if (n.i < s.len and !std.ascii.startsWithIgnoreCase(s[n.i..], "icc-color(")) return null;
    return c;
}

/// The id in `url(#id)`, with or without quotes.
pub fn url(text: []const u8) ?[]const u8 {
    const s = trim(text);
    if (s.len < 5 or !std.ascii.startsWithIgnoreCase(s, "url(") or s[s.len - 1] != ')') return null;
    var inner = trim(s[4 .. s.len - 1]);
    if (inner.len >= 2 and (inner[0] == '"' or inner[0] == '\'') and inner[inner.len - 1] == inner[0]) inner = trim(inner[1 .. inner.len - 1]);
    return fragment(inner);
}

/// The id in `#id`.
pub fn fragment(text: []const u8) ?[]const u8 {
    const s = trim(text);
    return if (s.len > 1 and s[0] == '#') s[1..] else null;
}

// ---- transforms ---------------------------------------------------------------------------------

/// A list of transform functions, or `none`. Null if any part is wrong.
pub fn transform(text: []const u8) ?Matrix {
    if (eq(trim(text), "none")) return .identity;
    var n: Scanner = .{ .s = text };
    var m: Matrix = .identity;
    while (!n.done()) {
        const name = n.word();
        n.space();
        if (!n.take('(')) return null;
        var v: [6]f64 = undefined;
        var count: usize = 0;
        while (true) {
            n.space();
            if (n.take(')')) break;
            if (count > 0) _ = n.separator();
            if (count == 6) return null;
            v[count] = argument(&n) orelse return null;
            count += 1;
        }
        const next: Matrix = if (eq(name, "matrix") and count == 6)
            .{ .a = v[0], .b = v[1], .c = v[2], .d = v[3], .e = v[4], .f = v[5] }
        else if (eq(name, "translate") and (count == 1 or count == 2))
            .translate(v[0], if (count == 2) v[1] else 0)
        else if (eq(name, "scale") and (count == 1 or count == 2))
            .scale(v[0], if (count == 2) v[1] else v[0])
        else if (eq(name, "rotate") and count == 1)
            .rotate(v[0])
        else if (eq(name, "rotate") and count == 3)
            Matrix.translate(v[1], v[2]).mul(.rotate(v[0])).mul(.translate(-v[1], -v[2]))
        else if (eq(name, "skewX") and count == 1)
            .{ .c = @tan(v[0] * (std.math.pi / 180.0)) }
        else if (eq(name, "skewY") and count == 1)
            .{ .b = @tan(v[0] * (std.math.pi / 180.0)) }
        else
            return null;
        m = m.mul(next);
        _ = n.separator();
    }
    return m;
}

/// A number, or in CSS a length in pixels or an angle.
fn argument(n: *Scanner) ?f64 {
    const at = n.i;
    if (n.length()) |l| {
        return if (l.unit == .percent) null else l.resolve(0, 16);
    }
    n.i = at;
    return degrees(n);
}

pub const Aspect = struct {
    /// Null for `none`: stretch.
    x: ?f64 = 0.5,
    y: f64 = 0.5,
    slice: bool = false,

    /// Takes the view box to a viewport of `w` by `h`.
    pub fn fit(a: Aspect, view: geom.Box, w: f64, h: f64) Matrix {
        const sx = w / view.width();
        const sy = h / view.height();
        const ax = a.x orelse return Matrix.scale(sx, sy).mul(.translate(-view.x0, -view.y0));
        const s = if (a.slice) @max(sx, sy) else @min(sx, sy);
        const m: Matrix = .translate((w - view.width() * s) * ax, (h - view.height() * s) * a.y);
        return m.mul(.scale(s, s)).mul(.translate(-view.x0, -view.y0));
    }
};

pub fn aspect(s: []const u8) ?Aspect {
    var words = std.mem.tokenizeAny(u8, s, " \t\n\r\x0c");
    var w = words.next() orelse return null;
    if (std.mem.eql(u8, w, "defer")) w = words.next() orelse return null;
    var a: Aspect = .{};
    if (std.mem.eql(u8, w, "none")) {
        a.x = null;
    } else {
        if (w.len != 8 or w[0] != 'x' or w[4] != 'Y') return null;
        const place = std.StaticStringMap(f64).initComptime(.{ .{ "Min", 0 }, .{ "Mid", 0.5 }, .{ "Max", 1 } });
        a.x = place.get(w[1..4]) orelse return null;
        a.y = place.get(w[5..8]) orelse return null;
    }
    if (words.next()) |m| {
        if (std.mem.eql(u8, m, "slice")) a.slice = true else if (!std.mem.eql(u8, m, "meet")) return null;
    }
    return if (words.next() == null) a else null;
}

/// Null unless it has an area.
pub fn viewBox(s: []const u8) ?geom.Box {
    var n: Scanner = .{ .s = s };
    var v: [4]f64 = undefined;
    for (&v) |*x| {
        n.space();
        x.* = n.number() orelse return null;
        _ = n.separator();
    }
    if (!n.done()) return null;
    const b: geom.Box = .xywh(v[0], v[1], v[2], v[3]);
    return if (v[2] > 0 and v[3] > 0 and b.solid()) b else null;
}

// ---- outlines -----------------------------------------------------------------------------------

/// The points of a polygon. A coordinate without a partner is dropped.
pub fn points(gpa: Allocator, s: []const u8, p: *Path) !void {
    var n: Scanner = .{ .s = s };
    while (true) {
        n.space();
        const x = n.number() orelse return;
        _ = n.separator();
        const y = n.number() orelse return;
        _ = n.separator();
        const to: Point = .{ .x = x, .y = y };
        if (p.verbs.items.len == 0) try p.move(gpa, to) else try p.line(gpa, to);
    }
}

/// Path data. It is followed up to the first mistake, as SVG asks.
pub fn pathData(gpa: Allocator, s: []const u8, p: *Path) !void {
    var n: Scanner = .{ .s = s };
    var command: u8 = 0;
    var control: Point = undefined;
    var previous: u8 = 0;
    while (!n.done()) {
        const c = n.s[n.i];
        if (std.ascii.isAlphabetic(c)) {
            if (std.mem.indexOfScalar(u8, "MmLlHhVvCcSsQqTtAaZz", c) == null) return;
            if (command == 0 and c != 'M' and c != 'm') return;
            command = c;
            n.i += 1;
        } else switch (command) {
            0, 'z', 'Z' => return,
            // More pairs after a move are lines.
            'M' => command = 'L',
            'm' => command = 'l',
            else => {},
        }
        const relative = std.ascii.isLower(command);
        const o: Point = if (relative) p.at else .{ .x = 0, .y = 0 };
        const kind = std.ascii.toLower(command);
        const at = p.at;
        switch (kind) {
            'z' => try p.close(gpa),
            'm' => try p.move(gpa, pair(&n, o) orelse return),
            'l' => try p.line(gpa, pair(&n, o) orelse return),
            'h' => {
                n.space();
                const x = n.number() orelse return;
                try p.line(gpa, .{ .x = o.x + x, .y = at.y });
            },
            'v' => {
                n.space();
                const y = n.number() orelse return;
                try p.line(gpa, .{ .x = at.x, .y = o.y + y });
            },
            'c', 's' => {
                const c1 = if (kind == 'c') pair(&n, o) orelse return else if (previous == 'c' or previous == 's') at.mul(2).sub(control) else at;
                _ = n.separator();
                const c2 = pair(&n, o) orelse return;
                _ = n.separator();
                const to = pair(&n, o) orelse return;
                try p.cubic(gpa, c1, c2, to);
                control = c2;
            },
            'q', 't' => {
                const k = if (kind == 'q') pair(&n, o) orelse return else if (previous == 'q' or previous == 't') at.mul(2).sub(control) else at;
                _ = n.separator();
                const to = pair(&n, o) orelse return;
                try p.quad(gpa, k, to);
                control = k;
            },
            'a' => {
                const r = pair(&n, .{ .x = 0, .y = 0 }) orelse return;
                _ = n.separator();
                const turn = n.number() orelse return;
                _ = n.separator();
                const large = flag(&n) orelse return;
                _ = n.separator();
                const sweep = flag(&n) orelse return;
                _ = n.separator();
                const to = pair(&n, o) orelse return;
                try p.arc(gpa, r.x, r.y, turn, large, sweep, to);
            },
            else => unreachable,
        }
        previous = kind;
        if (kind != 'z') _ = n.separator();
    }
}

fn pair(n: *Scanner, o: Point) ?Point {
    n.space();
    const x = n.number() orelse return null;
    _ = n.separator();
    const y = n.number() orelse return null;
    // Relative steps add up; the sum stays in range too.
    return .{ .x = std.math.clamp(o.x + x, -huge, huge), .y = std.math.clamp(o.y + y, -huge, huge) };
}

/// One digit, which may run into the next number.
fn flag(n: *Scanner) ?bool {
    if (n.take('0')) return false;
    if (n.take('1')) return true;
    return null;
}
