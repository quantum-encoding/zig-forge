//! Plays sounds. The game puts orders in a ring; CoreAudio's own thread takes them and mixes, and
//! never waits for the game, allocates or locks.

const std = @import("std");
const builtin = @import("builtin");
const m = @import("math.zig");
const synth = @import("synth.zig");

pub const Order = struct {
    sound: []const f32,
    gain: f32 = 1,
    /// -1 left, 1 right.
    pan: f32 = 0,
    /// Speed and pitch.
    rate: f32 = 1,
    /// How much of it echoes round the place.
    echo: f32 = 0.18,
};

const Voice = struct { sound: []const f32 = &.{}, at: f64 = 0, rate: f64 = 1, left: f32 = 0, right: f32 = 0, echo: f32 = 0 };

/// Four combs and two all-passes to each side (Schroeder): a small stone place.
const Room = struct {
    const combs = [4]usize{ 1557, 1617, 1491, 1422 };
    const passes = [2]usize{ 225, 556 };
    const spread = 23;
    comb: [4][combs[1] + spread]f32 = @splat(@splat(0)),
    pass: [2][passes[1] + spread]f32 = @splat(@splat(0)),
    dull: [4]f32 = @splat(0),
    n: usize = 0,
    extra: usize = 0,

    fn run(r: *Room, x: f32) f32 {
        var y: f32 = 0;
        for (combs, 0..) |size, i| {
            const k = r.n % (size + r.extra);
            const old = r.comb[i][k];
            r.dull[i] = old * 0.75 + r.dull[i] * 0.25;
            r.comb[i][k] = x + r.dull[i] * 0.8;
            y += old;
        }
        for (passes, 0..) |size, i| {
            const k = r.n % (size + r.extra);
            const old = r.pass[i][k];
            r.pass[i][k] = y + old * 0.5;
            y = old - y * 0.5;
        }
        r.n +%= 1;
        return y * 0.25;
    }
};

pub const Mixer = struct {
    const ring = 64;
    orders: [ring]Order = undefined,
    /// Written by the game, and by the audio thread.
    put_at: std.atomic.Value(usize) = .init(0),
    take_at: std.atomic.Value(usize) = .init(0),
    volume: std.atomic.Value(f32) = .init(0.7),
    voices: [32]Voice = @splat(.{}),
    heard: f32 = 0,
    rooms: [2]Room = .{ .{}, .{ .extra = Room.spread } },

    /// From the game's thread. An order that finds the ring full is dropped.
    pub fn play(x: *Mixer, o: Order) void {
        const p = x.put_at.load(.monotonic);
        if (p -% x.take_at.load(.acquire) >= ring or o.sound.len == 0) return;
        x.orders[p % ring] = o;
        x.put_at.store(p +% 1, .release);
    }

    /// Louder when near what the camera looks at, and to the side it is on.
    pub fn playAt(x: *Mixer, o: Order, camera: @import("scene.zig").Camera, at: m.V) void {
        const d = at - camera.target;
        var q = o;
        q.pan = std.math.clamp(m.dot(d, camera.axes().right) / 12, -0.8, 0.8);
        q.gain *= 1 / (1 + m.length(d) * 0.03);
        x.play(q);
    }

    /// Fill `out` with left and right in turn. Runs on the audio thread.
    pub fn mix(x: *Mixer, out: []f32) void {
        const end = x.put_at.load(.acquire);
        var t = x.take_at.load(.monotonic);
        while (t != end) : (t +%= 1) x.start(x.orders[t % ring]);
        x.take_at.store(t, .release);
        @memset(out, 0);
        const goal = x.volume.load(.monotonic);
        var i: usize = 0;
        while (i + 1 < out.len) : (i += 2) {
            var left: f32 = 0;
            var right: f32 = 0;
            var send: f32 = 0;
            for (&x.voices) |*v| {
                if (v.sound.len == 0) continue;
                const k: usize = @intFromFloat(v.at);
                if (k + 1 >= v.sound.len) {
                    v.sound = &.{};
                    continue;
                }
                const f: f32 = @floatCast(v.at - @floor(v.at));
                const s = v.sound[k] + (v.sound[k + 1] - v.sound[k]) * f;
                left += s * v.left;
                right += s * v.right;
                send += s * v.echo;
                v.at += v.rate;
            }
            left += x.rooms[0].run(send);
            right += x.rooms[1].run(send);
            // The volume glides, so that moving it does not crackle.
            x.heard += (goal - x.heard) * 0.002;
            out[i] = limit(left * x.heard);
            out[i + 1] = limit(right * x.heard);
        }
    }

    fn start(x: *Mixer, o: Order) void {
        // A free voice, or the one nearest its end.
        var best: usize = 0;
        var least: f64 = std.math.inf(f64);
        for (&x.voices, 0..) |*v, i| {
            const left = if (v.sound.len == 0) -1 else @as(f64, @floatFromInt(v.sound.len)) - v.at;
            if (left < least) {
                least = left;
                best = i;
            }
        }
        const a = (std.math.clamp(o.pan, -1, 1) + 1) * std.math.pi / 4.0;
        x.voices[best] = .{ .sound = o.sound, .rate = o.rate, .left = o.gain * @cos(a) * std.math.sqrt2, .right = o.gain * @sin(a) * std.math.sqrt2, .echo = o.gain * o.echo };
    }

    /// Straight for quiet sound; loud sound bends toward 1 and never passes it.
    fn limit(s: f32) f32 {
        const a = @abs(s);
        if (a <= 0.6) return s;
        return std.math.sign(s) * (0.6 + 0.4 * (1 - @exp(-(a - 0.6) / 0.4)));
    }
};

/// The system's default output, pulling from a mixer.
pub const Output = struct {
    unit: *anyopaque,

    const Component = extern struct { kind: u32, sub: u32, maker: u32, flags: u32 = 0, mask: u32 = 0 };
    const Format = extern struct { rate: f64, id: u32, flags: u32, packet: u32, frames: u32, frame: u32, channels: u32, bits: u32, _: u32 = 0 };
    const Pull = extern struct { call: *const fn (*anyopaque, *u32, *const anyopaque, u32, u32, ?*Buffers) callconv(.c) i32, ctx: *anyopaque };
    const Buffers = extern struct { n: u32, channels: u32, bytes: u32, data: ?[*]f32 };

    extern "c" fn AudioComponentFindNext(after: ?*anyopaque, what: *const Component) ?*anyopaque;
    extern "c" fn AudioComponentInstanceNew(c: *anyopaque, out: *?*anyopaque) i32;
    extern "c" fn AudioComponentInstanceDispose(unit: *anyopaque) i32;
    extern "c" fn AudioUnitSetProperty(unit: *anyopaque, id: u32, scope: u32, element: u32, data: *const anyopaque, size: u32) i32;
    extern "c" fn AudioUnitInitialize(unit: *anyopaque) i32;
    extern "c" fn AudioUnitUninitialize(unit: *anyopaque) i32;
    extern "c" fn AudioOutputUnitStart(unit: *anyopaque) i32;
    extern "c" fn AudioOutputUnitStop(unit: *anyopaque) i32;

    fn code(c: *const [4]u8) u32 {
        return std.mem.readInt(u32, c, .big);
    }

    /// `x` must stay where it is until `stop`.
    pub fn start(x: *Mixer) error{NoAudio}!Output {
        if (builtin.os.tag != .macos) return error.NoAudio;
        const c = AudioComponentFindNext(null, &.{ .kind = code("auou"), .sub = code("def "), .maker = code("appl") }) orelse return error.NoAudio;
        var made: ?*anyopaque = null;
        if (AudioComponentInstanceNew(c, &made) != 0) return error.NoAudio;
        const unit = made orelse return error.NoAudio;
        errdefer _ = AudioComponentInstanceDispose(unit);
        const input = 1;
        const float_packed = 1 | 8;
        const format = Format{ .rate = synth.rate, .id = code("lpcm"), .flags = float_packed, .packet = 8, .frames = 1, .frame = 8, .channels = 2, .bits = 32 };
        const pull_from = Pull{ .call = pull, .ctx = x };
        if (AudioUnitSetProperty(unit, 8, input, 0, &format, @sizeOf(Format)) != 0) return error.NoAudio;
        if (AudioUnitSetProperty(unit, 23, input, 0, &pull_from, @sizeOf(Pull)) != 0) return error.NoAudio;
        if (AudioUnitInitialize(unit) != 0) return error.NoAudio;
        if (AudioOutputUnitStart(unit) != 0) return error.NoAudio;
        return .{ .unit = unit };
    }
    pub fn stop(o: Output) void {
        _ = AudioOutputUnitStop(o.unit);
        _ = AudioUnitUninitialize(o.unit);
        _ = AudioComponentInstanceDispose(o.unit);
    }

    fn pull(ctx: *anyopaque, _: *u32, _: *const anyopaque, _: u32, frames: u32, out: ?*Buffers) callconv(.c) i32 {
        const x: *Mixer = @ptrCast(@alignCast(ctx));
        const b = out orelse return 0;
        const data = b.data orelse return 0;
        x.mix(data[0 .. frames * 2]);
        return 0;
    }
};

test "a sound comes out once, on its side, and never too loud" {
    const t = std.testing;
    const x = try t.allocator.create(Mixer);
    defer t.allocator.destroy(x);
    x.* = .{};
    x.heard = 1;
    x.volume.store(1, .monotonic);
    var loud: [1000]f32 = @splat(3);
    x.play(.{ .sound = &loud, .pan = -1, .echo = 0 });
    var out: [4096]f32 = undefined;
    x.mix(&out);
    for (0..998) |i| {
        try t.expect(out[2 * i] > 0.9 and out[2 * i] <= 1);
        try t.expectApproxEqAbs(@as(f32, 0), out[2 * i + 1], 1e-5);
    }
    for (out[2000..]) |s| try t.expectEqual(@as(f32, 0), s);
}

test "too many sounds at once are survived, and the echo dies away" {
    const t = std.testing;
    const x = try t.allocator.create(Mixer);
    defer t.allocator.destroy(x);
    x.* = .{};
    var b = synth.Buffer{ .gpa = t.allocator };
    defer b.deinit();
    try b.call(.{ .pitch = .{ 300, 330, 230 }, .mouth = .{ 1100, 1500 }, .long = 0.17, .loud = 0.75 });
    for (0..100) |i| x.play(.{ .sound = b.data.items, .rate = 0.8 + 0.01 * @as(f32, @floatFromInt(i)), .pan = 0.3, .echo = 1 });
    var out: [2 * 4800]f32 = undefined;
    var last: f32 = 1;
    for (0..60) |_| {
        x.mix(&out);
        last = 0;
        for (out) |s| {
            try t.expect(std.math.isFinite(s) and @abs(s) <= 1);
            last = @max(last, @abs(s));
        }
    }
    try t.expect(last < 1e-3);
}
