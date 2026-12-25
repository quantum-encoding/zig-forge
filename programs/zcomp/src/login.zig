//! The login screen. It only shows and asks, and decides nothing: the program that uses it, and
//! the service that does decide, are in zigix-os.

const std = @import("std");
const zui = @import("zui");
const client = @import("zcomp_client");
const w = zui.widgets;
const Widget = zui.Widget;

pub const Greeter = struct {
    ui: zui.Ui = undefined,
    title: w.Label = .{ .text = "Zigix", .size = 24 },
    name: w.TextField = .{ .placeholder = "User name" },
    password: w.TextField = .{ .placeholder = "Password", .password = true },
    sign_in: w.Button = .{ .label = "Sign in", .primary = true },
    message: w.Label = .{ .text = "" },
    root: w.Box = .{ .padding = 24, .spacing = 12 },
    kids: [5]Widget = undefined,
    text: [80]u8 = undefined,
    /// Asked, not answered: keys do nothing, so nothing typed now lands in a field, and
    /// nothing more is sent.
    busy: bool = false,
    /// Gets the name and password once; the password field is wiped when it returns.
    on_submit: *const fn (*anyopaque, name: []const u8, password: []const u8) void = undefined,
    ctx: *anyopaque = undefined,

    /// `self` stays where it is afterwards.
    pub fn init(self: *Greeter, allocator: std.mem.Allocator, ctx: *anyopaque, on_submit: *const fn (*anyopaque, []const u8, []const u8) void) !void {
        self.* = .{ .ctx = ctx, .on_submit = on_submit };
        const theme = try zui.Theme.zinc(allocator);
        self.message.ink = theme.ink2;
        self.root.background = theme.card;
        self.kids = .{ self.title.widget(), self.name.widget(), self.password.widget(), self.sign_in.widget(), self.message.widget() };
        self.root.kids = &self.kids;
        self.root.constraints = &.{ .{ .fixed = 36 }, .{ .fixed = 34 }, .{ .fixed = 34 }, .{ .fixed = 34 }, .{ .flex = 1 } };
        self.name.on_submit = .{ .ctx = self, .f = nameEntered };
        self.password.on_submit = .{ .ctx = self, .f = submit };
        self.sign_in.on_click = .{ .ctx = self, .f = submit };
        try self.ui.init(allocator, theme, self.root.widget());
        self.ui.setFocus(self.name.widget());
    }

    pub fn deinit(self: *Greeter) void {
        self.password.setText("");
        self.ui.deinit();
    }

    pub fn options(self: *Greeter) client.Options {
        return .{ .title = "Sign in", .name = "zgreeter", .width = 360, .height = 270, .on_key = key, .on_close = ignoreClose, .ctx = self };
    }

    fn nameEntered(ctx: ?*anyopaque, ui: *zui.Ui, _: usize) void {
        const self: *Greeter = @ptrCast(@alignCast(ctx.?));
        if (self.name.text().len > 0) ui.setFocus(self.password.widget());
    }

    fn submit(ctx: ?*anyopaque, ui: *zui.Ui, _: usize) void {
        const self: *Greeter = @ptrCast(@alignCast(ctx.?));
        if (self.busy) return;
        if (self.name.text().len == 0) return ui.setFocus(self.name.widget());
        self.busy = true;
        self.on_submit(self.ctx, self.name.text(), self.password.text());
        self.password.setText("");
        self.say("Checking", self.ui.theme.ink2);
    }

    fn say(self: *Greeter, words: []const u8, ink: @TypeOf(self.ui.theme.ink)) void {
        self.message.ink = ink;
        self.message.setText(words);
    }

    fn again(self: *Greeter, words: []const u8) void {
        self.busy = false;
        self.say(words, self.ui.theme.danger);
        self.ui.setFocus(self.password.widget());
    }

    /// Checked and refused. The words are the same whatever the reason.
    pub fn refused(self: *Greeter) void {
        self.again("That name and password do not match.");
    }

    pub fn wait(self: *Greeter, seconds: u32) void {
        const words = if (seconds > 90)
            std.fmt.bufPrint(&self.text, "Too many attempts. Try again in {d} minutes.", .{(seconds + 59) / 60})
        else
            std.fmt.bufPrint(&self.text, "Too many attempts. Try again in {d} seconds.", .{seconds});
        self.again(words catch "Too many attempts.");
    }

    /// Nothing is taken until `ready`: the machine has no random numbers yet, and may have no
    /// source of them.
    pub fn noRandom(self: *Greeter) void {
        self.busy = true;
        self.password.setText("");
        self.say("Waiting: this computer has no random numbers.", self.ui.theme.danger);
    }

    pub fn ready(self: *Greeter) void {
        self.busy = false;
        self.say("", self.ui.theme.ink2);
        self.ui.setFocus(self.name.widget());
    }

    fn key(ctx: *anyopaque, _: zui.event.Key) bool {
        const self: *Greeter = @ptrCast(@alignCast(ctx));
        return self.busy;
    }

    fn ignoreClose(_: *anyopaque) void {}
};
