//! The row of pages at the top, each with the key that opens it.

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const Rect = zr.Rect;
const sym = zui.event.sym;

pub const Page = enum { overview, cpus, memory, disks, network, programs };
const titles = [_][]const u8{ "Overview", "CPUs", "Memory", "Disks", "Network", "Programs" };

pub const Tabs = struct {
    node: zui.Node = .{},
    page: Page = .overview,
    /// At the right end: what this window itself costs.
    note_buf: [64]u8 = undefined,
    note_len: usize = 0,
    changed: ?zui.widget.Callback = null,

    pub fn widget(self: *Tabs) zui.Widget {
        return zui.widget.make(Tabs, self);
    }
    pub fn focusable(_: *Tabs) bool {
        return true;
    }

    fn place(self: *const Tabs, ui: *const zui.Ui, k: usize) Rect {
        const b = self.node.bounds;
        var x = b.x;
        for (titles, 0..) |title, i| {
            const w = @as(i32, @intFromFloat(@ceil(ui.textWidth(.ui, ui.theme.font_size, title)))) + 44;
            if (i == k) return Rect.init(x, b.y, w, b.h);
            x += w + 4;
        }
        unreachable;
    }

    pub fn say(self: *Tabs, note: []const u8) void {
        if (note.len > self.note_buf.len or std.mem.eql(u8, note, self.note_buf[0..self.note_len])) return;
        @memcpy(self.note_buf[0..note.len], note);
        self.note_len = note.len;
        self.node.invalidate();
    }

    pub fn open(self: *Tabs, ui: *zui.Ui, page: Page) void {
        if (page == self.page) return;
        self.page = page;
        self.node.invalidate();
        if (self.changed) |c| c.call(ui, @backingInt(page));
    }

    /// 1 to 6, wherever the focus is.
    pub fn number(self: *Tabs, ui: *zui.Ui, k: zui.event.Key) bool {
        if (k.sym < '1' or k.sym >= '1' + titles.len or k.mods.ctrl or k.mods.alt) return false;
        self.open(ui, @fromBackingInt(@intCast(k.sym - '1')));
        return true;
    }

    pub fn event(self: *Tabs, ui: *zui.Ui, e: zui.Event) bool {
        const at: usize = @backingInt(self.page);
        switch (e) {
            .key => |k| self.open(ui, @fromBackingInt(@intCast(switch (k.sym) {
                sym.left => at -| 1,
                sym.right => @min(at + 1, titles.len - 1),
                sym.home => 0,
                sym.end => titles.len - 1,
                else => return false,
            }))),
            .button => |b| if (b.pressed and b.button == zui.event.button_left) for (0..titles.len) |i| {
                if (self.place(ui, i).contains(@intFromFloat(b.x), @intFromFloat(b.y))) self.open(ui, @fromBackingInt(@intCast(i)));
            },
            else => return false,
        }
        return true;
    }

    pub fn describe(self: *Tabs, v: zui.describe.View) zui.describe.View {
        for (titles, 0..) |title, i| {
            const r = self.place(v.ui, i);
            const chosen = i == @backingInt(self.page);
            _ = v.add(.{
                .role = .tab,
                .at = r,
                .name = v.line(.ui, v.ui.theme.font_size, title, @floatFromInt(r.x + 30)),
                .chosen = chosen,
                .focused = chosen and self.node.focused,
            });
        }
        return v;
    }

    pub fn paint(self: *Tabs, p: *zui.Painter) void {
        const t = p.ui.theme;
        const px = t.font_size;
        for (titles, 0..) |title, i| {
            const r = self.place(p.ui, i);
            const y = p.ui.baseline(.ui, px, r);
            const chosen = i == @backingInt(self.page);
            if (chosen) {
                p.rounded(r, @floatFromInt(t.radius), t.card2);
                p.border(r, @floatFromInt(t.radius), 1, if (self.node.focused) t.accent else t.rule);
            }
            p.text(@floatFromInt(r.x + 14), y, &.{'1' + @as(u8, @intCast(i))}, .ui, px, t.ink2);
            p.text(@floatFromInt(r.x + 30), y, title, .ui, px, if (chosen) t.ink else t.ink2);
        }
        const b = self.node.bounds;
        const note = self.note_buf[0..self.note_len];
        const x = @as(f32, @floatFromInt(b.right() - 6)) - p.ui.textWidth(.ui, px, note);
        // A small window has no room for it.
        if (x > @as(f32, @floatFromInt(self.place(p.ui, titles.len - 1).right() + 10))) p.text(x, p.ui.baseline(.ui, px, b), note, .ui, px, t.ink2);
    }
};
