//! A window with one terminal in it. Closing it while something other than the shell runs in it
//! asks first.

const std = @import("std");
const zui = @import("zui");
const client = @import("zcomp_client");
const View = @import("view.zig").View;
const view = @import("view.zig");
const paste = @import("paste.zig");
const names = @import("names");
const w = zui.widgets;

pub const Window = struct {
    ui: zui.Ui = undefined,
    view: View,
    ask: w.Dialog = .{ .title = "Close the terminal?", .message = "A program is still running in it and will be ended.", .buttons = &.{ "Close", "Cancel" }, .default = 1 },
    ask_paste: w.Dialog = .{ .title = "Paste with line breaks?", .message = "", .buttons = &.{ "Paste", "Cancel" }, .default = 1 },
    ask_text: [96]u8 = undefined,
    /// The process's own `App` callback, called with `self`.
    on_copy: ?*const fn (*anyopaque, i32) void = null,
    /// What waits for the answer.
    held: []u8 = &.{},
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
        self.ask_paste.on_result = .{ .ctx = self, .f = pasteAnswered };
        try self.ui.init(allocator, try zui.Theme.standard(allocator), self.view.widget());
        self.ui.setFocus(self.view.widget());
    }

    pub fn deinit(self: *Window) void {
        self.drop();
        self.ui.deinit();
        self.view.deinit();
    }

    pub fn options(self: *Window) client.Options {
        const s = view.sizeFor(80, 24);
        const least = view.sizeFor(20, 4);
        return .{ .title = "Terminal", .name = "terminal", .width = s.w, .height = s.h, .min_width = least.w, .min_height = least.h, .on_focus = focus, .on_close = close, .close_state = closeState, .on_copy = self.on_copy, .ctx = self };
    }

    /// What the user pasted has come. Several lines for a program that would take each as entered
    /// are asked about first: a shell runs them as they arrive.
    pub fn pasted(self: *Window, text: []const u8) void {
        // One question at a time.
        if (self.ui.n_overlays > 0) return;
        const n = paste.lines(text);
        if (n == 0 or !self.view.pastesAsTyped()) return self.view.paste(text);
        self.drop();
        self.held = self.view.allocator.dupe(u8, text) catch return;
        self.ask_paste.message = if (n == 1) "The text has a line break. A shell runs a line as soon as it ends." else std.fmt.bufPrint(&self.ask_text, "The text has {d} line breaks. A shell runs a line as soon as it ends.", .{n}) catch "A shell runs a line as soon as it ends.";
        self.ask_paste.open(&self.ui);
    }

    fn pasteAnswered(ctx: ?*anyopaque, _: *zui.Ui, button: usize) void {
        const self: *Window = @ptrCast(@alignCast(ctx.?));
        if (button == 0) self.view.paste(self.held);
        self.drop();
    }

    fn drop(self: *Window) void {
        std.crypto.secureZero(u8, self.held);
        self.view.allocator.free(self.held);
        self.held = &.{};
    }

    /// Say above the shell's first prompt that it could not begin in `folder`, `why` not, and where
    /// it does. A folder's name is any bytes, and here they would be obeyed: it is made safe.
    pub fn notOpened(self: *Window, folder: []const u8, why: []const u8, instead: []const u8) void {
        var b: [4096]u8 = undefined;
        self.view.feed("zterm: cannot open ");
        self.view.feed(names.safe(&b, folder));
        self.view.feed(": ");
        self.view.feed(why);
        self.view.feed(". Using ");
        self.view.feed(names.safe(&b, instead));
        self.view.feed("\r\n");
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
        if (self.ui.n_overlays > 0) return;
        if (self.busy(self.ctx)) self.ask.open(&self.ui) else self.quit = true;
    }

    fn closeState(ctx: *anyopaque) client.CloseState {
        const self: *Window = @ptrCast(@alignCast(ctx));
        if (self.quit) return .going;
        return if (self.ui.n_overlays > 0) .asking else .kept;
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
