//! The bar along the bottom of a session's screen: a menu to start programs, log out,
//! restart and shut down, a button for each open window, and the clock. It shows and asks; the
//! program that runs it carries out what was chosen.
//!
//! Its window is only as high as the bar. For its menu it grows as far as the menu does, and for a
//! question over the whole output, see-through where nothing is drawn. Meanwhile every click is the
//! panel's, wherever it is: one beside the menu closes it. After each `App.turn` call `step`.

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const client = @import("zcomp_client");
const p = @import("zwp").protocol;
const w = zui.widgets;
const Widget = zui.Widget;
const Rect = zr.Rect;
const sym = zui.event.sym;

/// Logical pixels.
pub const height = 36;
pub const max_programs = 12;
/// Between the menu and the bar.
const menu_gap = 6;

pub const Panel = struct {
    ui: zui.Ui = undefined,
    menu_button: w.Button = .{ .label = "Menu" },
    tasks: Tasks,
    clock: w.Label = .{ .text = "" },
    bar: Bar = .{},
    space: w.Label = .{ .text = "" },
    root: w.Box = .{ .spacing = 0 },
    bar_kids: [3]Widget = undefined,
    kids: [2]Widget = undefined,
    menu: w.Menu = .{ .items = &.{} },
    items: [max_programs + ways.len]w.MenuItem = undefined,
    /// Cancel is the default, whatever is asked.
    ask: w.Dialog = .{ .title = "", .message = "", .buttons = &.{}, .default = 1 },
    ask_text: [128]u8 = undefined,
    asked: End = .log_out,
    clock_text: [16]u8 = undefined,
    /// To be opened as soon as the window has room for it.
    want: union(enum) { none, menu, ask: End } = .none,
    choice: ?Choice = null,

    pub const Choice = union(enum) {
        /// By its place in `programs`.
        start: usize,
        end: End,
    };

    pub const End = enum { log_out, restart, shut_down };

    /// The ways out, at the menu's end.
    const ways = [_]struct { label: []const u8, title: []const u8, buttons: []const []const u8 }{
        .{ .label = "Log out", .title = "Log out?", .buttons = &.{ "Log out", "Cancel" } },
        .{ .label = "Restart", .title = "Restart?", .buttons = &.{ "Restart", "Cancel" } },
        .{ .label = "Shut down", .title = "Shut down?", .buttons = &.{ "Shut down", "Cancel" } },
    };

    /// `self` stays where it is afterwards, and so do the names.
    pub fn init(self: *Panel, allocator: std.mem.Allocator, programs: []const []const u8) !void {
        std.debug.assert(programs.len <= max_programs);
        self.* = .{ .tasks = .{ .allocator = allocator } };
        for (programs, 0..) |name, i| self.items[i] = .{ .label = name };
        for (ways, programs.len..) |way, i| self.items[i] = .{ .label = way.label };
        self.menu.items = self.items[0 .. programs.len + ways.len];
        self.menu.on_activate = .{ .ctx = self, .f = chosen };
        self.ask.on_result = .{ .ctx = self, .f = answered };
        self.menu_button.on_click = .{ .ctx = self, .f = menuClicked };
        self.bar_kids = .{ self.menu_button.widget(), self.tasks.widget(), self.clock.widget() };
        self.bar.kids = &self.bar_kids;
        self.kids = .{ self.space.widget(), self.bar.widget() };
        self.root.kids = &self.kids;
        self.root.constraints = &.{ .{ .flex = 1 }, .{ .fixed = height } };
        try self.ui.init(allocator, try zui.Theme.zinc(allocator), self.root.widget());
    }

    pub fn deinit(self: *Panel) void {
        self.tasks.list.deinit(self.tasks.allocator);
        self.ui.deinit();
    }

    pub fn options(self: *Panel) client.Options {
        return .{ .title = "Panel", .name = "panel", .width = 0, .height = height, .panel = true, .on_window = onWindow, .on_menu = onMenu, .on_focus = onFocus, .on_close = ignoreClose, .on_size = onSize, .ctx = self };
    }

    /// The time to show, at most 16 bytes.
    pub fn setClock(self: *Panel, text: []const u8) void {
        if (std.mem.eql(u8, self.clock.text, text)) return;
        const n = @min(text.len, self.clock_text.len);
        @memcpy(self.clock_text[0..n], text[0..n]);
        self.clock.setText(self.clock_text[0..n]);
        // The bar gives the clock the room it needs.
        self.bar.layout(&self.ui, self.bar.node.bounds);
        self.bar.node.invalidate();
    }

    /// What the last events asked for. True: call `App.turn` again.
    pub fn step(self: *Panel, app: *client.App) client.Error!bool {
        if (self.tasks.clicked) |number| {
            self.tasks.clicked = null;
            try app.activate(number);
        }
        if (self.want == .none) {
            if (!app.expanded or self.ui.n_overlays > 0) return false;
            try app.collapse();
            return true;
        }
        try app.expand(if (self.want == .menu) height + menu_gap + self.menu.height(&self.ui) + self.menu.node.overflow else 0);
        // Not yet: the window's new size comes with a later message, and then `onSize`. What comes
        // first can be the answer to an earlier `collapse`.
        if (app.sizing or self.ui.height <= height) return false;
        self.openWanted();
        return true;
    }

    fn onSize(ctx: *anyopaque) void {
        const self: *Panel = @ptrCast(@alignCast(ctx));
        // The bar's own size may still come before the one asked for.
        if (self.ui.height > height) self.openWanted();
    }

    fn openWanted(self: *Panel) void {
        const what = self.want;
        self.want = .none;
        switch (what) {
            .none => {},
            .menu => self.menu.openAbove(&self.ui, 6, @intCast(self.ui.height -| (height + menu_gap))),
            .ask => |end| {
                const way = &ways[@intFromEnum(end)];
                self.asked = end;
                self.ask.title = way.title;
                self.ask.buttons = way.buttons;
                self.ask.message = self.warning(end);
                self.ask.open(&self.ui);
            },
        }
    }

    /// What the question for `end` says; it is good until the next.
    pub fn warning(self: *Panel, end: End) []const u8 {
        const n = self.tasks.list.items.len;
        if (end == .log_out) return if (n == 1) "One program is open and will be closed." else std.fmt.bufPrint(&self.ask_text, "{d} windows are open and will be closed.", .{n}) catch "Open programs will be closed.";
        // The machine may have others on it, who are not to be seen from here.
        const all = "Everything running on this computer will be ended, for everyone who uses it.";
        return switch (n) {
            0 => all,
            1 => all ++ " One program is open here.",
            else => std.fmt.bufPrint(&self.ask_text, all ++ " {d} windows are open here.", .{n}) catch all,
        };
    }

    fn menuClicked(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
        const self: *Panel = @ptrCast(@alignCast(ctx.?));
        self.want = .menu;
    }

    fn chosen(ctx: ?*anyopaque, _: *zui.Ui, i: usize) void {
        const self: *Panel = @ptrCast(@alignCast(ctx.?));
        const programs = self.menu.items.len - ways.len;
        if (i < programs) {
            self.choice = .{ .start = i };
            return;
        }
        const end: End = @enumFromInt(i - programs);
        // Logging out with nothing open loses nothing. The other two are always asked.
        if (end == .log_out and self.tasks.list.items.len == 0) {
            self.choice = .{ .end = .log_out };
        } else self.want = .{ .ask = end };
    }

    fn answered(ctx: ?*anyopaque, _: *zui.Ui, button: usize) void {
        const self: *Panel = @ptrCast(@alignCast(ctx.?));
        if (button == 0) self.choice = .{ .end = self.asked };
    }

    fn onWindow(ctx: *anyopaque, number: u32, flags: p.PanelFlags, title: ?[]const u8) void {
        const self: *Panel = @ptrCast(@alignCast(ctx));
        self.tasks.update(number, flags.focused, title);
    }

    /// Without the keyboard nothing in the bar looks as if it had it.
    fn onFocus(ctx: *anyopaque, on: bool) void {
        const self: *Panel = @ptrCast(@alignCast(ctx));
        if (!on) self.ui.setFocus(null);
    }

    /// The key opens the menu and closes it. A question has to be answered.
    fn onMenu(ctx: *anyopaque) void {
        const self: *Panel = @ptrCast(@alignCast(ctx));
        if (self.ui.isOpen(self.menu.widget())) return self.menu.close(&self.ui);
        if (self.ui.n_overlays == 0 and self.want == .none) self.want = .menu;
    }

    fn ignoreClose(_: *anyopaque) void {}
};

/// The bar's ground, and its children: the first and the last as wide as they are, the middle
/// one what is left.
const Bar = struct {
    node: zui.Node = .{},
    kids: []const Widget = &.{},

    fn widget(self: *Bar) Widget {
        return zui.widget.make(Bar, self);
    }
    pub fn children(self: *Bar) []const Widget {
        return self.kids;
    }
    pub fn layout(self: *Bar, ui: *zui.Ui, r: Rect) void {
        self.node.bounds = r;
        const in = Rect.fromEdges(@as(i64, r.x) + 6, @as(i64, r.y) + 5, r.right() - 6, r.bottom() - 4);
        const first: i32 = @intCast(self.kids[0].measure(ui).w);
        const last: i32 = @intCast(self.kids[2].measure(ui).w);
        self.kids[0].layout(ui, Rect.init(in.x, in.y, first, in.h));
        const end = @as(i32, @intCast(in.right())) - last - 6;
        self.kids[2].layout(ui, Rect.init(end, in.y, last, in.h));
        const from = in.x + first + 8;
        self.kids[1].layout(ui, Rect.init(from, in.y, @max(0, end - 12 - from), in.h));
    }
    pub fn paint(self: *Bar, q: *zui.Painter) void {
        const t = q.ui.theme;
        const b = self.node.bounds;
        q.fill(b, t.card);
        q.fill(Rect.init(b.x, b.y, b.w, 1), zr.color.over(t.rule, t.card));
    }
};

/// A button for each window, in the order they appeared, narrower the more there are.
const Tasks = struct {
    node: zui.Node = .{},
    allocator: std.mem.Allocator,
    list: std.ArrayList(Task) = .empty,
    hover: ?usize = null,
    pressed: ?usize = null,
    clicked: ?u32 = null,

    const Task = struct {
        number: u32,
        focused: bool,
        text: [p.max_title_bytes]u8 = undefined,
        len: usize = 0,
    };
    const widest = 180;
    /// Narrower than this says nothing; windows past it have no button.
    const narrowest = 40;
    const gap = 4;

    fn widget(self: *Tasks) Widget {
        return zui.widget.make(Tasks, self);
    }

    fn update(self: *Tasks, number: u32, focused: bool, title: ?[]const u8) void {
        self.node.invalidate();
        const at = for (self.list.items, 0..) |t, i| {
            if (t.number == number) break i;
        } else null;
        const text = title orelse {
            if (at) |i| _ = self.list.orderedRemove(i);
            // The buttons moved: a press that began on one is no click on another.
            self.pressed = null;
            return;
        };
        const t = if (at) |i| &self.list.items[i] else self.list.addOne(self.allocator) catch return;
        t.* = .{ .number = number, .focused = focused, .len = @min(text.len, p.max_title_bytes) };
        @memcpy(t.text[0..t.len], text[0..t.len]);
    }

    pub fn focusable(_: *Tasks) bool {
        return true;
    }

    fn width(self: *const Tasks) i32 {
        const n: i32 = @intCast(@max(1, self.list.items.len));
        return std.math.clamp(@divTrunc(self.node.bounds.w + gap, n) - gap, narrowest, widest);
    }

    fn rect(self: *const Tasks, i: usize) ?Rect {
        const wide = self.width();
        const x = @as(i64, self.node.bounds.x) + @as(i64, @intCast(i)) * (wide + gap);
        const r = Rect.fromEdges(x, self.node.bounds.y, x + wide, self.node.bounds.bottom());
        return if (r.right() <= self.node.bounds.right()) r else null;
    }

    fn taskAt(self: *const Tasks, x: f32, y: f32) ?usize {
        for (0..self.list.items.len) |i| {
            const r = self.rect(i) orelse return null;
            if (r.contains(@intFromFloat(@floor(x)), @intFromFloat(@floor(y)))) return i;
        }
        return null;
    }

    pub fn event(self: *Tasks, _: *zui.Ui, e: zui.Event) bool {
        switch (e) {
            .motion => |m| {
                const now = self.taskAt(m.x, m.y);
                if (now == self.hover) return true;
                self.hover = now;
                self.node.invalidate();
            },
            .button => |b| {
                if (b.button != zui.event.button_left) return false;
                const now = self.taskAt(b.x, b.y);
                if (b.pressed) {
                    self.pressed = now;
                } else {
                    if (now) |i| if (self.pressed == i) {
                        self.clicked = self.list.items[i].number;
                    };
                    self.pressed = null;
                }
                self.node.invalidate();
            },
            .leave => {
                self.pressed = null;
                self.node.invalidate();
            },
            else => return false,
        }
        return true;
    }

    pub fn describe(self: *Tasks, v: zui.describe.View) zui.describe.View {
        const t = v.ui.theme;
        for (self.list.items, 0..) |*task, i| {
            const r = self.rect(i) orelse break;
            var cut: [p.max_title_bytes + 3]u8 = undefined;
            const title = if (task.len == 0) "Untitled" else task.text[0..task.len];
            const seen = fit(v.ui, title, @floatFromInt(r.w - 2 * t.padding), &cut);
            _ = v.add(.{ .role = .button, .at = r, .name = .{ .text = seen, .cut = seen.ptr != title.ptr }, .chosen = task.focused });
        }
        return v;
    }

    pub fn paint(self: *Tasks, q: *zui.Painter) void {
        const t = q.ui.theme;
        const radius: f32 = @floatFromInt(t.radius);
        for (self.list.items, 0..) |*task, i| {
            const r = self.rect(i) orelse return;
            var bg = if (task.focused) t.card2 else t.card;
            if (self.pressed == i) bg = zr.color.over(zr.color.rgba(0x000000, 60), bg) else if (self.node.hovered and self.hover == i) bg = zr.color.over(zr.color.rgba(0xffffff, 18), bg);
            q.rounded(r, radius, bg);
            q.border(r, radius, 1, if (task.focused) t.accent else t.rule);
            var cut: [p.max_title_bytes + 3]u8 = undefined;
            const title = if (task.len == 0) "Untitled" else task.text[0..task.len];
            const text = fit(q.ui, title, @floatFromInt(r.w - 2 * t.padding), &cut);
            q.text(@floatFromInt(r.x + @as(i32, t.padding)), q.ui.baseline(.ui, t.font_size, r), text, .ui, t.font_size, if (task.focused) t.ink else t.ink2);
        }
    }
};

/// `text`, or as much of its beginning as fits in `room` logical pixels with an ellipsis.
pub fn fit(ui: *const zui.Ui, text: []const u8, room: f32, buf: *[p.max_title_bytes + 3]u8) []const u8 {
    const size = ui.theme.font_size;
    if (ui.textWidth(.ui, size, text) <= room) return text;
    const dots = "\u{2026}";
    var n = text.len;
    while (n > 0) {
        n -= 1;
        // Only between characters.
        if (text[n] & 0xc0 == 0x80) continue;
        @memcpy(buf[0..n], text[0..n]);
        @memcpy(buf[n..][0..dots.len], dots);
        const s = buf[0 .. n + dots.len];
        if (ui.textWidth(.ui, size, s) <= room) return s;
    }
    return "";
}
