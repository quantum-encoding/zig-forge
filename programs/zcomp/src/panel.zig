//! The bar at the lower edge of a session's screen: a menu to start programs, log out, restart and shut down,
//! the open windows, and the clock. It shows and asks; the program that runs it carries out what was chosen.
//! What there is in it is `bar/model.zig`; how it looks is a style (`bar/style.zig`), which can be changed
//! while it runs.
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

pub const model = @import("bar/model.zig");
pub const styles = @import("bar/style.zig");
pub const Launcher = model.Launcher;
pub const Style = styles.Style;
pub const fit = styles.fit;

pub const max_programs = 12;
/// Between the menu and the bar.
const menu_gap = 6;

pub const Panel = struct {
    ui: zui.Ui = undefined,
    model: model.Model,
    bar: Bar = .{},
    menu: w.Menu = .{ .items = &.{} },
    items: [max_programs + model.ways.len]w.MenuItem = undefined,
    /// Cancel is the default, whatever is asked.
    ask: w.Dialog = .{ .title = "", .message = "", .buttons = &.{}, .default = 1 },
    ask_text: [128]u8 = undefined,
    again_text: [256]u8 = undefined,
    asked: End = .log_out,
    /// A window that was asked to close and does not answer.
    dead: w.Dialog = .{ .title = "A program does not answer", .message = "", .buttons = &.{ "End it", "Wait", "Cancel" }, .default = 2 },
    dead_text: [p.max_title_bytes + 160]u8 = undefined,
    silent: u32 = 0,
    /// What is done once every window has closed; the windows are being asked.
    leaving: ?End = null,
    /// A window kept the session, or still may: the next question has a way that asks no window.
    held: bool = false,
    /// What zcomp is to be told about that, in the next `step`.
    tell: union(enum) { nothing, close_all, keep, end: u32 } = .nothing,
    /// To be opened as soon as the window has room for it.
    want: union(enum) { none, menu, ask: End, dead } = .none,
    /// A window to bring forward.
    activate: ?u32 = null,
    choice: ?Choice = null,
    /// To be shown as soon as nothing is open; and, asked for, as soon as the window is of its height.
    next_style: ?*const Style = null,
    changing: bool = false,

    pub const Choice = union(enum) {
        /// By its place in the launchers.
        start: usize,
        end: End,
    };

    pub const End = model.End;

    /// `self` stays where it is afterwards, and so do the launchers.
    pub fn init(self: *Panel, allocator: std.mem.Allocator, launchers: []const Launcher, style: *const Style) !void {
        std.debug.assert(launchers.len <= max_programs);
        self.* = .{ .model = .{ .allocator = allocator, .launchers = launchers } };
        for (launchers, 0..) |l, i| self.items[i] = .{ .label = l.name };
        for (model.ways, launchers.len..) |way, i| self.items[i] = .{ .label = way.label };
        self.menu.items = self.items[0 .. launchers.len + model.ways.len];
        self.menu.on_activate = .{ .ctx = self, .f = chosen };
        self.ask.on_result = .{ .ctx = self, .f = answered };
        self.dead.on_result = .{ .ctx = self, .f = deadAnswered };
        self.bar.panel = self;
        self.bar.style = style;
        try self.ui.init(allocator, try zui.Theme.standard(allocator), self.bar.widget());
    }

    pub fn deinit(self: *Panel) void {
        self.model.deinit();
        self.ui.deinit();
    }

    pub fn options(self: *Panel) client.Options {
        return .{ .title = "Panel", .name = "panel", .width = 0, .height = self.bar.style.height, .panel = true, .on_window = onWindow, .on_program = onProgram, .on_closing = onClosing, .on_menu = onMenu, .on_focus = onFocus, .on_close = ignoreClose, .on_size = onSize, .shape = shape, .ctx = self };
    }

    /// The time to show, at most 16 bytes.
    pub fn setClock(self: *Panel, text: []const u8) void {
        if (self.model.setClock(text)) self.changed();
    }

    /// Another style, from the next `step` on or when the menu that is open is closed.
    pub fn setStyle(self: *Panel, style: *const Style) void {
        self.next_style = if (style == self.bar.style and !self.changing) null else style;
    }

    /// Where the bar is, and its menu, if that is not all of its window: a dock's has much that is empty.
    fn shape(ctx: *anyopaque) ?Rect {
        const self: *Panel = @ptrCast(@alignCast(ctx));
        const g = self.bar.places.ground;
        if (g.w == self.bar.node.bounds.w or g.isEmpty()) return null;
        const top = self.ui.top() orelse return g;
        // A question darkens all there is.
        return if (top.eql(self.menu.widget())) g.unionBounds(self.menu.node.ink()).intersect(self.ui.bounds()) else null;
    }

    /// Something in the model is another: it may need more room than it had.
    fn changed(self: *Panel) void {
        self.bar.place(&self.ui);
        self.ui.damage(self.bar.strip());
    }

    /// What the last events asked for. True: call `App.turn` again.
    pub fn step(self: *Panel, app: *client.App) client.Error!bool {
        if (self.activate) |number| {
            self.activate = null;
            try app.activate(number);
        }
        const tell = self.tell;
        self.tell = .nothing;
        switch (tell) {
            .nothing => {},
            .close_all => if (!try app.closeAll()) {
                // Nobody there asks the windows: they are closed with the session.
                self.choice = .{ .end = self.leaving.? };
                self.leaving = null;
            },
            .keep => try app.keepAll(),
            .end => |number| try app.endWindow(number),
        }
        if (self.want == .none) {
            if (self.ui.n_overlays > 0) return false;
            if (app.expanded) {
                try app.collapse();
                return true;
            }
            const next = self.next_style orelse return false;
            // The next answer is then the one to this.
            if (app.sizing or self.ui.height == 0 or self.changing) return false;
            self.changing = true;
            try app.setBar(next.height);
            return true;
        }
        try app.expand(if (self.want == .menu) @as(u32, @intCast(self.bar.strip().bottom() - self.bar.places.ground.y)) + menu_gap + self.menu.height(&self.ui) + self.menu.node.overflow else 0);
        // Not yet: the window's new size comes with a later message, and then `onSize`. What comes
        // first can be the answer to an earlier `collapse`.
        if (app.sizing or self.ui.height <= self.bar.style.height) return false;
        self.openWanted();
        return true;
    }

    fn onSize(ctx: *anyopaque) void {
        const self: *Panel = @ptrCast(@alignCast(ctx));
        if (self.changing) {
            self.changing = false;
            self.bar.style = self.next_style.?;
            self.next_style = null;
            self.bar.hand = .{};
            self.bar.place(&self.ui);
            self.ui.damage(self.ui.bounds());
        }
        // The bar's own size may still come before the one asked for.
        if (self.ui.height > self.bar.style.height) self.openWanted();
    }

    fn openWanted(self: *Panel) void {
        const what = self.want;
        self.want = .none;
        switch (what) {
            .none => {},
            .menu => self.menu.openAbove(&self.ui, if (self.bar.places.of(.menu)) |x| x.at.x else self.bar.places.ground.x, self.bar.places.ground.y - menu_gap),
            .ask => |end| {
                const way = &model.ways[@intFromEnum(end)];
                self.asked = end;
                self.ask.title = way.title;
                self.ask.buttons = if (self.held) way.again else way.buttons;
                self.ask.default = self.ask.buttons.len - 1;
                self.ask.message = self.warning(end);
                if (self.held) self.ask.message = std.fmt.bufPrint(&self.again_text, "{s} \"End all\" does not ask them: what is not saved can be lost.", .{self.ask.message}) catch self.ask.message;
                self.ask.open(&self.ui);
            },
            .dead => {
                const i = self.model.find(self.silent) orelse return;
                self.dead.message = std.fmt.bufPrint(&self.dead_text, "{s}\nIt was asked to close. If it is ended, what is not saved in it can be lost.", .{self.model.windows.items[i].title()}) catch "";
                self.dead.open(&self.ui);
            },
        }
    }

    fn deadAnswered(ctx: ?*anyopaque, _: *zui.Ui, button: usize) void {
        const self: *Panel = @ptrCast(@alignCast(ctx.?));
        if (self.leaving == null) return;
        switch (button) {
            0 => self.tell = .{ .end = self.silent },
            1 => {},
            else => self.stay(),
        }
    }

    /// The session goes on, and no further window is asked.
    fn stay(self: *Panel) void {
        if (self.leaving == null) return;
        self.leaving = null;
        self.tell = .keep;
    }

    fn endDead(self: *Panel) void {
        if (self.want == .dead) self.want = .none;
        if (self.ui.isOpen(self.dead.widget())) self.ui.popOverlay(self.dead.widget());
    }

    fn onClosing(ctx: *anyopaque, window: u32, state: p.ClosingState) void {
        const self: *Panel = @ptrCast(@alignCast(ctx));
        // It was given up here while this was on its way.
        const end = self.leaving orelse return;
        switch (state) {
            .closed => {
                self.endDead();
                self.leaving = null;
                self.held = false;
                self.choice = .{ .end = end };
            },
            .asking => {},
            .silent => {
                self.endDead();
                self.silent = window;
                if (self.ui.n_overlays == 0) self.want = .dead else if (self.ui.isOpen(self.menu.widget())) {
                    self.menu.close(&self.ui);
                    self.want = .dead;
                }
            },
            .kept => {
                self.endDead();
                self.leaving = null;
            },
        }
    }

    /// Ask, as if it had been chosen in the menu: for a request that comes from elsewhere, as the machine's power
    /// button. A question that is open stays, and a menu is closed.
    pub fn askFor(self: *Panel, end: End) void {
        if (self.want == .ask or self.ui.isOpen(self.ask.widget())) return;
        if (self.ui.isOpen(self.menu.widget())) self.menu.close(&self.ui);
        self.want = .{ .ask = end };
    }

    /// What the question for `end` says; it is good until the next.
    pub fn warning(self: *Panel, end: End) []const u8 {
        return self.model.warning(end, &self.ask_text);
    }

    fn clicked(self: *Panel, item: model.Item) void {
        switch (self.model.click(item) orelse return) {
            .menu => self.want = .menu,
            .start => |i| {
                self.stay();
                self.choice = .{ .start = i };
            },
            .activate => |number| self.activate = number,
        }
    }

    fn chosen(ctx: ?*anyopaque, _: *zui.Ui, i: usize) void {
        const self: *Panel = @ptrCast(@alignCast(ctx.?));
        const programs = self.model.launchers.len;
        if (i < programs) {
            // Who starts something does not want to leave.
            self.stay();
            self.choice = .{ .start = i };
            return;
        }
        const end: End = @enumFromInt(i - programs);
        // Logging out with nothing open loses nothing. The other two are always asked.
        if (end == .log_out and self.model.windows.items.len == 0) {
            self.choice = .{ .end = .log_out };
        } else self.want = .{ .ask = end };
    }

    fn answered(ctx: ?*anyopaque, _: *zui.Ui, button: usize) void {
        const self: *Panel = @ptrCast(@alignCast(ctx.?));
        // Cancel is the last; what is under way goes on.
        if (button + 1 == self.ask.buttons.len) return;
        if (button == 1) {
            self.leaving = null;
            self.choice = .{ .end = self.asked };
            return;
        }
        self.held = true;
        self.leaving = self.asked;
        self.tell = .close_all;
    }

    fn onProgram(ctx: *anyopaque, number: u32, name: []const u8) void {
        const self: *Panel = @ptrCast(@alignCast(ctx));
        self.model.setProgram(number, name);
        self.changed();
    }

    fn onWindow(ctx: *anyopaque, number: u32, flags: p.PanelFlags, title: ?[]const u8) void {
        const self: *Panel = @ptrCast(@alignCast(ctx));
        if (title) |t| self.model.setWindow(number, flags, t) else {
            self.model.removeWindow(number);
            if (number == self.silent) self.endDead();
            // The others moved: a press that began on one is no click on another.
            self.bar.hand.pressed = null;
        }
        self.changed();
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

/// The bar at the foot of its window, in any style.
pub const Bar = struct {
    /// All of the window.
    node: zui.Node = .{},
    panel: *Panel = undefined,
    style: *const Style = styles.default,
    places: styles.Places = .{},
    hand: styles.Hand = .{},

    fn widget(self: *Bar) Widget {
        return zui.widget.make(Bar, self);
    }

    fn strip(self: *const Bar) Rect {
        const b = self.node.bounds;
        return Rect.fromEdges(b.x, @max(b.y, b.bottom() - self.style.height), b.right(), b.bottom());
    }

    fn place(self: *Bar, ui: *const zui.Ui) void {
        self.places = .{};
        self.style.layout(&self.panel.model, ui, self.strip(), &self.places);
    }

    pub fn layout(self: *Bar, ui: *zui.Ui, r: Rect) void {
        self.node.bounds = r;
        self.place(ui);
    }

    /// It is told when the pointer leaves it.
    pub fn focusable(_: *Bar) bool {
        return true;
    }

    fn repaint(self: *Bar, item: ?model.Item) void {
        const ui = self.node.ui orelse return;
        if (self.places.of(item orelse return)) |x| ui.damage(x.at);
    }

    fn setHand(self: *Bar, new: styles.Hand) void {
        for ([_]?model.Item{ self.hand.over, self.hand.pressed, new.over, new.pressed }) |i| self.repaint(i);
        self.hand = new;
    }

    pub fn event(self: *Bar, _: *zui.Ui, e: zui.Event) bool {
        switch (e) {
            .motion => |m| {
                const over = self.places.hit(m.x, m.y);
                if (std.meta.eql(over, self.hand.over)) return true;
                self.setHand(.{ .over = over, .pressed = self.hand.pressed });
            },
            .button => |b| {
                if (b.button != zui.event.button_left) return false;
                const at = self.places.hit(b.x, b.y);
                const was = self.hand.pressed;
                self.setHand(.{ .over = at, .pressed = if (b.pressed) at else null });
                if (!b.pressed) if (at) |i| if (i.eql(was)) self.panel.clicked(i);
            },
            .leave => self.setHand(.{}),
            else => return false,
        }
        return true;
    }

    pub fn describe(self: *Bar, v: zui.describe.View) zui.describe.View {
        const m = &self.panel.model;
        for (self.places.slice()) |x| {
            var cut: styles.Cut = undefined;
            const name = m.name(x.item);
            const seen = if (x.room) |r| fit(v.ui, name, r, &cut) else name;
            _ = v.add(.{ .role = .button, .at = x.at, .name = .{ .text = seen, .cut = seen.ptr != name.ptr }, .chosen = m.focused(x.item) });
        }
        _ = v.add(.{ .role = .text, .at = self.places.clock, .name = .{ .text = m.clock() } });
        return v;
    }

    pub fn paint(self: *Bar, q: *zui.Painter) void {
        self.style.paint(&self.panel.model, q, &self.places, if (self.node.hovered) self.hand else .{ .pressed = self.hand.pressed });
    }
};

test {
    _ = model;
}
