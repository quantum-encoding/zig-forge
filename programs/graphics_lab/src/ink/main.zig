//! Ink: pigment in water. Move to stir, press to pour. Left alone, it paints by itself.

const std = @import("std");
const zwin = @import("zwin");
const stage = @import("../stage.zig");
const fl = @import("fluid.zig");
const V2 = fl.V2;
const V4 = fl.V4;
const sym = zwin.sym;

const Palette = struct { paper: u24, inks: [5]u24 };
const palettes = [_]Palette{
    .{ .paper = 0xf4ecdc, .inks = .{ 0x12355b, 0xd72638, 0x1b998b, 0xf46036, 0x2e294e } },
    .{ .paper = 0xf1efe9, .inks = .{ 0x3d1e6d, 0xc72c6c, 0xff9f1c, 0x0b4f6c, 0x01baef } },
    .{ .paper = 0xefeadb, .inks = .{ 0x14281d, 0x355834, 0xb5651d, 0x7b2d26, 0x6e8898 } },
    .{ .paper = 0xf3eee6, .inks = .{ 0x111111, 0x2b2d42, 0x8d99ae, 0xb80c09, 0x3a3a3a } },
};

pub const Ink = struct {
    gpa: std.mem.Allocator,
    pool: *stage.Pool,
    fluid: ?fl.Fluid = null,
    prng: std.Random.DefaultPrng,
    palette: usize = 0,
    dark: bool = false,
    scale: f32 = 1,
    pointer: ?V2 = null,
    /// Where the last stroke ended; null until the pointer has been drawn once.
    last: ?V2 = null,
    pressed: bool = false,
    ink: usize = 0,
    /// Seconds since a hand last touched it; the brushes below paint when that is long ago.
    alone: f32 = 1e9,
    /// Solve for pressure one cell at a time, to compare.
    scalar: bool = false,
    time: f32 = 0,
    last_ns: u64 = 0,
    brushes: [3]Brush = undefined,
    grain: []f32 = &.{},
    meter: stage.Meter = .{},

    /// A wandering brush: a point on slow sine curves.
    const Brush = struct { phase: [4]f32, rate: [4]f32, ink: usize, at: ?V2 = null, until: f32 = 0, pours: bool = true };

    pub fn init(gpa: std.mem.Allocator, pool: *stage.Pool, seed: u32) Ink {
        var s = Ink{ .gpa = gpa, .pool = pool, .prng = .init(seed), .palette = (seed -% 1) % palettes.len };
        for (&s.brushes, 0..) |*b, i| {
            const r = s.prng.random();
            for (&b.phase) |*p| p.* = r.float(f32) * std.math.tau;
            for (&b.rate) |*p| p.* = 0.35 + r.float(f32) * 0.75;
            b.ink = i;
            b.until = 0;
            b.at = null;
            b.pours = true;
        }
        return s;
    }

    pub fn deinit(s: *Ink) void {
        if (s.fluid) |*f| f.deinit();
        s.gpa.free(s.grain);
    }

    pub fn event(s: *Ink, w: zwin.Window, e: zwin.Event) !void {
        switch (e) {
            .motion => |m| {
                s.pointer = .{ m.x, m.y };
                s.alone = 0;
            },
            .button => |b| {
                s.pressed = b.pressed;
                s.pointer = .{ b.x, b.y };
                s.alone = 0;
                if (b.pressed) s.ink = (s.ink + 1) % 5;
            },
            .leave => {
                s.pointer = null;
                s.last = null;
            },
            .key => |k| if (k.pressed) switch (k.sym) {
                sym.space => s.bloom(),
                'c' => if (s.fluid) |*f| {
                    @memset(f.dye, @splat(0));
                },
                'p' => s.palette = (s.palette + 1) % palettes.len,
                'd' => s.dark = !s.dark,
                'v' => s.scalar = !s.scalar,
                sym.escape => w.close(),
                else => {},
            },
            .close => w.close(),
            else => {},
        }
        w.requestFrame();
    }

    /// How much light each channel loses to a full dose of an ink.
    fn pigment(s: *const Ink, i: usize, dose: f32) V4 {
        const c = linear(palettes[s.palette].inks[i % 5]);
        var out: V4 = @splat(0);
        inline for (0..3) |k| out[k] = -@log(@max(c[k], 0.012)) * dose;
        return out;
    }

    /// A ring of drops that burst outward.
    fn bloom(s: *Ink) void {
        const f = &(s.fluid orelse return);
        const r = s.prng.random();
        const size = V2{ @floatFromInt(f.dw), @floatFromInt(f.dh) };
        const c = size * V2{ 0.25 + 0.5 * r.float(f32), 0.25 + 0.5 * r.float(f32) };
        const n = 7;
        const turn = r.float(f32);
        const reach = size[1] * 0.1;
        for (0..n) |i| {
            const a = (@as(f32, @floatFromInt(i)) / n + turn) * std.math.tau;
            const d = V2{ @cos(a), @sin(a) };
            const at = c + d * @as(V2, @splat(reach));
            f.stroke(at, at, size[1] * 0.032, d * @as(V2, @splat(size[1] * 0.75)), s.pigment(i, 0.8));
        }
    }

    pub fn draw(s: *Ink, w: zwin.Window, frame: zwin.Frame) !void {
        const sf = frame.surface;
        if (s.fluid == null or s.fluid.?.dw != sf.width or s.fluid.?.dh != sf.height) try s.resize(sf.width, sf.height);
        const f = &s.fluid.?;
        s.scale = frame.scale;
        const elapsed = @as(f32, @floatFromInt(frame.time_ns -| s.last_ns)) / 1e9;
        s.last_ns = frame.time_ns;
        // A slow frame slows the water rather than tearing it.
        const dt = std.math.clamp(elapsed, 1.0 / 240.0, 1.0 / 40.0);
        s.time += dt;
        s.alone += dt;

        if (s.pointer) |p| {
            const at = p * @as(V2, @splat(s.scale));
            const from = s.last orelse at;
            if (s.alone <= 0.1) {
                const push = (at - from) / @as(V2, @splat(dt));
                const moved = @reduce(.Add, @abs(at - from)) > 0;
                const size: f32 = @floatFromInt(f.dh);
                if (moved or s.pressed) f.stroke(from, at, size * 0.024, push * @as(V2, @splat(0.9)), s.pigment(s.ink, if (s.pressed) 0.1 else 0));
            }
            if (s.pressed) s.alone = 0;
            s.last = at;
        }
        if (s.alone > 4) s.paint(f, dt);
        f.scalar = s.scalar;
        f.step(dt);

        const Job = struct { s: *Ink, sf: @TypeOf(sf) };
        s.pool.run(sf.height, Job{ .s = s, .sf = sf }, struct {
            fn go(j: Job, y: usize) void {
                j.s.develop(j.sf.row(@intCast(y)), y);
            }
        }.go);
        w.requestFrame();
        if (s.meter.tick()) {
            var buf: [200]u8 = undefined;
            w.setTitle(std.fmt.bufPrint(&buf, "Ink  |  {d}x{d}, {d:.0} fps, {d} threads{s}  |  move to stir, press to pour, space, P palette, D dark, C clear", .{ sf.width, sf.height, s.meter.fps, s.pool.size(), if (f.scalar) ", scalar solver" else "" }) catch return);
        }
    }

    fn resize(s: *Ink, w: u32, h: u32) !void {
        var f = try fl.Fluid.init(s.gpa, s.pool, w, h);
        errdefer f.deinit();
        s.grain = try s.gpa.realloc(s.grain, @as(usize, w) * h);
        makeGrain(s.grain, w);
        if (s.fluid) |*old| {
            f.copyFrom(old);
            old.deinit();
        }
        s.fluid = f;
    }

    /// The paper: fibres made by smearing noise along two directions, about one part in fifty.
    fn makeGrain(out: []f32, w: usize) void {
        var prng = std.Random.DefaultPrng.init(7);
        const r = prng.random();
        var run: f32 = 0;
        for (out, 0..) |*g, i| {
            const n = r.float(f32) - 0.5;
            run += (n - run) * 0.35;
            const above = if (i >= w) out[i - w] - 1 else 0;
            g.* = 1 + (above * 0.55 + run * 0.05);
        }
    }

    fn paint(s: *Ink, f: *fl.Fluid, dt: f32) void {
        const size = V2{ @floatFromInt(f.dw), @floatFromInt(f.dh) };
        for (&s.brushes) |*b| {
            if (s.time > b.until) {
                b.pours = !b.pours or b.at == null;
                b.until = s.time + 1.2 + s.prng.random().float(f32) * 2.2;
                if (b.pours) b.ink = (b.ink + 2) % 5;
            }
            const t = s.time;
            const at = size * V2{
                0.5 + 0.27 * @sin(t * b.rate[0] + b.phase[0]) + 0.17 * @sin(t * b.rate[1] * 2.3 + b.phase[1]),
                0.5 + 0.25 * @sin(t * b.rate[2] + b.phase[2]) + 0.17 * @sin(t * b.rate[3] * 2.7 + b.phase[3]),
            };
            const from = b.at orelse at;
            b.at = at;
            f.stroke(from, at, size[1] * 0.023, (at - from) / @as(V2, @splat(dt)), s.pigment(b.ink, if (b.pours) 0.07 else 0));
        }
    }

    /// Light through the pigment, off the paper: one row of pixels.
    fn develop(s: *Ink, out: []u32, y: usize) void {
        @setFloatMode(.optimized);
        const f = &s.fluid.?;
        const start = y * f.dw;
        const row = f.dye[start..][0..f.dw];
        const above = f.dye[if (y > 0) start - f.dw else start..][0..f.dw];
        const paper = linear(palettes[s.palette].paper);
        const base = V4{ paper[0], paper[1], paper[2], 0 };
        const one: V4 = @splat(1);
        for (out, 0..) |*o, x| {
            const a = row[x];
            // exp(-a), from the series for exp(a).
            const e = one / (one + a * (one + a * (@as(V4, @splat(0.5)) + a * (@as(V4, @splat(1.0 / 6.0)) + a * @as(V4, @splat(1.0 / 24.0))))));
            var c: V4 = undefined;
            if (s.dark) {
                // The same pigment as light: what the ink would have let through, times how much
                // of it there is.
                const much = @reduce(.Add, a) * 0.22;
                c = e * @as(V4, @splat(much * 1.6 / (0.35 + much))) + V4{ 0.004, 0.005, 0.009, 0 };
            } else {
                // Thick ink catches light on the edge that faces it.
                const slope = @reduce(.Add, a - (above[if (x > 0) x - 1 else 0])) * 0.05;
                const lit = s.grain[start + x] + std.math.clamp(slope, -0.07, 0.07);
                c = base * e * @as(V4, @splat(lit));
            }
            const q: @Vector(4, u32) = @intFromFloat(@sqrt(@min(@max(c, @as(V4, @splat(0))), one)) * @as(V4, @splat(255)) + @as(V4, @splat(0.5)));
            o.* = 0xff00_0000 | q[0] << 16 | q[1] << 8 | q[2];
        }
    }
};

/// Gamma 2, to match `develop`'s square root.
fn linear(hex: u24) [3]f32 {
    var out: [3]f32 = undefined;
    for (&out, 0..) |*o, i| {
        const c = @as(f32, @floatFromInt((hex >> @intCast(16 - 8 * i)) & 0xff)) / 255;
        o.* = c * c;
    }
    return out;
}

pub fn main(init: std.process.Init.Minimal) !void {
    const gpa = std.heap.c_allocator;
    const args = stage.Args.parse(init, .{ .width = 1100, .height = 720, .frames = 300 });
    var pool: stage.Pool = undefined;
    try pool.init(gpa, args.threads);
    defer pool.deinit();
    var ink = Ink.init(gpa, &pool, args.seed);
    defer ink.deinit();
    try stage.run(gpa, args, .{ .title = "Ink", .min_width = 200, .min_height = 160, .render_scale = if (args.headless) 1 else 0.5 }, .from(&ink));
}

test "left alone it paints" {
    const t = std.testing;
    var pool: stage.Pool = undefined;
    try pool.init(t.allocator, 2);
    defer pool.deinit();
    var ink = Ink.init(t.allocator, &pool, 1);
    defer ink.deinit();
    var s = try zwin.headless.run(t.allocator, .{ .width = 160, .height = 100 }, .from(&ink), .{ .frames = 30 });
    defer s.deinit(t.allocator);
    const f = &ink.fluid.?;
    var sum: V4 = @splat(0);
    for (f.dye) |d| sum += d;
    try t.expect(sum[0] > 10);
    for (f.vel) |v| try t.expect(@reduce(.Max, @abs(v)) < 2000);
}
