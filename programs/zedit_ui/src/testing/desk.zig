//! A window over pretend files, and the hands that use it.

const std = @import("std");
const zui = @import("zui");
const zedit = @import("zedit");
const e = @import("zedit_ui");
const sym = zui.event.sym;
const MemFs = zedit.memfs.MemFs;

pub const home = "/home/alice";
pub const state = "/state";

pub const Desk = struct {
    win: e.Window = undefined,
    fs: MemFs,
    arena: std.heap.ArenaAllocator,
    ms: u64 = 1000,
    others: usize = 0,
    /// The user's settings for the view.
    conf: []const u8 = "",
    conf_fails: bool = false,
    seed: u64 = 7,

    /// `self` stays where it is afterwards.
    pub fn init(d: *Desk, gpa: std.mem.Allocator) !void {
        d.* = .{ .arena = .init(gpa), .fs = undefined };
        d.fs = .{ .a = d.arena.allocator() };
        for ([_][]const u8{ "/", "/home", home, state }) |p| _ = try d.fs.put(p, .{ .kind = .dir, .mode = 0o755 });
        try d.start(gpa);
    }

    /// Another window, over the files as they are.
    pub fn start(d: *Desk, gpa: std.mem.Allocator) !void {
        d.seed += 1;
        try d.win.init(gpa, .{ .ctx = d, .vt = &.{ .another = another, .remembered = remembered, .remember = remember, .now = now } }, .{ .fs = d.fs.fs(), .state_dir = state, .seed = d.seed }, home);
        d.win.ui.resize(720, 520);
    }

    pub fn deinit(d: *Desk) void {
        d.win.deinit();
        d.arena.deinit();
    }

    /// The program is gone without a word, and the next one begins.
    pub fn die(d: *Desk, gpa: std.mem.Allocator) !void {
        d.win.deinit();
        for (d.fs.inodes.items) |*n| n.lock = null;
        try d.start(gpa);
    }

    pub fn put(d: *Desk, path: []const u8, data: []const u8) !void {
        _ = try d.fs.put(path, .{ .data = data, .mtime = 5 });
    }

    /// Somebody else writes the file.
    pub fn rewrite(d: *Desk, path: []const u8, data: []const u8) !void {
        d.fs.clock += 10;
        _ = try d.fs.put(path, .{ .data = data, .mtime = d.fs.clock });
    }

    fn another(ctx: *anyopaque) bool {
        const d: *Desk = @ptrCast(@alignCast(ctx));
        d.others += 1;
        return true;
    }
    fn remembered(ctx: *anyopaque, buf: *[e.window.view_max]u8) []const u8 {
        const d: *Desk = @ptrCast(@alignCast(ctx));
        @memcpy(buf[0..d.conf.len], d.conf);
        return buf[0..d.conf.len];
    }
    fn remember(ctx: *anyopaque, data: []const u8) bool {
        const d: *Desk = @ptrCast(@alignCast(ctx));
        if (d.conf_fails) return false;
        d.conf = d.arena.allocator().dupe(u8, data) catch return false;
        return true;
    }
    fn now(ctx: *anyopaque) u64 {
        const d: *Desk = @ptrCast(@alignCast(ctx));
        return d.ms;
    }

    /// So much time goes by, and what was waiting for it is done.
    pub fn wait(d: *Desk, ms: u64) void {
        const end = d.ms + ms;
        while (d.win.wait(d.ms)) |n| {
            if (d.ms + n > end) break;
            d.ms += n;
            d.win.tick(d.ms);
        }
        d.ms = end;
    }

    pub fn key(d: *Desk, s: u32, mods: zui.event.Mods, gives: []const u8) void {
        const k: zui.event.Key = .{ .sym = s, .mods = mods, .text = gives };
        const o = d.win.options();
        if (!o.on_key.?(o.ctx, k)) d.win.ui.dispatch(.{ .key = k });
        d.ms += 1;
    }
    pub fn press(d: *Desk, s: u32) void {
        d.key(s, .{}, if (s == sym.@"return") "\r" else "");
    }
    pub fn shift(d: *Desk, s: u32) void {
        d.key(s, .{ .shift = true }, "");
    }
    pub fn ctrl(d: *Desk, s: u32) void {
        d.key(s, .{ .ctrl = true }, "");
    }
    pub fn ctrlShift(d: *Desk, s: u32) void {
        d.key(s, .{ .ctrl = true, .shift = true }, "");
    }
    pub fn typed(d: *Desk, s: []const u8) void {
        var it = std.unicode.Utf8View.initUnchecked(s).iterator();
        while (it.nextCodepointSlice()) |c| {
            if (c[0] == '\n') d.press(sym.@"return") else if (c[0] == '\t') d.press(sym.tab) else d.key(if (c.len == 1) c[0] else 0, .{}, c);
        }
    }

    pub fn mouse(d: *Desk, x: i32, y: i32, which: u16, pressed: bool, mods: zui.event.Mods) void {
        d.win.ui.dispatch(.{ .button = .{ .x = @floatFromInt(x), .y = @floatFromInt(y), .button = which, .pressed = pressed, .mods = mods } });
    }
    pub fn move(d: *Desk, x: i32, y: i32) void {
        d.win.ui.dispatch(.{ .motion = .{ .x = @floatFromInt(x), .y = @floatFromInt(y) } });
    }
    pub fn click(d: *Desk, x: i32, y: i32) void {
        d.mouse(x, y, zui.event.button_left, true, .{});
        d.mouse(x, y, zui.event.button_left, false, .{});
    }
    pub fn on(d: *Desk, node: *const zui.Node) void {
        const b = node.bounds;
        d.click(b.x + @divTrunc(b.w, 2), b.y + @divTrunc(b.h, 2));
    }
    /// In the middle of a cell of the text, by row and column of the view.
    pub fn cell(d: *Desk, row: i32, col: i32) [2]i32 {
        const a = &d.win.area;
        return .{ a.node.bounds.x + 7 + col * a.cellW() + 1, a.node.bounds.y + 5 + row * a.cellH() + 5 };
    }

    pub fn text(d: *Desk) []const u8 {
        const t = &d.win.file.doc.text;
        return t.dupeRange(d.arena.allocator(), 0, t.len()) catch @panic("OOM");
    }
    pub fn picked(d: *Desk) []const u8 {
        const s = d.win.area.sel;
        return d.win.file.doc.text.dupeRange(d.arena.allocator(), s.from(), s.to()) catch @panic("OOM");
    }
    pub fn asks(d: *Desk, title: []const u8) bool {
        return d.win.ui.isOpen(d.win.dialog.widget()) and std.mem.eql(u8, d.win.dialog.title, title);
    }
    pub fn answer(d: *Desk, button: []const u8) !void {
        if (!d.win.ui.isOpen(d.win.dialog.widget())) return error.NoQuestion;
        const i = for (d.win.dialog.buttons, 0..) |b, i| {
            if (std.mem.eql(u8, b, button)) break i;
        } else return error.NoSuchAnswer;
        while (d.win.dialog.focused_button != i) d.press(sym.tab);
        d.press(sym.@"return");
    }
    pub fn choose(d: *Desk, label: []const u8) !void {
        if (!d.win.ui.isOpen(d.win.menu.widget())) d.on(&d.win.actions.node);
        const i = for (d.win.menu.items, 0..) |m, i| {
            if (std.mem.startsWith(u8, m.label, label)) break i;
        } else return error.NoSuchChoice;
        if (!d.win.menu.items[i].enabled) return error.NotOffered;
        while (d.win.menu.highlight.? != i) d.press(sym.down);
        d.press(sym.@"return");
    }
    pub fn close(d: *Desk) void {
        const o = d.win.options();
        o.on_close.?(o.ctx);
    }
    pub fn focus(d: *Desk, active: bool) void {
        const o = d.win.options();
        o.on_focus.?(o.ctx, active);
    }
    /// The files in the state folder.
    pub fn left(d: *Desk) []const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (d.fs.names.keys()) |k| if (std.mem.startsWith(u8, k, state ++ "/")) out.append(d.arena.allocator(), k[state.len + 1 ..]) catch @panic("OOM");
        return out.items;
    }
};
