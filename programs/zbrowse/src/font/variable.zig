//! Fixing a variable font at one weight (OpenType `fvar`, `avar` and `gvar`): every glyph's
//! points and advance are moved to where the design puts them, and the result is an ordinary
//! font. Other axes, such as optical size, stay at their defaults.

const std = @import("std");
const Allocator = std.mem.Allocator;
const webfont = @import("webfont.zig");
const Reader = webfont.Reader;
const Tables = webfont.Tables;
const Out = webfont.Out;
const Point = webfont.Point;
const Error = webfont.Error;

pub const limits = struct {
    pub const max_axes = 16;
    pub const max_glyphs = 20_000;
};

const Axis = struct { tag: [4]u8, min: f32, default: f32, max: f32 };

fn axesOf(fvar: []const u8, out: *[limits.max_axes]Axis) Error![]Axis {
    var r: Reader = .{ .d = fvar, .i = 4 };
    const at = try r.u16_();
    _ = try r.u16_();
    const n = try r.u16_();
    const size = try r.u16_();
    if (n > limits.max_axes) return error.Unsupported;
    if (size < 20) return error.BadFont;
    for (out[0..n], 0..) |*x, i| {
        r.i = at + i * @as(usize, size);
        if (r.i > fvar.len) return error.BadFont;
        x.tag = (try r.bytes(4))[0..4].*;
        x.min = fixed(try r.u32_());
        x.default = fixed(try r.u32_());
        x.max = fixed(try r.u32_());
        if (!(x.min <= x.default and x.default <= x.max)) return error.BadFont;
    }
    return out[0..n];
}

fn fixed(v: u32) f32 {
    return @as(f32, @floatFromInt(@as(i32, @bitCast(v)))) / 65536;
}

fn f2dot14(v: i16) f32 {
    return @as(f32, @floatFromInt(v)) / 16384;
}

pub fn weightRange(fvar: []const u8) Error!?[2]f32 {
    var buf: [limits.max_axes]Axis = undefined;
    for (try axesOf(fvar, &buf)) |x| if (std.mem.eql(u8, &x.tag, "wght")) return .{ x.min, x.max };
    return null;
}

/// Where `weight` lies on the weight axis, from -1 to 1, after the font's own correction.
fn position(t: *const Tables, axes: []const Axis, index: usize, weight: f32) Error!f32 {
    const x = axes[index];
    const w = std.math.clamp(weight, x.min, x.max);
    var v: f32 = if (w < x.default) -(x.default - w) / (x.default - x.min) else if (w > x.default) (w - x.default) / (x.max - x.default) else 0;
    v = @round(v * 16384) / 16384;
    const avar = t.get("avar") orelse return v;
    var r: Reader = .{ .d = avar, .i = 6 };
    if (try r.u16_() != axes.len) return v;
    for (0..axes.len) |i| {
        const n = try r.u16_();
        const map = try r.bytes(@as(usize, n) * 4);
        if (i != index) continue;
        var m: Reader = .{ .d = map };
        var from: [2]f32 = .{ -1, -1 };
        for (0..n) |k| {
            const to: [2]f32 = .{ f2dot14(try m.i16_()), f2dot14(try m.i16_()) };
            if (v <= to[0]) {
                if (k == 0 or to[0] <= from[0]) return to[1];
                return from[1] + (to[1] - from[1]) * (v - from[0]) / (to[0] - from[0]);
            }
            from = to;
        }
        return v;
    }
    return v;
}

const Glyph = struct {
    ends: []const u16 = &.{},
    points: []Point = &.{},
    /// A composite's bytes after the box, and where each part's offsets are.
    composite: []u8 = &.{},
    parts: []Part = &.{},
    box: [4]i16 = .{ 0, 0, 0, 0 },

    const Part = struct { at: usize, words: bool, offsets: bool };
};

/// Replace `glyf`, `loca` and `hmtx` with those of the font at `weight`.
pub fn fix(a: Allocator, t: *Tables, weight: f32) Error!void {
    var buf: [limits.max_axes]Axis = undefined;
    const axes = try axesOf(t.get("fvar").?, &buf);
    var where: [limits.max_axes]f32 = @splat(0);
    for (axes, 0..) |x, i| if (std.mem.eql(u8, &x.tag, "wght")) {
        // Places are in steps of 1/16384, after the correction as before it.
        where[i] = @round(try position(t, axes, i, weight) * 16384) / 16384;
    };
    const still = for (where) |w| {
        if (w != 0) break false;
    } else true;
    if (still) return;

    const head = t.get("head") orelse return error.BadFont;
    const maxp = t.get("maxp") orelse return error.BadFont;
    const hhea = t.get("hhea") orelse return error.BadFont;
    const hmtx = t.get("hmtx") orelse return error.BadFont;
    const loca = t.get("loca") orelse return error.BadFont;
    const glyf = t.get("glyf") orelse return error.BadFont;
    if (head.len < 54 or maxp.len < 6 or hhea.len < 36) return error.BadFont;
    const count = std.mem.readInt(u16, maxp[4..6], .big);
    const long_loca = std.mem.readInt(i16, head[50..52], .big) != 0;
    const long_metrics = std.mem.readInt(u16, hhea[34..36], .big);
    if (count > limits.max_glyphs or long_metrics == 0 or long_metrics > count) return error.Unsupported;
    if (loca.len < (@as(usize, count) + 1) * @as(usize, if (long_loca) 4 else 2)) return error.BadFont;
    const v = try Variations.init(t.get("gvar").?, axes.len, count);

    var new_glyf: Out = .{ .a = a };
    var new_loca: Out = .{ .a = a };
    var new_hmtx: Out = .{ .a = a };
    var scratch_state = std.heap.ArenaAllocator.init(a);
    defer scratch_state.deinit();
    for (0..count) |g| {
        _ = scratch_state.reset(.retain_capacity);
        const s = scratch_state.allocator();
        try new_loca.int(u32, @intCast(new_glyf.list.items.len));
        const from = locaAt(loca, long_loca, g);
        const to = locaAt(loca, long_loca, g + 1);
        if (from > to or to > glyf.len) return error.BadFont;
        var glyph = try readGlyph(s, glyf[from..to]);
        const m = @min(g, long_metrics - 1);
        var advance: f32 = @floatFromInt(std.mem.readInt(u16, (try slice(hmtx, m * 4, 2))[0..2], .big));
        const parts = if (glyph.parts.len > 0) glyph.parts.len else glyph.points.len;
        const moves = try v.moves(s, g, where[0..axes.len], parts + 4, &glyph);
        var left: i32 = 0;
        if (glyph.parts.len > 0) {
            left = glyph.box[0];
            try new_glyf.int(i16, -1);
            for (glyph.box) |b| try new_glyf.int(i16, b);
            for (glyph.parts, moves[0..parts], 0..) |p, d, k| {
                const end = if (k + 1 < parts) glyph.parts[k + 1].at - 4 else glyph.composite.len;
                const c = glyph.composite[p.at - 4 .. end];
                if (!p.offsets) {
                    try new_glyf.bytes(c);
                    continue;
                }
                // Offsets are written in two bytes, as they may no longer fit in one.
                try new_glyf.int(u16, std.mem.readInt(u16, c[0..2], .big) | 1);
                try new_glyf.bytes(c[2..4]);
                for (0..2) |i| {
                    const old: f32 = if (p.words) @floatFromInt(std.mem.readInt(i16, c[4 + i * 2 ..][0..2], .big)) else @floatFromInt(@as(i8, @bitCast(c[4 + i])));
                    try new_glyf.int(i16, try rounded(i16, old + d[i]));
                }
                try new_glyf.bytes(c[if (p.words) 8 else 6..]);
            }
            if (new_glyf.list.items.len % 2 == 1) try new_glyf.list.append(a, 0);
        } else if (glyph.points.len > 0) {
            left = std.math.maxInt(i32);
            for (glyph.points, moves[0..parts]) |*p, d| {
                p.x = try rounded(i32, @as(f32, @floatFromInt(p.x)) + d[0]);
                p.y = try rounded(i32, @as(f32, @floatFromInt(p.y)) + d[1]);
                left = @min(left, p.x);
            }
            try webfont.writeSimple(&new_glyf, glyph.ends, glyph.points, null);
        }
        // The first two extra points mark where the glyph starts and where the next one does.
        advance += moves[parts + 1][0] - moves[parts][0];
        try new_hmtx.int(u16, try rounded(u16, @max(0, advance)));
        try new_hmtx.int(i16, std.math.cast(i16, left) orelse return error.BadFont);
        if (new_glyf.list.items.len > webfont.limits.max_size) return error.TooLarge;
    }
    try new_loca.int(u32, @intCast(new_glyf.list.items.len));
    if (new_glyf.list.items.len == 0) try new_glyf.int(u32, 0);
    const new_head = try a.dupe(u8, head);
    std.mem.writeInt(i16, new_head[50..52], 1, .big);
    const new_hhea = try a.dupe(u8, hhea);
    std.mem.writeInt(u16, new_hhea[34..36], count, .big);
    try t.put("head", new_head);
    try t.put("hhea", new_hhea);
    try t.put("glyf", new_glyf.list.items);
    try t.put("loca", new_loca.list.items);
    try t.put("hmtx", new_hmtx.list.items);
}

fn rounded(comptime T: type, v: f32) Error!T {
    // Halves go up, as in the reference implementation.
    const r = @floor(v + 0.5);
    if (!(r >= std.math.minInt(i16) and r <= std.math.maxInt(u16))) return error.BadFont;
    return std.math.cast(T, @as(i32, @intFromFloat(r))) orelse error.BadFont;
}

fn slice(d: []const u8, at: usize, n: usize) Error![]const u8 {
    if (at > d.len or n > d.len - at) return error.BadFont;
    return d[at..][0..n];
}

fn locaAt(loca: []const u8, long: bool, g: usize) usize {
    return if (long) std.mem.readInt(u32, loca[g * 4 ..][0..4], .big) else @as(usize, std.mem.readInt(u16, loca[g * 2 ..][0..2], .big)) * 2;
}

fn readGlyph(a: Allocator, d: []const u8) Error!Glyph {
    if (d.len == 0) return .{};
    var r: Reader = .{ .d = d };
    const contours = try r.i16_();
    var g: Glyph = .{ .box = .{ try r.i16_(), try r.i16_(), try r.i16_(), try r.i16_() } };
    if (contours == 0) return .{};
    if (contours < 0) {
        const from = r.i;
        var parts: std.ArrayList(Glyph.Part) = .empty;
        while (true) {
            const f = try r.u16_();
            _ = try r.u16_();
            const at = r.i - from;
            _ = try r.bytes((if (f & 1 != 0) @as(usize, 4) else 2) + (if (f & 0x08 != 0) @as(usize, 2) else if (f & 0x40 != 0) @as(usize, 4) else if (f & 0x80 != 0) @as(usize, 8) else 0));
            if (parts.items.len >= 256) return error.BadFont;
            try parts.append(a, .{ .at = at, .words = f & 1 != 0, .offsets = f & 2 != 0 });
            if (f & 0x20 == 0) break;
        }
        g.composite = try a.dupe(u8, d[from..r.i]);
        // Instructions are not carried over, so nothing may say they follow.
        for (parts.items) |p| g.composite[p.at - 4] &= 0xfe;
        g.parts = parts.items;
        return g;
    }
    const ends = try a.alloc(u16, @intCast(contours));
    var n: usize = 0;
    for (ends, 0..) |*e, i| {
        e.* = try r.u16_();
        if (i > 0 and e.* < n) return error.BadFont;
        n = @as(usize, e.*) + 1;
    }
    if (n > webfont.limits.max_glyph_points) return error.BadFont;
    _ = try r.bytes(try r.u16_());
    const flags = try a.alloc(u8, n);
    var i: usize = 0;
    while (i < n) {
        const f = try r.byte();
        const times = if (f & 8 != 0) @as(usize, try r.byte()) + 1 else 1;
        if (times > n - i) return error.BadFont;
        @memset(flags[i..][0..times], f);
        i += times;
    }
    const points = try a.alloc(Point, n);
    inline for (.{ "x", "y" }, .{ 0x02, 0x04 }, .{ 0x10, 0x20 }) |axis, short, same| {
        var at: i32 = 0;
        for (points, flags) |*p, f| {
            if (f & short != 0) {
                const m: i32 = try r.byte();
                at += if (f & same != 0) m else -m;
            } else if (f & same == 0) at += try r.i16_();
            @field(p, axis) = at;
        }
    }
    for (points, flags) |*p, f| p.on = f & 1 != 0;
    g.ends = ends;
    g.points = points;
    return g;
}

// ---- gvar -----------------------------------------------------------------------------------------

const Move = [2]f32;

const Variations = struct {
    d: []const u8,
    axes: usize,
    shared: []const u8,
    long: bool,
    data: usize,

    fn init(d: []const u8, axes: usize, glyphs: usize) Error!Variations {
        var r: Reader = .{ .d = d, .i = 4 };
        if (try r.u16_() != axes) return error.BadFont;
        const n = try r.u16_();
        const at = try r.u32_();
        const count = try r.u16_();
        const flags = try r.u16_();
        const data = try r.u32_();
        const long = flags & 1 != 0;
        if (count != glyphs) return error.BadFont;
        _ = try r.bytes((glyphs + 1) * @as(usize, if (long) 4 else 2));
        return .{ .d = d, .axes = axes, .shared = try slice(d, at, @as(usize, n) * axes * 2), .long = long, .data = data };
    }

    /// How far each point of a glyph moves, the four that stand for its edges last.
    fn moves(v: *const Variations, a: Allocator, g: usize, where: []const f32, n: usize, glyph: *const Glyph) Error![]Move {
        const out = try a.alloc(Move, n);
        @memset(out, .{ 0, 0 });
        const offsets = v.d[20..];
        const from = locaAt(offsets, v.long, g);
        const to = locaAt(offsets, v.long, g + 1);
        if (to <= from) return out;
        const d = try slice(v.d, v.data + from, to - from);
        var r: Reader = .{ .d = d };
        const head = try r.u16_();
        const body = try r.u16_();
        var s: Reader = .{ .d = d, .i = body };
        if (body > d.len) return error.BadFont;
        // Point numbers all the variations below may share.
        const shared: ?[]const u16 = if (head & 0x8000 != 0) try pointNumbers(a, &s, n) else null;
        const one = try a.alloc(Move, n);
        const touched = try a.alloc(bool, n);
        for (0..head & 0x0fff) |_| {
            const size = try r.u16_();
            const index = try r.u16_();
            const peak = if (index & 0x8000 != 0) try r.bytes(v.axes * 2) else try slice(v.shared, @as(usize, index & 0x0fff) * v.axes * 2, v.axes * 2);
            const lo = if (index & 0x4000 != 0) try r.bytes(v.axes * 2) else null;
            const hi = if (index & 0x4000 != 0) try r.bytes(v.axes * 2) else null;
            const k = share(where, peak, lo, hi);
            var x: Reader = .{ .d = try s.bytes(size) };
            if (k == 0) continue;
            const own = if (index & 0x2000 != 0) try pointNumbers(a, &x, n) else shared;
            const count = if (own) |p| p.len else n;
            const dx = try a.alloc(i16, count);
            const dy = try a.alloc(i16, count);
            try deltas(&x, dx);
            try deltas(&x, dy);
            if (own) |p| {
                @memset(one, .{ 0, 0 });
                @memset(touched, false);
                for (p, dx, dy) |i, mx, my| {
                    if (i >= n) continue;
                    one[i] = .{ @floatFromInt(mx), @floatFromInt(my) };
                    touched[i] = true;
                }
                if (glyph.parts.len == 0) infer(glyph, one, touched);
                for (out, one) |*o, m| {
                    o[0] += m[0] * k;
                    o[1] += m[1] * k;
                }
            } else for (out, dx, dy) |*o, mx, my| {
                o[0] += @as(f32, @floatFromInt(mx)) * k;
                o[1] += @as(f32, @floatFromInt(my)) * k;
            }
        }
        return out;
    }
};

/// How much of a variation applies at a place in the design space.
fn share(where: []const f32, peak: []const u8, lo: ?[]const u8, hi: ?[]const u8) f32 {
    var k: f32 = 1;
    for (where, 0..) |w, i| {
        const read = struct {
            fn f(d: []const u8, n: usize) f32 {
                return f2dot14(std.mem.readInt(i16, d[n * 2 ..][0..2], .big));
            }
        }.f;
        const p = read(peak, i);
        if (p == 0) continue;
        if (w == p) continue;
        const from = if (lo) |d| read(d, i) else @min(p, 0);
        const to = if (hi) |d| read(d, i) else @max(p, 0);
        if (from > p or p > to or from < 0 and to > 0) continue;
        if (w <= from or w >= to) return 0;
        k *= if (w < p) (w - from) / (p - from) else (to - w) / (to - p);
    }
    return k;
}

/// Null means every point.
fn pointNumbers(a: Allocator, r: *Reader, n: usize) Error!?[]const u16 {
    var count: usize = try r.byte();
    if (count & 0x80 != 0) count = (count & 0x7f) << 8 | try r.byte();
    if (count == 0) return null;
    if (count > n) return error.BadFont;
    const out = try a.alloc(u16, count);
    var i: usize = 0;
    var at: u16 = 0;
    while (i < count) {
        const c = try r.byte();
        for (0..@as(usize, c & 0x7f) + 1) |_| {
            if (i == count) return error.BadFont;
            at +%= if (c & 0x80 != 0) try r.u16_() else try r.byte();
            out[i] = at;
            i += 1;
        }
    }
    return out;
}

fn deltas(r: *Reader, out: []i16) Error!void {
    var i: usize = 0;
    while (i < out.len) {
        const c = try r.byte();
        const n = @as(usize, c & 0x3f) + 1;
        if (n > out.len - i) return error.BadFont;
        for (out[i..][0..n]) |*o| o.* = if (c & 0x80 != 0) 0 else if (c & 0x40 != 0) try r.i16_() else @as(i8, @bitCast(try r.byte()));
        i += n;
    }
}

/// Points without a move of their own follow their neighbours along the contour.
fn infer(g: *const Glyph, m: []Move, touched: []const bool) void {
    var from: usize = 0;
    for (g.ends) |e| {
        const to = @as(usize, e) + 1;
        defer from = to;
        const first = for (from..to) |i| {
            if (touched[i]) break i;
        } else continue;
        var a = first;
        while (true) {
            var b = a;
            while (true) {
                b = if (b + 1 == to) from else b + 1;
                if (touched[b]) break;
            }
            var i = a;
            while (true) {
                i = if (i + 1 == to) from else i + 1;
                if (i == b) break;
                m[i] = .{
                    between(g.points[i].x, g.points[a].x, g.points[b].x, m[a][0], m[b][0]),
                    between(g.points[i].y, g.points[a].y, g.points[b].y, m[a][1], m[b][1]),
                };
            }
            a = b;
            if (a == first) break;
        }
    }
}

fn between(at: i32, a: i32, b: i32, ma: f32, mb: f32) f32 {
    if (a == b) return if (ma == mb) ma else 0;
    const lo, const hi, const mlo, const mhi = if (a < b) .{ a, b, ma, mb } else .{ b, a, mb, ma };
    if (at <= lo) return mlo;
    if (at >= hi) return mhi;
    return mlo + (mhi - mlo) * @as(f32, @floatFromInt(at - lo)) / @as(f32, @floatFromInt(hi - lo));
}
