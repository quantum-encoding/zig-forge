//! A window with one terminal in it. Closing it while something other than the shell runs in it
//! asks first.

const std = @import("std");
const zui = @import("zui");
const client = @import("zcomp_client");
const View = @import("view.zig").View;
const view = @import("view.zig");
const w = zui.widgets;

pub const Window = struct {
    ui: zui.Ui = undefined,
    view: View,
    ask: w.Dialog = .{ .title = "Close the terminal?", .message = "A program is still running in it and will be ended.", .buttons = &.{ "Close", "Cancel" }, .default = 1 },
    /// Whether a program other than the shell has the terminal, for the caller to answer.
    busy: *const fn (*anyopaque) bool,
    ctx: *anyopaque,
    quit: bool = false,
    title: [256]u8 = undefined,
    title_len: usize = 0,

    /// `self` stays where it is afterwards.
    pub fn init(self: *Window, allocator: std.mem.Allocator, ctx: *anyopaque, busy: *const fn (*anyopaque) bool) !void {
        self.* = .{ .view = try View.init(allocator, 80, 24), .busy = busy, .ctx = ctx };
        errdefer self.view.deinit();
        self.ask.on_result = .{ .ctx = self, .f = answered };
        try self.ui.init(allocator, try zui.Theme.zinc(allocator), self.view.widget());
        self.ui.setFocus(self.view.widget());
    }

    pub fn deinit(self: *Window) void {
        self.ui.deinit();
        self.view.deinit();
    }

    pub fn options(self: *Window) client.Options {
        const s = view.sizeFor(80, 24);
        const least = view.sizeFor(20, 4);
        return .{ .title = "Terminal", .name = "terminal", .width = s.w, .height = s.h, .min_width = least.w, .min_height = least.h, .on_focus = focus, .on_close = close, .ctx = self };
    }

    /// The title the program in the terminal set, once after each change; null otherwise.
    pub fn newTitle(self: *Window) ?[]const u8 {
        const t = &self.view.term;
        const now = t.title[0..t.title_len];
        if (std.mem.eql(u8, now, self.title[0..self.title_len])) return null;
        // The compositor ends a client whose title is no UTF-8.
        if (!std.unicode.utf8ValidateSlice(now)) return null;
        @memcpy(self.title[0..now.len], now);
        self.title_len = now.len;
        return if (now.len == 0) "Terminal" else self.title[0..self.title_len];
    }

    fn close(ctx: *anyopaque) void {
        const self: *Window = @ptrCast(@alignCast(ctx));
        if (self.ui.isOpen(self.ask.widget())) return;
        if (self.busy(self.ctx)) self.ask.open(&self.ui) else self.quit = true;
    }

    fn answered(ctx: ?*anyopaque, _: *zui.Ui, button: usize) void {
        const self: *Window = @ptrCast(@alignCast(ctx.?));
        if (button == 0) self.quit = true;
    }

    fn focus(ctx: *anyopaque, on: bool) void {
        const self: *Window = @ptrCast(@alignCast(ctx));
        self.view.setActive(on);
    }
};
