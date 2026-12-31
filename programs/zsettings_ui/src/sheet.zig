//! A page of what is so: a name and a value in each line, and a bar under one that is a share.

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const Rect = zr.Rect;

pub const Line = struct {
    name: []const u8,
    value: []const u8,
    /// Thousandths that are used.
    share: ?u16 = null,
};

pub const Sheet = struct {
    node: zui.Node = .{},
    lines: []const Line = &.{},

    const name_width = 150;
    const bar = 8;

    pub fn widget(self: *Sheet) zui.Widget {
        return zui.widget.make(Sheet, self);
    }
    fn height(ui: *const zui.Ui, l: Line) i32 {
        return @as(i32, @intCast(ui.lineHeight(.ui, ui.theme.font_size))) + 12 + @as(i32, if (l.share != null) bar + 8 else 0);
    }
    pub fn measure(self: *Sheet, ui: *zui.Ui) zui.widget.Size {
        var h: i32 = 0;
        for (self.lines) |l| h += height(ui, l);
        return .{ .w = 320, .h = @intCast(h) };
    }
    pub fn set(self: *Sheet, lines: []const Line) void {
        self.lines = lines;
        self.node.invalidate();
    }

    pub fn describe(self: *Sheet, v: zui.describe.View) zui.describe.View {
        const b = self.node.bounds;
        const px = v.ui.theme.font_size;
        const all = v.add(.{ .role = .table, .at = b });
        var y = b.y;
        for (self.lines) |l| {
            const at = Rect.init(b.x, y, b.w, height(v.ui, l));
            const names = all.within(Rect.init(b.x, y, name_width - 10, at.h));
            _ = all.add(.{
                .role = .row,
                .at = at,
                .name = names.line(.ui, px, l.name, @floatFromInt(b.x)),
                .value = all.within(at).line(.ui, px, l.value, @floatFromInt(b.x + name_width)),
            });
            y += at.h;
        }
        return all;
    }

    pub fn paint(self: *Sheet, p: *zui.Painter) void {
        const t = p.ui.theme;
        const b = self.node.bounds;
        const q = p.clipped(b);
        var y = b.y;
        for (self.lines) |l| {
            const h = height(p.ui, l);
            const text = Rect.init(b.x, y, b.w, h - @as(i32, if (l.share != null) bar + 8 else 0));
            const base = p.ui.baseline(.ui, t.font_size, text);
            q.clipped(Rect.init(b.x, y, name_width - 10, h)).text(@floatFromInt(b.x), base, l.name, .ui, t.font_size, t.ink2);
            q.text(@floatFromInt(b.x + name_width), base, l.value, .ui, t.font_size, t.ink);
            if (l.share) |s| {
                const r = Rect.init(b.x + name_width, y + text.h, @max(0, b.w - name_width), bar);
                q.rounded(r, bar / 2, t.card2);
                const used = @divTrunc(r.w * @min(s, 1000), 1000);
                // Nearly full is when things begin to fail.
                if (used > 0) q.clipped(Rect.init(r.x, r.y, used, r.h)).rounded(r, bar / 2, if (s >= 900) t.danger else t.accent);
            }
            y += h;
            q.fill(Rect.init(b.x, y - 1, b.w, 1), t.rule);
        }
    }
};
