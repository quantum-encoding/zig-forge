//! Game controllers: what the one last used is doing now, and presses worked out from that. A
//! program asks once a frame, on the main thread. Everything but `read` works without hardware, so
//! a test can play through a `Pad` it fills in itself.

const std = @import("std");
const builtin = @import("builtin");
const objc = @import("macos/objc.zig");
const Id = objc.Id;
const msg = objc.msg;

/// Buttons by where they are, as on an Xbox controller; a PlayStation's cross is `a`.
pub const Button = enum(u4) { a, b, x, y, left_shoulder, right_shoulder, left_trigger, right_trigger, up, down, left, right, menu, options, left_stick, right_stick };
pub const Buttons = std.EnumSet(Button);

/// Which letters and shapes are printed on it.
pub const Kind = enum { letters, shapes };

pub const Pad = struct {
    kind: Kind = .letters,
    /// Right and up are positive, at most 1 long, and exactly 0 at rest.
    left: [2]f32 = .{ 0, 0 },
    right: [2]f32 = .{ 0, 0 },
    down: Buttons = .empty,
};

/// The controller in use, or null when there is none. macOS reports nothing while another program
/// is in front.
pub fn read() ?Pad {
    if (comptime builtin.os.tag != .macos) return null;
    const pool = objc.Pool.begin();
    defer pool.end();
    const c = msg(?Id, objc.class("GCController"), "current", .{}) orelse return null;
    const g = msg(?Id, c, "extendedGamepad", .{}) orelse return null;
    var p = Pad{};
    const maker = objc.utf8Of(msg(Id, c, "productCategory", .{}));
    if (std.mem.startsWith(u8, maker, "Dual")) p.kind = .shapes;
    p.left = stick(msg(Id, g, "leftThumbstick", .{}));
    p.right = stick(msg(Id, g, "rightThumbstick", .{}));
    const dpad = msg(Id, g, "dpad", .{});
    inline for (names) |n| {
        const from = if (n[2]) dpad else g;
        // Some controllers lack the last few.
        if (msg(?Id, from, n[1], .{})) |b| if (msg(objc.Bool, b, "isPressed", .{}) != 0) p.down.insert(n[0]);
    }
    return p;
}

/// Each button, the property it is, and whether that is the direction pad's.
const names = .{
    .{ Button.a, "buttonA", false },
    .{ Button.b, "buttonB", false },
    .{ Button.x, "buttonX", false },
    .{ Button.y, "buttonY", false },
    .{ Button.left_shoulder, "leftShoulder", false },
    .{ Button.right_shoulder, "rightShoulder", false },
    .{ Button.left_trigger, "leftTrigger", false },
    .{ Button.right_trigger, "rightTrigger", false },
    .{ Button.menu, "buttonMenu", false },
    .{ Button.options, "buttonOptions", false },
    .{ Button.left_stick, "leftThumbstickButton", false },
    .{ Button.right_stick, "rightThumbstickButton", false },
    .{ Button.up, "up", true },
    .{ Button.down, "down", true },
    .{ Button.left, "left", true },
    .{ Button.right, "right", true },
};

fn stick(s: Id) [2]f32 {
    return rounded(.{ msg(f32, msg(Id, s, "xAxis", .{}), "value", .{}), msg(f32, msg(Id, s, "yAxis", .{}), "value", .{}) });
}

/// A worn stick rests a little off its middle: near it is 0, and from there it grows evenly to 1.
pub fn rounded(v: [2]f32) [2]f32 {
    const dead = 0.18;
    const full = 0.95;
    const n = @sqrt(v[0] * v[0] + v[1] * v[1]);
    if (!(n > dead)) return .{ 0, 0 };
    const k = @min((n - dead) / (full - dead), 1) / n;
    return .{ v[0] * k, v[1] * k };
}

/// Presses, from one frame to the next. The left stick also counts as the direction pad does in
/// `steps`, and a held direction repeats.
pub const Presses = struct {
    before: Buttons = .empty,
    way: [2]i8 = .{ 0, 0 },
    held: f32 = 0,

    pub const Now = struct {
        /// Went down since the last frame.
        pressed: Buttons = .empty,
        /// One step right or down, from the stick alone and from the pad alone.
        stick: [2]i8 = .{ 0, 0 },
    };

    const first_repeat = 0.38;
    const next_repeat = 0.11;

    /// Null forgets what was held, so that nothing is pressed when a controller comes back.
    pub fn next(p: *Presses, pad: ?Pad, dt: f32) Now {
        const q = pad orelse {
            p.* = .{ .before = .full };
            return .{};
        };
        var now = Now{ .pressed = q.down.differenceWith(p.before) };
        p.before = q.down;
        // Easier to stay in a direction than to enter it, so a stick held between two does not flutter.
        const way = [2]i8{ lean(q.left[0], p.way[0]), lean(-q.left[1], p.way[1]) };
        if (way[0] != p.way[0] or way[1] != p.way[1]) {
            p.way = way;
            p.held = 0;
            now.stick = way;
        } else if (way[0] != 0 or way[1] != 0) {
            p.held += dt;
            if (p.held >= first_repeat) {
                p.held -= next_repeat;
                now.stick = way;
            }
        }
        return now;
    }
    fn lean(x: f32, was: i8) i8 {
        const s: i8 = if (x > 0) 1 else -1;
        return if (@abs(x) > @as(f32, if (was == s) 0.35 else 0.55)) s else 0;
    }
};

test "a stick rests at nothing, reaches the edge, and steps once and then again when held" {
    const t = std.testing;
    try t.expectEqual([2]f32{ 0, 0 }, rounded(.{ 0.1, -0.1 }));
    try t.expectApproxEqAbs(@as(f32, 1), rounded(.{ 0.96, 0 })[0], 1e-6);
    try t.expectEqual([2]f32{ 0, 0 }, rounded(.{ std.math.nan(f32), 0 }));
    var p = Presses{};
    const held = Pad{ .left = .{ 0.9, 0 } };
    var steps: usize = 0;
    for (0..60) |_| steps += @intCast(p.next(held, 1.0 / 60.0).stick[0]);
    // At once, then after 0.38 s, then every 0.11 s: 0.38, 0.49, .. 0.93.
    try t.expectEqual(7, steps);
    // Letting it slip half way back is not a new step.
    try t.expectEqual([2]i8{ 0, 0 }, p.next(.{ .left = .{ 0.4, 0 } }, 0.001).stick);
    try t.expectEqual([2]i8{ 0, 0 }, p.next(.{}, 0.001).stick);
    try t.expectEqual([2]i8{ 0, -1 }, p.next(.{ .left = .{ 0, 1 } }, 0.001).stick);
}

test "a button is pressed once, and not by a controller that arrives with it down" {
    const t = std.testing;
    var p = Presses{};
    const a = Pad{ .down = .initOne(.a) };
    try t.expect(p.next(a, 0.01).pressed.contains(.a));
    try t.expect(!p.next(a, 0.01).pressed.contains(.a));
    _ = p.next(.{}, 0.01);
    try t.expect(p.next(a, 0.01).pressed.contains(.a));
    _ = p.next(null, 0.01);
    try t.expect(!p.next(a, 0.01).pressed.contains(.a));
}

test "Apple's framework has every property that is read" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const has = struct {
        fn f(comptime class: [:0]const u8, comptime name: [:0]const u8) !void {
            errdefer std.debug.print("{s} has no {s}\n", .{ class, name });
            try std.testing.expect(msg(objc.Bool, objc.class(class), "instancesRespondToSelector:", .{objc.sel(name)}) != 0);
        }
    }.f;
    try std.testing.expect(msg(objc.Bool, objc.class("GCController"), "respondsToSelector:", .{objc.sel("current")}) != 0);
    inline for (.{ "extendedGamepad", "productCategory" }) |n| try has("GCController", n);
    inline for (.{ "leftThumbstick", "rightThumbstick", "dpad" }) |n| try has("GCExtendedGamepad", n);
    inline for (names) |n| try has(if (n[2]) "GCControllerDirectionPad" else "GCExtendedGamepad", n[1]);
    inline for (.{ "xAxis", "yAxis" }) |n| try has("GCControllerDirectionPad", n);
    try has("GCControllerAxisInput", "value");
    try has("GCControllerButtonInput", "isPressed");
    _ = read();
}
