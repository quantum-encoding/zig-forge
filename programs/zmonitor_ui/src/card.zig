//! The ground that everything stands on: a filled box with round corners and a thin border. Only its
//! ends are worked out pixel by pixel; what lies between is one plain fill. The picture is the same
//! to the pixel, and a window that draws two million of them each second is cheap by that.

const zui = @import("zui");
const zr = @import("zraster");
const Rect = zr.Rect;

pub fn fill(p: zui.Painter, r: Rect, ink: zr.Pixel) void {
    const end = p.ui.theme.radius + 1;
    if (r.h <= 2 * end) return p.rounded(r, @floatFromInt(p.ui.theme.radius), ink);
    for (ends(r, end)) |e| p.clipped(e).rounded(r, @floatFromInt(p.ui.theme.radius), ink);
    p.fill(Rect.init(r.x, r.y + end, r.w, r.h - 2 * end), ink);
}

pub fn border(p: zui.Painter, r: Rect, ink: zr.Pixel) void {
    const end = p.ui.theme.radius + 1;
    if (r.h <= 2 * end or r.w < 2) return p.border(r, @floatFromInt(p.ui.theme.radius), 1, ink);
    for (ends(r, end)) |e| p.clipped(e).border(r, @floatFromInt(p.ui.theme.radius), 1, ink);
    for ([_]i32{ r.x, r.x + r.w - 1 }) |x| p.fill(Rect.init(x, r.y + end, 1, r.h - 2 * end), ink);
}

fn ends(r: Rect, h: i32) [2]Rect {
    return .{ Rect.init(r.x, r.y, r.w, h), Rect.init(r.x, r.y + r.h - h, r.w, h) };
}
