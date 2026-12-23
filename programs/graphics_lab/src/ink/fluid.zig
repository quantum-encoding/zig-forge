//! An incompressible fluid in a box, with pigment in it (Stam's stable fluids). Velocity lives on
//! a grid half as fine as the pigment. Each step: curl is given back what the grid smears away,
//! pressure is solved so nothing piles up, and velocity and pigment are carried along the flow
//! with MacCormack's correction.

const std = @import("std");
const Pool = @import("../stage.zig").Pool;
const Lanes = @import("zplay_cpu").simd.Lanes;

pub const V2 = @Vector(2, f32);
pub const V4 = @Vector(4, f32);

/// The side of a velocity cell in pigment cells.
const cell = 2;

pub const max_width = 8192;

/// Rows a thread takes at a time.
const band = 16;

pub const Fluid = struct {
    gpa: std.mem.Allocator,
    pool: *Pool,
    /// Velocity cells.
    w: usize,
    h: usize,
    /// Pigment cells: how much of red, green and blue each absorbs.
    dw: usize,
    dh: usize,

    vel: []V2,
    vel2: []V2,
    vel3: []V2,
    p: []f32,
    p2: []f32,
    p3: []f32,
    div: []f32,
    curl: []f32,
    dye: []V4,
    dye2: []V4,
    dye3: []V4,
    /// Lanes for the pressure solver: 8, or 1 to compare.
    scalar: bool = false,
    iterations: usize = 28,
    fade: f32 = 0.9992,
    swirl: f32 = 0.1,
    /// The current step's length, and the current pressure sweep's weight.
    dt: f32 = 0,
    omega: f32 = 1,

    pub fn init(gpa: std.mem.Allocator, pool: *Pool, dw: usize, dh: usize) !Fluid {
        if (dw < 2 * 8 or dh < 2 * 8 or dw > max_width) return error.InvalidSize;
        const w = dw / cell;
        const h = dh / cell;
        var f = Fluid{ .gpa = gpa, .pool = pool, .w = w, .h = h, .dw = dw, .dh = dh, .vel = &.{}, .vel2 = &.{}, .vel3 = &.{}, .p = &.{}, .p2 = &.{}, .p3 = &.{}, .div = &.{}, .curl = &.{}, .dye = &.{}, .dye2 = &.{}, .dye3 = &.{} };
        errdefer f.deinit();
        inline for (.{ "vel", "vel2", "vel3" }) |n| @field(f, n) = try zeroed(gpa, V2, w * h);
        inline for (.{ "p", "p2", "p3", "div", "curl" }) |n| @field(f, n) = try zeroed(gpa, f32, w * h);
        inline for (.{ "dye", "dye2", "dye3" }) |n| @field(f, n) = try zeroed(gpa, V4, dw * dh);
        return f;
    }

    fn zeroed(gpa: std.mem.Allocator, comptime T: type, n: usize) ![]T {
        const s = try gpa.alloc(T, n);
        @memset(s, std.mem.zeroes(T));
        return s;
    }

    pub fn deinit(f: *Fluid) void {
        inline for (.{ "vel", "vel2", "vel3", "p", "p2", "p3", "div", "curl", "dye", "dye2", "dye3" }) |n| f.gpa.free(@field(f, n));
    }

    /// Take over another fluid's state, stretched to this one's size.
    pub fn copyFrom(f: *Fluid, old: *const Fluid) void {
        const s = V2{ @as(f32, @floatFromInt(old.dw)) / @as(f32, @floatFromInt(f.dw)), @as(f32, @floatFromInt(old.dh)) / @as(f32, @floatFromInt(f.dh)) };
        for (0..f.dh) |y| for (0..f.dw) |x| {
            f.dye[y * f.dw + x] = sample(V4, old.dye, old.dw, old.dh, at(x, y) * s);
        };
        for (0..f.h) |y| for (0..f.w) |x| {
            f.vel[y * f.w + x] = sample(V2, old.vel, old.w, old.h, at(x, y) * s);
        };
    }

    inline fn at(x: usize, y: usize) V2 {
        return .{ @floatFromInt(x), @floatFromInt(y) };
    }

    /// Push the fluid along `push` (pigment cells a second) and drop `pigment` around a point.
    pub fn stroke(f: *Fluid, from: V2, to: V2, radius: f32, push: V2, pigment: V4) void {
        const rv = radius * 1.6 / cell;
        splat(V2, f.vel, f.w, f.h, from / @as(V2, @splat(cell)), to / @as(V2, @splat(cell)), rv, push, true);
        if (@reduce(.Add, pigment) > 0) splat(V4, f.dye, f.dw, f.dh, from, to, radius, pigment, false);
    }

    /// Blend toward a value, or add it, with a soft round brush drawn from a to b.
    fn splat(comptime T: type, field: []T, w: usize, h: usize, a: V2, b: V2, r: f32, value: T, toward: bool) void {
        const reach = r * 2.6;
        const lo = @min(a, b) - @as(V2, @splat(reach));
        const hi = @max(a, b) + @as(V2, @splat(reach));
        const x0 = clampIndex(lo[0], w);
        const x1 = clampIndex(hi[0] + 1, w);
        const y0 = clampIndex(lo[1], h);
        const y1 = clampIndex(hi[1] + 1, h);
        const ab = b - a;
        const len2 = @max(@reduce(.Add, ab * ab), 1e-6);
        for (y0..y1) |y| for (x0..x1) |x| {
            const ap = at(x, y) - a;
            const t = std.math.clamp(@reduce(.Add, ap * ab) / len2, 0, 1);
            const d = ap - ab * @as(V2, @splat(t));
            const k = @exp(-@reduce(.Add, d * d) / (r * r));
            const c = &field[y * w + x];
            const kk: T = @splat(k);
            c.* = if (toward) c.* + (value - c.*) * kk else c.* + value * kk;
        };
    }

    fn clampIndex(v: f32, n: usize) usize {
        return @intFromFloat(std.math.clamp(v, 0, @as(f32, @floatFromInt(n))));
    }

    pub fn step(f: *Fluid, dt: f32) void {
        f.dt = dt;
        f.rows(f.h, findCurl);
        f.rows(f.h, confine);
        f.project();
        // Velocity carries itself.
        f.rows(f.h, velBack);
        f.rows(f.h, velForth);
        f.rows(f.h, velFix);
        std.mem.swap([]V2, &f.vel, &f.vel2);
        f.project();
        f.rows(f.dh, dyeBack);
        f.rows(f.dh, dyeForth);
        f.rows(f.dh, dyeFix);
        std.mem.swap([]V4, &f.dye, &f.dye2);
    }

    fn rows(f: *Fluid, n: usize, comptime pass: fn (*Fluid, usize, usize) void) void {
        const Job = struct { f: *Fluid, n: usize };
        f.pool.run((n + band - 1) / band, Job{ .f = f, .n = n }, struct {
            fn go(j: Job, i: usize) void {
                pass(j.f, i * band, @min((i + 1) * band, j.n));
            }
        }.go);
    }

    /// Solve for the pressure that cancels the divergence, and take its push out.
    pub fn project(f: *Fluid) void {
        f.rows(f.h, findDivergence);
        // Jacobi sweeps with Chebyshev weights: each sweep overshoots by a known amount, which
        // settles large eddies in tens of sweeps instead of hundreds.
        // From rest every time: the last step's pressure belongs to another flow, and what a few
        // sweeps leave of it feeds back.
        @memset(f.p, 0);
        const rho: f32 = 0.9992;
        var omega: f32 = 1;
        for (0..f.iterations) |i| {
            omega = switch (i) {
                0 => 1,
                1 => 1 / (1 - rho * rho / 2),
                else => 1 / (1 - rho * rho * omega / 4),
            };
            f.omega = omega;
            f.rows(f.h, relax);
            // p2 has the new sweep; p becomes the one before it.
            const old = f.p3;
            f.p3 = f.p;
            f.p = f.p2;
            f.p2 = old;
        }
        f.rows(f.h, subtractGradient);
    }

    fn findDivergence(f: *Fluid, y0: usize, y1: usize) void {
        for (y0..y1) |y| for (0..f.w) |x| {
            const i = y * f.w + x;
            // Walls reflect: the flow through the edge is the opposite of the cell's own.
            const l = if (x > 0) f.vel[i - 1][0] else -f.vel[i][0];
            const r = if (x + 1 < f.w) f.vel[i + 1][0] else -f.vel[i][0];
            const u = if (y > 0) f.vel[i - f.w][1] else -f.vel[i][1];
            const d = if (y + 1 < f.h) f.vel[i + f.w][1] else -f.vel[i][1];
            f.div[i] = 0.5 * (r - l + d - u);
        };
    }

    fn relax(f: *Fluid, y0: usize, y1: usize) void {
        if (f.scalar) relaxLanes(1, f, y0, y1) else relaxLanes(8, f, y0, y1);
    }

    /// One Jacobi sweep, n cells at a time.
    pub fn relaxLanes(comptime n: comptime_int, f: *Fluid, y0: usize, y1: usize) void {
        const L = Lanes(n);
        const w = f.w;
        const om = f.omega;
        for (y0..y1) |y| {
            const i = y * w;
            const mid = f.p[i..][0..w];
            const up = if (y > 0) f.p[i - w ..][0..w] else mid;
            const down = if (y + 1 < f.h) f.p[i + w ..][0..w] else mid;
            const div = f.div[i..][0..w];
            const last = f.p3[i..][0..w];
            const out = f.p2[i..][0..w];
            const one = struct {
                inline fn at1(m: []const f32, u: []const f32, d: []const f32, dv: []const f32, ls: []const f32, o: []f32, x: usize, k: f32) void {
                    const l = m[if (x > 0) x - 1 else 0];
                    const r = m[if (x + 1 < m.len) x + 1 else x];
                    const j = (l + r + u[x] + d[x] - dv[x]) * 0.25;
                    o[x] = ls[x] + (j - ls[x]) * k;
                }
            }.at1;
            one(mid, up, down, div, last, out, 0, om);
            var x: usize = 1;
            while (x + n < w) : (x += n) {
                const l: L.F = mid[x - 1 ..][0..n].*;
                const r: L.F = mid[x + 1 ..][0..n].*;
                const u: L.F = up[x..][0..n].*;
                const d: L.F = down[x..][0..n].*;
                const dv: L.F = div[x..][0..n].*;
                const ls: L.F = last[x..][0..n].*;
                const j = (l + r + u + d - dv) * L.f(0.25);
                out[x..][0..n].* = ls + (j - ls) * L.f(om);
            }
            while (x < w) : (x += 1) one(mid, up, down, div, last, out, x, om);
        }
    }

    fn subtractGradient(f: *Fluid, y0: usize, y1: usize) void {
        for (y0..y1) |y| for (0..f.w) |x| {
            const i = y * f.w + x;
            const l = f.p[if (x > 0) i - 1 else i];
            const r = f.p[if (x + 1 < f.w) i + 1 else i];
            const u = f.p[if (y > 0) i - f.w else i];
            const d = f.p[if (y + 1 < f.h) i + f.w else i];
            f.vel[i] -= V2{ 0.5 * (r - l), 0.5 * (d - u) };
        };
    }

    fn findCurl(f: *Fluid, y0: usize, y1: usize) void {
        for (y0..y1) |y| for (0..f.w) |x| {
            const i = y * f.w + x;
            const l = f.vel[if (x > 0) i - 1 else i];
            const r = f.vel[if (x + 1 < f.w) i + 1 else i];
            const u = f.vel[if (y > 0) i - f.w else i];
            const d = f.vel[if (y + 1 < f.h) i + f.w else i];
            f.curl[i] = 0.5 * (r[1] - l[1] - d[0] + u[0]);
        };
    }

    /// Push small eddies the way they already turn, as much as the grid damps them.
    fn confine(f: *Fluid, y0: usize, y1: usize) void {
        for (@max(y0, 1)..@min(y1, f.h - 1)) |y| for (1..f.w - 1) |x| {
            const i = y * f.w + x;
            const g = V2{ @abs(f.curl[i + 1]) - @abs(f.curl[i - 1]), @abs(f.curl[i + f.w]) - @abs(f.curl[i - f.w]) };
            const len = @sqrt(@reduce(.Add, g * g)) + 1e-3;
            const n = g / @as(V2, @splat(len));
            f.vel[i] += V2{ n[1], -n[0] } * @as(V2, @splat(f.curl[i] * f.swirl * f.dt * 60 * 0.1));
        };
    }

    // Three passes a field: carry it, carry it back, and correct by half of what did not return.

    fn velBack(f: *Fluid, y0: usize, y1: usize) void {
        carry(V2, f, f.vel3, f.vel, f.w, f.h, 1.0 / @as(f32, cell), -f.dt, y0, y1);
    }
    fn velForth(f: *Fluid, y0: usize, y1: usize) void {
        carry(V2, f, f.vel2, f.vel3, f.w, f.h, 1.0 / @as(f32, cell), f.dt, y0, y1);
    }
    fn velFix(f: *Fluid, y0: usize, y1: usize) void {
        correct(V2, f, f.vel2, f.vel3, f.vel, f.w, f.h, 1.0 / @as(f32, cell), 0.9995, y0, y1);
    }
    fn dyeBack(f: *Fluid, y0: usize, y1: usize) void {
        carry(V4, f, f.dye3, f.dye, f.dw, f.dh, 1, -f.dt, y0, y1);
    }
    fn dyeForth(f: *Fluid, y0: usize, y1: usize) void {
        carry(V4, f, f.dye2, f.dye3, f.dw, f.dh, 1, f.dt, y0, y1);
    }
    fn dyeFix(f: *Fluid, y0: usize, y1: usize) void {
        correct(V4, f, f.dye2, f.dye3, f.dye, f.dw, f.dh, 1, f.fade, y0, y1);
    }

    /// The velocity, in pigment cells a second, at each cell of row y of a grid: the velocity's
    /// own, or the pigment's, which has two cells for each of its.
    fn flowRow(f: *const Fluid, y: usize, fine: bool, buf: *[max_width]V2) []const V2 {
        if (!fine) return f.vel[y * f.w ..][0..f.w];
        // A pigment cell's centre is a quarter of a velocity cell from the nearest one's.
        const near = @min(y / 2, f.h - 1);
        const next = if (y % 2 == 0) near -| 1 else @min(near + 1, f.h - 1);
        const a = f.vel[near * f.w ..][0..f.w];
        const b = f.vel[next * f.w ..][0..f.w];
        var left = mix(a[0], b[0]);
        var here = left;
        for (0..f.w) |x| {
            const right = if (x + 1 < f.w) mix(a[x + 1], b[x + 1]) else here;
            buf[2 * x] = mix(here, left);
            buf[2 * x + 1] = mix(here, right);
            left = here;
            here = right;
        }
        if (f.dw > 2 * f.w) @memset(buf[2 * f.w .. f.dw], buf[2 * f.w - 1]);
        return buf[0..f.dw];
    }

    inline fn mix(near: V2, far: V2) V2 {
        return near * @as(V2, @splat(0.75)) + far * @as(V2, @splat(0.25));
    }

    fn carry(comptime T: type, f: *Fluid, out: []T, in: []const T, w: usize, h: usize, comptime unit: f32, dt: f32, y0: usize, y1: usize) void {
        @setFloatMode(.optimized);
        var buf: [max_width]V2 = undefined;
        const k: V2 = @splat(dt * unit);
        for (y0..y1) |y| for (f.flowRow(y, unit == 1, &buf), 0..) |v, x| {
            out[y * w + x] = sample(T, in, w, h, at(x, y) + v * k);
        };
    }

    fn correct(comptime T: type, f: *Fluid, out: []T, carried: []const T, in: []const T, w: usize, h: usize, comptime unit: f32, keep: f32, y0: usize, y1: usize) void {
        @setFloatMode(.optimized);
        var buf: [max_width]V2 = undefined;
        const k: V2 = @splat(f.dt * unit);
        for (y0..y1) |y| for (f.flowRow(y, unit == 1, &buf), 0..) |u, x| {
            const i = y * w + x;
            const c = corners(T, in, w, h, at(x, y) - u * k);
            // Never beyond what was there to carry, or ripples appear.
            const lo = @min(@min(c.a, c.b), @min(c.c, c.d));
            const hi = @max(@max(c.a, c.b), @max(c.c, c.d));
            const v = carried[i] + (in[i] - out[i]) * @as(T, @splat(0.5));
            out[i] = @min(@max(v, lo), hi) * @as(T, @splat(keep));
        };
    }
};

fn Corners(comptime T: type) type {
    return struct { a: T, b: T, c: T, d: T, t: V2 };
}

inline fn corners(comptime T: type, field: []const T, w: usize, h: usize, p: V2) Corners(T) {
    const hi = V2{ @floatFromInt(w - 1), @floatFromInt(h - 1) };
    const q = @min(@max(p, @as(V2, @splat(0))), hi - @as(V2, @splat(1e-3)) * hi);
    const c = @floor(q);
    const x: usize = @intFromFloat(c[0]);
    const y: usize = @intFromFloat(c[1]);
    const i = y * w + x;
    const dx: usize = @intFromBool(x + 1 < w);
    const dy: usize = if (y + 1 < h) w else 0;
    return .{ .a = field[i], .b = field[i + dx], .c = field[i + dy], .d = field[i + dy + dx], .t = q - c };
}

/// The field between its cells. No vector unit here fetches from four addresses at once, so
/// each cell of the result is computed alone; the arithmetic on its channels is one vector.
pub inline fn sample(comptime T: type, field: []const T, w: usize, h: usize, p: V2) T {
    const c = corners(T, field, w, h, p);
    const tx: T = @splat(c.t[0]);
    const ty: T = @splat(c.t[1]);
    const top = c.a + (c.b - c.a) * tx;
    const bottom = c.c + (c.d - c.c) * tx;
    return top + (bottom - top) * ty;
}

/// Mean absolute divergence away from the walls, in cells a second.
pub fn divergence(f: *Fluid) f32 {
    var sum: f64 = 0;
    for (2..f.h - 2) |y| for (2..f.w - 2) |x| {
        const i = y * f.w + x;
        sum += @abs(0.5 * (f.vel[i + 1][0] - f.vel[i - 1][0] + f.vel[i + f.w][1] - f.vel[i - f.w][1]));
    };
    return @floatCast(sum / @as(f64, @floatFromInt((f.h - 4) * (f.w - 4))));
}

test "projection removes nearly all smooth divergence" {
    const t = std.testing;
    var pool: Pool = undefined;
    try pool.init(t.allocator, 2);
    defer pool.deinit();
    var f = try Fluid.init(t.allocator, &pool, 200, 160);
    defer f.deinit();
    // A source: velocity pointing away from the middle.
    for (0..f.h) |y| for (0..f.w) |x| {
        const d = (Fluid.at(x, y) - V2{ 50, 40 }) / @as(V2, @splat(12));
        f.vel[y * f.w + x] = d * @as(V2, @splat(100 * @exp(-@reduce(.Add, d * d))));
    };
    const before = divergence(&f);
    f.iterations = 300;
    f.project();
    try t.expect(before > 0.5);
    try t.expect(divergence(&f) < before * 0.06);
}

test "one lane and eight give the same pressure" {
    const t = std.testing;
    var pool: Pool = undefined;
    try pool.init(t.allocator, 1);
    defer pool.deinit();
    var f = try Fluid.init(t.allocator, &pool, 134, 60);
    defer f.deinit();
    var prng = std.Random.DefaultPrng.init(3);
    inline for (.{ f.p, f.p3, f.div }) |a| for (a) |*v| {
        v.* = prng.random().float(f32);
    };
    f.omega = 1.7;
    Fluid.relaxLanes(1, &f, 0, f.h);
    const one = try t.allocator.dupe(f32, f.p2);
    defer t.allocator.free(one);
    Fluid.relaxLanes(8, &f, 0, f.h);
    try t.expectEqualSlices(f32, one, f.p2);
}

test "still water keeps its ink where it is" {
    const t = std.testing;
    var pool: Pool = undefined;
    try pool.init(t.allocator, 1);
    defer pool.deinit();
    var f = try Fluid.init(t.allocator, &pool, 64, 64);
    defer f.deinit();
    f.fade = 1;
    f.dye[32 * 64 + 32] = @splat(1);
    for (0..10) |_| f.step(1.0 / 60.0);
    try t.expectApproxEqAbs(@as(f32, 1), f.dye[32 * 64 + 32][0], 1e-4);
}
