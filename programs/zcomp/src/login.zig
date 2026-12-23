//! What a user sees around a login: the login screen (`Greeter`) and the small window a session
//! starts with (`Welcome`). Both only show and ask; they decide nothing. The programs that use
//! them, and the service that does decide, are in zigix-os.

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

    fn key(ctx: *anyopaque, _: zui.event.Key) bool {
        const self: *Greeter = @ptrCast(@alignCast(ctx));
        return self.busy;
    }

    fn ignoreClose(_: *anyopaque) void {}
};

pub const Welcome = struct {
    ui: zui.Ui = undefined,
    who: w.Label = .{ .text = "", .size = 16 },
    notes: w.Button = .{ .label = "Notes" },
    counter: w.Button = .{ .label = "Counter" },
    log_out: w.Button = .{ .label = "Log out", .primary = true },
    row: w.Box = .{ .dir = .horizontal },
    root: w.Box = .{ .padding = 16, .spacing = 12 },
    row_kids: [2]Widget = undefined,
    kids: [3]Widget = undefined,
    text: [80]u8 = undefined,
    choice: ?Choice = null,

    pub const Choice = enum { notes, counter, log_out };

    /// `self` stays where it is afterwards.
    pub fn init(self: *Welcome, allocator: std.mem.Allocator, user: []const u8) !void {
        self.* = .{};
        self.who.text = std.fmt.bufPrint(&self.text, "Signed in as {s}", .{user}) catch "Signed in";
        self.row_kids = .{ self.notes.widget(), self.counter.widget() };
        self.row.kids = &self.row_kids;
        self.row.constraints = &.{ .{ .flex = 1 }, .{ .flex = 1 } };
        self.kids = .{ self.who.widget(), self.row.widget(), self.log_out.widget() };
        self.root.kids = &self.kids;
        self.root.constraints = &.{ .{ .flex = 1 }, .{ .fixed = 32 }, .{ .fixed = 32 } };
        self.notes.on_click = .{ .ctx = self, .f = choose(.notes) };
        self.counter.on_click = .{ .ctx = self, .f = choose(.counter) };
        self.log_out.on_click = .{ .ctx = self, .f = choose(.log_out) };
        try self.ui.init(allocator, try zui.Theme.zinc(allocator), self.root.widget());
    }

    pub fn deinit(self: *Welcome) void {
        self.ui.deinit();
    }

    /// Closing this window is logging out: it is what the session lasts as long as.
    pub fn options(self: *Welcome) client.Options {
        return .{ .title = "Session", .name = "zsession", .width = 260, .height = 150, .min_width = 220, .min_height = 140, .on_close = closed, .ctx = self };
    }

    fn choose(comptime c: Choice) *const fn (?*anyopaque, *zui.Ui, usize) void {
        return struct {
            fn f(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
                const self: *Welcome = @ptrCast(@alignCast(ctx.?));
                self.choice = c;
            }
        }.f;
    }

    fn closed(ctx: *anyopaque) void {
        const self: *Welcome = @ptrCast(@alignCast(ctx));
        self.choice = .log_out;
    }
};
