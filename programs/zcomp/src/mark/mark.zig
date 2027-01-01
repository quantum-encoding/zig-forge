//! The moving Z on a display, by the clock of whoever shows it. A login screen has it for as long as it is there:
//! at rest, turning while a password is checked, and saying no. After a yes that screen is gone at once, and the
//! desktop's compositor, which knows when the attempt began and when the answer came, goes on from there over its own
//! first frames: the bar finishes the first half of its turn if that was not seen, the pieces close, the light swells,
//! and it fades. It is only a picture over the others. Nobody waits for it, a pointer goes through it, and as soon as
//! somebody does something else it goes.

const std = @import("std");
const zr = @import("zraster");
const mo = @import("motion.zig");
const room = @import("room.zig");
const Flat = @import("flat.zig").Flat;

/// Which of the ideas is shown, everywhere.
pub const idea: mo.Idea = .clockwork;

/// The login box, in the units of a display of scale 1. Of the forms that it has this is the largest: the Z has
/// the same place for all of them, and for the desktop, which does not know which of them there was.
pub const box_w = 360;
pub const box_h = 320;

/// Between two pictures. A large one costs a small machine without a graphics driver a third of a processor even so.
fn frameOf(side: i32) u64 {
    return std.time.ns_per_s / @as(u64, if (side > 640) 20 else 30);
}
/// After a yes: how long the picture takes to go when it has been seen.
const fade = 0.35;
/// And when somebody does something meanwhile.
const quick_fade = 0.15;
/// A desktop that comes later after the yes than this shows nothing of it: nobody has the movement in mind any more.
const latest = 0.5;

/// When an attempt began and when it was answered with a yes, by CLOCK_MONOTONIC.
pub const Welcome = struct { began: u64, answered: u64 };

pub const Mark = struct {
    allocator: std.mem.Allocator,
    less: bool,
    state: union(enum) { login, welcome: struct { times: Welcome, first: ?u64 = null, dismissed: ?u64 = null }, gone },
    motion: mo.Motion,
    /// What `motion` counts from.
    zero: u64 = 0,
    /// The drawing and where it is. Null: there is no room, or no memory.
    flat: ?Flat = null,
    at: zr.Rect = .empty,
    /// The picture is not that of any moment yet.
    stale: bool = true,
    next_at: u64 = 0,

    /// `less`: for who wants no movement.
    pub fn login(allocator: std.mem.Allocator, less: bool) Mark {
        return .{ .allocator = allocator, .less = less, .state = .login, .motion = rest(less) };
    }
    pub fn welcome(allocator: std.mem.Allocator, less: bool, times: Welcome) Mark {
        var m = Mark{ .allocator = allocator, .less = less, .state = .{ .welcome = .{ .times = times } }, .motion = rest(less), .zero = times.began };
        if (times.answered < times.began) m.state = .gone;
        m.motion.began = 0;
        m.motion.full = true;
        // For who wants no movement it only fades, from the light that it had.
        if (!less) m.motion.answer(seconds(times.began, times.answered), .right);
        return m;
    }
    pub fn deinit(m: *Mark) void {
        if (m.flat) |*f| f.deinit(m.allocator);
        m.flat = null;
        m.at = .empty;
    }

    /// Before the first `step`, and after another size of the display. `scale` is the login screen's.
    pub fn place(m: *Mark, w: u32, h: u32, scale: u32) void {
        m.deinit();
        if (m.state == .gone) return;
        const k = @max(scale, 1);
        const q = room.place(w / k, h / k, box_w, box_h) orelse return;
        m.flat = Flat.init(m.allocator, q.side * k) catch return;
        const s: i32 = @intCast(k);
        m.at = .init(q.x * s, q.y * s, @intCast(q.side * k), @intCast(q.side * k));
        m.stale = true;
        m.next_at = 0;
    }

    /// A password is being checked, from `now` on.
    pub fn attempt(m: *Mark, now: u64) void {
        if (m.state != .login) return;
        if (m.motion.began == never or m.motion.still(seconds(m.zero, now))) {
            m.zero = now;
            m.motion = .{ .idea = idea, .less = m.less, .began = 0 };
        } else m.motion = m.motion.next(seconds(m.zero, now));
    }
    /// It was not the right one, or none was looked at.
    pub fn refused(m: *Mark, now: u64) void {
        if (m.state != .login or m.motion.began == never or m.motion.answered != null) return;
        m.motion.answer(seconds(m.zero, now), .wrong);
    }

    /// Somebody has begun with the desktop: what is left of a welcome goes at once.
    pub fn dismiss(m: *Mark, now: u64) void {
        if (m.state == .welcome and m.state.welcome.dismissed == null) m.state.welcome.dismissed = now;
    }

    /// When `step` has something to do; null: not until something happens.
    pub fn due(m: *const Mark) ?u64 {
        if (m.flat == null) return null;
        return if (m.stale or m.moves()) m.next_at else null;
    }
    fn moves(m: *const Mark) bool {
        return switch (m.state) {
            .login => m.motion.began != never,
            .welcome => true,
            .gone => false,
        };
    }

    /// Draw the picture for `now`, if it is time: what comes back is then to be painted again.
    pub fn step(m: *Mark, now: u64) ?zr.Rect {
        const at = m.due() orelse return null;
        if (now < at) return null;
        var t: f32 = 0;
        var strength: f32 = 1;
        switch (m.state) {
            .gone => return null,
            .login => if (m.motion.began != never) {
                t = seconds(m.zero, now);
                // The last one, at rest.
                if (m.motion.still(t)) m.motion = rest(m.less);
            },
            .welcome => |*w| {
                const first = w.first orelse now;
                w.first = first;
                // What stood still since the answer is the login screen's last frame: it goes on from that one.
                const shown: f32 = if (m.less) 0 else m.motion.done();
                const r = seconds(first, now);
                strength = 1 - mo.smooth(shown, shown + fade, r);
                if (w.dismissed) |d| strength *= 1 - mo.smooth(0, quick_fade, seconds(d, now));
                if (first < w.times.answered or seconds(w.times.answered, first) > latest or strength <= 0) {
                    const was = m.at;
                    const drawn = !m.stale;
                    m.deinit();
                    m.state = .gone;
                    return if (drawn) was else null;
                }
                const answered = seconds(w.times.began, w.times.answered);
                t = if (m.less) answered else answered + r;
            },
        }
        m.flat.?.render(if (m.motion.began == never) .{} else m.motion.at(t), strength);
        m.stale = false;
        m.next_at = now + frameOf(m.at.w);
        return m.at;
    }

    /// The part of the picture that is in `clip`, over what is there.
    pub fn paint(m: *const Mark, s: zr.Surface, clip: zr.Rect) void {
        if (m.stale) return;
        const f = &(m.flat orelse return);
        zr.ops.blit(.simd, s, m.at.x, m.at.y, f.picture, f.picture.bounds(), clip, .over);
    }

    const never = std.math.inf(f32);
    fn rest(less: bool) mo.Motion {
        return .{ .idea = idea, .less = less, .began = never };
    }
    fn seconds(from: u64, to: u64) f32 {
        return @floatCast(@as(f64, @floatFromInt(to -| from)) / std.time.ns_per_s);
    }
};

const testing = std.testing;
const s_ns = std.time.ns_per_s;
const ms = std.time.ns_per_ms;

/// Steps a mark as a compositor does, and counts the pictures.
fn run(m: *Mark, from: u64, to: u64) usize {
    var n: usize = 0;
    var now = from;
    while (now < to) : (now += ms) n += @intFromBool(m.step(now) != null);
    return n;
}

test "login: still at rest, no more than 30 pictures a second, and still again after a no" {
    var m = Mark.login(testing.allocator, false);
    defer m.deinit();
    m.place(1280, 800, 1);
    try testing.expectEqual(1, run(&m, 0, s_ns));
    try testing.expect(m.due() == null);
    const at_rest = try testing.allocator.dupe(zr.Pixel, m.flat.?.picture.pixels);
    defer testing.allocator.free(at_rest);
    var now: u64 = 5 * s_ns;
    for (0..3) |_| {
        m.attempt(now);
        const n = run(&m, now, now + 3 * s_ns);
        try testing.expect(n > 80 and n <= 91);
        m.refused(now + 3 * s_ns);
        _ = run(&m, now + 3 * s_ns, now + 6 * s_ns);
        try testing.expect(m.due() == null);
        try testing.expectEqualSlices(zr.Pixel, at_rest, m.flat.?.picture.pixels);
        now += 3600 * s_ns;
    }
}

test "welcome: goes on from the login screen's last picture, fades, and gives its memory back" {
    const Case = struct { less: bool, check: u64, long: u64 };
    // The whole turn, if the check was over before it; what was left of one; and only the fade.
    for ([_]Case{ .{ .less = false, .check = 100, .long = 1300 }, .{ .less = false, .check = 730, .long = 900 }, .{ .less = true, .check = 730, .long = 400 } }) |case| {
        const less = case.less;
        var a = Mark.login(testing.allocator, less);
        defer a.deinit();
        a.place(1024, 768, 1);
        const began = 77 * s_ns;
        const answered = began + case.check * ms;
        a.attempt(began);
        _ = a.step(answered);

        var b = Mark.welcome(testing.allocator, less, .{ .began = began, .answered = answered });
        defer b.deinit();
        b.place(1024, 768, 1);
        try testing.expectEqual(a.at, b.at);
        // The desktop was ready 300 ms later.
        const first = answered + 300 * ms;
        try testing.expect(b.step(first) != null);
        for (a.flat.?.picture.pixels, b.flat.?.picture.pixels) |x, y| {
            for ([_]u5{ 0, 8, 16, 24 }) |k| try testing.expect(@abs(@as(i32, @intCast(x >> k & 255)) - @as(i32, @intCast(y >> k & 255))) <= 2);
        }
        _ = run(&b, first, first + (case.long - 200) * ms);
        try testing.expect(b.state != .gone);
        _ = run(&b, first + (case.long - 200) * ms, first + case.long * ms);
        try testing.expect(b.state == .gone and b.flat == null and b.due() == null);
        var s = try zr.Surface.init(testing.allocator, 1024, 768);
        defer s.deinit(testing.allocator);
        b.paint(s, s.bounds());
        for (s.pixels) |p| try testing.expectEqual(0, p);
    }
}

test "welcome: who does something meanwhile is rid of it in 0.15 s" {
    for ([_]u64{ 0, 40, 400, 900, 1100 }) |after| {
        var m = Mark.welcome(testing.allocator, false, .{ .began = s_ns, .answered = s_ns + 100 * ms });
        defer m.deinit();
        m.place(1280, 800, 1);
        const first = s_ns + 200 * ms;
        _ = run(&m, first, first + after * ms);
        const d = first + after * ms;
        m.dismiss(d);
        // Again changes nothing.
        _ = run(&m, d, d + 90 * ms);
        m.dismiss(d + 90 * ms);
        _ = run(&m, d + 90 * ms, d + 200 * ms);
        try testing.expect(m.state == .gone and m.flat == null);
    }
    // A login screen's stays.
    var m = Mark.login(testing.allocator, false);
    defer m.deinit();
    m.place(1280, 800, 1);
    m.dismiss(0);
    try testing.expect(run(&m, 0, s_ns) == 1 and m.flat != null);
}

test "welcome: nothing of it if the desktop comes late, or the times cannot be" {
    for ([_][3]u64{ .{ 10, 11, 12 }, .{ 11, 10, 12 }, .{ 10, 12, 11 } }) |t| {
        var m = Mark.welcome(testing.allocator, false, .{ .began = t[0] * s_ns, .answered = t[1] * s_ns });
        defer m.deinit();
        m.place(1280, 800, 1);
        try testing.expectEqual(0, run(&m, t[2] * s_ns, (t[2] + 2) * s_ns));
        try testing.expect(m.due() == null);
    }
}

test "no room, or a display of twice the scale" {
    var m = Mark.login(testing.allocator, false);
    defer m.deinit();
    m.place(640, 480, 1);
    try testing.expect(m.due() == null and m.step(1) == null);
    m.place(1920, 1080, 1);
    const one = m.at;
    m.place(3840, 2160, 2);
    try testing.expectEqual(one.scaled(2), m.at);
    _ = run(&m, 0, 100 * ms);
    m.attempt(s_ns);
    const n = run(&m, s_ns, 2 * s_ns);
    try testing.expect(n >= 19 and n <= 21);
}
