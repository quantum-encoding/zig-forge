//! What the seat asks a person before a command runs as somebody else, in the place of a device that could be asked. It only
//! shows and asks, as question.zig does. All of the command can be read: what does not fit scrolls, and nothing allows it
//! before its last line was on the screen.
//!
//! The texts come as they are to be shown, each in quotes and in printable ASCII; any other is an error.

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

/// Lines that scroll, and how far somebody can have read.
const Lines = struct {
    node: zui.Node = .{},
    rows: []const Row = &.{},
    top: usize = 0,
    /// So many of them were on the screen, without a gap.
    read: usize = 0,

    const name_width = 100;
    const pad = 8;

    fn widget(self: *Lines) Widget {
        return zui.widget.make(Lines, self);
    }
    pub fn measure(_: *Lines, _: *zui.Ui) zui.widget.Size {
        return .{ .w = 320, .h = 100 };
    }
    fn rowHeight(ui: *const zui.Ui) i32 {
        return @as(i32, @intCast(ui.lineHeight(.mono, ui.theme.font_size))) + 4;
    }
    /// How many have room, whole.
    fn room(self: *const Lines, ui: *const zui.Ui) usize {
        return @intCast(@max(1, @divTrunc(self.node.bounds.h - 2 * pad, rowHeight(ui))));
    }
    /// Never further than one page, so that no line is passed over.
    fn scroll(self: *Lines, ui: *const zui.Ui, by: i64) void {
        const most: i64 = @intCast(self.rows.len -| self.room(ui));
        const page: i64 = @intCast(self.room(ui));
        self.top = @intCast(std.math.clamp(@as(i64, @intCast(self.top)) + std.math.clamp(by, -page, page), 0, most));
        self.node.invalidate();
    }
    fn isRead(self: *const Lines) bool {
        return self.read >= self.rows.len;
    }

    pub fn event(self: *Lines, ui: *zui.Ui, e: zui.Event) bool {
        if (e != .scroll) return false;
        const dy = std.math.clamp(e.scroll.dy, -100, 100);
        self.scroll(ui, if (dy > 0) @max(1, @as(i64, @intFromFloat(dy * 2))) else if (dy < 0) @min(-1, @as(i64, @intFromFloat(dy * 2))) else 0);
        return true;
    }
    pub fn describe(self: *Lines, v: zui.describe.View) zui.describe.View {
        return v.add(.{ .role = .table, .at = self.node.bounds });
    }

    pub fn paint(self: *Lines, p: *zui.Painter) void {
        const t = p.ui.theme;
        const b = self.node.bounds;
        const radius: f32 = @floatFromInt(t.radius);
        p.rounded(b, radius, t.ground);
        const h = rowHeight(p.ui);
        const end = @min(self.rows.len, self.top + self.room(p.ui));
        const q = p.clipped(b.inset(1));
        for (self.rows[self.top..end], 0..) |r, i| {
            const at = Rect.init(b.x + pad, b.y + pad + @as(i32, @intCast(i)) * h, b.w - 2 * pad, h);
            const base = p.ui.baseline(.mono, t.font_size, at);
            q.text(@floatFromInt(at.x), base, r.name, .ui, t.font_size, t.ink2);
            q.text(@floatFromInt(at.x + name_width), base, r.text, .mono, t.font_size, t.ink);
        }
        if (self.top <= self.read) self.read = @max(self.read, end);
        if (end - self.top < self.rows.len) {
            const long = b.h - 2 * pad;
            const thumb: i32 = @max(@as(i32, 24), @divTrunc(long * @as(i32, @intCast(end - self.top)), @as(i32, @intCast(self.rows.len))));
            const rest: i64 = @intCast(self.rows.len - (end - self.top));
            const y: i32 = b.y + pad + @as(i32, @intCast(@divTrunc(@as(i64, long - thumb) * @as(i64, @intCast(self.top)), rest)));
            p.rounded(Rect.init(b.x + b.w - 7, y, 4, thumb), 2, t.ink2);
        }
        p.border(b, radius, 1, t.edge);
    }
};

pub const Approval = struct {
    ui: zui.Ui = undefined,
    allocator: std.mem.Allocator = undefined,
    title: w.Label = .{ .text = "Run a command", .size = 24 },
    names: [facts]w.Label = undefined,
    values: [facts]w.Label = undefined,
    pairs: [facts][2]Widget = undefined,
    fact: [facts]w.Box = undefined,
    lines: Lines = .{},
    rows: std.ArrayList(Row) = .empty,
    password: w.TextField = .{ .password = true },
    whose: w.Label = .{ .text = "", .ink = .ink2 },
    pair: [2]Widget = undefined,
    ask: w.Box = .{ .dir = .horizontal, .spacing = 8, .constraints = &.{ .{ .fixed = 200 }, .{ .flex = 1 } } },
    message: w.Label = .{ .text = "", .ink = .ink2 },
    cancel: w.Button = .{ .label = "Cancel" },
    allow: w.Button = .{ .label = "Run", .primary = true },
    choice: [2]Widget = undefined,
    buttons: w.Box = .{ .dir = .horizontal, .constraints = &.{ .{ .flex = 1 }, .{ .flex = 1 } } },
    /// A window of a program can look like this one, but it cannot cover the panel.
    sign: w.Label = .{ .text = "System questions always hide the panel.", .ink = .ink2 },
    root: w.Box = .{ .padding = padding, .spacing = 6, .background = .card },
    kids: [facts + 6]Widget = undefined,
    numbers: std.ArrayList(u8) = .empty,
    user: [64]u8 = undefined,
    of: [64]u8 = undefined,
    text: [48]u8 = undefined,
    /// Nothing is taken: before `begin`, while a password is checked, and after "no".
    busy: bool = true,
    on_submit: *const fn (*anyopaque, password: []const u8) void = undefined,
    on_cancel: *const fn (*anyopaque) void = undefined,
    ctx: *anyopaque = undefined,

    pub const width = 680;
    pub const height = 570;
    const padding = 20;
    const facts = 3;
    const to_read = "Page Down shows the rest. It has to be read to its end.";
    const read = "Not your request? Press Escape.";

    /// `self` stays where it is afterwards, and so do the texts of `c`. It takes nothing until `begin`.
    pub fn init(self: *Approval, allocator: std.mem.Allocator, c: Command, ctx: *anyopaque, on_submit: *const fn (*anyopaque, []const u8) void, on_cancel: *const fn (*anyopaque) void) !void {
        self.* = .{ .ctx = ctx, .on_submit = on_submit, .on_cancel = on_cancel, .allocator = allocator };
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
            self.fact[i] = .{ .dir = .horizontal, .spacing = 0, .kids = &self.pairs[i], .constraints = &.{ .{ .fixed = Lines.name_width + Lines.pad }, .{ .flex = 1 } } };
            self.kids[1 + i] = self.fact[i].widget();
        }
        if (c.script.len > 0) try self.put("Script", c.script);
        try self.put(if (c.script.len > 0) "Run by" else "Program", c.program);
        try self.put("Folder", c.folder);
        // "Argument 4096" at the longest; the names stay where they are.
        try self.numbers.ensureTotalCapacityPrecise(allocator, 13 * c.arguments.len);
        for (c.arguments, 1..) |a, i| {
            const from = self.numbers.items.len;
            self.numbers.printAssumeCapacity("Argument {d}", .{i});
            try self.put(self.numbers.items[from..], a);
        }
        if (c.arguments.len == 0) try self.rows.append(allocator, .{ .name = "Arguments", .text = "none" });
        self.lines.rows = self.rows.items;

        // Beside the field, for one that has the keys shows no placeholder.
        self.whose.text = std.fmt.bufPrint(&self.of, "Password of {s}", .{c.password_of}) catch unreachable;
        self.pair = .{ self.whose.widget(), self.password.widget() };
        self.ask.kids = &self.pair;
        self.password.on_submit = .{ .ctx = self, .f = submit };
        self.allow.on_click = .{ .ctx = self, .f = submit };
        self.cancel.on_click = .{ .ctx = self, .f = refuse };
        self.choice = .{ self.cancel.widget(), self.allow.widget() };
        self.buttons.kids = &self.choice;
        self.kids[1 + facts ..][0..5].* = .{ self.lines.widget(), self.message.widget(), self.ask.widget(), self.buttons.widget(), self.sign.widget() };
        self.root.kids = self.kids[0 .. facts + 6];
        self.root.constraints = &.{ .{ .fixed = 34 }, .{ .fixed = 20 }, .{ .fixed = 20 }, .{ .fixed = 20 }, .{ .flex = 1 }, .{ .fixed = 20 }, .{ .fixed = 34 }, .{ .fixed = 34 }, .{ .fixed = 20 } };
        self.ui.resize(width, height);
        self.ui.relayout();
        self.ui.setFocus(self.password.widget());
        self.hint();
    }

    pub fn deinit(self: *Approval) void {
        self.password.setText("");
        self.rows.deinit(self.allocator);
        self.numbers.deinit(self.allocator);
        self.ui.deinit();
    }

    /// A text in as many lines as it needs, each cut at the same column.
    fn put(self: *Approval, name: []const u8, text: []const u8) !void {
        const columns = self.fits();
        var rest = text;
        var first = true;
        while (first or rest.len > 0) : (first = false) {
            const n = @min(rest.len, columns);
            try self.rows.append(self.allocator, .{ .name = if (first) name else "", .text = rest[0..n] });
            rest = rest[n..];
        }
    }
    fn fits(self: *const Approval) usize {
        const one = self.ui.textWidth(.mono, self.ui.theme.font_size, "0");
        const room: f32 = width - 2 * padding - Lines.name_width - 3 * Lines.pad;
        return @intFromFloat(@floor(room / one));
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

    /// What is still to do, as far as the lines show it.
    fn hint(self: *Approval) void {
        const all = self.lines.isRead() or self.lines.top + self.lines.room(&self.ui) >= self.lines.rows.len;
        self.say(if (all) read else to_read, .ink2);
    }

    fn submit(ctx: ?*anyopaque, ui: *zui.Ui, _: usize) void {
        const self: *Approval = @ptrCast(@alignCast(ctx.?));
        if (self.busy) return;
        if (!self.lines.isRead()) return self.say(to_read, .danger);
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
        const page: i64 = @intCast(self.lines.room(&self.ui));
        const by: i64 = switch (k.sym) {
            sym.up => -1,
            sym.down => 1,
            sym.page_up => -page,
            sym.page_down => page,
            else => {
                if (self.busy) return true;
                if (k.sym != sym.escape) return false;
                refuse(self, &self.ui, 0);
                return true;
            },
        };
        self.lines.scroll(&self.ui, by);
        if (!self.busy) self.hint();
        return true;
    }

    fn ignoreClose(_: *anyopaque) void {}
};

/// Characters that look like themselves.
fn isText(t: []const u8) bool {
    for (t) |c| if (c < ' ' or c > '~') return false;
    return true;
}
