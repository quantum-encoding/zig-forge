//! How the three pieces of the Zigix Z move while somebody signs in. Only arithmetic: a `Motion` knows when it began
//! and when an answer came, and says for any moment where each piece is. Two programs draw it, one with the engine and
//! one with filled polygons.
//!
//! An idea is a function of a phase, which goes on by one a round, and of how far the pieces are out of their places.
//! At each whole phase, with nothing out of place, it is the Z at rest. So whenever the answer comes, the phase runs
//! on to a whole number and the pieces go home, both from the place and the speed that they have: nothing can jump.

const std = @import("std");
const tau = std.math.tau;
const pi = std.math.pi;

pub const V = @Vector(3, f32);
inline fn all(x: f32) V {
    return @splat(x);
}

pub fn dot(a: V, b: V) f32 {
    return @reduce(.Add, a * b);
}
pub fn cross(a: V, b: V) V {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

/// A turn and a move: the columns say where x (right), y (up) and z (to the viewer) go.
pub const Place = struct {
    x: V = .{ 1, 0, 0 },
    y: V = .{ 0, 1, 0 },
    z: V = .{ 0, 0, 1 },
    at: V = .{ 0, 0, 0 },

    pub fn dir(p: Place, v: V) V {
        return p.x * all(v[0]) + p.y * all(v[1]) + p.z * all(v[2]);
    }
    pub fn point(p: Place, v: V) V {
        return p.dir(v) + p.at;
    }
    /// `b`, then `a`.
    pub fn mul(a: Place, b: Place) Place {
        return .{ .x = a.dir(b.x), .y = a.dir(b.y), .z = a.dir(b.z), .at = a.point(b.at) };
    }
    pub fn move(v: V) Place {
        return .{ .at = v };
    }
    /// A turn about a line through the middle; `n` has length 1.
    pub fn turn(n: V, angle: f32) Place {
        const c = @cos(angle);
        const s = @sin(angle);
        const k = n * all(1 - c);
        return .{
            .x = V{ k[0] * n[0] + c, k[0] * n[1] + s * n[2], k[0] * n[2] - s * n[1] },
            .y = V{ k[1] * n[0] - s * n[2], k[1] * n[1] + c, k[1] * n[2] + s * n[0] },
            .z = V{ k[2] * n[0] + s * n[1], k[2] * n[1] - s * n[0], k[2] * n[2] + c },
        };
    }
};

pub const Idea = enum {
    /// The bar turns in the plane, in front of the hooks, which step aside.
    wheel,
    /// The pieces turn about the upright axis, one after the other.
    coin,
    /// The hooks go round the bar, which stands still, as round an axle.
    orbit,
    /// The pieces part in depth, and the whole sways.
    layers,
    /// A light goes round; the pieces hardly part.
    light,
    /// The bar makes half a turn, then the hooks do: after each round it is the Z again.
    clockwork,

    /// Rounds a second.
    fn speed(i: Idea) f32 {
        return switch (i) {
            .wheel => 0.95,
            .coin => 0.5,
            .orbit => 0.55,
            .layers => 0.4,
            .light => 0.5,
            .clockwork => 0.55,
        };
    }
    /// The part of a round after which the pieces make the Z again.
    fn beat(i: Idea) f32 {
        return if (i == .clockwork) 0.5 else 1;
    }
    /// The longest part of a round that can be gone in the time after a right answer without being a blur.
    fn reach(i: Idea) f32 {
        return if (i == .clockwork) 0.38 else 0.5;
    }
};

/// How far away the viewer is, in units of the drawing.
pub const eye: f32 = 3200;

pub const Answer = enum { right, wrong };

pub const Pose = struct {
    piece: [3]Place = @splat(.{}),
    /// 0: flat and all white, the drawing itself. 1: solid, and shaded.
    solid: f32 = 0,
    /// The light around it: 1 at rest.
    glow: f32 = 1,
    /// The wide light of a right answer.
    wide: f32 = 0,
    /// How far that light has gone from blue to the red of a refusal.
    red: f32 = 0,
    /// How far the faces are darkened, for a light to be seen on them.
    dim: f32 = 0,
    /// Where that light is, as an angle about the middle.
    lamp: f32 = 0,
    /// Whether the bar is in front of the hooks or behind them, where the idea knows it.
    bar: enum { front, behind, unknown } = .unknown,

    /// The pieces, the farthest first.
    pub fn order(p: *const Pose) [3]usize {
        switch (p.bar) {
            .front => return .{ 0, 2, 1 },
            .behind => return .{ 1, 0, 2 },
            .unknown => {
                var o = [3]usize{ 0, 1, 2 };
                std.mem.sort(usize, &o, p, struct {
                    fn farther(q: *const Pose, a: usize, b: usize) bool {
                        return q.piece[a].point(middles[a])[2] < q.piece[b].point(middles[b])[2];
                    }
                }.farther);
                return o;
            },
        }
    }
};

/// The middle of each piece, from that of the drawing.
const middles = [3]V{ .{ -200, 270, 0 }, .{ 0, 0, 0 }, .{ 200, -270, 0 } };
/// How far a piece has gone back from the viewer, 0 to 1: it is then drawn darker, or white would lie on white.
pub fn far(p: Pose, i: usize) f32 {
    return smooth(20, -260, p.piece[i].point(middles[i])[2]);
}

/// The bar's long axis.
const axle: V = .{ 528.0 / 910.67, 742.0 / 910.67, 0 };
/// From the bar to the top hook, square to the axle.
const aside: V = .{ -742.0 / 910.67, 528.0 / 910.67, 0 };
const front: V = .{ 0, 0, 1 };
const upright: V = .{ 0, 1, 0 };
const level: V = .{ 1, 0, 0 };

pub fn smooth(lo: f32, hi: f32, x: f32) f32 {
    const t = std.math.clamp((x - lo) / (hi - lo), 0, 1);
    return t * t * (3 - 2 * t);
}
fn bump(lo: f32, hi: f32, x: f32) f32 {
    const t = std.math.clamp((x - lo) / (hi - lo), 0, 1);
    const s = @sin(pi * t);
    return s * s;
}

/// The moment `phase` of an idea, the pieces `out` of their places (0 to 1).
pub fn pose(idea: Idea, phase: f32, out: f32) Pose {
    const u = phase - @floor(phase);
    const round = @floor(phase);
    var p = Pose{ .solid = out };
    switch (idea) {
        .wheel => {
            const view = Place.turn(upright, 0.3 * out).mul(.turn(level, 0.22 * out));
            p.piece[0] = view.mul(.move(aside * all(70 * out) + front * all(-60 * out)));
            p.piece[1] = view.mul(.move(front * all(90 * out))).mul(.turn(front, -pi * phase));
            p.piece[2] = view.mul(.move(aside * all(-70 * out) + front * all(-60 * out)));
        },
        .coin => for (&p.piece, 0..) |*q, i| {
            const lag = 0.1 * @as(f32, @floatFromInt(i));
            q.* = Place.turn(upright, tau * smooth(lag, lag + 0.8, u));
        },
        .orbit => {
            const view = Place.turn(upright, -0.28 * out).mul(.turn(level, 0.16 * out));
            const round_bar = view.mul(.turn(axle, tau * phase));
            p.piece[0] = round_bar.mul(.move(aside * all(34 * out)));
            p.piece[1] = view;
            p.piece[2] = round_bar.mul(.move(aside * all(-34 * out)));
        },
        .layers => {
            const view = Place.turn(upright, 0.62 * out * @sin(tau * phase)).mul(.turn(level, 0.3 * out * @sin(tau * phase + 1.2)));
            for (&p.piece, [3]f32{ 1, 0, -1 }) |*q, k| q.* = view.mul(.move(front * all(k * 190 * out)));
        },
        .light => {
            p.solid = 0.5 * out;
            p.dim = out;
            p.lamp = -tau * phase;
            p.piece[0] = .move(aside * all(14 * out));
            p.piece[2] = .move(aside * all(-14 * out));
        },
        .clockwork => {
            const view = Place.turn(upright, 0.26 * out).mul(.turn(level, 0.2 * out));
            const first = bump(0, 0.5, u) * out;
            const then = bump(0.5, 1, u) * out;
            const bar = -pi * (round + smooth(0, 0.5, u));
            const hooks = -pi * (round + smooth(0.5, 1, u));
            p.bar = if (u < 0.5) .front else .behind;
            p.piece[1] = view.mul(.move(front * all(70 * first - 180 * then))).mul(.turn(front, bar));
            const both = view.mul(.move(front * all(70 * then - 180 * first))).mul(.turn(front, hooks));
            p.piece[0] = both.mul(.move(aside * all(28 * out)));
            p.piece[2] = both.mul(.move(aside * all(-28 * out)));
        },
    }
    return p;
}

pub const Motion = struct {
    idea: Idea,
    /// Nothing moves, and only the light changes.
    less: bool = false,
    /// A right answer that came before the first turn was over does not cut it short. For where nobody waits for the end.
    full: bool = false,
    began: f32,
    answered: ?Given = null,
    /// The answers to the three attempts before, the latest first, whose light and shaking may still go on.
    last: [3]?Past = @splat(null),

    const Given = struct { at: f32, what: Answer };
    const Past = struct { began: f32, given: Given, long: f32 };

    /// The next attempt. Somebody may be quick with it: then the pieces first come home from the last one.
    pub fn next(m: Motion, now: f32) Motion {
        var n = Motion{ .idea = m.idea, .less = m.less, .began = now };
        // Nothing has been seen yet of this one: the next takes its place.
        if (now < m.began) {
            n = m;
            n.answered = null;
        } else if (m.answered) |a| {
            const long = m.home(m.going(@max(a.at - m.began, 0)), a.what).long;
            n.last = .{ .{ .began = m.began, .given = a, .long = long }, m.last[0], m.last[1] };
            n.began = @max(now, a.at + long);
        }
        return n;
    }
    pub fn answer(m: *Motion, now: f32, what: Answer) void {
        m.answered = .{ .at = @max(now, m.began), .what = what };
    }

    /// The longest that the pieces take to come home after an answer, and until the picture is still.
    const longest = 1.1;
    const still_after = 2.5;

    /// The longest way home after a right answer that somebody waits behind.
    const right_home = 0.4;
    /// From when the pieces may be home until the light is at its brightest: all of it has been seen.
    const to_light = 0.1;
    /// From a right answer until then. It is no more than half a second, if it is not for a turn in full.
    pub fn done(m: Motion) f32 {
        const a = m.answered orelse return right_home + to_light;
        return @max(m.home(m.going(@max(a.at - m.began, 0)), .right).long, right_home) + to_light;
    }

    /// Where the phase ends, how long it takes to, and how long until the pieces have closed as well.
    const Home = struct { goal: f32, turn: f32, long: f32 };
    fn home(m: Motion, go: [2]f32, what: Answer) Home {
        const beat = m.idea.beat();
        const near = beat * @round(go[0] / beat);
        // Nobody waits for the picture after a right answer: on to the next Z, or back if this one has hardly been left.
        if (what == .right) {
            if (m.full and go[0] < beat) {
                // What is left of it in its time, as all of it takes 0.7 s, or 1 s where a turn is a whole one.
                const turn = @max((0.4 + 0.6 * beat) * (beat - go[0]) / beat, 0.3);
                return .{ .goal = beat, .turn = turn, .long = turn };
            }
            const next_z = beat * @ceil(go[0] / beat);
            const way = next_z - go[0];
            if (way > m.idea.reach()) return .{ .goal = near, .turn = right_home, .long = right_home };
            // At this speed it would run past the end in a longer time.
            const turn = std.math.clamp(3 * way / @max(go[1], 1e-3), 0.01, right_home);
            return .{ .goal = next_z, .turn = turn, .long = @max(turn, 0.3) };
        }
        const long = std.math.clamp(@abs(near - go[0]) / (1.7 * m.idea.speed()), 0.45, longest);
        return .{ .goal = near, .turn = long, .long = long };
    }

    /// The phase and its speed, `s` after the start: quick at first, and calmer when it takes long.
    fn going(m: Motion, s: f32) [2]f32 {
        const up = 0.18;
        const tired = 4;
        const slow = 0.6;
        const a = @exp(-s / up);
        const b = @exp(-s / tired);
        const v = m.idea.speed();
        return .{
            v * (slow * (s - up * (1 - a)) + (1 - slow) * (tired * (1 - b) - up * (1 - a))),
            v * (slow * (1 - a) + (1 - slow) * (b - a)),
        };
    }
    fn parted(s: f32) f32 {
        return smooth(0, 0.35, s);
    }
    /// From a place and speed to another place and no speed, in `long`.
    fn land(from: [2]f32, to: f32, long: f32, s: f32) f32 {
        const t = std.math.clamp(s / long, 0, 1);
        const r = 1 - t;
        return from[0] * r * r * (1 + 2 * t) + from[1] * long * t * r * r + to * t * t * (3 - 2 * t);
    }

    pub fn at(m: Motion, now: f32) Pose {
        const s = now - m.began;
        if (s < 0) {
            // Only the last attempt is there to be seen, on its way home.
            const l = m.last[0] orelse return .{};
            const before = Motion{ .idea = m.idea, .less = m.less, .began = l.began, .answered = l.given, .last = .{ m.last[1], m.last[2], null } };
            return before.at(now);
        }
        var p = Pose{};
        const a = if (m.answered) |q| (if (now >= q.at) q else null) else null;
        if (a) |given| {
            const before = given.at - m.began;
            const r = now - given.at;
            const go = m.going(before);
            const to = m.home(go, given.what);
            if (m.less) {
                p.glow = std.math.lerp(breathe(before), 1, smooth(0, 0.4, r));
            } else {
                // They stay parted, solid and shaded while they pass each other, and close at the end of the way.
                const out = parted(before + r) * (1 - smooth(0.45 * to.long, to.long, r));
                p = pose(m.idea, land(go, to.goal, to.turn, r), out);
                p.glow = 1 + 0.35 * out;
            }
            sign(&p, given.what, r, to.long, m.less);
        } else if (m.less) {
            p.glow = breathe(s);
        } else {
            p = pose(m.idea, m.going(s)[0], parted(s));
            p.glow = 1 + 0.35 * parted(s);
        }
        for (m.last) |q| if (q) |l| sign(&p, l.given.what, now - l.given.at, l.long, m.less);
        return p;
    }

    /// What says yes or no, `r` after the answer, over the pieces as they are; they come home in `long`.
    fn sign(p: *Pose, what: Answer, r: f32, long: f32, less: bool) void {
        switch (what) {
            .right => {
                const from = if (less) 0 else @max(0, long - 0.2);
                const top = @max(long, right_home) + to_light;
                const wide = smooth(from, top, r) * (1 - 0.45 * smooth(top + 0.2, top + 1.3, r));
                p.wide = @max(p.wide, wide);
                p.glow += wide;
            },
            .wrong => {
                const red = smooth(0.1, 0.5, r) * (1 - smooth(1.5, still_after, r));
                p.glow += 0.6 * @max(0, red - p.red);
                p.red = @max(p.red, red);
                // A head that says no: twice to each side, smaller the second time.
                const t = std.math.clamp((r - 0.6 * long) / 0.95, 0, 1);
                const no = if (less) 0 else @sin(tau * 2 * t) * bump(0, 1, std.math.pow(f32, t, 0.7)) * 0.42;
                for (&p.piece) |*q| q.* = Place.turn(upright, no).mul(q.*);
                p.solid = @max(p.solid, @min(1, @abs(no) * 6));
            },
        }
    }
    /// For those who want no motion: the light comes and goes, once in two seconds.
    fn breathe(s: f32) f32 {
        return 1 + 0.45 * (1 - @cos(pi * s)) * smooth(0, 0.4, s);
    }
    /// Whether nothing changes from here on.
    pub fn still(m: Motion, now: f32) bool {
        return if (m.answered) |a| now >= a.at + still_after else false;
    }
};

test "no piece jumps, whenever the answer comes, and all end at rest" {
    const t = std.testing;
    const corner = V{ 400, 371, 0 };
    const step = 1.0 / 240.0;
    for (std.enums.values(Idea)) |idea| for ([_]Answer{ .right, .wrong }) |what| {
        var when: f32 = 0;
        while (when < 9) : (when += 0.0531) {
            var m = Motion{ .idea = idea, .began = 0 };
            m.answer(when, what);
            const waiting = Motion{ .idea = idea, .began = 0 };
            const a = m.at(when);
            const b = waiting.at(when);
            try t.expectEqual(waiting.at(when * 0.7), m.at(when * 0.7));
            var now = when;
            for (a.piece, b.piece) |p, q| try t.expect(@reduce(.Max, @abs(p.point(corner) - q.point(corner))) < 0.5);
            var last = a;
            while (now < when + Motion.still_after + 0.1) : (now += step) {
                const p = m.at(now);
                for (p.piece, last.piece) |x, y| {
                    const d = x.point(corner) - y.point(corner);
                    try t.expect(@sqrt(dot(d, d)) < 45);
                }
                last = p;
            }
            try t.expect(m.still(now));
            // The Z is the same after half a turn.
            for (0..3) |i| {
                const q = last.piece[i].point(corner);
                const same = @reduce(.Add, @abs(q - corner)) < 1;
                const half = @reduce(.Add, @abs(q + corner)) < 1;
                try t.expect(same or half);
            }
            try t.expect(last.solid < 1e-3 and last.red < 1e-3);
        }
    };
}

test "attempts that follow each other at once do not jump, nor does the light flash" {
    const t = std.testing;
    const corner = V{ 400, 371, 0 };
    const step = 1.0 / 240.0;
    for (std.enums.values(Idea)) |idea| for ([_]bool{ false, true }) |less| {
        var gap: f32 = 0.05;
        while (gap < 3) : (gap += 0.19) {
            var m = Motion{ .idea = idea, .less = less, .began = 0 };
            var last = m.at(0);
            var now: f32 = 0;
            // How often the light turns from growing to fading.
            var tops: [64]f32 = undefined;
            var n: usize = 0;
            var grew = false;
            for (0..6) |i| {
                const asked = now;
                if (i > 0) m = m.next(now);
                const answered = asked + 0.1;
                var given = false;
                const until = answered + gap;
                while (now < until) : (now += step) {
                    if (!given and now >= answered) {
                        m.answer(now, .wrong);
                        given = true;
                    }
                    const p = m.at(now);
                    for (p.piece, last.piece) |x, y| {
                        const d = x.point(corner) - y.point(corner);
                        // Home may be half a turn from where the drawing has it, where the Z is the same.
                        const sum = x.point(corner) + y.point(corner);
                        try t.expect(@sqrt(@min(dot(d, d), dot(sum, sum))) < 45);
                    }
                    try t.expect(@abs(p.red - last.red) < 0.03 and @abs(p.glow - last.glow) < 0.05);
                    const change = p.glow - last.glow;
                    if (grew and change < -1e-4) {
                        if (n < tops.len) tops[n] = now;
                        n += 1;
                        grew = false;
                    } else if (change > 1e-4) grew = true;
                    last = p;
                }
            }
            var k: usize = 3;
            while (k < n) : (k += 1) try t.expect(tops[k] - tops[k - 3] > 1);
        }
    };
}

test "a right answer to a turn in full: the first is finished, the pieces nowhere too fast, and there is no second" {
    const t = std.testing;
    const corner = V{ 400, 371, 0 };
    const step = 1.0 / 240.0;
    var when: f32 = 0;
    while (when < 6) : (when += 0.0137) {
        var m = Motion{ .idea = .clockwork, .full = true, .began = 0 };
        m.answer(when, .right);
        const first = m.going(when)[0] < 0.5;
        const long = m.done();
        try t.expect(if (first) long <= 0.85 else long <= 0.501);
        var last = m.at(when);
        var now = when;
        while (now < when + long) : (now += step) {
            const p = m.at(now);
            const d = p.piece[1].point(corner) - last.piece[1].point(corner);
            try t.expect(@sqrt(dot(d, d)) < 45);
            last = p;
        }
        try t.expect(last.solid < 0.01 and last.wide > 0.98);
        // Half a turn of the bar from rest, if it was the first.
        if (first) try t.expect(@reduce(.Add, @abs(last.piece[1].point(corner) + corner)) < 2);
    }
}

test "a right answer is over in half a second, whenever it comes" {
    for (std.enums.values(Idea)) |idea| {
        var when: f32 = 0;
        while (when < 9) : (when += 0.0137) {
            var m = Motion{ .idea = idea, .began = 0 };
            m.answer(when, .right);
            const p = m.at(when + 0.5);
            try std.testing.expect(p.solid < 1e-3 and p.wide > 0.99);
        }
    }
}
