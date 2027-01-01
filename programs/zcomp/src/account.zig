//! Making an account at the login screen: the administrator's password (`Permission`), and then who the account is for
//! (`NewAccount`). The same page takes a new password for an account that there is. Like the login screen they only show and ask. What a name may be is asked of the code that writes the
//! account files, so that a mistake is said beside its field; the service in zigix-os, which makes the
//! account, asks it again.

const std = @import("std");
const zui = @import("zui");
const client = @import("zcomp_client");
const accounts = @import("accounts");
const w = zui.widgets;
const Widget = zui.Widget;
const Constraint = zui.layout.Constraint;
const sym = zui.event.sym;

/// In bytes, as the service takes them.
pub const max_name = 32;
pub const max_full_name = 64;
pub const max_password = 256;

const padding = 24;
/// As at the login screen, which says it too.
const caps_note = @import("login.zig").caps_note;

/// What is wrong with a user name. Null: nothing.
pub fn nameProblem(s: []const u8) ?[]const u8 {
    if (s.len == 0) return "Choose a user name.";
    if (s.len > max_name) return "At most 32 characters.";
    if (s[0] == '-') return "It cannot begin with a hyphen.";
    for (s, 0..) |c, i| {
        const end = c == '$' and i > 0 and i == s.len - 1;
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '.' and c != '-' and !end) return "Only a-z, A-Z, 0-9, dot, hyphen and _";
    }
    return if (accounts.isName(s)) null else "It needs at least one letter.";
}

pub fn fullNameProblem(s: []const u8) ?[]const u8 {
    if (s.len > max_full_name) return "This is too long.";
    return if (accounts.isText(s)) null else "It cannot have a colon.";
}

pub fn passwordProblem(s: []const u8) ?[]const u8 {
    if (s.len == 0) return "Choose a password.";
    return if (s.len > max_password) "This is too long." else null;
}

fn waitText(b: []u8, seconds: u32) []const u8 {
    return (if (seconds > 90)
        std.fmt.bufPrint(b, "Too many attempts. Try again in {d} minutes.", .{seconds / 60 + @intFromBool(seconds % 60 != 0)})
    else
        std.fmt.bufPrint(b, "Too many attempts. Try again in {d} seconds.", .{seconds})) catch unreachable;
}

const two_buttons = [_]Constraint{ .{ .flex = 1 }, .{ .flex = 1 } };

pub const Permission = struct {
    ui: zui.Ui = undefined,
    title: w.Label = .{ .text = "Create account", .size = 24 },
    explain: w.Label = .{ .text = "Root's password allows a new account.", .ink = .ink2 },
    password: w.TextField = .{ .placeholder = "Root's password", .password = true },
    message: w.Label = .{ .text = "", .ink = .ink2 },
    cancel: w.Button = .{ .label = "Cancel" },
    go_on: w.Button = .{ .label = "Continue", .primary = true },
    choice: [2]Widget = undefined,
    buttons: w.Box = .{ .dir = .horizontal, .constraints = &two_buttons },
    root: w.Box = .{ .padding = padding, .spacing = 12, .background = .card },
    kids: [5]Widget = undefined,
    text: [64]u8 = undefined,
    /// Nothing is taken: while a password is checked, and after "no".
    busy: bool = false,
    /// Presses of keys, for who wants to know whether somebody is there.
    presses: u32 = 0,
    calls: Calls = undefined,
    ctx: *anyopaque = undefined,

    pub const Calls = struct {
        /// Gets the password once; the field is wiped when it returns.
        password: *const fn (*anyopaque, []const u8) void,
        cancel: *const fn (*anyopaque) void,
    };
    pub const width = 360;
    pub const height = 250;

    /// `self` stays where it is afterwards.
    pub fn init(self: *Permission, allocator: std.mem.Allocator, ctx: *anyopaque, calls: Calls) !void {
        self.* = .{ .ctx = ctx, .calls = calls };
        self.choice = .{ self.cancel.widget(), self.go_on.widget() };
        self.buttons.kids = &self.choice;
        self.kids = .{ self.title.widget(), self.explain.widget(), self.password.widget(), self.buttons.widget(), self.message.widget() };
        self.root.kids = &self.kids;
        self.root.constraints = &.{ .{ .fixed = 36 }, .{ .fixed = 20 }, .{ .fixed = 34 }, .{ .fixed = 34 }, .{ .flex = 1 } };
        self.password.on_submit = .{ .ctx = self, .f = submit };
        self.go_on.on_click = .{ .ctx = self, .f = submit };
        self.cancel.on_click = .{ .ctx = self, .f = refuse };
        try self.ui.init(allocator, try zui.Theme.standard(allocator), self.root.widget());
        self.ui.setFocus(self.password.widget());
    }

    pub fn deinit(self: *Permission) void {
        self.password.setText("");
        self.ui.deinit();
    }

    pub fn options(self: *Permission) client.Options {
        return .{ .title = "Create account", .name = "zgreeter", .width = width, .height = height, .on_key = key, .on_close = ignoreClose, .ctx = self };
    }

    fn submit(ctx: ?*anyopaque, ui: *zui.Ui, _: usize) void {
        const self: *Permission = @ptrCast(@alignCast(ctx.?));
        if (self.busy) return;
        if (self.password.text().len == 0) return ui.setFocus(self.password.widget());
        self.busy = true;
        self.calls.password(self.ctx, self.password.text());
        self.password.setText("");
        self.say("Checking", .ink2);
    }

    fn refuse(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
        const self: *Permission = @ptrCast(@alignCast(ctx.?));
        if (self.busy) return;
        self.leave();
    }

    /// Nobody goes on here.
    pub fn leave(self: *Permission) void {
        self.busy = true;
        self.password.setText("");
        self.calls.cancel(self.ctx);
    }

    /// Caps Lock, as the service that starts this screen knows it. From then on each key says it.
    pub fn setCaps(self: *Permission, on: bool) void {
        self.password.setNote(if (on) caps_note else "");
    }

    fn say(self: *Permission, words: []const u8, ink: zui.theme.Tone) void {
        self.message.ink = ink;
        self.message.setText(words);
    }

    fn again(self: *Permission, words: []const u8) void {
        self.busy = false;
        self.password.setText("");
        self.say(words, .danger);
        self.ui.setFocus(self.password.widget());
    }

    pub fn refused(self: *Permission) void {
        self.again("That password was not accepted.");
    }

    pub fn wait(self: *Permission, seconds: u32) void {
        self.again(waitText(&self.text, seconds));
    }

    fn key(ctx: *anyopaque, k: zui.event.Key) bool {
        const self: *Permission = @ptrCast(@alignCast(ctx));
        self.presses +%= 1;
        self.setCaps(k.mods.caps);
        if (self.busy) return true;
        if (k.sym != sym.escape) return false;
        self.leave();
        return true;
    }

    fn ignoreClose(_: *anyopaque) void {}
};

/// Why there is no account, as far as the service says.
pub const Problem = enum {
    name_taken,
    bad_name,
    bad_full_name,
    bad_password,
    disk_full,
    too_many,
    busy,
    failed,

    pub fn words(p: Problem) []const u8 {
        return switch (p) {
            .name_taken => "This name is in use.",
            .bad_name => "This name cannot be used.",
            .bad_full_name => "This cannot be used.",
            .bad_password => "This cannot be used.",
            .disk_full => "The disk is full. No account was created.",
            .too_many => "There is no room for another account.",
            .busy => "Accounts are being changed. Try again.",
            .failed => "The account could not be created.",
        };
    }
};

/// What the page is for.
pub const Purpose = enum {
    /// The first account of the computer: there is no login screen to go back to.
    first,
    another,
    /// A new password for who is signed in.
    password,
};

pub const NewAccount = struct {
    ui: zui.Ui = undefined,
    title: w.Label = .{ .text = "Create account", .size = 24 },
    names: [rows]w.Label = undefined,
    fields: [rows]w.TextField = undefined,
    problems: [rows]w.Label = undefined,
    gaps: [rows + 1]w.Label = undefined,
    sizes: [2 * rows + 6]Constraint = undefined,
    pairs: [2 * rows + 1][2]Widget = undefined,
    lines: [2 * rows + 1]w.Box = undefined,
    show: w.Button = .{ .label = "Show password" },
    message: w.Label = .{ .text = "", .ink = .ink2 },
    cancel: w.Button = .{ .label = "Cancel" },
    create: w.Button = .{ .label = "Create account", .primary = true },
    space: w.Label = .{ .text = "" },
    to_text: w.Button = .{ .label = "Command line (Ctrl+Alt+F2)" },
    choice: [2]Widget = undefined,
    buttons: w.Box = .{ .dir = .horizontal, .constraints = &two_buttons },
    root: w.Box = .{ .padding = padding, .spacing = 0, .background = .card },
    kids: [2 * rows + 6]Widget = undefined,
    purpose: Purpose = .first,
    /// Nothing is taken: while the account is being made, and after the end.
    busy: bool = false,
    presses: u32 = 0,
    calls: Calls = undefined,
    ctx: *anyopaque = undefined,

    pub const Calls = struct {
        /// Gets each once, checked; the passwords are wiped when it returns.
        create: *const fn (*anyopaque, full_name: []const u8, name: []const u8, password: []const u8) void,
        /// Not in a first start, where there is no login screen to go back to.
        cancel: *const fn (*anyopaque) void,
        /// Somebody wants the text console. Null: there is none to go to.
        text: ?*const fn (*anyopaque) void,
    };
    const rows = 4;
    const Row = enum(usize) { full_name, name, password, again };
    const labels = [rows][]const u8{ "Full name", "User name", "Password", "Repeat password" };
    const name_width = 130;
    const line = 34;
    const below = 22;
    pub const width = 480;

    pub fn height(self: *const NewAccount) u32 {
        return 2 * padding + 44 + self.shown() * (line + below) + line + 30 + line + if (self.calls.text == null) @as(u32, 0) else 10 + line;
    }

    /// How many fields there are: a new password has no names.
    fn shown(self: *const NewAccount) u32 {
        return if (self.purpose == .password) 2 else rows;
    }

    /// `self` stays where it is afterwards.
    pub fn init(self: *NewAccount, allocator: std.mem.Allocator, purpose: Purpose, ctx: *anyopaque, calls: Calls) !void {
        self.* = .{ .ctx = ctx, .calls = calls, .purpose = purpose };
        switch (purpose) {
            .first => self.title.text = "Create your account",
            .another => {},
            .password => {
                self.title.text = "New password";
                self.create.label = "Change password";
            },
        }
        const pair = [_]Constraint{ .{ .fixed = name_width }, .{ .flex = 1 } };
        for (0..rows) |i| {
            self.names[i] = .{ .text = labels[i], .ink = .ink2 };
            self.fields[i] = .{ .placeholder = if (i == 0) "Optional" else labels[i], .password = i >= 2, .secret = i >= 2, .on_submit = .{ .ctx = self, .f = entered } };
            self.problems[i] = .{ .text = "", .ink = .danger };
            self.gaps[i] = .{ .text = "" };
            self.pairs[2 * i] = .{ self.names[i].widget(), self.fields[i].widget() };
            self.pairs[2 * i + 1] = .{ self.gaps[i].widget(), self.problems[i].widget() };
        }
        self.gaps[rows] = .{ .text = "" };
        self.pairs[2 * rows] = .{ self.gaps[rows].widget(), self.show.widget() };
        for (&self.lines, 0..) |*l, i| {
            l.* = .{ .dir = .horizontal, .spacing = 0, .constraints = &pair, .kids = &self.pairs[i] };
        }
        self.show.on_click = .{ .ctx = self, .f = toggle };
        self.create.on_click = .{ .ctx = self, .f = submit };
        self.cancel.on_click = .{ .ctx = self, .f = refuse };
        self.to_text.on_click = .{ .ctx = self, .f = wantText };
        self.choice = .{ self.cancel.widget(), self.create.widget() };
        self.buttons.kids = if (purpose == .first) self.choice[1..] else &self.choice;
        self.kids[0] = self.title.widget();
        self.sizes[0] = .{ .fixed = 44 };
        var n: usize = 1;
        for (2 * (rows - self.shown())..2 * rows) |i| {
            self.kids[n] = self.lines[i].widget();
            self.sizes[n] = .{ .fixed = if (i % 2 == 0) line else below };
            n += 1;
        }
        const last = [_]Widget{ self.lines[2 * rows].widget(), self.message.widget(), self.buttons.widget(), self.space.widget(), self.to_text.widget() };
        const tall = [_]u32{ line, 30, line, 10, line };
        const many: usize = if (calls.text == null) 3 else 5;
        for (last[0..many], tall[0..many]) |k, h| {
            self.kids[n] = k;
            self.sizes[n] = .{ .fixed = h };
            n += 1;
        }
        self.root.kids = self.kids[0..n];
        self.root.constraints = self.sizes[0..n];
        try self.ui.init(allocator, try zui.Theme.standard(allocator), self.root.widget());
        self.ui.setFocus(self.top().widget());
    }

    pub fn deinit(self: *NewAccount) void {
        self.forget();
        self.ui.deinit();
    }

    pub fn options(self: *NewAccount) client.Options {
        return .{ .title = self.title.text, .name = "zgreeter", .width = width, .height = self.height(), .on_key = key, .on_close = ignoreClose, .ctx = self };
    }

    /// The first of them.
    fn top(self: *NewAccount) *w.TextField {
        return &self.fields[rows - self.shown()];
    }

    pub fn field(self: *NewAccount, r: Row) *w.TextField {
        return &self.fields[@intFromEnum(r)];
    }

    /// The passwords, and that they are shown.
    pub fn forget(self: *NewAccount) void {
        self.field(.password).setText("");
        self.field(.again).setText("");
        self.showPasswords(false);
    }

    /// Whether there is a password to forget.
    pub fn holds(self: *NewAccount) bool {
        return self.field(.password).text().len + self.field(.again).text().len > 0;
    }

    fn showPasswords(self: *NewAccount, on: bool) void {
        for ([_]Row{ .password, .again }) |r| {
            self.field(r).password = !on;
            self.field(r).node.invalidate();
        }
        self.show.label = if (on) "Hide password" else "Show password";
        self.show.node.invalidate();
    }

    fn toggle(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
        const self: *NewAccount = @ptrCast(@alignCast(ctx.?));
        if (!self.busy) self.showPasswords(self.field(.password).password);
    }

    fn entered(ctx: ?*anyopaque, ui: *zui.Ui, _: usize) void {
        const self: *NewAccount = @ptrCast(@alignCast(ctx.?));
        for (self.fields[0 .. rows - 1], self.fields[1..]) |*f, *next| if (f.node.focused) return ui.setFocus(next.widget());
        submit(ctx, ui, 0);
    }

    fn submit(ctx: ?*anyopaque, ui: *zui.Ui, _: usize) void {
        const self: *NewAccount = @ptrCast(@alignCast(ctx.?));
        if (self.busy) return;
        const password = self.field(.password).text();
        const found = [rows]?[]const u8{
            fullNameProblem(self.field(.full_name).text()),
            if (self.purpose == .password) null else nameProblem(self.field(.name).text()),
            passwordProblem(password),
            // Both are in this process, and typed by who sits here.
            if (password.len > 0 and !std.mem.eql(u8, password, self.field(.again).text())) "The passwords are not the same." else null, // zig-lens-ignore: EQL-FOR-SECRETS both are the user's own
        };
        self.say("", .ink2);
        var at: ?usize = null;
        for (found, 0..) |p, i| {
            self.problems[i].setText(p orelse "");
            if (p != null and at == null) at = i;
        }
        if (at) |i| return ui.setFocus(self.fields[i].widget());
        self.busy = true;
        self.calls.create(self.ctx, self.field(.full_name).text(), self.field(.name).text(), password);
        self.forget();
        self.say(if (self.purpose == .password) "Changing the password" else "Creating the account", .ink2);
    }

    /// Nothing was made.
    pub fn failed(self: *NewAccount, p: Problem) void {
        self.busy = false;
        const at: ?Row = switch (p) {
            .name_taken, .bad_name => .name,
            .bad_full_name => .full_name,
            .bad_password => .password,
            else => null,
        };
        self.say(if (at != null) "" else if (p == .failed and self.purpose == .password) "The password could not be changed." else p.words(), .danger);
        if (at) |r| self.problems[@intFromEnum(r)].setText(p.words());
        // The passwords are gone: they are asked for again, after what was wrong.
        self.ui.setFocus(self.field(at orelse .password).widget());
    }

    /// Nothing is taken until `ready`: the machine has no random numbers yet, and may have no source of them.
    pub fn noRandom(self: *NewAccount) void {
        self.busy = true;
        self.forget();
        self.say("Waiting: this computer has no random numbers.", .danger);
    }

    pub fn ready(self: *NewAccount) void {
        self.busy = false;
        self.say("", .ink2);
        self.ui.setFocus(self.top().widget());
    }

    fn refuse(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
        const self: *NewAccount = @ptrCast(@alignCast(ctx.?));
        if (!self.busy) self.leave();
    }

    /// Nobody goes on here. In a first start the page stays, without the passwords.
    pub fn leave(self: *NewAccount) void {
        self.forget();
        if (self.purpose == .first) return;
        self.busy = true;
        self.calls.cancel(self.ctx);
    }

    /// At any time, as at the login screen.
    fn wantText(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
        const self: *NewAccount = @ptrCast(@alignCast(ctx.?));
        self.forget();
        if (self.calls.text) |f| f(self.ctx);
    }

    /// Caps Lock, as the service that starts this screen knows it. From then on each key says it.
    pub fn setCaps(self: *NewAccount, on: bool) void {
        for ([_]Row{ .password, .again }) |x| self.field(x).setNote(if (on) caps_note else "");
    }

    fn say(self: *NewAccount, words: []const u8, ink: zui.theme.Tone) void {
        self.message.ink = ink;
        self.message.setText(words);
    }

    fn key(ctx: *anyopaque, k: zui.event.Key) bool {
        const self: *NewAccount = @ptrCast(@alignCast(ctx));
        self.presses +%= 1;
        self.setCaps(k.mods.caps);
        // Tab still leads to the button for the text console, and that takes its keys.
        if (self.busy) return self.calls.text == null or !(k.sym == sym.tab or self.to_text.node.focused);
        if (k.sym != sym.escape) return false;
        self.leave();
        return true;
    }

    fn ignoreClose(_: *anyopaque) void {}
};
