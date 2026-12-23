//! Time: a clock of equal steps, things due later, scraps that fly, and a camera that shakes.

const std = @import("std");
const m = @import("math.zig");
const sc = @import("scene.zig");
const color = @import("color.zig");
const V = m.V;
const all = m.all;

/// Turns the display's uneven frames into equal steps. What is drawn lies `alpha` of the way
/// from the state before the last step to the state after it.
pub const Clock = struct {
    step: f32 = 1.0 / 120.0,
    owed: f32 = 0,
    last_ns: ?u64 = null,
    /// Steps taken for one frame at most; beyond it the game runs slow rather than falling behind.
    limit: u32 = 12,

    pub fn advance(c: *Clock, now_ns: u64) u32 {
        const last = c.last_ns orelse now_ns;
        c.last_ns = now_ns;
        c.owed += @as(f32, @floatFromInt(now_ns -| last)) / 1e9;
        const n: u32 = @intFromFloat(@min(c.owed / c.step + 1e-3, @as(f32, @floatFromInt(c.limit))));
        c.owed = std.math.clamp(c.owed - @as(f32, @floatFromInt(n)) * c.step, 0, c.step);
        return n;
    }
    pub fn alpha(c: *const Clock) f32 {
        return std.math.clamp(c.owed / c.step, 0, 1);
    }
};

/// Things to happen at set times, given back in order as their time comes.
pub fn Cues(comptime T: type, comptime max: usize) type {
    return struct {
        const Self = @This();
        list: [max]struct { at: f32, what: T } = undefined,
        n: usize = 0,
        time: f32 = 0,

        pub fn clear(c: *Self) void {
            c.n = 0;
            c.time = 0;
        }
        /// `after` seconds from now. Things due together keep the order they were added in.
        pub fn add(c: *Self, after: f32, what: T) void {
            std.debug.assert(c.n < max);
            const at = c.time + after;
            var i = c.n;
            while (i > 0 and c.list[i - 1].at > at) : (i -= 1) c.list[i] = c.list[i - 1];
            c.list[i] = .{ .at = at, .what = what };
            c.n += 1;
        }
        pub fn step(c: *Self, dt: f32) void {
            c.time += dt;
        }
        pub fn next(c: *Self) ?T {
            if (c.n == 0 or c.list[0].at > c.time) return null;
            const what = c.list[0].what;
            std.mem.copyForwards(@TypeOf(c.list[0]), c.list[0 .. c.n - 1], c.list[1..c.n]);
            c.n -= 1;
            return what;
        }
        pub fn done(c: *const Self) bool {
            return c.n == 0;
        }
    };
}

pub const Burst = struct {
    mesh: sc.MeshId,
    at: V,
    count: usize,
    colors: []const u24,
    speed: f32 = 3,
    /// Added to the way every scrap goes.
    push: V = .{ 0, 0, 0, 0 },
    /// 1 throws half a ball upward, 0 goes every way alike.
    up: f32 = 1,
    gravity: f32 = 9,
    drag: f32 = 1.4,
    size: f32 = 1,
    /// Size at the end over size at the start.
    grow: f32 = 1,
    life: [2]f32 = .{ 0.7, 1.5 },
    spin: f32 = 9,
    glow: f32 = 0,
    alpha: f32 = 1,
    floor: f32 = 0.03,
};

/// Scraps of a mesh that fly, fall and shrink away. When all are in use the oldest is taken.
pub const Particles = struct {
    const One = struct { at: V, last: V, speed: V, turn: [3]f32, spin: f32, age: f32, life: f32, kind: Kind };
    const Kind = struct { mesh: sc.MeshId, tint: V, gravity: f32, drag: f32, size: f32, grow: f32, glow: f32, alpha: f32, floor: f32 };

    list: []One,
    next: usize = 0,
    prng: std.Random.DefaultPrng,

    pub fn init(gpa: std.mem.Allocator, max: usize, seed: u64) !Particles {
        const list = try gpa.alloc(One, max);
        for (list) |*p| {
            p.age = 1;
            p.life = 0;
        }
        return .{ .list = list, .prng = .init(seed) };
    }
    pub fn deinit(p: *Particles, gpa: std.mem.Allocator) void {
        gpa.free(p.list);
    }

    pub fn burst(p: *Particles, b: Burst) void {
        const r = p.prng.random();
        for (0..b.count) |i| {
            const a = r.float(f32) * std.math.tau;
            const y = m.lerp(2 * r.float(f32) - 1, 0.25 + 0.75 * r.float(f32), b.up);
            const s = @sqrt(@max(0, 1 - y * y));
            const go = m.v3(s * @cos(a), y, s * @sin(a)) * all(b.speed * (0.35 + 0.65 * r.float(f32)));
            p.list[p.next] = .{
                .at = b.at,
                .last = b.at,
                .speed = go + b.push,
                .turn = .{ r.float(f32) * 6, r.float(f32) * 6, r.float(f32) * 6 },
                .spin = (r.float(f32) - 0.5) * 2 * b.spin,
                .age = 0,
                .life = m.lerp(b.life[0], b.life[1], r.float(f32)),
                .kind = .{ .mesh = b.mesh, .tint = color.rgb(b.colors[i % b.colors.len]), .gravity = b.gravity, .drag = b.drag, .size = b.size * (0.7 + 0.6 * r.float(f32)), .grow = b.grow, .glow = b.glow, .alpha = b.alpha, .floor = b.floor },
            };
            p.next = (p.next + 1) % p.list.len;
        }
    }

    pub fn step(p: *Particles, dt: f32) void {
        for (p.list) |*q| {
            if (q.age >= q.life) continue;
            q.age += dt;
            q.last = q.at;
            q.speed[1] -= q.kind.gravity * dt;
            q.speed *= all(@exp(-q.kind.drag * dt));
            q.at += q.speed * all(dt);
            if (q.at[1] < q.kind.floor) {
                q.at[1] = q.kind.floor;
                q.speed *= .{ 0.6, -0.3, 0.6, 0 };
                q.spin *= 0.5;
            }
            for (&q.turn, 0..) |*t, i| t.* += q.spin * dt * (1 - 0.3 * @as(f32, @floatFromInt(i)));
        }
    }

    pub fn draw(p: *const Particles, s: *sc.Scene, alpha: f32) void {
        for (p.list) |*q| {
            if (q.age >= q.life) continue;
            const t = q.age / q.life;
            const size = q.kind.size * m.lerp(1, q.kind.grow, t) * @min(1, (1 - t) * 4);
            const faded = q.kind.alpha < 1;
            s.add(q.kind.mesh, .of(m.mix(q.last, q.at, alpha), q.turn, all(size)), .{
                .tint = q.kind.tint,
                .glow = q.kind.tint * all(q.kind.glow),
                .blend = if (faded) .glass else .solid,
                .alpha = q.kind.alpha * (1 - t),
                .casts = !faded,
            });
        }
    }
};

/// Shakes by the square of what is left, so knocks add up and die away smoothly.
pub const Shake = struct {
    left: f32 = 0,
    time: f32 = 0,

    pub fn add(s: *Shake, amount: f32) void {
        s.left = @min(1, s.left + amount);
    }
    pub fn step(s: *Shake, dt: f32) void {
        s.left = @max(0, s.left - dt * 1.7);
        s.time += dt;
    }
    pub fn apply(s: *const Shake, c: *sc.Camera, reach: f32) void {
        const k = s.left * s.left * reach;
        if (k == 0) return;
        const a = c.axes();
        const t = s.time;
        const move = a.right * all(k * (@sin(t * 61) + @sin(t * 37 + 1)) * 0.5) + a.up * all(k * (@sin(t * 53 + 2) + @sin(t * 41)) * 0.5);
        c.eye += move;
        c.target += move * all(0.7);
        c.roll += s.left * s.left * 0.02 * @sin(t * 47);
    }
};

test "the clock gives the same steps however the time is cut up" {
    const t = std.testing;
    var a = Clock{};
    var b = Clock{};
    _ = a.advance(0);
    _ = b.advance(0);
    var na: u32 = 0;
    var nb: u32 = 0;
    for (1..61) |i| na += a.advance(i * 1_000_000_000 / 60);
    var prng = std.Random.DefaultPrng.init(2);
    var at: u64 = 0;
    while (at < 1_000_000_000) {
        at = @min(1_000_000_000, at + prng.random().uintLessThan(u64, 30_000_000));
        nb += b.advance(at);
        try t.expect(b.alpha() >= 0 and b.alpha() <= 1);
    }
    try t.expect(na >= 119 and na <= 121);
    try t.expect(nb >= 119 and nb <= 121);
    // A long stall is not made up for.
    try t.expectEqual(@as(u32, 12), a.advance(10_000_000_000));
}

test "cues come back in time order, and in the order added when due together" {
    const t = std.testing;
    var c = Cues(u8, 8){};
    c.add(0.3, 'c');
    c.add(0.1, 'a');
    c.add(0.1, 'b');
    try t.expectEqual(@as(?u8, null), c.next());
    c.step(0.2);
    try t.expectEqual(@as(?u8, 'a'), c.next());
    try t.expectEqual(@as(?u8, 'b'), c.next());
    try t.expectEqual(@as(?u8, null), c.next());
    c.add(0.05, 'x');
    c.step(0.2);
    try t.expectEqual(@as(?u8, 'x'), c.next());
    try t.expectEqual(@as(?u8, 'c'), c.next());
    try t.expect(c.done());
}

test "scraps fall, stay above the floor, and are gone at the end" {
    const t = std.testing;
    var p = try Particles.init(t.allocator, 50, 1);
    defer p.deinit(t.allocator);
    p.burst(.{ .mesh = @enumFromInt(0), .at = m.v3(0, 1, 0), .count = 70, .colors = &.{ 0xff0000, 0x00ff00 } });
    for (0..200) |_| {
        p.step(1.0 / 120.0);
        for (p.list) |q| try t.expect(q.at[1] >= 0.03);
    }
    for (p.list) |q| try t.expect(q.age >= q.life);
}
