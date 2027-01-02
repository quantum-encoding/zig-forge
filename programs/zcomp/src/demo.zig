//! The two demo clients of the Phase 4 exit test: a notes window (a text field, a button, a
//! list) and a counter (two buttons). Both show whether they have the keyboard, and Escape
//! asks either to quit. The host tests
//! and the programs on zigix run this same code, so one set of goldens covers both.

const std = @import("std");
const zui = @import("zui");
const client = @import("zcomp_client");
const w = zui.widgets;
const Widget = zui.Widget;

const with_keyboard = "Keyboard: this window";
const without_keyboard = "Keyboard: another window";

pub const Notes = struct {
    ui: zui.Ui = undefined,
    title: w.Label = .{ .text = "Write a note and press Enter", .size = 16 },
    field: w.TextField = .{ .placeholder = "New note" },
    add: w.Button = .{ .label = "Add", .primary = true },
    entry: w.Box = .{ .dir = .horizontal },
    list: w.List = .{ .items = &.{} },
    status: w.Label = .{ .text = without_keyboard, .size = 12 },
    root: w.Box = .{ .padding = 12 },
    entry_kids: [2]Widget = undefined,
    root_kids: [4]Widget = undefined,
    texts: [max_notes][256]u8 = undefined,
    items: [max_notes][]const u8 = undefined,
    n: usize = 0,
    quit: bool = false,
    ask: w.Dialog = .{ .title = "Discard the note?", .message = "It has not been added to the list.", .buttons = &.{ "Discard", "Cancel" }, .default = 1 },

    const max_notes = 64;

    /// `self` stays where it is afterwards.
    pub fn init(self: *Notes, allocator: std.mem.Allocator) !void {
        self.* = .{};
        self.entry_kids = .{ self.field.widget(), self.add.widget() };
        self.entry.kids = &self.entry_kids;
        self.entry.constraints = &.{ .{ .flex = 1 }, .{ .fixed = 64 } };
        self.root_kids = .{ self.title.widget(), self.entry.widget(), self.list.widget(), self.status.widget() };
        self.root.kids = &self.root_kids;
        self.root.constraints = &.{ .{ .fixed = 22 }, .{ .fixed = 30 }, .{ .flex = 1 }, .{ .fixed = 16 } };
        self.field.on_submit = .{ .ctx = self, .f = submit };
        self.add.on_click = .{ .ctx = self, .f = submit };
        self.ask.on_result = .{ .ctx = self, .f = answered };
        try self.ui.init(allocator, try zui.Theme.standard(allocator), self.root.widget());
        self.ui.setFocus(self.field.widget());
    }

    pub fn deinit(self: *Notes) void {
        self.ui.deinit();
    }

    pub fn options(self: *Notes) client.Options {
        return .{ .title = "Notes", .name = "zdemo-notes", .width = 360, .height = 260, .min_width = 240, .min_height = 160, .on_focus = focus, .on_key = key, .on_close = close, .close_state = closeState, .ctx = self };
    }

    fn closeState(ctx: *anyopaque) client.CloseState {
        const self: *Notes = @ptrCast(@alignCast(ctx));
        if (self.quit) return .going;
        return if (self.ui.isOpen(self.ask.widget())) .asking else .kept;
    }

    fn submit(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
        const self: *Notes = @ptrCast(@alignCast(ctx.?));
        const text = self.field.text();
        if (text.len == 0 or self.n == max_notes) return;
        @memcpy(self.texts[self.n][0..text.len], text);
        self.items[self.n] = self.texts[self.n][0..text.len];
        self.n += 1;
        self.list.items = self.items[0..self.n];
        self.list.node.invalidate();
        self.list.select(&self.ui, self.n - 1);
        self.field.setText("");
    }

    /// A note typed but not added is asked about first.
    fn close(ctx: *anyopaque) void {
        const self: *Notes = @ptrCast(@alignCast(ctx));
        if (self.ui.isOpen(self.ask.widget())) return;
        if (self.field.text().len == 0) {
            self.quit = true;
            return;
        }
        self.ask.open(&self.ui);
    }

    fn answered(ctx: ?*anyopaque, _: *zui.Ui, button: usize) void {
        const self: *Notes = @ptrCast(@alignCast(ctx.?));
        if (button == 0) self.quit = true;
    }

    fn key(ctx: *anyopaque, k: zui.event.Key) bool {
        const self: *Notes = @ptrCast(@alignCast(ctx));
        if (k.sym != zui.event.sym.escape or self.ui.isOpen(self.ask.widget())) return false;
        self.quit = true;
        return true;
    }

    fn focus(ctx: *anyopaque, gained: bool) void {
        const self: *Notes = @ptrCast(@alignCast(ctx));
        self.status.setText(if (gained) with_keyboard else without_keyboard);
    }
};

pub const Counter = struct {
    ui: zui.Ui = undefined,
    count: i32 = 0,
    quit: bool = false,
    text: [16]u8 = undefined,
    value: w.Label = .{ .text = "0", .size = 40, .font = .mono },
    less: w.Button = .{ .label = "Less" },
    more: w.Button = .{ .label = "More", .primary = true },
    buttons: w.Box = .{ .dir = .horizontal },
    status: w.Label = .{ .text = without_keyboard, .size = 12 },
    root: w.Box = .{ .padding = 12 },
    button_kids: [2]Widget = undefined,
    root_kids: [3]Widget = undefined,

    pub fn init(self: *Counter, allocator: std.mem.Allocator) !void {
        self.* = .{};
        self.button_kids = .{ self.less.widget(), self.more.widget() };
        self.buttons.kids = &self.button_kids;
        self.buttons.constraints = &.{ .{ .flex = 1 }, .{ .flex = 1 } };
        self.root_kids = .{ self.value.widget(), self.buttons.widget(), self.status.widget() };
        self.root.kids = &self.root_kids;
        self.root.constraints = &.{ .{ .flex = 1 }, .{ .fixed = 30 }, .{ .fixed = 16 } };
        self.less.on_click = .{ .ctx = self, .f = down };
        self.more.on_click = .{ .ctx = self, .f = up };
        try self.ui.init(allocator, try zui.Theme.standard(allocator), self.root.widget());
        self.ui.setFocus(self.more.widget());
    }

    pub fn deinit(self: *Counter) void {
        self.ui.deinit();
    }

    pub fn options(self: *Counter) client.Options {
        return .{ .title = "Counter", .name = "zdemo-counter", .width = 280, .height = 180, .min_width = 200, .min_height = 140, .on_focus = focus, .on_key = key, .on_close = close, .ctx = self };
    }

    fn change(self: *Counter, by: i32) void {
        self.count +|= by;
        self.value.setText(std.fmt.bufPrint(&self.text, "{d}", .{self.count}) catch "?");
    }
    fn up(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
        change(@ptrCast(@alignCast(ctx.?)), 1);
    }
    fn down(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
        change(@ptrCast(@alignCast(ctx.?)), -1);
    }
    fn close(ctx: *anyopaque) void {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        self.quit = true;
    }

    fn key(ctx: *anyopaque, k: zui.event.Key) bool {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        if (k.sym != zui.event.sym.escape) return false;
        self.quit = true;
        return true;
    }

    fn focus(ctx: *anyopaque, gained: bool) void {
        const self: *Counter = @ptrCast(@alignCast(ctx));
        self.status.setText(if (gained) with_keyboard else without_keyboard);
    }
};
