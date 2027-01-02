//! What the seat asks a person before a command runs as somebody else, in the place of a device that could be asked. It only
//! shows and asks, as question.zig does. All of the command is on the screen at once, in rows that are cut at the same column;
//! what needs more of them is an error, and is not asked.
//!
//! The texts come as they are to be shown, each in quotes, in printable ASCII and letters with an accent; any other is an error.

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const client = @import("zcomp_client");
const w = zui.widgets;
const Widget = zui.Widget;
const Rect = zr.Rect;
const sym = zui.event.sym;

pub const Command = struct {
    /// Whose session it is, and the account the command would run as.
    user: []const u8,
    uid: u32,
    target: []const u8,
    /// The command reads what is typed in the asking program's terminal, and that program can type there.
    input: bool,
    folder: []const u8,
    program: []const u8,
    /// Run by `program`. Empty: there is none.
    script: []const u8 = "",
    arguments: []const []const u8,
    /// Whose password it takes.
    password_of: []const u8,
};

const Row = struct { name: []const u8 = "", text: []const u8 };

/// The rows, all of them.
const Rows = struct {
    node: zui.Node = .{},
    rows: []const Row = &.{},

    const name_width = 100;
    const pad = 8;
    const row_height = 19;

    fn widget(self: *Rows) Widget {
        return zui.widget.make(Rows, self);
    }
    pub fn measure(_: *Rows, _: *zui.Ui) zui.widget.Size {
        return .{ .w = 320, .h = Approval.lines * row_height + 2 * pad };
    }
    pub fn describe(self: *Rows, v: zui.describe.View) zui.describe.View {
        return v.add(.{ .role = .table, .at = self.node.bounds });
    }
    pub fn paint(self: *Rows, p: *zui.Painter) void {
        const t = p.ui.theme;
        const b = self.node.bounds;
        const radius: f32 = @floatFromInt(t.radius);
        p.rounded(b, radius, t.ground);
        for (self.rows, 0..) |r, i| {
            const at = Rect.init(b.x + pad, b.y + pad + @as(i32, @intCast(i)) * row_height, b.w - 2 * pad, row_height);
            const base = p.ui.baseline(.mono, t.font_size, at);
            p.text(@floatFromInt(at.x), base, r.name, .ui, t.font_size, t.ink2);
            p.text(@floatFromInt(at.x + name_width), base, r.text, .mono, t.font_size, t.ink);
        }
        p.border(b, radius, 1, t.edge);
    }
};

pub const Approval = struct {
    ui: zui.Ui = undefined,
    title: w.Label = .{ .text = "Run a command", .size = 24 },
    names: [facts]w.Label = undefined,
    values: [facts]w.Label = undefined,
    pairs: [facts][2]Widget = undefined,
    fact: [facts]w.Box = undefined,
    table: Rows = .{},
    rows: [lines]Row = undefined,
    n_rows: usize = 0,
    password: w.TextField = .{ .password = true },
    whose: w.Label = .{ .text = "", .ink = .ink2 },
    pair: [2]Widget = undefined,
    ask: w.Box = .{ .dir = .horizontal, .spacing = 8, .constraints = &.{ .{ .fixed = 200 }, .{ .flex = 1 } } },
    message: w.Label = .{ .text = "Not your request? Press Escape.", .ink = .ink2 },
    cancel: w.Button = .{ .label = "Cancel" },
    allow: w.Button = .{ .label = "Run", .primary = true },
    choice: [2]Widget = undefined,
    buttons: w.Box = .{ .dir = .horizontal, .constraints = &.{ .{ .flex = 1 }, .{ .flex = 1 } } },
    /// A window of a program can look like this one, but it cannot cover the panel.
    sign: w.Label = .{ .text = "System questions always hide the panel.", .ink = .ink2 },
    root: w.Box = .{ .padding = padding, .spacing = 6, .background = .card },
    kids: [facts + 6]Widget = undefined,
    numbers: [lines][16]u8 = undefined,
    user: [64]u8 = undefined,
    of: [64]u8 = undefined,
    text: [48]u8 = undefined,
    /// Nothing is taken: before `begin`, while a password is checked, and after "no".
    busy: bool = true,
    on_submit: *const fn (*anyopaque, password: []const u8) void = undefined,
    on_cancel: *const fn (*anyopaque) void = undefined,
    ctx: *anyopaque = undefined,

    /// The service asks about nothing that needs more than these, so they are fixed.
    pub const columns = 76;
    pub const lines = 15;
    pub const width = 760;
    pub const height = 592;
    const padding = 20;
    const facts = 3;

    /// `self` stays where it is afterwards, and so do the texts of `c`. It takes nothing until `begin`.
    pub fn init(self: *Approval, allocator: std.mem.Allocator, c: Command, ctx: *anyopaque, on_submit: *const fn (*anyopaque, []const u8) void, on_cancel: *const fn (*anyopaque) void) !void {
        self.* = .{ .ctx = ctx, .on_submit = on_submit, .on_cancel = on_cancel };
        try self.ui.init(allocator, try zui.Theme.standard(allocator), self.root.widget());
        errdefer self.deinit();
        for ([_][]const u8{ c.user, c.target, c.folder, c.program, c.script, c.password_of }) |t| if (!isText(t)) return error.NotText;
        for (c.arguments) |t| if (!isText(t)) return error.NotText;
        if (c.user.len > 32 or c.target.len > 32 or c.password_of.len > 32) return error.TooLong;

        const shown = [facts][2][]const u8{
            .{ "Requested by", std.fmt.bufPrint(&self.user, "{s} (uid {d})", .{ c.user, c.uid }) catch unreachable },
            .{ "Runs as", c.target },
            .{ "Input", if (c.input) "The asking program can type into it" else "None" },
        };
        self.kids[0] = self.title.widget();
        for (shown, 0..) |x, i| {
            self.names[i] = .{ .text = x[0], .ink = .ink2 };
            self.values[i] = .{ .text = x[1], .ink = if (i == 2 and c.input) .danger else .ink };
            self.pairs[i] = .{ self.names[i].widget(), self.values[i].widget() };
            self.fact[i] = .{ .dir = .horizontal, .spacing = 0, .kids = &self.pairs[i], .constraints = &.{ .{ .fixed = Rows.name_width + Rows.pad }, .{ .flex = 1 } } };
            self.kids[1 + i] = self.fact[i].widget();
        }
        if (c.script.len > 0) try self.put("Script", c.script);
        try self.put(if (c.script.len > 0) "Run by" else "Program", c.program);
        try self.put("Folder", c.folder);
        if (c.arguments.len > lines) return error.TooLong;
        for (c.arguments, 1..) |a, i| try self.put(std.fmt.bufPrint(&self.numbers[i - 1], "Argument {d}", .{i}) catch unreachable, a);
        if (c.arguments.len == 0) try self.put("Arguments", "none");
        self.table.rows = self.rows[0..self.n_rows];

        // Beside the field, for one that has the keys shows no placeholder.
        self.whose.text = std.fmt.bufPrint(&self.of, "Password of {s}", .{c.password_of}) catch unreachable;
        self.pair = .{ self.whose.widget(), self.password.widget() };
        self.ask.kids = &self.pair;
        self.password.on_submit = .{ .ctx = self, .f = submit };
        self.allow.on_click = .{ .ctx = self, .f = submit };
        self.cancel.on_click = .{ .ctx = self, .f = refuse };
        self.choice = .{ self.cancel.widget(), self.allow.widget() };
        self.buttons.kids = &self.choice;
        self.kids[1 + facts ..][0..5].* = .{ self.table.widget(), self.message.widget(), self.ask.widget(), self.buttons.widget(), self.sign.widget() };
        self.root.kids = self.kids[0 .. facts + 6];
        self.root.constraints = &.{ .{ .fixed = 34 }, .{ .fixed = 20 }, .{ .fixed = 20 }, .{ .fixed = 20 }, .{ .flex = 1 }, .{ .fixed = 20 }, .{ .fixed = 34 }, .{ .fixed = 34 }, .{ .fixed = 20 } };
        self.ui.resize(width, height);
        self.ui.relayout();
        self.ui.setFocus(self.password.widget());
    }

    pub fn deinit(self: *Approval) void {
        self.password.setText("");
        self.ui.deinit();
    }

    /// A text in as many rows as it needs.
    fn put(self: *Approval, name: []const u8, text: []const u8) error{TooLong}!void {
        var rest = text;
        var first = true;
        while (first or rest.len > 0) : (first = false) {
            if (self.n_rows == lines) return error.TooLong;
            // `isText` has looked at it: a letter has one byte or two.
            var n: usize = 0;
            var letters: usize = 0;
            while (n < rest.len and letters < columns) : (letters += 1) n += if (rest[n] < 0x80) 1 else 2;
            self.rows[self.n_rows] = .{ .name = if (first) name else "", .text = rest[0..n] };
            self.n_rows += 1;
            rest = rest[n..];
        }
    }

    pub fn options(self: *Approval) client.Options {
        return .{ .title = "System question", .name = "zgreeter", .width = width, .height = height, .on_key = key, .on_close = ignoreClose, .ctx = self };
    }

    /// Keys and clicks count from here on. What was typed before was meant for something else.
    pub fn begin(self: *Approval) void {
        self.password.setText("");
        self.busy = false;
        self.ui.setFocus(self.password.widget());
    }

    pub fn setCaps(self: *Approval, on: bool) void {
        self.password.setNote(if (on) @import("login.zig").caps_note else "");
    }

    fn submit(ctx: ?*anyopaque, ui: *zui.Ui, _: usize) void {
        const self: *Approval = @ptrCast(@alignCast(ctx.?));
        if (self.busy) return;
        if (self.password.text().len == 0) return ui.setFocus(self.password.widget());
        self.busy = true;
        self.on_submit(self.ctx, self.password.text());
        self.password.setText("");
        self.say("Checking", .ink2);
    }

    fn refuse(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
        const self: *Approval = @ptrCast(@alignCast(ctx.?));
        if (self.busy) return;
        self.busy = true;
        self.password.setText("");
        self.on_cancel(self.ctx);
    }

    fn say(self: *Approval, words: []const u8, ink: zui.theme.Tone) void {
        self.message.ink = ink;
        self.message.setText(words);
    }

    pub fn refused(self: *Approval) void {
        self.begin();
        self.say("Incorrect password.", .danger);
    }

    pub fn wait(self: *Approval, seconds: u32) void {
        self.begin();
        self.say(std.fmt.bufPrint(&self.text, "Too many attempts. Retry in {d} s.", .{seconds}) catch unreachable, .danger);
    }

    fn key(ctx: *anyopaque, k: zui.event.Key) bool {
        const self: *Approval = @ptrCast(@alignCast(ctx));
        self.setCaps(k.mods.caps);
        if (self.busy) return true;
        if (k.sym != sym.escape) return false;
        refuse(self, &self.ui, 0);
        return true;
    }

    fn ignoreClose(_: *anyopaque) void {}
};

/// Characters that look like themselves: printable ASCII, and letters that are an ASCII letter with an accent.
fn isText(t: []const u8) bool {
    var it = (std.unicode.Utf8View.init(t) catch return false).iterator();
    while (it.nextCodepoint()) |c| switch (c) {
        ' '...'~' => {},
        0xc0...0xc5, 0xc7...0xcf, 0xd1...0xd6, 0xd9...0xdd, 0xe0...0xe5, 0xe7...0xef, 0xf1...0xf6, 0xf9...0xfd, 0xff => {},
        0x100...0x10f, 0x112...0x125, 0x128...0x130, 0x134...0x137, 0x139...0x13e, 0x143...0x148, 0x14c...0x151, 0x154...0x165, 0x168...0x17e => {},
        else => return false,
    };
    return true;
}
