//! From edge to edge: the menu, a button with its title for each window, narrower the more there are, and the
//! time at the right.

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const model = @import("model.zig");
const s = @import("style.zig");
const Rect = zr.Rect;

pub const style: s.Style = .{ .name = "taskbar", .label = "Taskbar", .height = 36, .layout = layout, .paint = paint };

const widest = 180;
/// Narrower than this says nothing; windows past it have no button.
const narrowest = 40;
const gap = 4;

fn layout(m: *const model.Model, ui: *const zui.Ui, b: Rect, out: *s.Places) void {
    const px = ui.theme.font_size;
    const pad = ui.theme.padding;
    out.ground = b;
    const in = Rect.fromEdges(@as(i64, b.x) + 6, @as(i64, b.y) + 5, b.right() - 6, b.bottom() - 4);
    const menu = Rect.init(in.x, in.y, width(ui, px, m.name(.menu)) + 3 * pad, in.h);
    out.add(.{ .item = .menu, .at = menu });
    const wide = width(ui, px, m.clock());
    out.clock = Rect.init(@as(i32, @intCast(in.right())) - wide - 6, in.y, wide, in.h);
    const from = menu.x + menu.w + 8;
    const room = @max(0, out.clock.x - 12 - from);
    const n: i32 = @intCast(@max(1, m.windows.items.len));
    const each = std.math.clamp(@divTrunc(room + gap, n) - gap, narrowest, widest);
    for (m.windows.items, 0..) |w, i| {
        const at = Rect.init(from + @as(i32, @intCast(i)) * (each + gap), in.y, each, in.h);
        if (at.right() > from + room) break;
        out.add(.{ .item = .{ .window = w.number }, .at = at, .room = @floatFromInt(each - 2 * pad) });
    }
}

fn width(ui: *const zui.Ui, px: f32, text: []const u8) i32 {
    return @intFromFloat(@ceil(ui.textWidth(.ui, px, text)));
}

fn paint(m: *const model.Model, q: *zui.Painter, places: *const s.Places, hand: s.Hand) void {
    const t = q.ui.theme;
    const radius: f32 = @floatFromInt(t.radius);
    const b = places.ground;
    q.fill(b, t.card);
    q.fill(Rect.init(b.x, b.y, b.w, 1), zr.color.over(t.rule, t.card));
    for (places.slice()) |x| {
        const on = m.focused(x.item);
        var bg = if (on or x.item == .menu) t.card2 else t.card;
        switch (hand.look(x.item)) {
            .plain => {},
            .over => bg = zr.color.over(zr.color.rgba(0xffffff, 18), bg),
            .pressed => bg = zr.color.over(zr.color.rgba(0x000000, 60), bg),
        }
        q.rounded(x.at, radius, bg);
        q.border(x.at, radius, 1, if (on) t.accent else t.rule);
        var cut: s.Cut = undefined;
        const name = m.name(x.item);
        const text = if (x.room) |r| s.fit(q.ui, name, r, &cut) else name;
        const from = if (x.room != null) @as(f32, @floatFromInt(x.at.x + @as(i32, t.padding))) else @as(f32, @floatFromInt(x.at.x)) + @round((@as(f32, @floatFromInt(x.at.w)) - q.ui.textWidth(.ui, t.font_size, name)) / 2);
        q.text(from, q.ui.baseline(.ui, t.font_size, x.at), text, .ui, t.font_size, if (on or x.item == .menu) t.ink else t.ink2);
    }
    q.text(@floatFromInt(places.clock.x), q.ui.baseline(.ui, t.font_size, places.clock), m.clock(), .ui, t.font_size, t.ink);
}
