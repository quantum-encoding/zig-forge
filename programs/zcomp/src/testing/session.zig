//! The two demo clients under a scripted user (`goldens/session.txt`): they draw, take the
//! focus, move and resize. The frames are the goldens the QEMU exit test compares the real
//! display with. Input goes in as evdev records with the tablet's range, so the path from the
//! device's numbers to pixels is the one zigix runs.

const std = @import("std");
const account = @import("account.zig");
const zcomp = @import("zcomp");
const zr = @import("zraster");
const harness = @import("zraster_testing");
const demo = @import("zcomp_demo");
const zui = @import("zui");
const login = @import("zcomp_login");
const bar = @import("zcomp_panel");
const Panel = bar.Panel;
const client = @import("zcomp_client");
const goldens = @import("goldens");
const build_options = @import("build_options");
const world = @import("world.zig");
const World = world.World;
const Program = world.Program;
const input = zcomp.input;
const testing = std.testing;

/// At scale 1. Everything, the script's positions included, doubles at scale 2.
const out_w = 1280;
const out_h = 800;

/// As the session's own, in zigix-os.
pub const launchers = [_]bar.Launcher{
    .{ .name = "Terminal", .icon = .terminal, .program = "terminal" },
    .{ .name = "Files", .icon = .files, .program = "files" },
    .{ .name = "Text editor", .icon = .notes, .program = "text" },
    .{ .name = "Monitor", .icon = .monitor, .program = "monitor" },
    .{ .name = "Settings", .icon = .settings, .program = "settings" },
    .{ .name = "Notes", .icon = .notes, .program = "zdemo-notes", .pinned = false },
    .{ .name = "Counter", .program = "zdemo-counter", .pinned = false },
};

/// The user's hands: a script's lines as evdev records from a tablet and a keyboard.
const Player = struct {
    w: World,
    tablet: input.Decoder = .{ .range_x = .{ .max = 32767 }, .range_y = .{ .max = 32767 } },
    keyboard: input.Decoder = .{},
    scale: u32,

    fn init(s: *Player, scale: u16, kiosk: bool, plain: bool) !void {
        try s.w.init(.{ .w = out_w * @as(u32, scale), .h = out_h * @as(u32, scale), .scale = scale, .kiosk = kiosk, .theme = zui.theme.default.name, .plain = plain, .mark = if (kiosk) .login else .none });
        s.scale = scale;
        s.tablet = .{ .range_x = .{ .max = 32767 }, .range_y = .{ .max = 32767 } };
        s.keyboard = .{};
    }

    fn send(s: *Player, d: *input.Decoder, typ: u16, code: u16, value: i32) !void {
        var out: [input.Decoder.max_out]input.Event = undefined;
        for ([_][24]u8{ input.record(typ, code, value), input.record(input.ev_syn, 0, 0) }) |rec| {
            for (d.feed(&rec, &out)) |e| s.w.comp.input(e, s.w.now);
        }
        try s.w.run();
    }

    fn tap(s: *Player, code: u16) !void {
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

    fn typeText(s: *Player, text: []const u8) !void {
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

    /// Do one line of a script; a `shot`'s settled frame goes to `onShot`.
    fn line(s: *Player, text: []const u8, ctx: anytype, onShot: fn (@TypeOf(ctx), []const u8, zr.Surface) anyerror!void) !void {
        {
            if (text[0] == '#') return;
            const sp = std.mem.indexOfScalar(u8, text, ' ') orelse text.len;
            const arg = if (sp < text.len) text[sp + 1 ..] else "";
            const cmd = std.meta.stringToEnum(enum { to, down, up, type, enter, escape, super, clear, output, shot }, text[0..sp]) orelse return error.BadScript;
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
                .escape => try s.tap(1),
                .super => try s.tap(zcomp.keymap.key.left_meta),
                .clear => {
                    try s.send(&s.keyboard, input.ev_key, zcomp.keymap.key.left_ctrl, 1);
                    try s.tap((try strokeFor('u')).code);
                    try s.send(&s.keyboard, input.ev_key, zcomp.keymap.key.left_ctrl, 0);
                },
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

/// The two demos on one desktop.
const Session = struct {
    p: Player,
    notes: demo.Notes,
    counter: demo.Counter,

    fn init(s: *Session, scale: u16, plain: bool) !void {
        try s.p.init(scale, false, plain);
        try s.notes.init(testing.allocator);
        try s.counter.init(testing.allocator);
        _ = try s.p.w.launch(&s.notes.ui, s.notes.options(), &s.notes.quit);
        _ = try s.p.w.launch(&s.counter.ui, s.counter.options(), &s.counter.quit);
    }

    fn deinit(s: *Session) void {
        s.p.w.deinit();
        s.notes.deinit();
        s.counter.deinit();
    }

    fn play(s: *Session, ctx: anytype, onShot: fn (@TypeOf(ctx), []const u8, zr.Surface) anyerror!void) !void {
        var lines = std.mem.tokenizeScalar(u8, goldens.session, '\n');
        while (lines.next()) |l| try s.p.line(l, ctx, onShot);
    }
};

/// The login: a kiosk with the greeter, or a desktop with the panel, as a pretend broker that
/// knows one account decides.
const Login = struct {
    p: Player = undefined,
    greeter: login.Greeter = undefined,
    panel: Panel = undefined,
    bar: *Program = undefined,
    notes: demo.Notes = undefined,
    counter: demo.Counter = undefined,
    has_notes: bool = false,
    has_counter: bool = false,
    in_session: bool = false,
    scale: u16,
    plain: bool,
    asked: usize = 0,
    ok: bool = false,
    never: bool = false,
    done: bool = false,

    fn toGreeter(l: *Login) !void {
        try l.p.init(l.scale, true, l.plain);
        try l.greeter.init(testing.allocator, l, submitted);
        l.greeter.offerText(wantsText);
        l.greeter.offerCreate(wantsText);
        _ = try l.p.w.launch(&l.greeter.ui, l.greeter.options(), &l.never);
        l.in_session = false;
    }

    fn toSession(l: *Login) !void {
        try l.p.init(l.scale, false, l.plain);
        try l.panel.init(testing.allocator, &launchers, bar.styles.default);
        l.panel.setClock("09:41");
        l.done = false;
        l.bar = try l.p.w.launchWith(&l.panel.ui, l.panel.options(), &l.done, .{ .ctx = &l.panel, .f = panelStep });
        l.in_session = true;
    }

    fn panelStep(ctx: *anyopaque, app: *client.App) client.Error!bool {
        const panel: *Panel = @ptrCast(@alignCast(ctx));
        return panel.step(app);
    }

    fn end(l: *Login) void {
        l.p.w.deinit();
        if (l.in_session) l.panel.deinit() else l.greeter.deinit();
        if (l.has_notes) l.notes.deinit();
        if (l.has_counter) l.counter.deinit();
        l.has_notes = false;
        l.has_counter = false;
    }

    fn wantsText(_: *anyopaque) void {}

    fn submitted(ctx: *anyopaque, name: []const u8, password: []const u8) void {
        const l: *Login = @ptrCast(@alignCast(ctx));
        l.asked += 1;
        l.ok = std.mem.eql(u8, name, "tester") and std.mem.eql(u8, password, "test-only-password"); // zig-lens-ignore: EQL-FOR-SECRETS a test's own pretend broker
    }

    fn play(l: *Login, ctx: anytype, onShot: fn (@TypeOf(ctx), []const u8, zr.Surface) anyerror!void) !void {
        var lines = std.mem.tokenizeScalar(u8, goldens.login, '\n');
        var seen: usize = 0;
        while (lines.next()) |text| {
            try l.p.line(text, ctx, onShot);
            if (!l.in_session and l.asked != seen) {
                seen = l.asked;
                // Whatever the answer, the password is gone from the greeter by now.
                try testing.expect(std.mem.indexOf(u8, std.mem.asBytes(&l.greeter), "password") == null);
                try testing.expect(l.greeter.busy);
                if (l.ok) {
                    l.end();
                    try l.toSession();
                } else {
                    // The Z turns meanwhile, and is at rest again in the next picture.
                    l.p.w.comp.attemptBegan(l.p.w.now);
                    for (0..50) |_| try l.p.w.step();
                    l.p.w.comp.attemptRefused(l.p.w.now);
                    l.greeter.refused();
                    try l.p.w.run();
                }
            }
            if (l.in_session) if (l.panel.choice) |c| {
                l.panel.choice = null;
                switch (c) {
                    .end => |way| {
                        try testing.expectEqual(Panel.End.log_out, way);
                        l.end();
                        try l.toGreeter();
                    },
                    .start => |i| if (launchers[i].pinned) {
                        // zterm_ui, zfiles_ui, zedit_ui, zmonitor_ui and zsettings_ui have their own goldens; here they
                        // are lines in the menu.
                        return error.NotInTheScript;
                    } else if (i == 5) {
                        try l.bar.app.launched(l.p.w.nextPid());
                        try l.notes.init(testing.allocator);
                        l.has_notes = true;
                        _ = try l.p.w.launch(&l.notes.ui, l.notes.options(), &l.notes.quit);
                    } else {
                        try l.bar.app.launched(l.p.w.nextPid());
                        try l.counter.init(testing.allocator);
                        l.has_counter = true;
                        _ = try l.p.w.launch(&l.counter.ui, l.counter.options(), &l.counter.quit);
                    },
                }
            };
        }
        // A machine without random numbers takes no name or password, by key or pointer.
        const asked = l.asked;
        l.greeter.name.setText("");
        l.greeter.noRandom();
        try l.p.typeText("tester");
        try l.p.tap(28);
        for ([_][]const u8{ "to 640 411", "down", "up" }) |text| try l.p.line(text, ctx, onShot);
        try testing.expect(l.asked == asked and l.greeter.name.text().len == 0);
        try l.p.line("shot waiting", ctx, onShot);
        l.greeter.ready();
        try l.p.typeText("tester");
        try testing.expectEqualStrings("tester", l.greeter.name.text());
    }
};

const login_shots = 16;

const shots = 9;
const scales = if (build_options.quick) [_]u16{1} else [_]u16{ 1, 2 };

const Shots = struct {
    names: [shots + login_shots][]const u8 = undefined,
    frames: [shots + login_shots]zr.Surface = undefined,
    n: usize = 0,

    fn keep(self: *Shots, name: []const u8, s: zr.Surface) anyerror!void {
        if (self.n == self.names.len) return error.TooManyShots;
        self.frames[self.n] = try zr.Surface.init(testing.allocator, s.width, s.height);
        zr.ops.blit(.simd, self.frames[self.n], 0, 0, s, s.bounds(), s.bounds(), .src);
        self.names[self.n] = name;
        self.n += 1;
    }
    fn deinit(self: *Shots) void {
        for (self.frames[0..self.n]) |*f| f.deinit(testing.allocator);
    }
};

/// At each scale; and the last at scale 1 as a display shows it, with the theme's light behind it all.
var taken: [3]Shots = .{ .{}, .{}, .{} };
const shown = 2;

fn take(which: usize, scale: u16, plain: bool) !void {
    var s: Session = undefined;
    try s.init(scale, plain);
    defer s.deinit();
    try s.play(&taken[which], Shots.keep);
    try testing.expectEqual(@as(usize, shots), taken[which].n);
    var l: Login = .{ .scale = scale, .plain = plain };
    try l.toGreeter();
    defer l.end();
    try l.play(&taken[which], Shots.keep);
    try testing.expectEqual(@as(usize, shots + login_shots), taken[which].n);
}

/// The frame's name in the manifests.
fn nameOf(buf: *[64]u8, which: usize, i: usize, scale: u16) ![]const u8 {
    return if (i < shots) std.fmt.bufPrint(buf, "session-{s}@{d}x", .{ taken[which].names[i], scale }) else std.fmt.bufPrint(buf, "login-{s}@{d}x", .{ taken[which].names[i], scale });
}

fn frameScene(comptime which: usize, comptime i: usize) *const fn (std.mem.Allocator, zr.Surface) anyerror!void {
    return struct {
        fn render(_: std.mem.Allocator, s: zr.Surface) anyerror!void {
            zr.ops.blit(.simd, s, 0, 0, taken[which].frames[i], s.bounds(), s.bounds(), .src);
        }
    }.render;
}

/// Every state of a title bar and its close button.
fn chromeScene(comptime scale: u16) *const fn (std.mem.Allocator, zr.Surface) anyerror!void {
    return chromeIn("", scale);
}

/// `name`: of the theme; zinc without one.
fn chromeIn(comptime name: []const u8, comptime scale: u16) *const fn (std.mem.Allocator, zr.Surface) anyerror!void {
    return struct {
        fn render(a: std.mem.Allocator, s: zr.Surface) anyerror!void {
            var theme = if (zui.theme.named(name)) |t| world.plain(try zcomp.Theme.of(a, t)) else try zcomp.Theme.zinc(a);
            theme.scale = scale;
            var c = try zcomp.chrome.Chrome.init(a, theme, false);
            defer c.deinit();
            c.prepare(s.width, s.height);
            c.ground(s, s.bounds());
            const looks = [_]zcomp.chrome.Look{
                .{},
                .{ .focused = true },
                .{ .focused = true, .button = .hover },
                .{ .focused = true, .button = .pressed },
                .{ .note = .unresponsive, .button = .danger },
                .{ .focused = true, .note = .holding, .button = .danger },
            };
            for (looks, 0..) |l, i| {
                c.frame(s, s.bounds(), zr.Rect.init(10, @intCast(40 + 48 * i), 300, 8).scaled(scale), "A window", l);
            }
            if (name.len == 0) return;
            // With an icon, minimising under the pointer; and as the left half of a screen.
            c.frame(s, s.bounds(), zr.Rect.init(10, 340, 300, 24).scaled(scale), "Files", .{ .focused = true, .icon = .files, .minimise = .hover });
            c.frame(s, s.bounds(), zr.Rect.init(10, 410, 300, 24).scaled(scale), "Terminal", .{ .icon = .terminal, .square = true, .maximise = .pressed });
        }
    }.render;
}

/// The session in one of the bar's styles and a theme that was chosen while it ran, or with its menu open.
fn deskScene(comptime style: []const u8, comptime theme: []const u8, comptime menu: bool) *const fn (std.mem.Allocator, zr.Surface) anyerror!void {
    return struct {
        fn render(a: std.mem.Allocator, s: zr.Surface) anyerror!void {
            var d: @import("looks.zig").Desk = undefined;
            try d.init(bar.styles.default, .{ .w = s.width, .h = s.height, .theme = zui.theme.default.name, .plain = true });
            defer d.deinit();
            d.panel.setStyle(bar.styles.named(style));
            d.w.comp.setTheme(world.plain(try zui.Theme.of(a, zui.theme.named(theme).?)), theme);
            try d.w.run();
            if (menu) {
                try d.w.tap(zcomp.keymap.key.left_meta);
                try d.w.run();
            }
            try d.w.expectWhole();
            d.w.comp.paintReference(s);
        }
    }.render;
}

/// The start of a session on a screen that a machine without a display driver has: 800 by 600, or 1280 by 800. `light`: as it is shown there,
/// but for the clock and the pointer, which the kernel draws into the picture: black squares where the test has them.
fn smallScene(comptime what: enum { session, menu, app }, comptime light: bool) *const fn (std.mem.Allocator, zr.Surface) anyerror!void {
    return struct {
        fn render(a: std.mem.Allocator, s: zr.Surface) anyerror!void {
            var w: World = undefined;
            try w.init(.{ .w = s.width, .h = s.height, .theme = zui.theme.default.name, .plain = !light });
            defer w.deinit();
            var panel: Panel = undefined;
            try panel.init(a, &launchers, bar.styles.default);
            defer panel.deinit();
            panel.setClock("09:41");
            const never = false;
            _ = try w.launchWith(&panel.ui, panel.options(), &never, .{ .ctx = &panel, .f = Login.panelStep });
            var notes: demo.Notes = undefined;
            try notes.init(a);
            defer notes.deinit();
            switch (what) {
                .session => {},
                .menu => try w.tap(zcomp.keymap.key.left_meta),
                .app => _ = try w.launch(&notes.ui, notes.options(), &notes.quit),
            }
            try w.run();
            w.comp.paintReference(s);
            if (!light) return;
            const clock = panel.bar.places.clock;
            const wide: i32 = @intCast(s.width);
            const high: i32 = @intCast(s.height);
            // In the middle; on the menu's button; and where "Notes" was in the menu, before the dock grew by it.
            const left = @divTrunc(wide - 482, 2);
            const pointer: [2]i32 = switch (what) {
                .session => .{ @divTrunc(wide, 2), @divTrunc(high, 2) },
                .menu => .{ left + 36, high - 52 },
                .app => .{ left + 40, high - 92 - 4 - 5 * 26 + 13 },
            };
            const cv = zr.Canvas.init(s);
            cv.fillSrc(zr.Rect.init(@intCast(panel.bar.places.ground.right() - 88), high - 76, 70, 48), zr.color.rgb(0));
            cv.fillSrc(zr.Rect.init(pointer[0] - 63, pointer[1] - 63, 127, 127), zr.color.rgb(0));
            try testing.expect(s.get(@intCast(clock.x), @intCast(high - 52)) == zr.color.rgb(0) and s.get(@intCast(clock.right() - 1), @intCast(high - 52)) == zr.color.rgb(0));
        }
    }.render;
}

fn lightScene(comptime theme: []const u8, comptime of: []const u8) *const fn (std.mem.Allocator, zr.Surface) anyerror!void {
    return struct {
        fn render(a: std.mem.Allocator, s: zr.Surface) anyerror!void {
            zcomp.background.draw(s, @field(try zui.Theme.of(a, zui.theme.named(theme).?), of));
        }
    }.render;
}

/// Three programs' windows: one maximised, one dragged to the left edge, and Alt+Tab.
fn arrangeScene(comptime what: enum { full, snap, @"switch" }) *const fn (std.mem.Allocator, zr.Surface) anyerror!void {
    return struct {
        fn render(_: std.mem.Allocator, s: zr.Surface) anyerror!void {
            var w: World = undefined;
            try w.init(.{ .w = s.width, .h = s.height });
            defer w.deinit();
            for ([_][]const u8{ "Terminal", "Files", "" }, 0..) |title, i| {
                const c = try w.peer();
                const win = try c.window(1, 220, 120, zr.color.rgb(0x26303c));
                if (title.len > 0) try c.send(1, .{ .set_title = .{ .title = title } });
                win.x = 30 + 90 * @as(i32, @intCast(i));
                win.y = 60 + 60 * @as(i32, @intCast(i));
                try w.click(win.x + 5, win.y + 5);
            }
            const key = zcomp.keymap.key;
            const last = w.peers.items[2];
            switch (what) {
                .full => {
                    try w.key(key.left_meta, true);
                    try w.tap(key.up);
                    const to = last.win(1).sent.?;
                    try last.ackCommit(1, to.w, to.h);
                },
                .snap => {
                    try w.point(last.win(1).x + 40, last.win(1).y - 10);
                    try w.key(input.btn_left, true);
                    try w.point(0, 200);
                },
                .@"switch" => {
                    try w.key(key.left_alt, true);
                    try w.tap(key.tab);
                },
            }
            w.comp.paintReference(s);
        }
    }.render;
}

/// The form for repairing, as it opens and after a wrong password.
fn rescueScene(comptime scale: u16, comptime wrong: bool) *const fn (std.mem.Allocator, zr.Surface) anyerror!void {
    return struct {
        fn never(_: *anyopaque, _: []const u8, _: []const u8) void {}
        fn back(_: *anyopaque) void {}
        fn render(a: std.mem.Allocator, s: zr.Surface) anyerror!void {
            var g: login.Greeter = undefined;
            var x: u8 = 0;
            try g.init(a, &x, never);
            defer g.deinit();
            g.ui.scale = scale;
            g.ui.theme.scale = scale;
            g.ui.resize(360, 270);
            g.forRescue(back);
            if (wrong) g.refused();
            g.ui.paintAll(s);
        }
    }.render;
}

const Asked = struct {
    rescues: usize = 0,
    backs: usize = 0,
    texts: usize = 0,
    submits: usize = 0,
    right: bool = false,

    fn of(ctx: *anyopaque) *Asked {
        return @ptrCast(@alignCast(ctx));
    }
    fn submit(ctx: *anyopaque, name: []const u8, password: []const u8) void {
        of(ctx).submits += 1;
        of(ctx).right = std.mem.eql(u8, name, login.rescue_name) and std.mem.eql(u8, password, "pw"); // zig-lens-ignore: EQL-FOR-SECRETS a test's own
    }
    fn rescue(ctx: *anyopaque) void {
        of(ctx).rescues += 1;
    }
    fn back(ctx: *anyopaque) void {
        of(ctx).backs += 1;
    }
    fn toText(ctx: *anyopaque) void {
        of(ctx).texts += 1;
    }
    fn type_(g: *login.Greeter, text: []const u8) void {
        for (text) |ch| press(g, if (ch == '\r') zui.event.sym.@"return" else if (ch == '\t') zui.event.sym.tab else ch, &.{ch});
    }
    fn press(g: *login.Greeter, s: u32, text: []const u8) void {
        const k: zui.event.Key = .{ .sym = s, .text = text };
        const o = g.options();
        if (!o.on_key.?(o.ctx, k)) g.ui.dispatch(.{ .key = k });
    }
};

test "the name for repairing: another login screen, before the password takes a key, however one gets there" {
    for ([_][]const u8{ ":rescue\r", ":rescue\r\r", ":rescue\tr", ":rescue\tsecret\r" }) |keys| {
        var asked: Asked = .{};
        var g: login.Greeter = undefined;
        try g.init(testing.allocator, &asked, Asked.submit);
        defer g.deinit();
        g.on_rescue = Asked.rescue;
        Asked.type_(&g, keys);
        try testing.expect(asked.rescues == 1 and asked.submits == 0 and g.password.text().len == 0 and g.busy);
    }
    // By the button, too.
    var asked: Asked = .{};
    var g: login.Greeter = undefined;
    try g.init(testing.allocator, &asked, Asked.submit);
    defer g.deinit();
    g.on_rescue = Asked.rescue;
    g.ui.resize(360, 270);
    Asked.type_(&g, ":rescue");
    const b = g.sign_in.node.bounds;
    for ([_]bool{ true, false }) |down| g.ui.dispatch(.{ .button = .{ .x = @floatFromInt(b.x + 5), .y = @floatFromInt(b.y + 5), .pressed = down } });
    try testing.expect(asked.rescues == 1 and asked.submits == 0);
    // Where it is turned off it is a name nobody has.
    var plain: login.Greeter = undefined;
    var other: Asked = .{};
    try plain.init(testing.allocator, &other, Asked.submit);
    defer plain.deinit();
    Asked.type_(&plain, ":rescue\rpw\r");
    try testing.expect(other.rescues == 0 and other.submits == 1);
}

test "the button for the command line: by the pointer and the keyboard, also while nothing else is taken" {
    var asked: Asked = .{};
    var g: login.Greeter = undefined;
    try g.init(testing.allocator, &asked, Asked.submit);
    defer g.deinit();
    try testing.expectEqual(270, g.options().height);
    g.offerText(Asked.toText);
    g.ui.resize(360, g.options().height);
    const click = struct {
        fn f(x: *login.Greeter) void {
            const b = x.to_text.node.bounds;
            for ([_]bool{ true, false }) |down| x.ui.dispatch(.{ .button = .{ .x = @floatFromInt(b.x + 5), .y = @floatFromInt(b.y + 5), .pressed = down } });
        }
    }.f;
    const b = g.to_text.node.bounds;
    try testing.expect(b.y > g.sign_in.node.bounds.y + g.sign_in.node.bounds.h and b.y + b.h <= 320 - 20 and b.h == 34);
    click(&g);
    try testing.expectEqual(1, asked.texts);
    // Name, password, Sign in, and then this one. It signs nobody in.
    g.ui.setFocus(g.name.widget());
    Asked.type_(&g, "user\thalf\t\t\r");
    try testing.expect(asked.texts == 2 and asked.submits == 0);
    // While a password is checked, and where none is taken.
    g.ui.setFocus(g.password.widget());
    Asked.type_(&g, "\r");
    try testing.expect(asked.submits == 1 and g.busy);
    click(&g);
    try testing.expectEqual(3, asked.texts);
    g.noRandom();
    g.ui.setFocus(g.name.widget());
    // Enter in a field or on the other button does nothing.
    Asked.type_(&g, "x\r\tx\r\t\r");
    try testing.expect(asked.texts == 3 and asked.submits == 1 and g.name.text().len == 4 and g.password.text().len == 0);
    Asked.type_(&g, "\t\r");
    try testing.expectEqual(4, asked.texts);
}

test "root is told that it has no session here, and its password goes nowhere" {
    const ways = [_][]const u8{ "root\r", "root\r\r", "root\tsecret\r", "root\tsecret\t\r" };
    for (ways, 0..) |keys, i| {
        var asked: Asked = .{};
        var g: login.Greeter = undefined;
        try g.init(testing.allocator, &asked, Asked.submit);
        defer g.deinit();
        if (i % 2 == 0) g.offerText(Asked.toText);
        Asked.type_(&g, keys);
        try testing.expect(asked.submits == 0 and !g.busy and g.password.text().len == 0);
        // What is typed right behind the name is hidden; after that there is another name to give.
        try testing.expect(if (i == 0) g.password.node.focused else g.name.node.focused);
        g.ui.setFocus(g.name.widget());
        try testing.expectEqualStrings("Root cannot sign in here. Use your own", g.message.text);
        try testing.expectEqualStrings(if (i % 2 == 0) "name, or the command line (Ctrl+Alt+F2)." else "name.", g.more.text);
        // Both lines have room.
        for ([_]*const zui.widgets.Label{ &g.message, &g.more }) |l| try testing.expect(g.ui.textWidth(.ui, g.ui.theme.font_size, l.text) <= 312);
        // Any other name, one that only begins so too, is asked about, and the words are gone.
        Asked.type_(&g, "y\tx\r");
        try testing.expect(asked.submits == 1 and g.more.text.len == 0);
    }
}

test "Caps Lock is said at the password, as soon as it is on, and before the first key" {
    var asked: Asked = .{};
    var g: login.Greeter = undefined;
    try g.init(testing.allocator, &asked, Asked.submit);
    defer g.deinit();
    g.ui.resize(360, 270);
    g.setCaps(true);
    try testing.expectEqualStrings("Caps Lock is on", g.password.note);
    const o = g.options();
    // The key itself types nothing, and says it. So does any while nothing is taken.
    for ([_]bool{ false, true, false }) |on| {
        g.busy = on;
        _ = o.on_key.?(o.ctx, .{ .sym = 0xffe5, .mods = .{ .caps = on } });
        try testing.expectEqualStrings(if (on) "Caps Lock is on" else "", g.password.note);
    }
    // A long password ends before the words: none of it is drawn over them.
    g.ui.setFocus(g.password.widget());
    g.setCaps(true);
    var a = try zr.Surface.init(testing.allocator, 360, 270);
    defer a.deinit(testing.allocator);
    var b = try zr.Surface.init(testing.allocator, 360, 270);
    defer b.deinit(testing.allocator);
    g.ui.paintAll(a);
    for (0..100) |_| g.ui.dispatch(.{ .key = .{ .sym = 'x', .text = "x" } });
    g.ui.paintAll(b);
    const f = g.password.node.bounds;
    const from: u32 = @intCast(f.right() - 12 - @as(i32, @intFromFloat(@ceil(g.ui.textWidth(.ui, g.ui.theme.font_size, "Caps Lock is on")))));
    for (@intCast(f.y)..@intCast(f.bottom())) |y| for (from..@intCast(f.right())) |x| try testing.expectEqual(a.get(@intCast(x), @intCast(y)), b.get(@intCast(x), @intCast(y)));
}

test "the form for repairing asks for one password, says one thing of a wrong one, and lets one go back" {
    var asked: Asked = .{};
    var g: login.Greeter = undefined;
    try g.init(testing.allocator, &asked, Asked.submit);
    defer g.deinit();
    g.ui.resize(360, 270);
    g.forRescue(Asked.back);
    Asked.type_(&g, "\t\t\tpw\r");
    // Tab went round what there is, and the name is not there to be changed.
    Asked.type_(&g, "pw\r");
    try testing.expect(asked.submits == 1 and asked.rescues == 0);
    g.refused();
    try testing.expectEqualStrings("That password was not accepted.", g.message.text);
    Asked.type_(&g, "pw\r");
    try testing.expect(asked.submits == 2 and asked.right and g.password.text().len == 0);
    // Nothing is taken while it is checked, not even going back.
    Asked.press(&g, zui.event.sym.escape, "");
    try testing.expect(asked.backs == 0);
    g.refused();
    Asked.type_(&g, "half");
    Asked.press(&g, zui.event.sym.escape, "");
    try testing.expect(asked.backs == 1 and g.password.text().len == 0 and g.busy);
}

test "the login screen says the keyboard's layout, also while a password is typed, and when it changes" {
    var asked: Asked = .{};
    var g: login.Greeter = undefined;
    try g.init(testing.allocator, &asked, Asked.submit);
    defer g.deinit();
    g.ui.resize(360, 270);
    var a = try zr.Surface.init(testing.allocator, 360, 270);
    defer a.deinit(testing.allocator);
    var b = try zr.Surface.init(testing.allocator, 360, 270);
    defer b.deinit(testing.allocator);
    g.setKeyboard("es");
    try testing.expectEqualStrings("Zigix (keyboard: es)", g.title.text);
    g.setKeyboard(null);
    try testing.expectEqualStrings("Zigix", g.title.text);
    g.forRescue(Asked.back);
    g.setKeyboard("us");
    try testing.expectEqualStrings("Repair (keyboard: us)", g.title.text);
    // It is drawn with the password's field in use and something in it, and drawn anew when it changes.
    Asked.type_(&g, "pw");
    g.ui.paintAll(a);
    g.setKeyboard("es");
    g.ui.paintAll(b);
    try testing.expect(!std.mem.eql(zr.Pixel, a.pixels, b.pixels));
    g.setKeyboard("us");
    g.ui.paintAll(b);
    try testing.expect(std.mem.eql(zr.Pixel, a.pixels, b.pixels));
    // One that is too long for it is left out.
    const long: [48]u8 = @splat('x');
    g.setKeyboard(&long);
    try testing.expectEqualStrings("Repair", g.title.text);
}

fn accountScene(comptime name: []const u8, comptime what: account.What, comptime scale: u16) harness.Scene {
    const size = account.size(what);
    return .{ .name = name, .width = size[0] * scale, .height = size[1] * scale, .render = account.scene(what, scale) };
}

test "goldens: two clients draw, take focus, move, resize and close, at scales 1 and 2" {
    var scenes: [scales.len * (shots + login_shots + 1) + 31]harness.Scene = undefined;
    var names: [2 * (shots + login_shots)][64]u8 = undefined;
    defer for (&taken) |*t| {
        t.deinit();
        t.* = .{};
    };
    inline for (scales, 0..) |scale, which| {
        try take(which, scale, true);
        inline for (0..shots + login_shots) |i| {
            const at = which * (shots + login_shots) + i;
            scenes[at] = .{
                .name = try nameOf(&names[at], which, i, scale),
                .width = taken[which].frames[i].width,
                .height = taken[which].frames[i].height,
                .render = frameScene(which, i),
            };
        }
    }
    inline for (scales, 0..) |scale, which| scenes[scales.len * (shots + login_shots) + which] = .{
        .name = if (scale == 1) "chrome@1x" else "chrome@2x",
        .width = 320 * scale,
        .height = 300 * scale,
        .render = chromeScene(scale),
    };
    scenes[scenes.len - 31 ..].* = .{
        .{ .name = "chrome-dark@1x", .width = 320, .height = 440, .render = chromeIn("dark", 1) },
        .{ .name = "chrome-dark@2x", .width = 640, .height = 880, .render = chromeIn("dark", 2) },
        .{ .name = "chrome-light@1x", .width = 320, .height = 440, .render = chromeIn("light", 1) },
        .{ .name = "desk-taskbar-dark@1x", .width = 960, .height = 600, .render = deskScene("taskbar", "dark", false) },
        .{ .name = "desk-taskbar-light@1x", .width = 960, .height = 600, .render = deskScene("taskbar", "light", true) },
        .{ .name = "desk-dock-light@1x", .width = 960, .height = 600, .render = deskScene("dock", "light", true) },
        .{ .name = "arrange-full@1x", .width = 640, .height = 400, .render = arrangeScene(.full) },
        .{ .name = "arrange-snap@1x", .width = 640, .height = 400, .render = arrangeScene(.snap) },
        .{ .name = "arrange-switch@1x", .width = 640, .height = 400, .render = arrangeScene(.@"switch") },
        .{ .name = "background-dark@1x", .width = 320, .height = 200, .render = lightScene("dark", "background") },
        .{ .name = "background-login@1x", .width = 320, .height = 200, .render = lightScene("dark", "login") },
        .{ .name = "background-light@1x", .width = 320, .height = 200, .render = lightScene("light", "background") },
        .{ .name = "fb-session@1x", .width = 800, .height = 600, .render = smallScene(.session, false) },
        .{ .name = "fb-menu@1x", .width = 800, .height = 600, .render = smallScene(.menu, false) },
        .{ .name = "fb-app@1x", .width = 800, .height = 600, .render = smallScene(.app, false) },
        .{ .name = "rescue@1x", .width = 360, .height = 270, .render = rescueScene(1, false) },
        .{ .name = "rescue@2x", .width = 720, .height = 540, .render = rescueScene(2, false) },
        .{ .name = "rescue-wrong@1x", .width = 360, .height = 270, .render = rescueScene(1, true) },
        .{ .name = "question@1x", .width = 480, .height = 440, .render = @import("question.zig").scene(1, false) },
        .{ .name = "question@2x", .width = 960, .height = 880, .render = @import("question.zig").scene(2, false) },
        .{ .name = "question-wrong@1x", .width = 480, .height = 440, .render = @import("question.zig").scene(1, true) },
        .{ .name = "approval@1x", .width = 680, .height = 570, .render = @import("approval.zig").scene(.plain) },
        .{ .name = "approval-long@1x", .width = 680, .height = 570, .render = @import("approval.zig").scene(.long) },
        .{ .name = "approval-end@1x", .width = 680, .height = 570, .render = @import("approval.zig").scene(.end) },
        accountScene("account-permission@1x", .permission, 1),
        accountScene("account-first@1x", .first, 1),
        accountScene("account-first@2x", .first, 2),
        accountScene("account-filled@1x", .filled, 1),
        accountScene("account-problems@1x", .problems, 1),
        accountScene("account-password@1x", .password, 1),
        .{ .name = "question-remove@1x", .width = 480, .height = 440, .render = @import("question.zig").removal },
    };
    try harness.check(testing.allocator, &scenes, goldens.manifest, build_options.update_goldens, "goldens");
}

test "goldens: the same frames as a display shows them, by their hashes" {
    var scenes: [shots + login_shots + 6]harness.Scene = undefined;
    var names: [shots + login_shots][64]u8 = undefined;
    defer {
        taken[shown].deinit();
        taken[shown] = .{};
    }
    try take(shown, 1, false);
    inline for (0..shots + login_shots) |i| scenes[i] = .{
        .name = try nameOf(&names[i], shown, i, 1),
        .width = taken[shown].frames[i].width,
        .height = taken[shown].frames[i].height,
        .render = frameScene(shown, i),
    };
    scenes[shots + login_shots ..].* = .{
        .{ .name = "fb-800-session@1x", .width = 800, .height = 600, .render = smallScene(.session, true) },
        .{ .name = "fb-800-menu@1x", .width = 800, .height = 600, .render = smallScene(.menu, true) },
        .{ .name = "fb-800-app@1x", .width = 800, .height = 600, .render = smallScene(.app, true) },
        .{ .name = "fb-1280-session@1x", .width = 1280, .height = 800, .render = smallScene(.session, true) },
        .{ .name = "fb-1280-menu@1x", .width = 1280, .height = 800, .render = smallScene(.menu, true) },
        .{ .name = "fb-1280-app@1x", .width = 1280, .height = 800, .render = smallScene(.app, true) },
    };
    try harness.checkHashes(testing.allocator, &scenes, goldens.shown, build_options.update_goldens, "goldens", "shown.txt");
}

fn ignore(_: void, _: []const u8, _: zr.Surface) anyerror!void {}

test "the script does what the goldens show" {
    var s: Session = undefined;
    try s.init(1, true);
    defer s.deinit();
    try s.play({}, ignore);
    // Two notes typed before the counter was clicked, one after.
    try testing.expectEqual(@as(usize, 3), s.notes.n);
    try testing.expectEqualStrings("Second, with Shift!", s.notes.items[1]);
    try testing.expectEqualStrings("raised", s.notes.items[2]);
    try testing.expectEqual(@as(i32, 2), s.counter.count);
    const notes = s.p.w.programs.items[0].client.windows.get(1).?;
    // The counter closed at its button; the notes, with one half typed, asked first.
    try testing.expect(s.counter.quit and s.p.w.programs.items[1].gone);
    try testing.expect(!s.notes.quit and !s.notes.ui.isOpen(s.notes.ask.widget()));
    try testing.expectEqualStrings("half typed", s.notes.field.text());
    try testing.expect(s.p.w.comp.focused == notes);
    try testing.expectEqual(@as(usize, 1), s.p.w.comp.stack.items.len);
    // Escape goes to the focused program's own handler now that no dialog is open.
    try s.p.tap(1);
    try testing.expect(s.notes.quit and s.p.w.programs.items[0].gone);
}

test "closing Notes with a note half typed: Enter keeps it, and only Discard loses it" {
    const sym = zui.event.sym;
    var notes: demo.Notes = undefined;
    try notes.init(testing.allocator);
    defer notes.deinit();
    notes.ui.resize(360, 260);
    const o = notes.options();
    notes.field.setText("half typed");
    for ([_]u32{ sym.@"return", sym.escape }) |k| {
        o.on_close.?(o.ctx);
        try testing.expect(notes.ui.isOpen(notes.ask.widget()));
        notes.ui.dispatch(zui.Event.keyPress(k));
        try testing.expect(!notes.ui.isOpen(notes.ask.widget()) and !notes.quit);
        try testing.expectEqualStrings("half typed", notes.field.text());
    }
    o.on_close.?(o.ctx);
    notes.ui.dispatch(zui.Event.keyPress(sym.tab));
    notes.ui.dispatch(zui.Event.keyPress(sym.@"return"));
    try testing.expect(notes.quit);
}
