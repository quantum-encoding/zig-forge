//! Characters of rigid parts. A `Rig` says how parts hang together, a `Clip` moves them over
//! time, and a `Player` fades from clip to clip and lays short ones on top. Springs add squash
//! and wobble that no clip has to describe.

const std = @import("std");
const m = @import("math.zig");
const Placement = m.Placement;

/// How one part differs from its rest: turns, moves, and scale as an offset from 1.
pub const channels = 9;
pub const Change = [channels]f32;
pub const Channel = enum(u8) { turn_x, turn_y, turn_z, move_x, move_y, move_z, scale_x, scale_y, scale_z };

pub const Ease = enum {
    linear,
    /// Slow at both ends.
    smooth,
    /// Fast away, slow to arrive.
    out,
    /// Slow away, fast to arrive.
    in,
    /// Beyond the goal and back.
    over,

    pub fn at(e: Ease, t: f32) f32 {
        return switch (e) {
            .linear => t,
            .smooth => t * t * (3 - 2 * t),
            .out => 1 - (1 - t) * (1 - t) * (1 - t),
            .in => t * t * t,
            .over => 1 + 2.70158 * (t - 1) * (t - 1) * (t - 1) + 1.70158 * (t - 1) * (t - 1),
        };
    }
};

/// A time, the value then, and the shape of the way there from the key before.
pub const Key = struct { f32, f32, Ease };

pub fn Rig(comptime Part: type) type {
    return struct {
        pub const count = std.enums.values(Part).len;
        pub const Pose = [count]Change;
        pub const rest: Pose = @splat(@splat(0));
        const Self = @This();

        pub const Joint = struct { parent: ?Part = null, at: [3]f32 = .{ 0, 0, 0 } };
        pub const Track = struct { part: Part, channel: Channel, keys: []const Key };
        pub const Clip = struct {
            length: f32,
            loops: bool = false,
            tracks: []const Track,

            pub fn sample(c: *const Clip, time: f32, out: *Pose, weight: f32) void {
                const t = if (c.loops) @mod(time, c.length) else std.math.clamp(time, 0, c.length);
                for (c.tracks) |*k| out[@intFromEnum(k.part)][@intFromEnum(k.channel)] += value(k.keys, t) * weight;
            }
        };

        fn value(keys: []const Key, t: f32) f32 {
            if (t <= keys[0][0]) return keys[0][1];
            for (keys[1..], keys[0 .. keys.len - 1]) |b, a| if (t < b[0]) {
                return m.lerp(a[1], b[1], b[2].at((t - a[0]) / (b[0] - a[0])));
            };
            return keys[keys.len - 1][1];
        }

        /// Joints in the order of the parts; a parent comes before its children.
        joints: [count]Joint,

        /// Where every part is, for a character standing at `root`.
        pub fn place(r: *const Self, pose: *const Pose, root: Placement, out: *[count]Placement) void {
            for (r.joints, pose, 0..) |j, p, i| {
                const local = Placement.of(m.v3(j.at[0] + p[3], j.at[1] + p[4], j.at[2] + p[5]), .{ p[0], p[1], p[2] }, m.v3(1 + p[6], 1 + p[7], 1 + p[8]));
                const under = if (j.parent) |q| under: {
                    std.debug.assert(@intFromEnum(q) < i);
                    break :under out[@intFromEnum(q)];
                } else root;
                out[i] = under.mul(local);
            }
        }

        pub const Player = struct {
            now: ?*const Clip = null,
            time: f32 = 0,
            before: ?*const Clip = null,
            before_time: f32 = 0,
            /// 1 once the present clip has taken over.
            fade: f32 = 1,
            fade_rate: f32 = 0,
            /// Short clips over the top, oldest first.
            shots: [4]?struct { clip: *const Clip, time: f32 } = @splat(null),
            speed: f32 = 1,

            /// Fade to a clip over `seconds`. Asking for the one already playing does nothing.
            pub fn play(p: *Player, c: *const Clip, seconds: f32) void {
                if (p.now == c) return;
                p.before = p.now;
                p.before_time = p.time;
                p.now = c;
                p.time = 0;
                p.fade = if (p.before == null or seconds <= 0) 1 else 0;
                p.fade_rate = 1 / @max(seconds, 1e-3);
            }
            /// Add a clip on top until it ends. A fifth replaces the oldest.
            pub fn shoot(p: *Player, c: *const Clip) void {
                for (&p.shots) |*s| if (s.* == null) {
                    s.* = .{ .clip = c, .time = 0 };
                    return;
                };
                std.mem.copyForwards(@TypeOf(p.shots[0]), p.shots[0..3], p.shots[1..4]);
                p.shots[3] = .{ .clip = c, .time = 0 };
            }
            pub fn step(p: *Player, dt: f32) void {
                const d = dt * p.speed;
                p.time += d;
                p.before_time += d;
                p.fade = @min(1, p.fade + dt * p.fade_rate);
                if (p.fade == 1) p.before = null;
                for (&p.shots) |*s| if (s.*) |*q| {
                    q.time += d;
                    if (q.time >= q.clip.length) s.* = null;
                };
            }
            pub fn pose(p: *const Player) Pose {
                var out = rest;
                const k = Ease.smooth.at(p.fade);
                if (p.before) |c| c.sample(p.before_time, &out, 1 - k);
                if (p.now) |c| c.sample(p.time, &out, k);
                for (p.shots) |s| if (s) |q| q.clip.sample(q.time, &out, 1);
                return out;
            }
        };
    };
}

/// A value pulled to a goal and allowed to overshoot. `rate` is how fast it swings, in radians a
/// second; `damping` 1 stops it from swinging at all.
pub const Spring = struct {
    at: f32 = 0,
    speed: f32 = 0,
    goal: f32 = 0,
    rate: f32 = 18,
    damping: f32 = 0.35,

    pub fn kick(s: *Spring, speed: f32) void {
        s.speed += speed;
    }
    pub fn step(s: *Spring, dt: f32) void {
        // Velocity first, then place: stable for any step shorter than a swing.
        s.speed += ((s.goal - s.at) * s.rate * s.rate - s.speed * 2 * s.damping * s.rate) * dt;
        s.at += s.speed * dt;
    }
};

const Toy = enum { body, head, hat };
const ToyRig = Rig(Toy);
const nod = ToyRig.Clip{ .length = 1, .loops = true, .tracks = &.{.{ .part = .head, .channel = .turn_x, .keys = &.{ .{ 0, 0, .smooth }, .{ 0.5, 1, .smooth }, .{ 1, 0, .smooth } } }} };
const lift = ToyRig.Clip{ .length = 0.5, .tracks = &.{.{ .part = .body, .channel = .move_y, .keys = &.{ .{ 0, 0, .linear }, .{ 0.25, 2, .linear }, .{ 0.5, 0, .linear } } }} };

test "parts follow their parents" {
    const r = ToyRig{ .joints = .{ .{}, .{ .parent = .body, .at = .{ 0, 1, 0 } }, .{ .parent = .head, .at = .{ 0, 0.5, 0 } } } };
    var pose = ToyRig.rest;
    pose[@intFromEnum(Toy.head)][@intFromEnum(Channel.turn_x)] = std.math.pi / 2.0;
    pose[@intFromEnum(Toy.body)][@intFromEnum(Channel.scale_y)] = 1;
    var out: [3]Placement = undefined;
    r.place(&pose, .move(m.v3(10, 0, 0)), &out);
    // The body is twice as tall, and the bowed head carries the hat forward.
    try std.testing.expect(m.length(out[1].at - m.v3(10, 2, 0)) < 1e-5);
    try std.testing.expect(m.length(out[2].at - m.v3(10, 2, 0.5)) < 1e-5);
}

test "clips cross-fade, and a short one lies on top and ends" {
    const t = std.testing;
    var p = ToyRig.Player{};
    p.play(&nod, 0);
    for (0..25) |_| p.step(0.01);
    try t.expectApproxEqAbs(@as(f32, 0.5), p.pose()[1][0], 1e-3);
    p.shoot(&lift);
    for (0..12) |_| p.step(0.01);
    try t.expectApproxEqAbs(@as(f32, 0.96), p.pose()[0][4], 1e-3);
    for (0..40) |_| p.step(0.01);
    try t.expectEqual(@as(f32, 0), p.pose()[0][4]);
    const still = ToyRig.Clip{ .length = 1, .loops = true, .tracks = &.{} };
    var last = p.pose()[1][0];
    p.play(&still, 0.3);
    for (0..40) |_| {
        p.step(0.01);
        try t.expect(@abs(p.pose()[1][0] - last) < 0.08);
        last = p.pose()[1][0];
    }
    try t.expectEqual(@as(f32, 0), last);
}

test "a spring overshoots and settles" {
    var s = Spring{ .goal = 1 };
    var top: f32 = 0;
    for (0..600) |_| {
        s.step(1.0 / 120.0);
        top = @max(top, s.at);
    }
    try std.testing.expect(top > 1.2 and top < 1.6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), s.at, 1e-3);
}
