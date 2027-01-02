//! The login screen. It only shows and asks, and decides nothing: the program that uses it, and
//! the service that does decide, are in zigix-os.

const std = @import("std");
const zui = @import("zui");
const client = @import("zcomp_client");
const w = zui.widgets;
const Widget = zui.Widget;
const sym = zui.event.sym;

pub const Question = @import("question.zig").Question;
pub const question = @import("question.zig");
pub const account = @import("account.zig");
pub const Approval = @import("approval.zig").Approval;
pub const ApprovalCommand = @import("approval.zig").Command;

/// For any field that takes a password (`TextField.setNote`).
pub const caps_note = "Caps Lock is on";

/// What to give as the name for repairing the computer as root. No account can be called so.
pub const rescue_name = ":rescue";

pub const Greeter = struct {
    ui: zui.Ui = undefined,
    title: w.Label = .{ .text = "Zigix", .size = 24 },
    name: w.TextField = .{ .placeholder = "User name" },
    password: w.TextField = .{ .placeholder = "Password", .password = true },
    sign_in: w.Button = .{ .label = "Sign in", .primary = true },
    message: w.Label = .{ .text = "" },
    /// The message's second line.
    more: w.Label = .{ .text = "", .ink = .ink2 },
    words: [2]Widget = undefined,
    below: w.Box = .{ .spacing = 0, .constraints = &.{ .{ .fixed = 20 }, .{ .fixed = 20 } } },
    /// Below all, if there is a text console to go to (`offerText`). It says the keys, too, which a program cannot press.
    to_text: w.Button = .{ .label = "Command line (Ctrl+Alt+F2)" },
    /// Above that one, if an account can be made here (`offerCreate`).
    new_account: w.Button = .{ .label = "Create account" },
    root: w.Box = .{ .padding = 24, .spacing = 12 },
    kids: [7]Widget = undefined,
    sizes: [7]zui.layout.Constraint = undefined,
    text: [80]u8 = undefined,
    /// The title, if it says the keyboard's layout.
    heading: [48]u8 = undefined,
    /// Asked, not answered: keys do nothing, so nothing typed now lands in a field, and
    /// nothing more is sent.
    busy: bool = false,
    /// Gets the name and password once; the password field is wiped when it returns.
    on_submit: *const fn (*anyopaque, name: []const u8, password: []const u8) void = undefined,
    /// `rescue_name` was given. The service is to start another login screen, in the form that
    /// `forRescue` makes: this one takes no key for the password. Null: it is a name like any other.
    on_rescue: ?*const fn (*anyopaque) void = null,
    /// Of that form: the user went back.
    on_cancel: ?*const fn (*anyopaque) void = null,
    rescuing: bool = false,
    /// Somebody wants the text console. Whether they get it is the service's to say: this screen is ended then, or
    /// stays as it is.
    on_text: ?*const fn (*anyopaque) void = null,
    /// Somebody wants an account. The service decides, as for the text console.
    on_create: ?*const fn (*anyopaque) void = null,
    explain: w.Label = .{ .text = "Root's password opens a shell as root." },
    ctx: *anyopaque = undefined,

    /// `self` stays where it is afterwards.
    pub fn init(self: *Greeter, allocator: std.mem.Allocator, ctx: *anyopaque, on_submit: *const fn (*anyopaque, []const u8, []const u8) void) !void {
        self.* = .{ .ctx = ctx, .on_submit = on_submit };
        self.message.ink = .ink2;
        self.root.background = .card;
        self.kids[0..5].* = .{ self.title.widget(), self.name.widget(), self.password.widget(), self.sign_in.widget(), self.below.widget() };
        self.words = .{ self.message.widget(), self.more.widget() };
        self.below.kids = &self.words;
        self.sizes = .{ .{ .fixed = 36 }, .{ .fixed = 34 }, .{ .fixed = 34 }, .{ .fixed = 34 }, .{ .flex = 1 }, .{ .fixed = 34 }, .{ .fixed = 34 } };
        self.root.kids = self.kids[0..5];
        self.root.constraints = &self.sizes;
        self.name.on_submit = .{ .ctx = self, .f = nameEntered };
        self.password.on_submit = .{ .ctx = self, .f = submit };
        self.sign_in.on_click = .{ .ctx = self, .f = submit };
        self.to_text.on_click = .{ .ctx = self, .f = wantText };
        self.new_account.on_click = .{ .ctx = self, .f = wantAccount };
        try self.ui.init(allocator, try zui.Theme.standard(allocator), self.root.widget());
        self.ui.setFocus(self.name.widget());
    }

    /// The button for the text console. Before `options`, which then has room for it; not with `forRescue`.
    pub fn offerText(self: *Greeter, on_text: *const fn (*anyopaque) void) void {
        self.on_text = on_text;
        self.buttons();
    }

    /// The button for a new account, with the same conditions.
    pub fn offerCreate(self: *Greeter, on_create: *const fn (*anyopaque) void) void {
        self.on_create = on_create;
        self.buttons();
    }

    fn buttons(self: *Greeter) void {
        var n: usize = 5;
        for ([_]bool{ self.on_create != null, self.on_text != null }, [_]Widget{ self.new_account.widget(), self.to_text.widget() }) |there, b| if (there) {
            self.kids[n] = b;
            n += 1;
        };
        self.root.kids = self.kids[0..n];
        self.ui.relayout();
    }

    /// An account was made for `name`, whose turn it is. The text lives as long as this.
    pub fn welcome(self: *Greeter, name: []const u8) void {
        self.name.setText(name);
        self.say("The account was created.", .ink2);
        self.ui.setFocus(self.password.widget());
    }

    /// Ask for root's password alone. What is submitted has `rescue_name` for the name.
    pub fn forRescue(self: *Greeter, on_cancel: *const fn (*anyopaque) void) void {
        self.rescuing = true;
        self.on_cancel = on_cancel;
        self.title.text = "Repair";
        self.explain.ink = .ink2;
        self.explain.node.ui = &self.ui;
        self.password.placeholder = "Root's password";
        self.sign_in.label = "Open the shell";
        self.name.setText(rescue_name);
        self.kids[1] = self.explain.widget();
        self.ui.relayout();
        self.ready();
    }

    /// Say beside the title which layout the keyboard has; null: nothing. The program that uses this
    /// decides which are worth a word, and says so again when it changes.
    pub fn setKeyboard(self: *Greeter, layout: ?[]const u8) void {
        const what: []const u8 = if (self.rescuing) "Repair" else "Zigix";
        self.title.setText(if (layout) |l| std.fmt.bufPrint(&self.heading, "{s} (keyboard: {s})", .{ what, l }) catch what else what);
    }

    pub fn deinit(self: *Greeter) void {
        self.password.setText("");
        self.ui.deinit();
    }

    pub fn options(self: *Greeter) client.Options {
        return .{ .title = "Sign in", .name = "zgreeter", .width = 360, .height = 270 + 46 * @as(u32, @intCast(self.root.kids.len - 5)) + if (self.on_text == null) @as(u32, 0) else 4, .on_key = key, .on_close = ignoreClose, .ctx = self };
    }

    fn nameEntered(ctx: ?*anyopaque, ui: *zui.Ui, _: usize) void {
        const self: *Greeter = @ptrCast(@alignCast(ctx.?));
        if (self.rescue()) return;
        // Who is used to it types the password right behind the name: that must not land in the name, for all to see.
        _ = self.isRoot();
        if (self.name.text().len > 0) ui.setFocus(self.password.widget());
    }

    /// Whether it is time for the other form; then nothing more is taken here.
    fn rescue(self: *Greeter) bool {
        const f = self.on_rescue orelse return false;
        if (self.rescuing or self.busy or !std.mem.eql(u8, self.name.text(), rescue_name)) return false;
        self.busy = true;
        self.password.setText("");
        self.say("One moment", .ink2);
        f(self.ctx);
        return true;
    }

    /// Every system has root, so to say that it has no session here tells nobody anything, and nobody takes the answer
    /// for one about the password. None is sent, and no attempt counted.
    fn isRoot(self: *Greeter) bool {
        if (self.rescuing or !std.mem.eql(u8, self.name.text(), "root")) return false;
        self.password.setText("");
        self.say("Root cannot sign in here. Use your own", .danger);
        self.more.setText(if (self.on_text == null) "name." else "name, or the command line (Ctrl+Alt+F2).");
        self.more.ink = .danger;
        return true;
    }

    /// Caps Lock, as the service that starts this screen knows it. From then on each key says it.
    pub fn setCaps(self: *Greeter, on: bool) void {
        self.password.setNote(if (on) caps_note else "");
    }

    fn submit(ctx: ?*anyopaque, ui: *zui.Ui, _: usize) void {
        const self: *Greeter = @ptrCast(@alignCast(ctx.?));
        if (self.busy or self.rescue()) return;
        if (self.name.text().len == 0) return ui.setFocus(self.name.widget());
        if (self.isRoot()) return ui.setFocus(self.name.widget());
        self.busy = true;
        self.on_submit(self.ctx, self.name.text(), self.password.text());
        self.password.setText("");
        self.say("Checking", .ink2);
    }

    /// At any time, a password being checked or none being taken.
    fn wantText(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
        const self: *Greeter = @ptrCast(@alignCast(ctx.?));
        if (self.on_text) |f| f(self.ctx);
    }

    /// Not while a password is checked: that is somebody else's.
    fn wantAccount(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
        const self: *Greeter = @ptrCast(@alignCast(ctx.?));
        if (self.busy) return;
        self.password.setText("");
        if (self.on_create) |f| f(self.ctx);
    }

    fn say(self: *Greeter, words: []const u8, ink: zui.theme.Tone) void {
        self.message.ink = ink;
        self.message.setText(words);
        self.more.setText("");
    }

    fn again(self: *Greeter, words: []const u8) void {
        self.busy = false;
        self.say(words, .danger);
        self.ui.setFocus(self.password.widget());
    }

    /// Checked and refused. The words are the same whatever the reason.
    pub fn refused(self: *Greeter) void {
        self.again(if (self.rescuing) "That password was not accepted." else "That name and password do not match.");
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
        self.say("Waiting: this computer has no random numbers.", .danger);
    }

    pub fn ready(self: *Greeter) void {
        self.busy = false;
        self.say(if (self.rescuing) "Esc goes back to signing in." else "", .ink2);
        self.ui.setFocus(if (self.rescuing) self.password.widget() else self.name.widget());
    }

    fn key(ctx: *anyopaque, k: zui.event.Key) bool {
        const self: *Greeter = @ptrCast(@alignCast(ctx));
        self.setCaps(k.mods.caps);
        // Tab still leads to the button for the text console, and that takes its keys.
        if (self.busy) return self.on_text == null or !(k.sym == sym.tab or self.to_text.node.focused);
        if (self.rescuing) {
            if (k.sym != sym.escape) return false;
            self.busy = true;
            self.password.setText("");
            self.on_cancel.?(self.ctx);
            return true;
        }
        // However the password came to have the keys.
        return self.password.node.focused and self.rescue();
    }

    fn ignoreClose(_: *anyopaque) void {}
};
