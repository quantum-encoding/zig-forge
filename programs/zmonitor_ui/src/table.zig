//! The programs that run, sorted by the column whose head was clicked. Which one is selected stays
//! so from one sample to the next, wherever it is then.

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const names = @import("names");
const ground = @import("card.zig");
const Process = @import("sample.zig").Process;
const rank = @import("rank.zig");
pub const bytes = @import("proc.zig").bytes;
const Rect = zr.Rect;
const sym = zui.event.sym;

pub const row_h = 22;
pub const Column = rank.Column;

/// Where each begins, from the left, and which are set to the right.
const Place = struct { column: Column, head: []const u8, from_right: i32, width: i32, right: bool };
const places = [_]Place{
    .{ .column = .pid, .head = "Number", .from_right = 430, .width = 64, .right = true },
    .{ .column = .owner, .head = "User", .from_right = 350, .width = 92, .right = false },
    .{ .column = .cpu, .head = "CPU", .from_right = 250, .width = 72, .right = true },
    .{ .column = .memory, .head = "Memory", .from_right = 170, .width = 70, .right = true },
    .{ .column = .state, .head = "State", .from_right = 84, .width = 76, .right = false },
};

pub const Table = struct {
    node: zui.Node = .{},
    rows: []Process = &.{},
    /// Whether this system counts processor time, and memory that is really used.
    has_cpu: bool = false,
    has_resident: bool = false,
    by: Column = .name,
    up: bool = false,
    selected: ?struct { pid: u32, started: u64 } = null,
    top: usize = 0,
    ctx: *anyopaque,
    changed: *const fn (*anyopaque) void,

    pub fn widget(self: *Table) zui.Widget {
        return zui.widget.make(Table, self);
    }
    pub fn focusable(_: *Table) bool {
        return true;
    }
    pub fn measure(_: *Table, _: *zui.Ui) zui.widget.Size {
        return .{ .w = 520, .h = 10 * row_h };
    }
    pub fn layout(self: *Table, _: *zui.Ui, r: Rect) void {
        self.node.bounds = r;
        self.top = @min(self.top, self.rows.len -| self.visible());
    }

    pub fn memory(self: *const Table, p: Process) u64 {
        return if (self.has_resident) p.resident else p.virtual;
    }

    pub fn set(self: *Table, rows: []Process) void {
        self.rows = rows;
        self.sort();
        self.top = @min(self.top, rows.len -| self.visible());
        // What has ended is no longer selected: another may get its number.
        if (self.index() == null and self.selected != null) {
            self.selected = null;
            self.changed(self.ctx);
        }
        self.node.invalidate();
    }

    pub fn index(self: *const Table) ?usize {
        const s = self.selected orelse return null;
        for (self.rows, 0..) |p, i| if (p.pid == s.pid and p.started == s.started) return i;
        return null;
    }

    pub fn current(self: *const Table) ?Process {
        return self.rows[self.index() orelse return null];
    }

    fn sort(self: *Table) void {
        std.mem.sort(Process, self.rows, rank.Order{ .by = self.by, .up = self.up, .has_resident = self.has_resident }, rank.Order.less);
    }

    pub fn sortBy(self: *Table, column: Column) void {
        if (column == .cpu and !self.has_cpu) return;
        // Again: the other way round.
        self.up = if (self.by == column) !self.up else rank.mostFirst(column);
        self.by = column;
        self.sort();
        self.show();
    }

    fn visible(self: *const Table) usize {
        return @as(usize, @intCast(@max(row_h, self.node.bounds.h - 2 - row_h))) / row_h;
    }

    fn show(self: *Table) void {
        if (self.index()) |i| {
            const n = self.visible();
            if (i < self.top) self.top = i else if (i >= self.top + n) self.top = i + 1 - n;
        }
        self.node.invalidate();
    }

    pub fn select(self: *Table, i: usize) void {
        self.selected = .{ .pid = self.rows[i].pid, .started = self.rows[i].started };
        self.show();
        self.changed(self.ctx);
    }

    /// By the next column to the right, or the left.
    fn next(self: *Table, step: i32) void {
        var c = @as(i32, @backingInt(self.by)) + step;
        if (c == @backingInt(Column.cpu) and !self.has_cpu) c += step;
        if (c >= 0 and c < std.enums.values(Column).len) self.sortBy(@fromBackingInt(@intCast(c)));
    }

    fn go(self: *Table, key: u32) bool {
        if (self.rows.len == 0) return false;
        const at = self.index();
        const last = self.rows.len - 1;
        const to = switch (key) {
            sym.up => if (at) |i| i -| 1 else last,
            sym.down => if (at) |i| i + 1 else 0,
            sym.page_up => (at orelse 0) -| self.visible(),
            sym.page_down => (at orelse 0) + self.visible(),
            sym.home => 0,
            sym.end => last,
            else => return false,
        };
        self.select(@min(to, last));
        return true;
    }

    pub fn event(self: *Table, _: *zui.Ui, e: zui.Event) bool {
        switch (e) {
            .key => |k| {
                switch (k.sym) {
                    sym.left => self.next(-1),
                    sym.right => self.next(1),
                    sym.space => self.sortBy(self.by),
                    else => return self.go(k.sym),
                }
            },
            .button => |b| {
                if (!b.pressed or b.button != zui.event.button_left) return true;
                const y = @as(i32, @intFromFloat(b.y)) - self.node.bounds.y - 1;
                if (y < row_h) {
                    self.sortBy(self.columnAt(@intFromFloat(b.x)));
                    return true;
                }
                const k: usize = @intCast(@divFloor(y - row_h, row_h));
                const i = self.top + k;
                if (k < self.visible() and i < self.rows.len) self.select(i);
            },
            .scroll => |s| {
                const step: i64 = @intFromFloat(std.math.clamp(@round(s.dy * 3), -1e6, 1e6));
                self.top = @intCast(std.math.clamp(@as(i64, @intCast(self.top)) + step, 0, @as(i64, @intCast(self.rows.len -| self.visible()))));
                self.node.invalidate();
            },
            else => return false,
        }
        return true;
    }

    fn columnAt(self: *const Table, x: i32) Column {
        const right: i32 = @intCast(self.node.bounds.right());
        var found: Column = .name;
        for (places) |p| if (x >= right - p.from_right) {
            found = p.column;
        };
        return found;
    }

    pub fn describe(self: *Table, v: zui.describe.View) zui.describe.View {
        const b = self.node.bounds;
        const inner = v.add(.{ .role = .table, .at = b, .focused = self.node.focused }).within(b.inset(1));
        const head = Rect.init(b.x + 1, b.y + 1, b.w - 2, row_h);
        const right: i32 = @intCast(head.right());
        const px = v.ui.theme.font_size;
        const first = Rect.init(head.x, head.y, @max(0, right - places[0].from_right - head.x), row_h);
        _ = inner.add(.{ .role = .button, .at = first, .name = inner.line(.ui, px, "Program", @floatFromInt(head.x + 10)), .chosen = self.by == .name });
        for (places) |c| {
            if (c.column == .cpu and !self.has_cpu) continue;
            const text = if (c.column == .memory and !self.has_resident) "Reserved" else c.head;
            const at = Rect.init(right - c.from_right, head.y, c.width, row_h);
            _ = inner.add(.{ .role = .button, .at = at, .name = .{ .text = text }, .chosen = self.by == c.column });
        }
        for (0..self.visible()) |k| {
            const i = self.top + k;
            if (i >= self.rows.len) break;
            const x = self.rows[i];
            const r = Rect.init(b.x + 1, b.y + 1 + row_h * @as(i32, @intCast(k + 1)), b.w - 2, row_h);
            var safe: [names.max_shown]u8 = undefined;
            var owner: [names.max_shown]u8 = undefined;
            var n: [32]u8 = undefined;
            var buf: [names.max_shown + 128]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            w.print("{d}, {s}", .{ x.pid, names.safe(&owner, x.owner) }) catch {};
            if (self.has_cpu) if (x.share) |s| w.print(", {d}.{d} %", .{ s / 10, s % 10 }) catch {};
            w.print(", {s}, {s}", .{ bytes(&n, self.memory(x)), stateWord(x) }) catch {};
            _ = inner.add(.{
                .role = .row,
                .at = r,
                .name = inner.within(Rect.init(r.x, r.y, first.w, r.h)).line(.ui, px, names.safe(&safe, x.name), @floatFromInt(r.x + 10)),
                .value = .{ .text = w.buffered() },
                .chosen = if (self.selected) |s| s.pid == x.pid and s.started == x.started else false,
            });
        }
        return inner;
    }

    fn stateWord(x: Process) []const u8 {
        return switch (x.state) {
            .running => "running",
            .sleeping => "sleeping",
            .waiting => "for a disk",
            .stopped => "stopped",
            .zombie => "ended",
            .other => "",
        };
    }

    pub fn paint(self: *Table, p: *zui.Painter) void {
        const t = p.ui.theme;
        const b = self.node.bounds;
        ground.fill(p.*, b, t.card);
        const q = p.clipped(b.inset(1));
        const head = Rect.init(b.x + 1, b.y + 1, b.w - 2, row_h);
        q.fill(head, t.card2);
        const px = t.font_size;
        const line = p.ui.baseline(.ui, px, head);
        self.word(q, head, .name, "Program", line, if (self.by == .name) t.ink else t.ink2);
        for (places) |c| {
            if (c.column == .cpu and !self.has_cpu) continue;
            const text = if (c.column == .memory and !self.has_resident) "Reserved" else c.head;
            self.word(q, head, c.column, text, line, if (self.by == c.column) t.ink else t.ink2);
        }
        for (0..self.visible()) |k| {
            const i = self.top + k;
            if (i >= self.rows.len) break;
            const x = self.rows[i];
            const r = Rect.init(b.x + 1, b.y + 1 + row_h * @as(i32, @intCast(k + 1)), b.w - 2, row_h);
            const chosen = if (self.selected) |s| s.pid == x.pid and s.started == x.started else false;
            if (chosen) q.fill(r, zr.color.rgba(0x93b4f5, if (self.node.focused) 70 else 40));
            const y = p.ui.baseline(.ui, px, r);
            var safe: [names.max_shown]u8 = undefined;
            var n: [32]u8 = undefined;
            self.word(q, r, .name, names.safe(&safe, x.name), y, t.ink);
            self.word(q, r, .pid, std.fmt.bufPrint(&n, "{d}", .{x.pid}) catch "", y, t.ink2);
            self.word(q, r, .owner, names.safe(&safe, x.owner), y, t.ink2);
            if (self.has_cpu) if (x.share) |s| self.word(q, r, .cpu, std.fmt.bufPrint(&n, "{d}.{d} %", .{ s / 10, s % 10 }) catch "", y, if (s >= 100) t.ink else t.ink2);
            self.word(q, r, .memory, bytes(&n, self.memory(x)), y, t.ink2);
            self.word(q, r, .state, stateWord(x), y, t.ink2);
        }
        ground.border(p.*, b, if (self.node.focused) t.accent else t.rule);
    }

    fn word(self: *Table, p: zui.Painter, r: Rect, column: Column, text: []const u8, y: i32, ink: zr.Pixel) void {
        _ = self;
        const right: i32 = @intCast(r.right());
        const px = p.ui.theme.font_size;
        for (places) |c| if (c.column == column) {
            const x = right - c.from_right;
            const cell = p.clipped(Rect.init(x, r.y, @intCast(c.width), r.h));
            const at: f32 = if (c.right) @as(f32, @floatFromInt(x + c.width)) - p.ui.textWidth(.ui, px, text) else @floatFromInt(x);
            return cell.text(at, y, text, .ui, px, ink);
        };
        p.clipped(Rect.init(r.x, r.y, @intCast(@max(0, right - places[0].from_right - r.x)), r.h)).text(@floatFromInt(r.x + 10), y, text, .ui, px, ink);
    }
};
