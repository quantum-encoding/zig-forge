//! The two demo clients under a scripted user (`goldens/session.txt`): they draw, take the
//! focus, move and resize. The frames are the goldens the QEMU exit test compares the real
//! display with. Input goes in as evdev records with the tablet's range, so the path from the
//! device's numbers to pixels is the one zigix runs.

const std = @import("std");
const zcomp = @import("zcomp");
const zr = @import("zraster");
const harness = @import("zraster_testing");
const demo = @import("zcomp_demo");
const goldens = @import("goldens");
const build_options = @import("build_options");
const world = @import("world.zig");
const World = world.World;
const input = zcomp.input;
const testing = std.testing;

const script = goldens.session;
/// At scale 1. Everything, the script's positions included, doubles at scale 2.
const out_w = 1280;
const out_h = 800;

const Session = struct {
    w: World,
    notes: demo.Notes,
    counter: demo.Counter,
    tablet: input.Decoder = .{ .range_x = .{ .max = 32767 }, .range_y = .{ .max = 32767 } },
    keyboard: input.Decoder = .{},
    scale: u32,

    fn init(s: *Session, scale: u16) !void {
        try s.w.init(.{ .w = out_w * @as(u32, scale), .h = out_h * @as(u32, scale), .scale = scale });
        s.scale = scale;
        s.tablet = .{ .range_x = .{ .max = 32767 }, .range_y = .{ .max = 32767 } };
        s.keyboard = .{};
        try s.notes.init(testing.allocator);
        try s.counter.init(testing.allocator);
        _ = try s.w.launch(&s.notes.ui, s.notes.options());
        _ = try s.w.launch(&s.counter.ui, s.counter.options());
    }

    fn deinit(s: *Session) void {
        s.w.deinit();
        s.notes.deinit();
        s.counter.deinit();
    }

    fn send(s: *Session, d: *input.Decoder, typ: u16, code: u16, value: i32) !void {
        var out: [input.Decoder.max_out]input.Event = undefined;
        for ([_][24]u8{ input.record(typ, code, value), input.record(input.ev_syn, 0, 0) }) |rec| {
            for (d.feed(&rec, &out)) |e| s.w.comp.input(e, s.w.now);
        }
        try s.w.run();
    }

    fn tap(s: *Session, code: u16) !void {
        try s.send(&s.keyboard, input.ev_key, code, 1);
        try s.send(&s.keyboard, input.ev_key, code, 0);
    }

    const Stroke = struct { code: u16, shift: bool };

    /// The key that types `ch`, found through the layout itself.
    fn strokeFor(ch: u8) !Stroke {
        for ([_]bool{ false, true }) |shift| {
            var code: u16 = 1;
            while (code < 128) : (code += 1) {
                const r = zcomp.keymap.resolve(code, .{ .shift = shift });
                if (std.mem.eql(u8, r.text(), &.{ch})) return .{ .code = code, .shift = shift };
            }
        }
        return error.NoSuchKey;
    }

    fn typeText(s: *Session, text: []const u8) !void {
        for (text) |ch| {
            const k = try strokeFor(ch);
            if (k.shift) try s.send(&s.keyboard, input.ev_key, zcomp.keymap.key.left_shift, 1);
            try s.tap(k.code);
            if (k.shift) try s.send(&s.keyboard, input.ev_key, zcomp.keymap.key.left_shift, 0);
        }
    }

    /// The smallest tablet value zcomp maps to output pixel `px`.
    fn tabletValue(px: u32, extent: u32) i32 {
        return @intCast((px * 32768 + extent - 1) / extent);
    }

    /// Play the script, giving each `shot` to `onShot`.
    fn play(s: *Session, ctx: anytype, onShot: fn (@TypeOf(ctx), []const u8, zr.Surface) anyerror!void) !void {
        var lines = std.mem.tokenizeScalar(u8, script, '\n');
        while (lines.next()) |line| {
            if (line[0] == '#') continue;
            const sp = std.mem.indexOfScalar(u8, line, ' ') orelse line.len;
            const arg = if (sp < line.len) line[sp + 1 ..] else "";
            const cmd = std.meta.stringToEnum(enum { to, down, up, type, enter, output, shot }, line[0..sp]) orelse return error.BadScript;
            switch (cmd) {
                .to => {
                    const c = std.mem.indexOfScalar(u8, arg, ' ') orelse return error.BadScript;
                    const x = try std.fmt.parseInt(u32, arg[0..c], 10) * s.scale;
                    const y = try std.fmt.parseInt(u32, arg[c + 1 ..], 10) * s.scale;
                    var out: [input.Decoder.max_out]input.Event = undefined;
                    _ = s.tablet.feed(&input.record(input.ev_abs, input.abs_x, tabletValue(x, out_w * s.scale)), &out);
                    try s.send(&s.tablet, input.ev_abs, input.abs_y, tabletValue(y, out_h * s.scale));
                    try testing.expect(s.w.comp.px >> 8 == x and s.w.comp.py >> 8 == y);
                },
                .down, .up => try s.send(&s.tablet, input.ev_key, input.btn_left, @intFromBool(cmd == .down)),
                .type => try s.typeText(arg),
                .enter => try s.tap(28),
                .output => {
                    const c = std.mem.indexOfScalar(u8, arg, ' ') orelse return error.BadScript;
                    const w = try std.fmt.parseInt(u32, arg[0..c], 10) * s.scale;
                    const h = try std.fmt.parseInt(u32, arg[c + 1 ..], 10) * s.scale;
                    try s.w.mem.scanout.resize(w, h);
                    s.w.comp.outputResized();
                },
                .shot => {
                    try s.w.run();
                    try s.w.expectWhole();
                    try onShot(ctx, arg, s.w.mem.scanout.front());
                },
            }
        }
    }
};

const shots = 7;
const scales = if (build_options.quick) [_]u16{1} else [_]u16{ 1, 2 };

const Shots = struct {
    names: [shots][]const u8 = undefined,
    frames: [shots]zr.Surface = undefined,
    n: usize = 0,

    fn keep(self: *Shots, name: []const u8, s: zr.Surface) anyerror!void {
        if (self.n == shots) return error.TooManyShots;
        self.frames[self.n] = try zr.Surface.init(testing.allocator, s.width, s.height);
        zr.ops.blit(.simd, self.frames[self.n], 0, 0, s, s.bounds(), s.bounds(), .src);
        self.names[self.n] = name;
        self.n += 1;
    }
    fn deinit(self: *Shots) void {
        for (self.frames[0..self.n]) |*f| f.deinit(testing.allocator);
    }
};

var taken: [2]Shots = .{ .{}, .{} };

fn frameScene(comptime which: usize, comptime i: usize) *const fn (std.mem.Allocator, zr.Surface) anyerror!void {
    return struct {
        fn render(_: std.mem.Allocator, s: zr.Surface) anyerror!void {
            zr.ops.blit(.simd, s, 0, 0, taken[which].frames[i], s.bounds(), s.bounds(), .src);
        }
    }.render;
}

test "goldens: two clients draw, take focus, move and resize, at scales 1 and 2" {
    var scenes: [2 * shots]harness.Scene = undefined;
    var names: [2 * shots][64]u8 = undefined;
    defer for (&taken) |*t| {
        t.deinit();
        t.* = .{};
    };
    inline for (scales, 0..) |scale, which| {
        var s: Session = undefined;
        try s.init(scale);
        defer s.deinit();
        try s.play(&taken[which], Shots.keep);
        try testing.expectEqual(@as(usize, shots), taken[which].n);
        inline for (0..shots) |i| {
            const at = which * shots + i;
            scenes[at] = .{
                .name = try std.fmt.bufPrint(&names[at], "session-{s}@{d}x", .{ taken[which].names[i], scale }),
                .width = taken[which].frames[i].width,
                .height = taken[which].frames[i].height,
                .render = frameScene(which, i),
            };
        }
    }
    try harness.check(testing.allocator, scenes[0 .. scales.len * shots], goldens.manifest, build_options.update_goldens, "goldens");
}

fn ignore(_: void, _: []const u8, _: zr.Surface) anyerror!void {}

test "the script does what the goldens show" {
    var s: Session = undefined;
    try s.init(1);
    defer s.deinit();
    try s.play({}, ignore);
    // Two notes typed before the counter was clicked, one after.
    try testing.expectEqual(@as(usize, 3), s.notes.n);
    try testing.expectEqualStrings("Second, with Shift!", s.notes.items[1]);
    try testing.expectEqualStrings("raised", s.notes.items[2]);
    try testing.expectEqual(@as(i32, 2), s.counter.count);
    const notes = s.w.programs.items[0].client.windows.get(1).?;
    const counter = s.w.programs.items[1].client.windows.get(1).?;
    // Dragged by (-250, 130) from its first place, then its corner by (120, 80).
    try testing.expect(counter.x == 409 - 250 and counter.y == 53 + 130);
    try testing.expect(counter.w == 280 + 120 and counter.h == 180 + 80);
    try testing.expect(s.w.comp.focused == notes);
    try testing.expect(s.w.comp.stack.items[1] == notes);
    // Escape goes to the focused program's own handler, and to no other program.
    try s.tap(1);
    try testing.expect(s.notes.quit and !s.counter.quit);
}
