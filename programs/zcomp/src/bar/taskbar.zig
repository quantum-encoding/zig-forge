//! From edge to edge: the menu, the programs that are pinned, a button with its title for each window, narrower the
//! more there are, and the time at the right.

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const model = @import("model.zig");
const s = @import("style.zig");
const Rect = zr.Rect;

pub const style: s.Style = .{ .name = "taskbar", .label = "Taskbar", .height = 40, .layout = layout, .paint = paint };

const widest = 180;
/// The icon and nothing else; windows past it have no button.
const narrowest = 44;
const gap = 4;
const cell = 36;
const icon = 24;
/// Of a window's button, before its title.
const small = 16;

fn layout(m: *const model.Model, ui: *const zui.Ui, b: Rect, out: *s.Places) void {
    const pad = ui.theme.padding;
    out.ground = b;
    const in = Rect.fromEdges(@as(i64, b.x) + 6, @as(i64, b.y) + 4, b.right() - 6, b.bottom() - 3);
    const wide: i32 = @intFromFloat(@ceil(ui.textWidth(.ui, ui.theme.font_size, m.clock())));
    const end: i32 = @intCast(in.right());
    var x = in.x;
    if (x + cell > end) return;
    out.add(.{ .item = .menu, .at = Rect.init(x, in.y, cell, in.h) });
    x += cell + gap;
    const clock = Rect.init(end - wide - 6, in.y, wide, in.h);
    const right = if (clock.x - 12 > x) clock.x - 12 else end;
    if (right != end) out.clock = clock;
    for (m.launchers, 0..) |l, i| if (l.pinned) {
        if (x + cell > right) return;
        out.add(.{ .item = .{ .launcher = i }, .at = Rect.init(x, in.y, cell, in.h) });
        x += cell + gap;
    };
    // Room for a line.
    x += gap + 1;
    const room = right - x;
    const n: i32 = @intCast(@max(1, m.windows.items.len));
    const each = std.math.clamp(@divTrunc(@max(0, room) + gap, n) - gap, narrowest, widest);
    for (m.windows.items, 0..) |w, i| {
        const at = Rect.init(x + @as(i32, @intCast(i)) * (each + gap), in.y, each, in.h);
        if (at.right() > right) break;
        out.add(.{ .item = .{ .window = w.number }, .at = at, .room = @floatFromInt(each - 2 * pad - small - 6) });
    }
}

fn paint(m: *const model.Model, q: *zui.Painter, places: *const s.Places, hand: s.Hand) void {
    const t = q.ui.theme;
    const radius: f32 = @floatFromInt(t.radius);
    const b = places.ground;
    q.fill(b, t.bar.ground);
    q.fill(Rect.init(b.x, b.y, b.w, 1), t.bar.edge);
    var line: ?i32 = null;
    for (places.slice()) |x| {
        const window = if (x.item == .window) &m.windows.items[m.find(x.item.window) orelse continue] else null;
        const on = if (window) |w| w.focused else false;
        if (on) q.rounded(x.at, radius, t.bar.active);
        switch (hand.look(x.item)) {
            .plain => {},
            .over => q.rounded(x.at, radius, t.hover),
            .pressed => q.rounded(x.at, radius, t.pressed),
        }
        const w = window orelse {
            q.icon(m.icon(x.item), x.at.x + (cell - icon) / 2, x.at.y + @divTrunc(x.at.h - icon, 2), icon);
            line = @intCast(x.at.right() + gap);
            continue;
        };
        const ink = if (on) t.ink else t.ink2;
        q.smallIcon(m.icon(x.item), x.at.x + @as(i32, t.padding), x.at.y + @divTrunc(x.at.h - small, 2), small, ink);
        var cut: s.Cut = undefined;
        const text = s.fit(q.ui, w.title(), x.room.?, &cut);
        q.text(@floatFromInt(x.at.x + t.padding + small + 6), q.ui.baseline(.ui, t.font_size, x.at), text, .ui, t.font_size, ink);
        // On the screen: a line under it, a long one for the one in use.
        if (!w.minimised) {
            const long: i32 = if (on) x.at.w - 2 * @as(i32, t.padding) else small;
            q.rounded(Rect.init(x.at.x + t.padding, @intCast(x.at.bottom() - 2), long, 2), 1, if (on) t.bar.dot else t.bar.separator);
        }
    }
    if (line) |x| if (m.windows.items.len > 0) q.fill(Rect.init(x, b.y + 10, 1, b.h - 20), t.bar.separator);
    if (!places.clock.isEmpty()) q.text(@floatFromInt(places.clock.x), q.ui.baseline(.ui, t.font_size, places.clock), m.clock(), .ui, t.font_size, t.ink);
}
