//! What the seat asks a person before a program of theirs changes a setting of the machine, or an account. Like the login screen it
//! only shows and asks: the service that checks the password and makes the change is in zigix-os.
//!
//! All of what is asked can be read, or there is no question: a text that does not fit is an error, never cut.

const std = @import("std");
const zui = @import("zui");
const client = @import("zcomp_client");
const w = zui.widgets;
const Widget = zui.Widget;
const sym = zui.event.sym;

pub const Kind = enum {
    time_zone,
    keyboard,
    /// What follows a right password is another page (account.zig): who it is for, or the new password.
    add_account,
    password,
    /// `from` is the account.
    remove_account,
};

pub const Facts = struct {
    kind: Kind,
    /// The setting as it is, and as it would be. Empty where there is none.
    from: []const u8,
    to: []const u8,
    /// The file of the program that asks, as the kernel names it. Nothing that the program says of itself.
    program: []const u8,
    process: u32,
    /// Whose session it is.
    user: []const u8,
    /// Whose password it takes.
    password_of: []const u8,
};

pub const Question = struct {
    ui: zui.Ui = undefined,
    title: w.Label = .{ .text = "", .size = 24 },
    names: [rows]w.Label = undefined,
    values: [rows]w.Label = undefined,
    pairs: [rows][2]Widget = undefined,
    lines: [rows]w.Box = undefined,
    /// A window of a program can look like this one, but it cannot cover the panel.
    sign: w.Label = .{ .text = "System questions always hide the panel." },
    password: w.TextField = .{ .password = true },
    message: w.Label = .{ .text = "Not your request? Press Escape." },
    cancel: w.Button = .{ .label = "Cancel" },
    allow: w.Button = .{ .label = "", .primary = true },
    choice: [2]Widget = undefined,
    buttons: w.Box = .{ .dir = .horizontal, .constraints = &.{ .{ .flex = 1 }, .{ .flex = 1 } } },
    root: w.Box = .{ .padding = padding },
    kids: [rows + 5]Widget = undefined,
    sizes: [rows + 5]zui.layout.Constraint = @splat(.{ .fixed = 22 }),
    process: [16]u8 = undefined,
    text: [48]u8 = undefined,
    /// Nothing is taken: before `begin`, while a password is checked, and after "no".
    busy: bool = true,
    /// Gets the password once; the field is wiped when it returns.
    on_submit: *const fn (*anyopaque, password: []const u8) void = undefined,
    on_cancel: *const fn (*anyopaque) void = undefined,
    ctx: *anyopaque = undefined,

    pub const width = 480;
    pub const height = 440;
    const padding = 24;
    const name_width = 120;
    /// The program's file has two.
    const rows = 7;

    /// `self` stays where it is afterwards, and so do the texts of `f`. It takes nothing until `begin`.
    pub fn init(self: *Question, allocator: std.mem.Allocator, f: Facts, ctx: *anyopaque, on_submit: *const fn (*anyopaque, []const u8) void, on_cancel: *const fn (*anyopaque) void) !void {
        self.* = .{ .ctx = ctx, .on_submit = on_submit, .on_cancel = on_cancel };
        try self.ui.init(allocator, try zui.Theme.standard(allocator), self.root.widget());
        errdefer self.ui.deinit();
        for ([_][]const u8{ f.from, f.to, f.program, f.user, f.password_of }) |t| if (!isText(t)) return error.NotText;

        self.title.text = switch (f.kind) {
            .time_zone => "Change time zone",
            .keyboard => "Change keyboard",
            .add_account => "Add account",
            .password => "Change password",
            .remove_account => "Remove account",
        };
        self.allow.label = switch (f.kind) {
            .add_account, .password => "Continue",
            else => self.title.text,
        };
        const first: [2][2][]const u8 = switch (f.kind) {
            .time_zone, .keyboard => .{ .{ "Current", f.from }, .{ "New", f.to } },
            .remove_account => .{ .{ "Account", f.from }, .{ "Home folder", "Deleted, with all files in it" } },
            .add_account, .password => .{ .{ "", "" }, .{ "", "" } },
        };
        const cut = self.fits(f.program);
        const shown = [rows][2][]const u8{
            first[0],
            first[1],
            .{ "User", f.user },
            .{ "Requested by", f.program[0..cut] },
            .{ "", f.program[cut..] },
            .{ "Process", std.fmt.bufPrint(&self.process, "{d}", .{f.process}) catch unreachable },
            // Beside the field, for one that has the keys shows no placeholder.
            .{ "Password of", f.password_of },
        };
        self.kids[0] = self.title.widget();
        var n: usize = 1;
        for (shown, 0..) |x, i| {
            if (self.fits(x[1]) != x[1].len) return error.TooLong;
            self.names[i] = .{ .text = x[0], .ink = .ink2 };
            self.values[i] = .{ .text = x[1] };
            self.pairs[i] = .{ self.names[i].widget(), self.values[i].widget() };
            self.lines[i] = .{ .dir = .horizontal, .spacing = 0, .kids = &self.pairs[i], .constraints = &.{ .{ .fixed = name_width }, .{ .flex = 1 } } };
            if (x[0].len + x[1].len == 0) continue;
            self.kids[n] = self.lines[i].widget();
            n += 1;
        }
        self.password.on_submit = .{ .ctx = self, .f = submit };
        self.allow.on_click = .{ .ctx = self, .f = submit };
        self.cancel.on_click = .{ .ctx = self, .f = refuse };
        self.sign.ink = .ink2;
        self.message.ink = .ink2;
        self.choice = .{ self.cancel.widget(), self.allow.widget() };
        self.buttons.kids = &self.choice;
        self.kids[n..][0..4].* = .{ self.password.widget(), self.message.widget(), self.buttons.widget(), self.sign.widget() };
        self.root.background = .card;
        self.root.kids = self.kids[0 .. n + 4];
        self.sizes[0] = .{ .fixed = 36 };
        self.sizes[n] = .{ .fixed = 34 };
        self.sizes[n + 2] = .{ .fixed = 34 };
        self.sizes[n + 3] = .{ .flex = 1 };
        self.root.constraints = self.sizes[0 .. n + 4];
        self.ui.relayout();
        self.ui.setFocus(self.password.widget());
    }

    pub fn deinit(self: *Question) void {
        self.password.setText("");
        self.ui.deinit();
    }

    pub fn options(self: *Question) client.Options {
        return .{ .title = "System question", .name = "zgreeter", .width = width, .height = height, .on_key = key, .on_close = ignoreClose, .ctx = self };
    }

    /// How much of it one line has room for.
    fn fits(self: *Question, t: []const u8) usize {
        const room: f32 = width - 2 * padding - name_width;
        var n = t.len;
        while (n > 0 and self.ui.textWidth(.ui, self.ui.theme.font_size, t[0..n]) > room) n -= 1;
        return n;
    }

    /// Keys and clicks count from here on. What was typed before was meant for something else.
    pub fn begin(self: *Question) void {
        self.password.setText("");
        self.busy = false;
        self.ui.setFocus(self.password.widget());
    }

    fn submit(ctx: ?*anyopaque, ui: *zui.Ui, _: usize) void {
        const self: *Question = @ptrCast(@alignCast(ctx.?));
        // Always so while a password is checked, and before `begin`.
        if (self.password.text().len == 0) return ui.setFocus(self.password.widget());
        self.busy = true;
        self.on_submit(self.ctx, self.password.text());
        self.password.setText("");
        self.say("Checking", .ink2);
    }

    fn refuse(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
        const self: *Question = @ptrCast(@alignCast(ctx.?));
        if (self.busy) return;
        self.busy = true;
        self.password.setText("");
        self.on_cancel(self.ctx);
    }

    fn say(self: *Question, words: []const u8, ink: zui.theme.Tone) void {
        self.message.ink = ink;
        self.message.setText(words);
    }

    fn again(self: *Question, words: []const u8) void {
        self.begin();
        self.say(words, .danger);
    }

    pub fn refused(self: *Question) void {
        self.again("Incorrect password.");
    }

    pub fn wait(self: *Question, seconds: u32) void {
        self.again(std.fmt.bufPrint(&self.text, "Too many attempts. Retry in {d} s.", .{seconds}) catch unreachable);
    }

    fn key(ctx: *anyopaque, k: zui.event.Key) bool {
        const self: *Question = @ptrCast(@alignCast(ctx));
        if (self.busy) return true;
        if (k.sym != sym.escape) return false;
        refuse(self, &self.ui, 0);
        return true;
    }

    fn ignoreClose(_: *anyopaque) void {}
};

/// Characters that look like themselves: a file's name can have any others, and could look like another file's.
fn isText(t: []const u8) bool {
    for (t) |c| if (c < ' ' or c > '~') return false;
    return true;
}
