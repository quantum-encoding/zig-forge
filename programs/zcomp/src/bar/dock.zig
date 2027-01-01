//! A rounded strip that floats above the output's lower edge, in the middle and as wide as what is in it: the menu, an
//! icon for each program with a dot for each of its windows, and the time. A click on a dot is for that window.
//!
//! The whole of `height` is kept free of other windows, the margins above and below the strip too. The strip could
//! lie over a maximised window, but what it covered there would be that window's last rows, where a terminal has its
//! prompt and many programs their status and buttons, with no way to scroll them up. Nothing else of the margins is
//! the bar's: a window that is dragged there can be seen and clicked beside it.

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const model = @import("model.zig");
const s = @import("style.zig");
const Rect = zr.Rect;

pub const style: s.Style = .{ .name = "dock", .label = "Dock", .height = above + high + below, .layout = layout, .paint = paint };

const high = 68;
const above = 6;
const below = 18;
const radius = 14;
/// Of one program; less on an output that is too narrow for all.
const widest = 52;
const narrowest = 40;
const cell_high = 56;
const icon = 36;
const gap = 8;
const before = 10;
const after = 20;
/// A line with a gap at each side.
const split = 1 + gap;
const clock_size = 22;
const dot = 5;
const dot_cell = 9;

fn clockWidth(m: *const model.Model, ui: *const zui.Ui) i32 {
    return @intFromFloat(@ceil(ui.textWidth(.mono, clock_size, m.clock())));
}

fn layout(m: *const model.Model, ui: *const zui.Ui, b: Rect, out: *s.Places) void {
    var n: i32 = 0;
    var it = m.programs();
    while (it.next()) |_| n += 1;
    const time = clockWidth(m, ui);
    const room = b.w - 2 * gap;
    const both = before + after;
    // The menu, the line behind it, and the programs, each with a gap behind it.
    const wide = struct {
        fn f(cell: i32, k: i32) i32 {
            return (k + 1) * (cell + gap) + split;
        }
    }.f;
    const clock = split + gap + time;
    var cell: i32 = widest;
    while (cell > narrowest and both + wide(cell, n) + clock > room) cell -= 1;
    const has_clock = time > 0 and both + wide(cell, n) + clock <= room;
    while (n > 0 and both + wide(cell, n) > room) n -= 1;
    const w = both + wide(cell, n) + if (has_clock) clock else 0;
    if (w > b.w) return;
    const y = @as(i32, @intCast(b.bottom())) - below - high;
    out.ground = Rect.init(b.x + @divTrunc(b.w - w, 2), y, w, high).intersect(b);
    const top = y + (high - cell_high) / 2;
    var x = out.ground.x + before;
    out.add(.{ .item = .menu, .at = Rect.init(x, top, cell, cell_high) });
    x += cell + gap + split;
    it = m.programs();
    while (it.next()) |item| {
        if (n == 0) break;
        n -= 1;
        const at = Rect.init(x, top, cell, cell_high);
        out.add(.{ .item = item, .at = at });
        dots(m, item, at, out);
        x += cell + gap;
    }
    if (has_clock) out.clock = Rect.init(x + split + gap, y, time, high);
}

/// A place for each window of the program, as many as there is room for, at the foot of its own.
fn dots(m: *const model.Model, item: model.Item, at: Rect, out: *s.Places) void {
    const k: i32 = @intCast(@min(m.count(item), @as(usize, @intCast(@divTrunc(at.w, dot_cell)))));
    var x = at.x + @divTrunc(at.w - k * dot_cell, 2);
    const end = x + k * dot_cell;
    for (m.windows.items) |*w| {
        if (x == end) return;
        if (!m.has(item, w)) continue;
        out.add(.{ .item = .{ .window = w.number }, .at = Rect.init(x, @as(i32, @intCast(at.bottom())) - 12, dot_cell, 12) });
        x += dot_cell;
    }
}

fn paint(m: *const model.Model, q: *zui.Painter, places: *const s.Places, hand: s.Hand) void {
    const t = q.ui.theme;
    const g = places.ground;
    if (g.isEmpty()) return;
    q.rounded(g, radius, t.bar.ground);
    q.border(g, radius, 1, t.bar.edge);
    var last: Rect = .{};
    for (places.slice()) |x| {
        const look = hand.look(x.item);
        if (x.item == .window) {
            const w = &m.windows.items[m.find(x.item.window) orelse continue];
            const size: i32 = if (look == .plain) dot else dot + 2;
            const at = Rect.init(x.at.x + @divTrunc(x.at.w - size, 2), x.at.y + 2 + @divTrunc(dot + 2 - size, 2), size, size);
            // One that is minimised is an empty ring.
            const half = @as(f32, @floatFromInt(size)) / 2;
            if (w.minimised) q.border(at, half, 1, t.bar.dot) else q.rounded(at, half, t.bar.dot);
            continue;
        }
        if (m.focused(x.item)) q.rounded(x.at, 9, t.bar.active);
        switch (look) {
            .plain => {},
            .over => q.rounded(x.at, 9, t.hover),
            .pressed => q.rounded(x.at, 9, t.pressed),
        }
        q.icon(m.icon(x.item), x.at.x + @divTrunc(x.at.w - icon, 2), x.at.y + (cell_high - 8 - icon) / 2, icon);
        last = x.at;
        if (x.item == .menu) line(q, @intCast(x.at.right() + gap), g, t.bar.separator);
    }
    if (places.clock.isEmpty()) return;
    line(q, @intCast(last.right() + gap), g, t.bar.separator);
    const c = places.clock;
    q.text(@floatFromInt(c.x), q.ui.baseline(.mono, clock_size, c), m.clock(), .mono, clock_size, t.ink);
}

fn line(q: *zui.Painter, x: i32, g: Rect, ink: zr.Pixel) void {
    q.fill(Rect.init(x, g.y + 17, 1, 34), ink);
}
