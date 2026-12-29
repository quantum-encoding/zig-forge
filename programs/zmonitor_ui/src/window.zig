//! The window: pages of how busy the system is and has been, and one of the programs that run, where
//! one can be ended, which is always asked first and only offered for one's own.

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const client = @import("zcomp_client");
const names = @import("names");
const sample = @import("sample.zig");
const table = @import("table.zig");
const tabs = @import("tabs.zig");
const history = @import("history.zig");
const View = @import("view.zig").View;
const w = zui.widgets;
const Rect = zr.Rect;
const sym = zui.event.sym;
const Sample = sample.Sample;
const Process = sample.Process;

pub const Fault = error{ NotAllowed, Gone, Failed };

pub const Host = struct {
    ctx: *anyopaque,
    vt: *const VTable,
    /// Who looks. 0 may end anybody's.
    uid: u32,
    /// This program itself, to tell what it costs.
    pid: ?u32 = null,

    pub const VTable = struct {
        /// Fill it with what is so now. What cannot be told is left as it is.
        look: *const fn (*anyopaque, *Sample) void,
        /// Ask this very process to end, or, `force`, end it. Another with its number is `Gone`.
        end: *const fn (*anyopaque, pid: u32, started: u64, force: bool) Fault!void,
    };
};

/// Milliseconds between two samples.
pub const period = 1000;
/// Samples after which a program that was asked to end is taken not to.
pub const patience = 6;

pub const Window = struct {
    ui: zui.Ui = undefined,
    allocator: std.mem.Allocator,
    host: Host,
    now: Sample,
    past: history.Past = .{},
    tabs: tabs.Tabs = .{},
    view: View,
    list: table.Table,
    status: w.Label = .{ .text = "" },
    end: w.Button = .{ .label = "End\u{2026}" },
    root: w.Box = .{ .padding = 8, .spacing = 8 },
    foot: w.Box = .{ .dir = .horizontal },
    foot_kids: [2]zui.Widget = undefined,
    kids: [3]zui.Widget = undefined,
    dialog: w.Dialog = .{ .title = "", .message = "", .buttons = &.{} },
    /// What the question is about; and who was asked to end, how many samples ago.
    asking: ?struct { pid: u32, started: u64, force: bool } = null,
    asked: ?struct { pid: u32, started: u64, looks: u32 = 0 } = null,
    quit: bool = false,
    note_buf: [48]u8 = undefined,
    status_buf: [names.max_shown + 100]u8 = undefined,
    text_buf: [names.max_shown + 300]u8 = undefined,

    /// `self` stays where it is afterwards.
    pub fn init(self: *Window, allocator: std.mem.Allocator, host: Host) !void {
        self.* = .{
            .allocator = allocator,
            .host = host,
            .now = .{ .arena = std.heap.ArenaAllocator.init(allocator) },
            .list = .{ .ctx = self, .changed = selectionChanged },
            .view = .{ .past = &self.past, .now = &self.now },
        };
        const theme = try zui.Theme.zinc(allocator);
        self.status.ink = theme.ink2;
        self.end.on_click = .{ .ctx = self, .f = endClicked };
        self.dialog.on_result = .{ .ctx = self, .f = answered };
        self.tabs.changed = .{ .ctx = self, .f = turned };
        self.foot_kids = .{ self.status.widget(), self.end.widget() };
        self.foot.kids = &self.foot_kids;
        self.foot.constraints = &.{ .{ .flex = 1 }, .{ .fixed = 84 } };
        self.kids = .{ self.tabs.widget(), self.list.widget(), self.foot.widget() };
        self.root.kids = &self.kids;
        self.root.constraints = &.{ .{ .fixed = 32 }, .{ .flex = 1 }, .{ .fixed = 32 } };
        try self.ui.init(allocator, theme, self.root.widget());
        // The tree has one page at a time.
        self.view.node.ui = &self.ui;
        self.tick();
        if (self.list.has_cpu) self.list.sortBy(.cpu);
        self.open(self.tabs.page);
    }

    pub fn deinit(self: *Window) void {
        self.ui.deinit();
        self.past.deinit(self.allocator);
        self.now.arena.deinit();
    }

    pub fn open(self: *Window, page: tabs.Page) void {
        self.tabs.page = page;
        const programs = page == .programs;
        self.kids[1] = if (programs) self.list.widget() else self.view.widget();
        self.foot.kids = self.foot_kids[0..if (programs) 2 else 1];
        self.view.open(page);
        self.ui.relayout();
        self.ui.setFocus(if (programs) self.list.widget() else self.tabs.widget());
        self.say();
    }
    fn turned(ctx: ?*anyopaque, _: *zui.Ui, page: usize) void {
        of(ctx.?).open(@fromBackingInt(@intCast(page)));
    }

    pub fn options(self: *Window) client.Options {
        return .{ .title = "Monitor", .name = "monitor", .width = 1100, .height = 700, .min_width = 640, .min_height = 400, .on_key = key, .on_close = closing, .ctx = self };
    }

    /// Look again; every `period`.
    pub fn tick(self: *Window) void {
        var s: Sample = .{ .arena = std.heap.ArenaAllocator.init(self.allocator) };
        self.host.vt.look(self.host.ctx, &s);
        s.since(&self.now);
        self.list.has_cpu = s.cpu != null;
        self.list.has_resident = for (s.list.items) |p| {
            if (p.resident > 0) break true;
        } else false;
        // What cannot be kept is a gap in the curves.
        self.past.add(self.allocator, &s, &self.now) catch {};
        self.list.set(s.list.items);
        self.now.arena.deinit();
        self.now = s;
        self.view.changed();
        self.tabs.say(self.cost());
        self.wait();
        self.say();
    }

    /// What this window itself uses.
    fn cost(self: *Window) []const u8 {
        const me = self.host.pid orelse return "";
        for (self.now.list.items) |p| if (p.pid == me) {
            const v = p.share orelse return "";
            return std.fmt.bufPrint(&self.note_buf, "This window: {d}.{d} % of one CPU", .{ v / 10, v % 10 }) catch "";
        };
        return "";
    }

    /// Someone who was asked to end: gone, or, after a while, still there.
    fn wait(self: *Window) void {
        const a = &(self.asked orelse return);
        const p = for (self.now.list.items) |p| {
            if (p.pid == a.pid and p.started == a.started) break p;
        } else {
            self.asked = null;
            return;
        };
        // One that has ended waits for its parent to take note; there is no more to do to it.
        if (p.state == .zombie) {
            self.asked = null;
            return;
        }
        a.looks += 1;
        if (a.looks < patience or self.ui.n_overlays > 0) return;
        self.asked = null;
        self.ask(p, true);
    }

    fn may(self: *const Window, p: Process) bool {
        return (self.host.uid == 0 or self.host.uid == p.uid) and p.pid != 1;
    }

    fn selectionChanged(ctx: *anyopaque) void {
        of(ctx).say();
    }

    fn say(self: *Window) void {
        var safe: [names.max_shown]u8 = undefined;
        self.status.setText(if (self.asked != null)
            "Waiting for it to end\u{2026}"
        else if (self.tabs.page != .programs) self.about() else if (self.list.current()) |p| (if (self.may(p))
            std.fmt.bufPrint(&self.status_buf, "{s}, number {d}", .{ names.safe(&safe, p.name), p.pid }) catch ""
        else if (p.pid == 1)
            "All other programs hang on this one: it cannot be ended here."
        else
            std.fmt.bufPrint(&self.status_buf, "Only {s} can end this.", .{names.safe(&safe, p.owner)}) catch "") else self.about());
    }

    fn about(self: *Window) []const u8 {
        const n = self.now.list.items.len;
        const up = self.now.uptime orelse return std.fmt.bufPrint(&self.status_buf, "{d} programs", .{n}) catch "";
        const minutes = up / 60 % 60;
        const hours = up / 3600 % 24;
        const days = up / 86400;
        return (if (days > 0)
            std.fmt.bufPrint(&self.status_buf, "{d} programs. Running for {d} d {d} h.", .{ n, days, hours })
        else if (hours > 0)
            std.fmt.bufPrint(&self.status_buf, "{d} programs. Running for {d} h {d} min.", .{ n, hours, minutes })
        else
            std.fmt.bufPrint(&self.status_buf, "{d} programs. Running for {d} min.", .{ n, minutes })) catch "";
    }

    // ---- ending one ------------------------------------------------------------------------

    fn endSelected(self: *Window) void {
        if (self.tabs.page != .programs) return;
        const p = self.list.current() orelse return;
        if (self.asked == null and self.ui.n_overlays == 0 and self.may(p)) self.ask(p, false);
    }

    fn ask(self: *Window, p: Process, force: bool) void {
        var safe: [names.max_shown]u8 = undefined;
        const name = names.safe(&safe, p.name);
        self.asking = .{ .pid = p.pid, .started = p.started, .force = force };
        // The two that a session is made of. A program can call itself so: then too much is said.
        const desktop = std.mem.eql(u8, p.name, "zcomp") or std.mem.eql(u8, p.name, "zpanel");
        const more: []const u8 = if (desktop) "It is part of your desktop: all your windows go with it, and you are logged out." else "What it has not saved is lost.";
        self.dialog.title = if (force) "It did not end. Make it?" else "End this program?";
        self.dialog.message = std.fmt.bufPrint(&self.text_buf, "{s}, number {d}\n{s}", .{ name, p.pid, if (force) "It gets no chance to save anything or tidy up." else more }) catch return;
        self.dialog.buttons = if (force) &.{ "Make it end", "Leave it" } else &.{ "End it", "Cancel" };
        self.dialog.default = 1;
        self.dialog.open(&self.ui);
    }

    fn answered(ctx: ?*anyopaque, _: *zui.Ui, button: usize) void {
        const self = of(ctx.?);
        const a = self.asking orelse return;
        self.asking = null;
        if (button != 0) return;
        self.host.vt.end(self.host.ctx, a.pid, a.started, a.force) catch |e| {
            // It ended by itself in the meantime.
            if (e == error.Gone) return self.tick();
            self.dialog.title = "That was not done";
            self.dialog.message = if (e == error.NotAllowed) "You are not allowed to end this program." else "It could not be ended.";
            self.dialog.buttons = &.{"Close"};
            self.dialog.default = 0;
            return self.dialog.open(&self.ui);
        };
        if (!a.force) self.asked = .{ .pid = a.pid, .started = a.started };
        self.say();
    }

    // ---- events ----------------------------------------------------------------------------

    fn of(ctx: *anyopaque) *Window {
        return @ptrCast(@alignCast(ctx));
    }
    fn endClicked(ctx: ?*anyopaque, _: *zui.Ui, _: usize) void {
        const self = of(ctx.?);
        self.ui.setFocus(self.list.widget());
        self.endSelected();
    }
    fn closing(ctx: *anyopaque) void {
        of(ctx).quit = true;
    }
    fn key(ctx: *anyopaque, k: zui.event.Key) bool {
        const self = of(ctx);
        if (self.ui.n_overlays > 0) return false;
        if (self.tabs.number(&self.ui, k)) return true;
        if (k.sym != sym.delete or self.tabs.page != .programs) return false;
        self.endSelected();
        return true;
    }
};
