//! Sounds made from nothing: tones, noise and throats, each shaped by a filter and an envelope and
//! mixed into one buffer while the game loads.

const std = @import("std");

pub const rate = 48000;

pub const Wave = enum { sine, triangle, square, saw };
pub const Pass = enum { none, low, high, band };

/// A second-order filter (Robert Bristow-Johnson's cookbook).
pub const Filter = struct {
    b: [3]f32 = .{ 1, 0, 0 },
    a: [2]f32 = .{ 0, 0 },
    x: [2]f32 = .{ 0, 0 },
    y: [2]f32 = .{ 0, 0 },

    pub fn set(f: *Filter, kind: Pass, hz: f32, q: f32) void {
        const w = std.math.tau * std.math.clamp(hz, 10, rate * 0.45) / rate;
        const c = @cos(w);
        const alpha = @sin(w) / (2 * q);
        const n = 1 / (1 + alpha);
        f.b = switch (kind) {
            .none => .{ 1, 0, 0 },
            .low => .{ (1 - c) / 2 * n, (1 - c) * n, (1 - c) / 2 * n },
            .high => .{ (1 + c) / 2 * n, -(1 + c) * n, (1 + c) / 2 * n },
            .band => .{ alpha * n, 0, -alpha * n },
        };
        f.a = if (kind == .none) .{ 0, 0 } else .{ -2 * c * n, (1 - alpha) * n };
    }
    pub fn run(f: *Filter, x: f32) f32 {
        const y = f.b[0] * x + f.b[1] * f.x[0] + f.b[2] * f.x[1] - f.a[0] * f.y[0] - f.a[1] * f.y[1];
        // One at a time: a literal that reads the array it is written to sees its own first half.
        f.x[1] = f.x[0];
        f.x[0] = x;
        f.y[1] = f.y[0];
        f.y[0] = y;
        return y;
    }
};

pub const Buffer = struct {
    gpa: std.mem.Allocator,
    data: std.ArrayList(f32) = .empty,
    prng: std.Random.DefaultPrng = .init(1),

    pub fn deinit(b: *Buffer) void {
        b.data.deinit(b.gpa);
    }
    fn room(b: *Buffer, end: usize) !void {
        if (b.data.items.len < end) try b.data.appendNTimes(b.gpa, 0, end - b.data.items.len);
    }

    /// Loudness at t: up in `attack`, level for `hold`, then down to nothing in `release`.
    fn shape(t: f32, attack: f32, hold: f32, release: f32) f32 {
        if (t < attack) return t / attack;
        if (t < attack + hold) return 1;
        const k = (t - attack - hold) / release;
        return if (k >= 1) 0 else @exp(-6 * k) * (1 - k);
    }

    pub const Tone = struct { wave: Wave = .sine, from: f32, to: ?f32 = null, long: f32, loud: f32, at: f32 = 0, attack: f32 = 0.006, hold: f32 = 0.3, pass: Pass = .none, cut: f32 = 1000, q: f32 = 1, wobble: f32 = 0, wobble_hz: f32 = 6 };

    pub fn tone(b: *Buffer, o: Tone) !void {
        const start: usize = @intFromFloat(o.at * rate);
        const n: usize = @intFromFloat((o.long + 0.05) * rate);
        try b.room(start + n);
        const to = o.to orelse o.from;
        var phase: f32 = 0;
        var f = Filter{};
        f.set(o.pass, o.cut, o.q);
        for (0..n) |i| {
            const t = @as(f32, @floatFromInt(i)) / rate;
            // Pitch moves by ratio, as it is heard.
            const hz = o.from * std.math.pow(f32, to / o.from, @min(t / o.long, 1)) * (1 + o.wobble * @sin(std.math.tau * o.wobble_hz * t));
            phase += hz / rate;
            phase -= @floor(phase);
            const s: f32 = switch (o.wave) {
                .sine => @sin(std.math.tau * phase),
                .triangle => 4 * @abs(phase - 0.5) - 1,
                .square => if (phase < 0.5) 0.7 else -0.7,
                .saw => 2 * phase - 1,
            };
            b.data.items[start + i] += f.run(s) * o.loud * shape(t, o.attack, o.long * o.hold, o.long * (1 - o.hold));
        }
    }

    pub const Noise = struct { cut: f32, to: ?f32 = null, q: f32 = 1, long: f32, loud: f32, at: f32 = 0, pass: Pass = .band, attack: f32 = 0.004, hold: f32 = 0.15 };

    pub fn noise(b: *Buffer, o: Noise) !void {
        const start: usize = @intFromFloat(o.at * rate);
        const n: usize = @intFromFloat((o.long + 0.05) * rate);
        try b.room(start + n);
        const to = o.to orelse o.cut;
        const r = b.prng.random();
        var f = Filter{};
        for (0..n) |i| {
            const t = @as(f32, @floatFromInt(i)) / rate;
            if (i % 32 == 0) f.set(o.pass, o.cut * std.math.pow(f32, to / o.cut, @min(t / o.long, 1)), o.q);
            // A narrow band lets less through, so it is made louder to match.
            b.data.items[start + i] += f.run(r.float(f32) * 2 - 1) * 2.4 * @sqrt(o.q) * o.loud * shape(t, o.attack, o.long * o.hold, o.long * (1 - o.hold));
        }
    }

    /// An animal's call: a buzzing throat gliding through three pitches, and a mouth that opens
    /// from one resonance to another and closes.
    pub const Call = struct { pitch: [3]f32, mouth: [2]f32, long: f32, loud: f32, at: f32 = 0, rasp: f32 = 0.05 };

    pub fn call(b: *Buffer, o: Call) !void {
        const start: usize = @intFromFloat(o.at * rate);
        const n: usize = @intFromFloat((o.long + 0.05) * rate);
        try b.room(start + n);
        const r = b.prng.random();
        var phase: f32 = 0;
        var low = Filter{};
        var high = Filter{};
        for (0..n) |i| {
            const t = @as(f32, @floatFromInt(i)) / rate;
            const k = @min(t / o.long, 1);
            const hz = if (k < 0.35) mix(o.pitch[0], o.pitch[1], k / 0.35) else mix(o.pitch[1], o.pitch[2], (k - 0.35) / 0.65);
            const open = if (k < 0.5) k * 2 else 2 - k * 2;
            if (i % 32 == 0) {
                low.set(.band, mix(o.mouth[0], o.mouth[1], open), 5);
                high.set(.band, mix(o.mouth[0], o.mouth[1], open) * 1.9, 7);
            }
            phase += hz / rate;
            phase -= @floor(phase);
            const s = 2 * phase - 1 + (r.float(f32) * 2 - 1) * o.rasp;
            b.data.items[start + i] += (low.run(s) * 1.6 + high.run(s) * 1.1) * o.loud * shape(t, 0.015, o.long * 0.5, o.long * 0.5);
        }
    }

    fn mix(a: f32, c: f32, t: f32) f32 {
        return a + (c - a) * t;
    }
};

test "a tone has the pitch and length asked for, and ends in silence" {
    const t = std.testing;
    var b = Buffer{ .gpa = t.allocator };
    defer b.deinit();
    try b.tone(.{ .from = 500, .long = 0.5, .loud = 0.5, .at = 0.1 });
    const d = b.data.items;
    for (d[0 .. rate / 10]) |x| try t.expectEqual(@as(f32, 0), x);
    // Count upward crossings over a tenth of a second.
    var n: usize = 0;
    const part = d[rate / 10 + 1200 ..][0 .. rate / 10];
    for (part[1..], part[0 .. part.len - 1]) |x, w| n += @intFromBool(w < 0 and x >= 0);
    try t.expect(n >= 49 and n <= 51);
    try t.expect(@abs(d[d.len - 1]) < 1e-3);
}

test "filters stay finite and pass what they should" {
    const t = std.testing;
    inline for (.{ .{ Pass.low, 200, 0.9, 1.1 }, .{ Pass.low, 8000, 0, 0.05 }, .{ Pass.high, 8000, 0.85, 1.1 }, .{ Pass.band, 1000, 0.9, 1.1 }, .{ Pass.band, 100, 0, 0.25 } }) |c| {
        var f = Filter{};
        f.set(c[0], 1000, 1);
        var top: f32 = 0;
        for (0..rate) |i| {
            const y = f.run(@sin(std.math.tau * @as(f32, c[1]) * @as(f32, @floatFromInt(i)) / rate));
            if (i > rate / 2) top = @max(top, @abs(y));
        }
        errdefer std.debug.print("{s} at {d} Hz lets through {d}\n", .{ @tagName(c[0]), @as(f32, c[1]), top });
        try t.expect(top >= c[2] and top <= c[3]);
    }
}
