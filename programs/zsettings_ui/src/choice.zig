//! One of a few, side by side, with a name before them. The one that is set is filled.

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const Rect = zr.Rect;
const sym = zui.event.sym;

pub const Choice = struct {
    node: zui.Node = .{},
    name: []const u8,
    of: []const []const u8,
    at: usize = 0,
    /// The user chose another; `at` stays until `set`.
    chosen: ?zui.widget.Callback = null,

    const name_width = 150;

    pub fn widget(self: *Choice) zui.Widget {
        return zui.widget.make(Choice, self);
    }
    pub fn focusable(_: *Choice) bool {
        return true;
    }
    pub fn measure(_: *Choice, _: *zui.Ui) zui.widget.Size {
        return .{ .w = 320, .h = 30 };
    }
    pub fn set(self: *Choice, i: usize) void {
        if (i == self.at) return;
        self.at = i;
        self.node.invalidate();
    }

    pub fn place(self: *const Choice, ui: *const zui.Ui, k: usize) Rect {
        const b = self.node.bounds;
        var x = b.x + name_width;
        for (self.of, 0..) |s, i| {
            const w = @as(i32, @intFromFloat(@ceil(ui.textWidth(.ui, ui.theme.font_size, s)))) + 28;
            if (i == k) return Rect.init(x, b.y, w, b.h);
            x += w + 6;
        }
        unreachable;
    }

    fn choose(self: *Choice, ui: *zui.Ui, i: usize) void {
        if (i != self.at) if (self.chosen) |c| c.call(ui, i);
    }

    pub fn event(self: *Choice, ui: *zui.Ui, e: zui.Event) bool {
        switch (e) {
            .key => |k| switch (k.sym) {
                sym.left => self.choose(ui, self.at -| 1),
                sym.right => self.choose(ui, @min(self.at + 1, self.of.len - 1)),
                else => return false,
            },
            .button => |b| if (b.pressed and b.button == zui.event.button_left) for (0..self.of.len) |i| {
                if (self.place(ui, i).contains(@intFromFloat(b.x), @intFromFloat(b.y))) {
                    self.choose(ui, i);
                    break;
                }
            },
            else => return false,
        }
        return true;
    }

    pub fn describe(self: *Choice, v: zui.describe.View) zui.describe.View {
        const b = self.node.bounds;
        const px = v.ui.theme.font_size;
        const all = v.add(.{ .role = .list, .at = b, .name = v.line(.ui, px, self.name, @floatFromInt(b.x)) });
        for (self.of, 0..) |s, i| {
            const r = self.place(v.ui, i);
            _ = all.add(.{ .role = .tab, .at = r, .name = all.line(.ui, px, s, @floatFromInt(r.x + 14)), .chosen = i == self.at, .focused = i == self.at and self.node.focused });
        }
        return all;
    }

    pub fn paint(self: *Choice, p: *zui.Painter) void {
        const t = p.ui.theme;
        const b = self.node.bounds;
        const radius: f32 = @floatFromInt(t.radius);
        p.text(@floatFromInt(b.x), p.ui.baseline(.ui, t.font_size, b), self.name, .ui, t.font_size, t.ink2);
        for (self.of, 0..) |s, i| {
            const r = self.place(p.ui, i);
            if (i == self.at) p.rounded(r, radius, t.card2);
            p.border(r, radius, 1, if (i == self.at and self.node.focused) t.accent else t.edge);
            p.text(@floatFromInt(r.x + 14), p.ui.baseline(.ui, t.font_size, r), s, .ui, t.font_size, if (i == self.at) t.ink else t.ink2);
        }
    }
};
