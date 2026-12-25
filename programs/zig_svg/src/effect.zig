//! What filter primitives do to pixels (Filter Effects Module Level 1), one function each.
//!
//! Every one fills `out.clip`, reads its inputs through `Source`, which is transparent outside
//! what is there, and pays before it takes memory or time. None costs more for a larger radius.

const std = @import("std");
const zr = @import("zraster");
const render = @import("render.zig");
const shader = @import("shader.zig");
const server = @import("server.zig");
const Clip = @import("raster.zig").Clip;
const Canvas = render.Canvas;
const Renderer = render.Renderer;
const Error = render.Error;
const Pixel = zr.Pixel;

const F4 = @Vector(4, f32);

/// An input as one primitive sees it.
pub const Source = struct {
    canvas: ?*const Canvas,
    /// Whether the pixels are, and are wanted, in linear light.
    linear: bool = false,
    want: bool = false,
    /// `SourceAlpha`.
    alpha: bool = false,

    /// The pixels from (x, y) on.
    fn read(s: Source, y: i64, x: i64, out: []Pixel) void {
        const c = s.canvas orelse return @memset(out, 0);
        if (y < c.clip.y0 or y >= c.clip.y1) return @memset(out, 0);
        const from = std.math.clamp(@as(i64, c.clip.x0) - x, 0, @as(i64, @intCast(out.len)));
        const to = std.math.clamp(@as(i64, c.clip.x1) - x, from, @as(i64, @intCast(out.len)));
        const a: usize = @intCast(from);
        const b: usize = @intCast(to);
        @memset(out[0..a], 0);
        @memset(out[b..], 0);
        if (a == b) return;
        @memcpy(out[a..b], c.row(@intCast(y), @intCast(x + from), @intCast(x + to)));
        if (s.alpha) {
            for (out[a..b]) |*p| p.* = zr.color.pack(zr.color.alpha(p.*), 0, 0, 0);
        } else if (s.linear != s.want) convert(out[a..b], s.want);
    }

    fn bounds(s: Source) Clip {
        return if (s.canvas) |c| c.clip else .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 };
    }
};

// ---- colours ------------------------------------------------------------------------------------

const to_linear = table(server.toLinear);
const from_linear = table(server.fromLinear);

fn table(comptime curve: fn (f32) f32) [256]u8 {
    @setEvalBranchQuota(200_000);
    var t: [256]u8 = undefined;
    for (&t, 0..) |*o, i| o.* = @intFromFloat(curve(@as(f32, i) / 255) * 255 + 0.5);
    return t;
}

pub fn convert(row: []Pixel, linear: bool) void {
    const t = if (linear) &to_linear else &from_linear;
    for (row) |*p| {
        if (p.* == 0) continue;
        const c = straight(p.*);
        p.* = zr.color.premultiply(t[c[0]], t[c[1]], t[c[2]], c[3]);
    }
}

/// Red, green, blue and alpha, alpha not multiplied in.
fn straight(p: Pixel) [4]u8 {
    const a: u32 = zr.color.alpha(p);
    if (a == 255) return .{ zr.color.red(p), zr.color.green(p), zr.color.blue(p), 255 };
    if (a == 0) return @splat(0);
    var c: [4]u8 = .{ 0, 0, 0, @intCast(a) };
    for (c[0..3], [3]u32{ zr.color.red(p), zr.color.green(p), zr.color.blue(p) }) |*o, v| o.* = @intCast(@min(255, (v * 255 + a / 2) / a));
    return c;
}

fn byte(v: f32) u8 {
    // Also right for a value that is not a number.
    return @intFromFloat(@max(0, @min(1, v)) * 255 + 0.5);
}

/// From colours that are not multiplied, 0 to 1.
fn pack(r: f32, g: f32, b: f32, a_in: f32) Pixel {
    const a = @max(0, @min(1, a_in));
    return zr.color.pack(byte(a), byte(@max(0, @min(1, r)) * a), byte(@max(0, @min(1, g)) * a), byte(@max(0, @min(1, b)) * a));
}

fn area(c: Clip) u64 {
    return @as(u64, c.width()) * c.height();
}

// ---- one pixel at a time ------------------------------------------------------------------------

pub const Composite = union(enum) { over, in, out, atop, xor, lighter, arithmetic: [4]f32 };

pub const Point = union(enum) {
    /// Rows of red, green, blue and alpha from the same and one, on colours that are not multiplied.
    matrix: [20]f32,
    /// What red, green, blue and alpha become.
    transfer: *const [4][256]f32,
};

/// `in` may be `out` itself.
pub noinline fn point(r: *Renderer, op: Point, in: Source, out: *const Canvas) Error!void {
    try r.work.spend(area(out.clip) * 25);
    var y = out.clip.y0;
    while (y < out.clip.y1) : (y += 1) {
        const row = out.row(y, out.clip.x0, out.clip.x1);
        if (in.canvas != out) in.read(y, out.clip.x0, row);
        for (row) |*p| {
            const c = straight(p.*);
            switch (op) {
                .matrix => |*m| {
                    var v: [4]f32 = undefined;
                    const k = 1.0 / 255.0;
                    for (&v, 0..) |*o, i| {
                        const q = m[i * 5 ..][0..5];
                        o.* = (q[0] * f(c[0]) + q[1] * f(c[1]) + q[2] * f(c[2]) + q[3] * f(c[3])) * k + q[4];
                    }
                    p.* = pack(v[0], v[1], v[2], v[3]);
                },
                .transfer => |t| p.* = pack(t[0][c[0]], t[1][c[1]], t[2][c[2]], t[3][c[3]]),
            }
        }
    }
}

fn f(v: u8) f32 {
    return @floatFromInt(v);
}

pub const Pair = union(enum) { composite: Composite, blend: shader.Blend };

/// `a` with `b` behind it.
pub noinline fn pair(r: *Renderer, op: Pair, a: Source, b: Source, out: *const Canvas) Error!void {
    try r.work.spend(area(out.clip) * 30);
    const line = try r.gpa.alloc(Pixel, out.clip.width());
    defer r.gpa.free(line);
    var y = out.clip.y0;
    while (y < out.clip.y1) : (y += 1) {
        const row = out.row(y, out.clip.x0, out.clip.x1);
        a.read(y, out.clip.x0, row);
        b.read(y, out.clip.x0, line);
        switch (op) {
            .blend => |mode| for (row, line) |*p, q| {
                p.* = shader.blend(mode, p.*, q);
            },
            .composite => |c| for (row, line) |*p, q| {
                p.* = combine(c, p.*, q);
            },
        }
    }
}

fn combine(op: Composite, s: Pixel, d: Pixel) Pixel {
    const sa = zr.color.alpha(s);
    const da = zr.color.alpha(d);
    return switch (op) {
        .over => zr.color.over(s, d),
        .in => zr.color.scale(s, da),
        .out => zr.color.scale(s, 255 - da),
        .atop => sum(zr.color.scale(s, da), zr.color.scale(d, 255 - sa)),
        .xor => sum(zr.color.scale(s, 255 - da), zr.color.scale(d, 255 - sa)),
        .lighter => sum(s, d),
        .arithmetic => |k| {
            const x = floats(s);
            const y = floats(d);
            const v = @as(F4, @splat(k[0])) * x * y + @as(F4, @splat(k[1])) * x + @as(F4, @splat(k[2])) * y + @as(F4, @splat(k[3]));
            return whole(v);
        },
    };
}

fn sum(a: Pixel, b: Pixel) Pixel {
    const x: @Vector(4, u8) = @bitCast(a);
    const y: @Vector(4, u8) = @bitCast(b);
    return @bitCast(x +| y);
}

/// In the order of the bytes, alpha last, 0 to 1.
fn floats(p: Pixel) F4 {
    const v: @Vector(4, u8) = @bitCast(p);
    return @as(F4, @floatFromInt(v)) * @as(F4, @splat(1.0 / 255.0));
}

/// Back again; no colour may pass alpha.
fn whole(v: F4) Pixel {
    const zero: F4 = @splat(0);
    const one: F4 = @splat(1);
    const w: @Vector(4, u8) = @intFromFloat(@max(zero, @min(one, v)) * @as(F4, @splat(255)) + @as(F4, @splat(0.5)));
    return @bitCast(@min(w, @as(@Vector(4, u8), @splat(w[3]))));
}

/// `in` over what is there.
pub noinline fn over(r: *Renderer, in: Source, out: *const Canvas) Error!void {
    try r.work.spend(area(out.clip) * 8);
    const line = try r.gpa.alloc(Pixel, out.clip.width());
    defer r.gpa.free(line);
    var y = out.clip.y0;
    while (y < out.clip.y1) : (y += 1) {
        in.read(y, out.clip.x0, line);
        zr.ops.blitRow(.simd, out.row(y, out.clip.x0, out.clip.x1), line, .over);
    }
}

pub noinline fn offset(r: *Renderer, by: [2]i64, in: Source, out: *const Canvas) Error!void {
    try r.work.spend(area(out.clip) * 8);
    var y = out.clip.y0;
    while (y < out.clip.y1) : (y += 1) in.read(y - by[1], out.clip.x0 - by[0], out.row(y, out.clip.x0, out.clip.x1));
}

/// `cell` of the input again and again.
pub noinline fn tile(r: *Renderer, cell: Clip, in: Source, out: *const Canvas) Error!void {
    if (cell.isEmpty()) return;
    try r.work.spend(area(out.clip) * 8 + @as(u64, out.clip.height()) * (out.clip.width() / cell.width() + 1) * 20);
    var y = out.clip.y0;
    while (y < out.clip.y1) : (y += 1) {
        const row = out.row(y, out.clip.x0, out.clip.x1);
        const from = @as(i64, cell.y0) + @mod(@as(i64, y) - cell.y0, cell.height());
        var i: usize = 0;
        while (i < row.len) {
            const into = @mod(@as(i64, out.clip.x0) + @as(i64, @intCast(i)) - cell.x0, cell.width());
            const n: usize = @min(row.len - i, @as(usize, @intCast(cell.width() - into)));
            in.read(from, cell.x0 + into, row[i..][0..n]);
            i += n;
        }
    }
}

/// Pixels of `in` from as far away as the colours of `map` say. `scale` is in pixels.
pub noinline fn displace(r: *Renderer, scale: [2]f64, channels: [2]u2, in: Source, map: Source, out: *const Canvas) Error!void {
    try r.work.spend(area(out.clip) * 25);
    var y = out.clip.y0;
    while (y < out.clip.y1) : (y += 1) {
        const row = out.row(y, out.clip.x0, out.clip.x1);
        map.read(y, out.clip.x0, row);
        for (row, 0..) |*p, i| {
            const c = straight(p.*);
            var by: [2]i64 = undefined;
            for (&by, scale, channels) |*o, s, k| o.* = @intFromFloat(@round(std.math.clamp(s, -1e9, 1e9) * (@as(f64, @floatFromInt(c[k])) / 255 - 0.5)));
            in.read(y + by[1], out.clip.x0 + @as(i64, @intCast(i)) + by[0], p[0..1]);
        }
    }
}

// ---- along lines --------------------------------------------------------------------------------

/// Something done to each row and then to each column.
pub const Line = union(enum) {
    keep,
    /// A bell curve by its weights from the middle outwards.
    bell: struct { n: u32, w: [7]f32 },
    /// Three boxes one after the other, two of `d` pixels and one of `e`, which come close to a
    /// bell curve; `h` is how far the last pixel of the sum lies ahead.
    boxes: struct { d: i64, e: i64, h: i64 },
    most: i64,
    least: i64,

    /// `sigma` in pixels. One above 2^17 is taken for that, so that sums fit in 64 bits.
    pub fn blur(sigma_in: f64) Line {
        const s = @min(sigma_in, 1 << 17);
        if (!(s > 0)) return .keep;
        if (s < 2) {
            const n: u32 = @intFromFloat(@ceil(s * 3));
            var w: [7]f32 = @splat(0);
            var all: f64 = 0;
            for (w[0 .. n + 1], 0..) |*o, i| {
                const x: f64 = @floatFromInt(i);
                const v = @exp(-x * x / (2 * s * s));
                o.* = @floatCast(v);
                all += if (i == 0) v else 2 * v;
            }
            for (&w) |*o| o.* = @floatCast(o.* / all);
            return .{ .bell = .{ .n = n, .w = w } };
        }
        const d: i64 = @intFromFloat(@floor(s * 3 * @sqrt(2 * std.math.pi) / 4 + 0.5));
        const e = d | 1;
        return .{ .boxes = .{ .d = d, .e = e, .h = @divExact(2 * d + e - 3, 2) } };
    }

    /// How far away a pixel may count.
    pub fn reach(l: Line) i64 {
        return switch (l) {
            .keep => 0,
            .bell => |b| b.n,
            .boxes => |b| b.h,
            .most, .least => |n| n,
        };
    }

    /// Places outside of the line that are gone through as well.
    fn more(l: Line) u64 {
        return switch (l) {
            .most, .least => |n| @intCast(2 * n),
            else => 0,
        };
    }

    fn cost(l: Line) u64 {
        return switch (l) {
            .keep => 4,
            .bell => |b| 10 + @as(u64, b.n) * 4,
            .boxes => 40,
            .most, .least => 20,
        };
    }
};

const U4 = @Vector(4, u64);
const B4 = @Vector(4, u8);

/// Working memory for lines of up to `in` pixels made into `out`.
const Scratch = struct {
    sums: []U4,
    ahead: []B4,
    behind: []B4,

    fn init(r: *Renderer, l: Line, in: usize, out: usize) Error!Scratch {
        var s: Scratch = .{ .sums = &.{}, .ahead = &.{}, .behind = &.{} };
        errdefer s.deinit(r);
        switch (l) {
            .boxes => s.sums = try r.gpa.alloc(U4, in),
            .most, .least => |n| {
                s.ahead = try r.gpa.alloc(B4, out + 2 * @as(usize, @intCast(n)));
                s.behind = try r.gpa.alloc(B4, s.ahead.len);
            },
            else => {},
        }
        return s;
    }

    fn deinit(s: *Scratch, r: *Renderer) void {
        r.gpa.free(s.sums);
        r.gpa.free(s.ahead);
        r.gpa.free(s.behind);
    }
};

/// One line. `in` starts `first` pixels after `out` does, and is transparent beyond its ends.
fn along(l: Line, in: []const Pixel, first: i64, out: []Pixel, s: *const Scratch) void {
    const n: i64 = @intCast(in.len);
    switch (l) {
        .keep => for (out, 0..) |*o, i| {
            const at = @as(i64, @intCast(i)) - first;
            o.* = if (at >= 0 and at < n) in[@intCast(at)] else 0;
        },
        .bell => |b| for (out, 0..) |*o, i| {
            const at = @as(i64, @intCast(i)) - first;
            const from = @max(0, at - b.n);
            const to = @min(n - 1, at + b.n);
            var v: F4 = @splat(0);
            var j = from;
            while (j <= to) : (j += 1) v += floats(in[@intCast(j)]) * @as(F4, @splat(b.w[@abs(j - at)]));
            o.* = whole(v);
        },
        .boxes => |b| {
            // The boxes are differences of the sum of the sum of the sum of all pixels so far.
            // It may wrap: what is left of it at the end is small.
            var a: U4 = @splat(0);
            var c: U4 = @splat(0);
            var e: U4 = @splat(0);
            for (in, s.sums[0..in.len]) |p, *o| {
                a +%= @as(B4, @bitCast(p));
                c +%= a;
                e +%= c;
                o.* = e;
            }
            const Sum = struct {
                list: []const U4,
                a: U4,
                c: U4,
                fn at(t: @This(), i: i64) U4 {
                    if (i < 0) return @splat(0);
                    const size: i64 = @intCast(t.list.len);
                    if (i < size) return t.list[@intCast(i)];
                    // Past the end it goes on as a polynomial.
                    const k: u64 = @intCast(i - size + 1);
                    return t.list[t.list.len - 1] +% t.c *% @as(U4, @splat(k)) +% t.a *% @as(U4, @splat(k *% (k + 1) / 2));
                }
            };
            if (n == 0) return @memset(out, 0);
            const t: Sum = .{ .list = s.sums[0..in.len], .a = a, .c = c };
            const two: U4 = @splat(2);
            const size: f32 = @floatFromInt(b.d * b.d * b.e);
            for (out, 0..) |*o, i| {
                const at = @as(i64, @intCast(i)) - first + b.h;
                const v = t.at(at) -% two *% t.at(at - b.d) +% t.at(at - 2 * b.d) -% t.at(at - b.e) +% two *% t.at(at - b.d - b.e) -% t.at(at - 2 * b.d - b.e);
                o.* = whole(@as(F4, @floatFromInt(v)) / @as(F4, @splat(size * 255)));
            }
        },
        // Van Herk's and Gil and Werman's way: in blocks as long as the window, the extreme so
        // far from either end. A window is the end of one block and the start of the next.
        inline .most, .least => |radius, tag| {
            const best = struct {
                fn best(x: B4, y: B4) B4 {
                    return if (tag == .most) @max(x, y) else @min(x, y);
                }
            }.best;
            const w: usize = @intCast(2 * radius + 1);
            const len = out.len + w - 1;
            const ahead = s.ahead[0..len];
            const behind = s.behind[0..len];
            for (ahead, 0..) |*o, i| {
                const at = @as(i64, @intCast(i)) - radius - first;
                const v: B4 = @bitCast(if (at >= 0 and at < n) in[@intCast(at)] else 0);
                behind[i] = v;
                o.* = if (i % w == 0) v else best(ahead[i - 1], v);
            }
            var i = len;
            while (i > 0) {
                i -= 1;
                if (i + 1 < len and (i + 1) % w != 0) behind[i] = best(behind[i], behind[i + 1]);
            }
            for (out, 0..) |*o, k| o.* = @bitCast(best(behind[k], ahead[k + w - 1]));
        },
    }
}

/// Rows with one line function and columns with another.
pub noinline fn lines(r: *Renderer, across_in: Line, down_in: Line, in: Source, out: *const Canvas) Error!void {
    const have = in.bounds();
    var across = across_in;
    var down = down_in;
    // A window that goes past everything is no different from a larger one.
    limit(&across, have.x0, have.x1, out.clip.x0, out.clip.x1);
    limit(&down, have.y0, have.y1, out.clip.y0, out.clip.y1);
    const from = have.intersect(.{ .x0 = less(out.clip.x0, across.reach()), .x1 = more(out.clip.x1, across.reach()), .y0 = less(out.clip.y0, down.reach()), .y1 = more(out.clip.y1, down.reach()) });
    if (from.isEmpty()) return;
    const width: u64 = out.clip.width();
    const height: u64 = out.clip.height();
    try r.work.spend((area(from) + (width + across.more()) * from.height()) * across.cost() + (from.height() + height + down.more()) * width * down.cost());
    // Turned over, so that columns lie together.
    var turned = try r.layer(.{ .x0 = from.y0, .x1 = from.y1, .y0 = out.clip.x0, .y1 = out.clip.x1 });
    defer r.drop(&turned);
    const line = try r.gpa.alloc(Pixel, @max(width, height, from.width()) * 2);
    defer r.gpa.free(line);
    const made = line[line.len / 2 ..];
    {
        var s: Scratch = try .init(r, across, from.width(), width);
        defer s.deinit(r);
        var y = from.y0;
        while (y < from.y1) : (y += 1) {
            in.read(y, from.x0, line[0..from.width()]);
            along(across, line[0..from.width()], @as(i64, from.x0) - out.clip.x0, made[0..width], &s);
            const at: usize = @intCast(y - from.y0);
            for (made[0..width], 0..) |p, i| turned.surface.pixels[i * turned.surface.stride + at] = p;
        }
    }
    var s: Scratch = try .init(r, down, from.height(), height);
    defer s.deinit(r);
    var x = out.clip.x0;
    while (x < out.clip.x1) : (x += 1) {
        along(down, turned.row(x, from.y0, from.y1), @as(i64, from.y0) - out.clip.y0, made[0..height], &s);
        for (made[0..height], 0..) |p, i| out.row(out.clip.y0 + @as(i32, @intCast(i)), x, x + 1)[0] = p;
    }
}

fn limit(l: *Line, a0: i32, a1: i32, b0: i32, b1: i32) void {
    const all = @as(i64, @max(a1, b1)) - @min(a0, b0) + 1;
    switch (l.*) {
        .most, .least => |*n| n.* = @min(n.*, all),
        else => {},
    }
}

fn less(v: i32, by: i64) i32 {
    return @intCast(std.math.clamp(v - by, std.math.minInt(i32) / 2, std.math.maxInt(i32) / 2));
}
fn more(v: i32, by: i64) i32 {
    return less(v, -by);
}

/// `c` with everything within `by` of it.
pub fn grow(c: Clip, by: [2]i64) Clip {
    if (c.isEmpty()) return c;
    return .{ .x0 = less(c.x0, by[0]), .y0 = less(c.y0, by[1]), .x1 = more(c.x1, by[0]), .y1 = more(c.y1, by[1]) };
}

/// Where in `cell` the pixels of `c` are when it is laid side by side.
pub fn repeated(c: Clip, cell: Clip) Clip {
    if (c.isEmpty() or cell.isEmpty()) return .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 };
    const along_ = struct {
        fn f(a0: i32, a1: i32, c0: i32, c1: i32) [2]i32 {
            const from = c0 + @mod(@as(i64, a0) - c0, @as(i64, c1) - c0);
            const to = from + a1 - a0;
            return if (to <= c1) .{ @intCast(from), @intCast(to) } else .{ c0, c1 };
        }
    }.f;
    const x = along_(c.x0, c.x1, cell.x0, cell.x1);
    const y = along_(c.y0, c.y1, cell.y0, cell.y1);
    return .{ .x0 = x[0], .x1 = x[1], .y0 = y[0], .y1 = y[1] };
}

pub fn shift(c: Clip, by: [2]i64) Clip {
    if (c.isEmpty()) return c;
    return .{ .x0 = more(c.x0, by[0]), .y0 = more(c.y0, by[1]), .x1 = more(c.x1, by[0]), .y1 = more(c.y1, by[1]) };
}

pub fn join(a: Clip, b: Clip) Clip {
    if (a.isEmpty()) return b;
    if (b.isEmpty()) return a;
    return .{ .x0 = @min(a.x0, b.x0), .y0 = @min(a.y0, b.y0), .x1 = @max(a.x1, b.x1), .y1 = @max(a.y1, b.y1) };
}

// ---- convolution --------------------------------------------------------------------------------

pub const Edge = enum { duplicate, wrap, mirror, none };

pub const Convolution = struct {
    size: [2]u32,
    /// As many as `size` says, already turned round and divided.
    weights: []const f32,
    target: [2]u32,
    bias: f32,
    edge: Edge,
    keep_alpha: bool,

    pub fn cost(c: *const Convolution) u64 {
        return @as(u64, c.size[0]) * c.size[1] * 3 + @as(u64, c.size[1]) * 12 + 30;
    }
};

/// `within` has the edges.
pub noinline fn convolve(r: *Renderer, c: *const Convolution, within: Clip, in: Source, out: *const Canvas) Error!void {
    const width: usize = out.clip.width();
    const wide = width + c.size[0] - 1;
    try r.work.spend((area(out.clip) + @as(u64, wide - width) * out.clip.height()) *| c.cost());
    const sums = try r.gpa.alloc(F4, width);
    defer r.gpa.free(sums);
    const values = try r.gpa.alloc(F4, wide);
    defer r.gpa.free(values);
    const columns = try r.gpa.alloc(?u32, wide);
    defer r.gpa.free(columns);
    for (columns, 0..) |*o, i| o.* = inside(@as(i64, out.clip.x0) - within.x0 + @as(i64, @intCast(i)) - c.target[0], within.width(), c.edge);
    // Only the columns that are read.
    var x0: u32 = within.width();
    var x1: u32 = 0;
    for (columns) |k| if (k) |v| {
        x0 = @min(x0, v);
        x1 = @max(x1, v + 1);
    };
    const together = x1 > x0 and x1 - x0 <= wide;
    const all = try r.gpa.alloc(Pixel, if (together) x1 - x0 else 1);
    defer r.gpa.free(all);
    var y = out.clip.y0;
    while (y < out.clip.y1) : (y += 1) {
        @memset(sums, @splat(0));
        for (0..c.size[1]) |j| {
            const row = inside(@as(i64, y) - within.y0 + @as(i64, @intCast(j)) - c.target[1], within.height(), c.edge) orelse continue;
            if (x0 >= x1) continue;
            const at = @as(i64, within.y0) + row;
            if (together) in.read(at, @as(i64, within.x0) + x0, all);
            for (values, columns) |*v, k| {
                v.* = @splat(0);
                const q = k orelse continue;
                if (!together) in.read(at, @as(i64, within.x0) + q, all);
                v.* = value(all[if (together) q - x0 else 0], c.keep_alpha);
            }
            for (c.weights[j * c.size[0] ..][0..c.size[0]], 0..) |w, i| {
                if (w == 0) continue;
                const k: F4 = @splat(w);
                for (sums, values[i..][0..width]) |*o, v| o.* += v * k;
            }
        }
        const to = out.row(y, out.clip.x0, out.clip.x1);
        if (c.keep_alpha) in.read(y, out.clip.x0, to);
        for (to, sums) |*p, v| {
            const a = if (c.keep_alpha) f(zr.color.alpha(p.*)) / 255 else @max(0, @min(1, v[3] + c.bias));
            const b = c.bias * a;
            p.* = if (c.keep_alpha) pack(v[2] + b, v[1] + b, v[0] + b, a) else whole(.{ v[0] + b, v[1] + b, v[2] + b, a });
        }
    }
}

/// Blue, green, red, alpha.
fn value(p: Pixel, divided: bool) F4 {
    if (!divided) return floats(p);
    const c = straight(p);
    return F4{ f(c[2]), f(c[1]), f(c[0]), f(c[3]) } * @as(F4, @splat(1.0 / 255.0));
}

/// Where a place outside of `size` pixels is taken from.
fn inside(i: i64, size: u32, edge: Edge) ?u32 {
    if (i >= 0 and i < size) return @intCast(i);
    return switch (edge) {
        .none => null,
        .duplicate => if (i < 0) 0 else size - 1,
        .wrap => @intCast(@mod(i, size)),
        .mirror => {
            const k = @mod(i, 2 * @as(i64, size));
            return @intCast(if (k < size) k else 2 * @as(i64, size) - 1 - k);
        },
    };
}

// ---- light --------------------------------------------------------------------------------------

const V3 = @Vector(3, f32);

pub const Light = struct {
    /// How strongly it shines back, and for a mirror also how sharply.
    kind: union(enum) { diffuse: f32, specular: [2]f32 },
    surface: f32,
    /// Red, green and blue as the result has them.
    color: V3,
    from: union(enum) {
        /// Towards the light.
        distant: V3,
        point: V3,
        /// `limit` is the cosine at the edge of the cone.
        spot: struct { at: V3, to: V3, exponent: f32, limit: ?f32 },
    },
    /// Pixels to a unit, and where the origin lies.
    scale: [2]f32,
    origin: [2]f32,

    pub fn cost(l: *const Light) u64 {
        return 60 + @as(u64, if (l.kind == .specular) 60 else 0) + @as(u64, if (l.from == .spot) 80 else 0);
    }
};

fn dot(a: V3, b: V3) f32 {
    return @reduce(.Add, a * b);
}

/// Alpha as the height of a surface. `within` has the edges.
pub noinline fn light(r: *Renderer, l: *const Light, within: Clip, in: Source, out: *const Canvas) Error!void {
    try r.work.spend(area(out.clip) * l.cost());
    const width: usize = out.clip.width();
    const line = try r.gpa.alloc(Pixel, width + 2);
    defer r.gpa.free(line);
    // One more on either side.
    const heights = try r.gpa.alloc(f32, (width + 2) * 3);
    defer r.gpa.free(heights);
    var y = out.clip.y0;
    while (y < out.clip.y1) : (y += 1) {
        // Rows that are not there do not count.
        const weight = [3]f32{ if (y > within.y0) 1 else 0, 2, if (y + 1 < within.y1) 1 else 0 };
        for (0..3) |k| {
            const h = heights[k * (width + 2) ..][0 .. width + 2];
            in.read(@as(i64, y) - 1 + @as(i64, @intCast(k)), @as(i64, out.clip.x0) - 1, line);
            for (h, line) |*o, p| o.* = f(zr.color.alpha(p)) / 255;
        }
        const mid = heights[width + 2 ..][0 .. width + 2];
        const top = if (weight[0] > 0) heights[0 .. width + 2] else mid;
        const low = if (weight[2] > 0) heights[2 * (width + 2) ..][0 .. width + 2] else mid;
        const rows = weight[0] + weight[2];
        for (out.row(y, out.clip.x0, out.clip.x1), 0..) |*p, i| {
            const x = out.clip.x0 + @as(i32, @intCast(i));
            const left = x > within.x0;
            const right = x + 1 < within.x1;
            // Over one pixel where there is no other on one side, which counts twice.
            const a = if (left) i else i + 1;
            const b = if (right) i + 2 else i + 1;
            const once: f32 = if (left and right) 1 else 2;
            const dx = once * (weight[0] * (top[b] - top[a]) + 2 * (mid[b] - mid[a]) + weight[2] * (low[b] - low[a])) / (rows + 2);
            var dy = 2 * (low[i + 1] - top[i + 1]);
            var columns: f32 = 2;
            if (left) {
                dy += low[i] - top[i];
                columns += 1;
            }
            if (right) {
                dy += low[i + 2] - top[i + 2];
                columns += 1;
            }
            dy = if (rows > 0) dy / columns * (2 / rows) else 0;
            const at: V3 = .{
                (@as(f32, @floatFromInt(x)) - l.origin[0]) / l.scale[0],
                (@as(f32, @floatFromInt(y)) - l.origin[1]) / l.scale[1],
                mid[i + 1] * l.surface,
            };
            p.* = shade(l, unit(.{ -l.surface * l.scale[0] * dx, -l.surface * l.scale[1] * dy, 1 }), at);
        }
    }
}

fn unit(v: V3) V3 {
    const n = @sqrt(dot(v, v));
    return if (n > 0) v / @as(V3, @splat(n)) else @splat(0);
}

fn shade(l: *const Light, normal: V3, at: V3) Pixel {
    var strength: f32 = 1;
    const towards: V3 = switch (l.from) {
        .distant => |d| d,
        .point => |q| unit(q - at),
        .spot => |s| spot: {
            const between = s.at - at;
            const to = unit(between);
            const cosine = -dot(to, s.to);
            strength = if (cosine > 0) std.math.pow(f32, cosine, s.exponent) else 0;
            if (s.limit) |edge| {
                // Smooth over one pixel: how much the cosine changes across it.
                const far = @sqrt(dot(between, between));
                const cx = (s.to[0] + cosine * to[0]) / (far * l.scale[0]);
                const cy = (s.to[1] + cosine * to[1]) / (far * l.scale[1]);
                const change = @sqrt(cx * cx + cy * cy);
                strength *= if (change > 0) @max(0, @min(1, (cosine - edge) / change + 0.5)) else if (cosine >= edge) 1 else 0;
            }
            break :spot to;
        },
    };
    switch (l.kind) {
        .diffuse => |k| {
            const c = @as(V3, @splat(k * strength * dot(normal, towards))) * l.color;
            return zr.color.pack(255, byte(c[0]), byte(c[1]), byte(c[2]));
        },
        .specular => |k| {
            const half = unit(towards + V3{ 0, 0, 1 });
            const c = @as(V3, @splat(k[0] * strength * std.math.pow(f32, @max(0, dot(normal, half)), k[1]))) * l.color;
            const v = [3]u8{ byte(c[0]), byte(c[1]), byte(c[2]) };
            return zr.color.pack(@max(v[0], v[1], v[2]), v[0], v[1], v[2]);
        },
    }
}

// ---- noise --------------------------------------------------------------------------------------

/// The program in the specification of `feTurbulence`, by way of SVG 1.1.
pub const Noise = struct {
    /// Waves to a pixel.
    frequency: [2]f64,
    octaves: u32,
    seed: f64,
    /// Pixels that go on without a seam.
    stitch: ?Clip,
    fractal: bool,
    origin: [2]f64,

    /// More change nothing that shows in 8 bits.
    pub const max_octaves = 24;

    pub fn cost(n: *const Noise) u64 {
        return 40 + @as(u64, n.octaves) * 60;
    }
};

const Lattice = struct {
    selector: [256]u8,
    gradients: [256][2]F4,

    const m = 2147483647;

    fn next(v: i64) i64 {
        const n = 16807 * @rem(v, 127773) - 2836 * @divTrunc(v, 127773);
        return if (n <= 0) n + m else n;
    }

    fn draw(v: *i64) i64 {
        v.* = next(v.*);
        return v.*;
    }

    fn init(seed_in: f64) Lattice {
        const start: i64 = @intFromFloat(std.math.clamp(seed_in, -1e15, 1e15));
        const seed = @min(m - 1, if (start <= 0) 1 - @rem(start, m - 1) else start);
        var random = seed;
        var l: Lattice = undefined;
        inline for (0..4) |channel| for (&l.gradients) |*g| {
            var v: [2]f64 = undefined;
            for (&v) |*o| o.* = @as(f64, @floatFromInt(@rem(draw(&random), 512) - 256)) / 256;
            const size = std.math.hypot(v[0], v[1]);
            for (g, v) |*o, c| o[channel] = @floatCast(if (size > 0) c / size else 0);
        };
        for (&l.selector, 0..) |*o, i| o.* = @intCast(i);
        var i: usize = 255;
        while (i > 0) : (i -= 1) std.mem.swap(u8, &l.selector[i], &l.selector[@intCast(@rem(draw(&random), 256))]);
        return l;
    }

    fn at(l: *const Lattice, i: u8, b: i64) *const [2]F4 {
        return &l.gradients[l.selector[i +% low8(b)]];
    }
};

fn low8(v: i64) u8 {
    return @truncate(@as(u64, @bitCast(v)));
}

/// Where a tile ends in steps of the lattice, and how many steps to go back there.
const Seam = struct { size: [2]i64, end: [2]i64 };

const shifted = 4096;

pub noinline fn noise(r: *Renderer, n_in: Noise, out: *const Canvas) Error!void {
    var n = n_in;
    n.octaves = @min(n.octaves, Noise.max_octaves);
    try r.work.spend(area(out.clip) * n.cost() + 10_000);
    const lattice: Lattice = .init(n.seed);
    var seam: ?Seam = null;
    if (n.stitch) |t| {
        seam = .{ .size = undefined, .end = undefined };
        for (&n.frequency, n.origin, [2]i32{ t.x0, t.y0 }, [2]u32{ t.width(), t.height() }, 0..) |*q, o, from, size_in, i| {
            const size: f64 = @floatFromInt(size_in);
            if (q.* != 0) {
                const less_ = @floor(size * q.*) / size;
                const more_ = @ceil(size * q.*) / size;
                q.* = if (q.* / less_ < more_ / q.*) less_ else more_;
            }
            seam.?.size[i] = int(size * q.* + 0.5);
            seam.?.end[i] = int((@as(f64, @floatFromInt(from)) - o) * q.* + shifted) +| seam.?.size[i];
        }
    }
    var y = out.clip.y0;
    while (y < out.clip.y1) : (y += 1) {
        const py = (@as(f64, @floatFromInt(y)) - n.origin[1]) * n.frequency[1];
        for (out.row(y, out.clip.x0, out.clip.x1), 0..) |*p, i| {
            const px = (@as(f64, @floatFromInt(out.clip.x0 + @as(i32, @intCast(i)))) - n.origin[0]) * n.frequency[0];
            var v: F4 = @splat(0);
            var k: f64 = 1;
            var s = seam;
            for (0..n.octaves) |_| {
                const one = wave(&lattice, px * k, py * k, s);
                v += (if (n.fractal) one else @abs(one)) * @as(F4, @splat(@floatCast(1 / k)));
                k *= 2;
                if (s) |*q| for (&q.size, &q.end) |*a, *b| {
                    a.* *|= 2;
                    b.* = b.* *| 2 -| shifted;
                };
            }
            if (n.fractal) v = (v + @as(F4, @splat(1))) * @as(F4, @splat(0.5));
            p.* = pack(v[0], v[1], v[2], v[3]);
        }
    }
}

fn int(v: f64) i64 {
    return @intFromFloat(std.math.clamp(v, -4e18, 4e18));
}

fn wave(l: *const Lattice, x: f64, y: f64, seam: ?Seam) F4 {
    var b0: [2]i64 = undefined;
    var b1: [2]i64 = undefined;
    var r0: [2]F4 = undefined;
    var s: [2]F4 = undefined;
    for ([2]f64{ x, y }, 0..) |v, i| {
        const t = v + shifted;
        b0[i] = int(t);
        b1[i] = b0[i] +| 1;
        const rest: f32 = @floatCast(std.math.clamp(t - @trunc(t), -1, 1));
        r0[i] = @splat(rest);
        s[i] = @splat(rest * rest * (3 - 2 * rest));
        if (seam) |q| {
            if (b0[i] >= q.end[i]) b0[i] -|= q.size[i];
            if (b1[i] >= q.end[i]) b1[i] -|= q.size[i];
        }
    }
    const one: F4 = @splat(1);
    const i = l.selector[low8(b0[0])];
    const j = l.selector[low8(b1[0])];
    const u = struct {
        fn u(g: *const [2]F4, a: F4, b: F4) F4 {
            return g[0] * a + g[1] * b;
        }
    }.u;
    const n00 = u(l.at(i, b0[1]), r0[0], r0[1]);
    const n10 = u(l.at(j, b0[1]), r0[0] - one, r0[1]);
    const n01 = u(l.at(i, b1[1]), r0[0], r0[1] - one);
    const n11 = u(l.at(j, b1[1]), r0[0] - one, r0[1] - one);
    const a = n00 + (n10 - n00) * s[0];
    const b = n01 + (n11 - n01) * s[0];
    return a + (b - a) * s[1];
}

// ---- tests --------------------------------------------------------------------------------------

fn testLine(l: Line, in: []const Pixel, first: i64, out: []Pixel) !void {
    var work: @import("work.zig").Work = .{ .left = 1 << 40 };
    var r: Renderer = undefined;
    r.gpa = std.testing.allocator;
    r.work = &work;
    var s: Scratch = try .init(&r, l, in.len, out.len);
    defer s.deinit(&r);
    along(l, in, first, out, &s);
}

test "blur: an edge becomes the integral of the bell curve" {
    // 300 white pixels from 0 on, seen from -150 to 450.
    const in: [300]Pixel = @splat(0xFFFFFFFF);
    for ([_]f64{ 0.5, 1, 1.9, 2, 2.6, 5, 11.3, 40 }) |sigma| {
        var out: [600]Pixel = undefined;
        const l: Line = .blur(sigma);
        try testLine(l, &in, 150, &out);
        for (out, 0..) |p, i| {
            const x = @as(f64, @floatFromInt(i)) - 150;
            // The sum of exact weights of all pixels, two hundred on either side being enough.
            var want: f64 = 0;
            var all: f64 = 0;
            for (0..601) |k| {
                const d = @as(f64, @floatFromInt(k)) - 300;
                const w = @exp(-d * d / (2 * sigma * sigma));
                all += w;
                if (x + d >= 0 and x + d < 300) want += w;
            }
            // Three boxes are said to be within 3 % of the bell.
            try std.testing.expectApproxEqAbs(want / all * 255, @as(f64, @floatFromInt(p & 255)), 255 * 0.03);
        }
    }
}

test "blur: running sums give what three boxes one after the other give, far outside as well" {
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();
    for ([_]i64{ 4, 5, 8, 31, 90 }) |d| {
        const e = d | 1;
        var in: [40]Pixel = undefined;
        for (&in) |*p| p.* = zr.color.premultiply(r.int(u8), r.int(u8), r.int(u8), r.int(u8));
        var line: [4][700]f64 = undefined;
        for (0..700) |i| line[0][i] = if (i >= 300 and i < 340) @floatFromInt(in[i - 300] & 255) else 0;
        // Centred boxes: of the even ones, one half a pixel to the left and one to the right.
        for ([_]i64{ d, d, e }, [_]i64{ @divFloor(d, 2), @divFloor(d - 1, 2), @divFloor(e, 2) }, 0..) |n, before, k| {
            for (0..700) |i| {
                var v: f64 = 0;
                for (0..@intCast(n)) |j| {
                    const at = @as(i64, @intCast(i)) - before + @as(i64, @intCast(j));
                    if (at >= 0 and at < 700) v += line[k][@intCast(at)];
                }
                line[k + 1][i] = v / @as(f64, @floatFromInt(n));
            }
        }
        var out: [500]Pixel = undefined;
        try testLine(.{ .boxes = .{ .d = d, .e = e, .h = @divExact(2 * d + e - 3, 2) } }, &in, 200, &out);
        for (out, 0..) |p, i| try std.testing.expectApproxEqAbs(line[3][i + 100], @as(f64, @floatFromInt(p & 255)), 0.6);
    }
    // The largest there is, of the most there may be: no more than white comes out.
    var out: [3]Pixel = undefined;
    const white: [2000]Pixel = @splat(0xFFFFFFFF);
    try testLine(.blur(1e300), &white, -1000, &out);
    for (out) |p| try std.testing.expectApproxEqAbs(2000.0 / (131072.0 * @sqrt(2 * std.math.pi)) * 255, @as(f64, @floatFromInt(p >> 24)), 1);
}

test "morphology: the extreme of each window" {
    var prng: std.Random.DefaultPrng = .init(2);
    const r = prng.random();
    for (0..300) |_| {
        var in: [30]Pixel = undefined;
        for (&in) |*p| p.* = r.int(u32);
        const used = in[0..r.intRangeAtMost(usize, 1, 30)];
        const first = r.intRangeAtMost(i64, -10, 10);
        const n = r.intRangeAtMost(i64, 1, 40);
        const most = r.boolean();
        var out: [25]Pixel = undefined;
        try testLine(if (most) .{ .most = n } else .{ .least = n }, used, first, &out);
        for (out, 0..) |p, i| {
            var want: B4 = @splat(if (most) 0 else 255);
            var at = @as(i64, @intCast(i)) - n;
            while (at <= @as(i64, @intCast(i)) + n) : (at += 1) {
                const v: B4 = @bitCast(if (at >= first and at < first + @as(i64, @intCast(used.len))) used[@intCast(at - first)] else 0);
                want = if (most) @max(want, v) else @min(want, v);
            }
            try std.testing.expectEqual(@as(Pixel, @bitCast(want)), p);
        }
    }
}

test "convolution: where places beyond the edges are taken from" {
    // Five pixels a to e, from three before to seven after, as Filter Effects 9.9 draws them.
    for ([_]struct { Edge, []const u8 }{
        .{ .duplicate, "aaaabcdeeee" },
        .{ .wrap, "cdeabcdeabc" },
        .{ .mirror, "cbaabcdeedc" },
        .{ .none, "---abcde---" },
    }) |c| {
        for (c[1], 0..) |want, i| {
            const at = inside(@as(i64, @intCast(i)) - 3, 5, c[0]);
            try std.testing.expectEqual(want, if (at) |k| "abcde"[k] else '-');
        }
    }
}

test "noise: the generator of the specification" {
    // Filter Effects 9.21: "the 10,000th number in the sequence should be 1043618065" from seed 1.
    var v: i64 = 1;
    for (0..10_000) |_| v = Lattice.next(v);
    try std.testing.expectEqual(1043618065, v);
}
