//! The window: how busy the system is and has been, the programs that run, and ending one, which is
//! always asked first and only offered for one's own.

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const client = @import("zcomp_client");
const names = @import("names");
const sample = @import("sample.zig");
const table = @import("table.zig");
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

    pub const VTable = struct {
        /// Fill it with what is so now. What cannot be told is left as it is.
        look: *const fn (*anyopaque, *Sample) void,
        /// Ask this very process to end, or, `force`, end it. Another with its number is `Gone`.
        end: *const fn (*anyopaque, pid: u32, started: u64, force: bool) Fault!void,
    };
};

/// Milliseconds between two samples.
pub const period = 2000;
/// Samples after which a program that was asked to end is taken not to.
const patience = 3;

pub const Window = struct {
    ui: zui.Ui = undefined,
    allocator: std.mem.Allocator,
    host: Host,
    now: Sample,
    cpu: Card = .{ .title = "Processor" },
    memory: Card = .{ .title = "Memory" },
    disk: Card = .{ .title = "Disk", .plain = true },
    list: table.Table,
    status: w.Label = .{ .text = "" },
    end: w.Button = .{ .label = "End\u{2026}" },
    root: w.Box = .{ .padding = 8, .spacing = 8 },
    top: w.Box = .{ .dir = .horizontal },
    foot: w.Box = .{ .dir = .horizontal },
    top_kids: [3]zui.Widget = undefined,
    foot_kids: [2]zui.Widget = undefined,
    kids: [3]zui.Widget = undefined,
    dialog: w.Dialog = .{ .title = "", .message = "", .buttons = &.{} },
    /// What the question is about; and who was asked to end, how many samples ago.
    asking: ?struct { pid: u32, started: u64, force: bool } = null,
    asked: ?struct { pid: u32, started: u64, looks: u32 = 0 } = null,
    quit: bool = false,
    cpu_buf: [48]u8 = undefined,
    memory_buf: [80]u8 = undefined,
    disk_buf: [80]u8 = undefined,
    status_buf: [names.max_shown + 100]u8 = undefined,
    text_buf: [names.max_shown + 300]u8 = undefined,

    /// `self` stays where it is afterwards.
    pub fn init(self: *Window, allocator: std.mem.Allocator, host: Host) !void {
        self.* = .{
            .allocator = allocator,
            .host = host,
            .now = .{ .arena = std.heap.ArenaAllocator.init(allocator) },
            .list = .{ .ctx = self, .changed = selectionChanged },
        };
        const theme = try zui.Theme.zinc(allocator);
        self.status.ink = theme.ink2;
        self.end.on_click = .{ .ctx = self, .f = endClicked };
        self.dialog.on_result = .{ .ctx = self, .f = answered };
        self.top_kids = .{ self.cpu.widget(), self.memory.widget(), self.disk.widget() };
        self.top.kids = &self.top_kids;
        self.top.constraints = &.{ .{ .flex = 1 }, .{ .flex = 1 }, .{ .flex = 1 } };
        self.foot_kids = .{ self.status.widget(), self.end.widget() };
        self.foot.kids = &self.foot_kids;
        self.foot.constraints = &.{ .{ .flex = 1 }, .{ .fixed = 84 } };
        self.kids = .{ self.top.widget(), self.list.widget(), self.foot.widget() };
        self.root.kids = &self.kids;
        self.root.constraints = &.{ .{ .fixed = 96 }, .{ .flex = 1 }, .{ .fixed = 32 } };
        try self.ui.init(allocator, theme, self.root.widget());
        self.ui.setFocus(self.list.widget());
        self.tick();
        if (self.list.has_cpu) self.list.sortBy(.cpu);
    }

    pub fn deinit(self: *Window) void {
        self.ui.deinit();
        self.now.arena.deinit();
    }

    pub fn options(self: *Window) client.Options {
        return .{ .title = "Monitor", .name = "monitor", .width = 720, .height = 480, .min_width = 560, .min_height = 280, .on_key = key, .on_close = closing, .ctx = self };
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
        self.list.set(s.list.items);
        self.now.arena.deinit();
        self.now = s;

        self.cpu.set(if (s.cpu == null) "not counted here" else if (s.busy) |b| std.fmt.bufPrint(&self.cpu_buf, "{d} % of {d} {s}", .{ (b + 5) / 10, s.cpus, if (s.cpus == 1) "core" else "cores" }) catch "" else "\u{2026}", s.busy);
        self.memory.set(used(&self.memory_buf, s.memory), if (s.memory) |m| part(m) else null);
        self.disk.set(used(&self.disk_buf, s.disk), if (s.disk) |m| part(m) else null);
        self.wait();
        self.say();
    }

    fn used(buf: *[80]u8, m: ?@import("proc.zig").Memory) []const u8 {
        const x = m orelse return "not known";
        var a: [32]u8 = undefined;
        var b: [32]u8 = undefined;
        return std.fmt.bufPrint(buf, "{s} of {s}", .{ table.bytes(&a, x.total - x.free), table.bytes(&b, x.total) }) catch "";
    }

    fn part(m: @import("proc.zig").Memory) ?u32 {
        if (m.total == 0) return null;
        return @intCast(@as(u128, m.total - m.free) * 1000 / m.total);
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
        else if (self.list.current()) |p| (if (self.may(p))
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
        if (self.ui.n_overlays > 0 or k.sym != sym.delete) return false;
        self.endSelected();
        return true;
    }
};

fn tenths(v: u32) i32 {
    return @intCast(@min(v, 1000));
}

/// A number, and how it was: a bar for each sample of the last two minutes.
pub const Card = struct {
    node: zui.Node = .{},
    title: []const u8,
    text: []const u8 = "",
    history: sample.History = .{},
    /// One bar for now, instead of the history: for what hardly changes.
    plain: bool = false,

    pub fn widget(self: *Card) zui.Widget {
        return zui.widget.make(Card, self);
    }
    pub fn measure(_: *Card, _: *zui.Ui) zui.widget.Size {
        return .{ .w = 160, .h = 96 };
    }
    fn set(self: *Card, text: []const u8, v: ?u32) void {
        self.text = text;
        self.history.push(v);
        self.node.invalidate();
    }
    pub fn paint(self: *Card, p: *zui.Painter) void {
        const t = p.ui.theme;
        const b = self.node.bounds;
        const radius: f32 = @floatFromInt(t.radius);
        p.rounded(b, radius, t.card);
        const q = p.clipped(b.inset(1));
        const line = Rect.init(b.x + 12, b.y + 8, @max(0, b.w - 24), 18);
        const y = p.ui.baseline(.ui, t.font_size, line);
        q.text(@floatFromInt(line.x), y, self.title, .ui, t.font_size, t.ink2);
        q.text(@as(f32, @floatFromInt(line.right())) - p.ui.textWidth(.ui, t.font_size, self.text), y, self.text, .ui, t.font_size, t.ink);
        const area = Rect.init(line.x, b.y + 34, line.w, @max(1, b.h - 44));
        if (self.plain) {
            const bar = Rect.init(area.x, area.y + 4, area.w, 10);
            q.rounded(bar, 4, t.card2);
            if (self.history.values[sample.History.size - 1]) |v| if (v > 0) q.rounded(Rect.init(bar.x, bar.y, @max(8, @divTrunc(bar.w * tenths(v), 1000)), bar.h), 4, if (v >= 900) t.danger else t.accent);
        } else {
            const floor = @as(i32, @intCast(area.bottom())) - 1;
            q.fill(Rect.init(area.x, floor, area.w, 1), t.rule);
            for (self.history.values, 0..) |have, i| {
                const v = have orelse continue;
                const n: i32 = @intCast(i);
                const x0 = area.x + @divTrunc(area.w * n, sample.History.size);
                const x1 = area.x + @divTrunc(area.w * (n + 1), sample.History.size);
                const h = @max(1, @divTrunc((area.h - 1) * tenths(v), 1000));
                q.fill(Rect.init(x0, floor - h, @max(1, x1 - x0 - 1), h), t.accent);
            }
        }
        p.border(b, radius, 1, t.rule);
    }
};
