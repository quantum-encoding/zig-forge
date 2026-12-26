//! Box drawing and block elements, U+2500 ..= U+259F, drawn by program into a cell-sized
//! coverage mask (GUI_SPEC §4.3). Never from font glyphs: line weights and their positions
//! depend only on the cell size and scale, so an arm leaving one cell meets the arm entering
//! the next exactly, and zig-tui's borders show no seams.
//!
//! Geometry, for a light weight L (at least one logical pixel):
//! - light lines are L thick, heavy 2L, double two L strokes with an L gap;
//! - every band is centred with the same integer rounding, so a light line sits inside a
//!   heavy one and in the gap of a double one;
//! - straight lines, blocks and quadrants cover whole pixels (crisp at any scale); arcs and
//!   diagonals are anti-aliased.

const std = @import("std");
const table = @import("boxdraw_table.zig");
const ops = @import("ops.zig");
const color = @import("color.zig");
const Rect = @import("geom.zig").Rect;
const Surface = @import("surface.zig").Surface;

pub const Weight = table.Weight;
pub const Line = table.Line;
pub const Block = table.Block;

pub const first: u21 = 0x2500;
pub const last: u21 = 0x259F;
pub const max_cell: u32 = 1024;

pub fn isBoxChar(cp: u21) bool {
    return cp >= first and cp <= last;
}

pub const Metrics = struct {
    light: u32,
    heavy: u32,
};

/// Stroke weights for a `w`×`h` cell at `scale`: light is an eighth of the cell's short side,
/// at least one logical pixel; heavy is twice light.
pub fn metrics(w: u32, h: u32, scale: u16) Metrics {
    const short = @min(w, h);
    const light = @max(@as(u32, @max(scale, 1)), (short + 4) / 8);
    return .{ .light = light, .heavy = 2 * light };
}

/// Render `cp` into `out` (`w`×`h` coverage, row-major). False when `cp` is not a box-drawing
/// or block character, or the cell is too small (under 3 pixels) or too large.
pub fn render(cp: u21, w: u32, h: u32, scale: u16, out: []u8) bool {
    if (!isBoxChar(cp) or w > max_cell or h > max_cell) return false;
    const m = metrics(w, h, scale);
    if (w < 3 * m.light or h < 3 * m.light or out.len < @as(usize, w) * h) return false;
    const c = Canvas{ .out = out[0 .. @as(usize, w) * h], .w = w, .h = h };
    @memset(c.out, 0);
    const g = Geo.init(w, h, m);
    if (cp >= 0x2580) {
        drawBlock(c, table.blocks[cp - 0x2580]);
        return true;
    }
    const ln = table.lines[cp - first];
    switch (ln.kind) {
        .lines => drawLines(c, g, ln),
        .dash2 => drawDashes(c, g, ln, 2),
        .dash3 => drawDashes(c, g, ln, 3),
        .dash4 => drawDashes(c, g, ln, 4),
        .arc => drawArc(c, g, ln),
        .diag_rise => drawDiagonal(c, g, true),
        .diag_fall => drawDiagonal(c, g, false),
        .diag_cross => {
            drawDiagonal(c, g, true);
            drawDiagonal(c, g, false);
        },
    }
    return true;
}

const Canvas = struct {
    out: []u8,
    w: u32,
    h: u32,

    /// Cover [x0, x1) × [y0, y1), keeping the larger coverage where shapes overlap.
    fn rect(c: Canvas, x0: u32, y0: u32, x1: u32, y1: u32, v: u8) void {
        var y = y0;
        while (y < @min(y1, c.h)) : (y += 1) {
            var x = x0;
            while (x < @min(x1, c.w)) : (x += 1) {
                const i = @as(usize, y) * c.w + x;
                c.out[i] = @max(c.out[i], v);
            }
        }
    }

    fn plot(c: Canvas, x: u32, y: u32, cov: f32) void {
        const v: u8 = @intFromFloat(std.math.clamp(cov, 0, 1) * 255 + 0.5);
        const i = @as(usize, y) * c.w + x;
        c.out[i] = @max(c.out[i], v);
    }
};

/// Stroke positions. Single bands are centred by weight; a double line is two light strokes,
/// left/right (`dl`, `dr`) when vertical, top/bottom (`t`, `b`) when horizontal.
const Geo = struct {
    w: u32,
    h: u32,
    l: u32,
    dl: u32,
    dr: u32,
    t: u32,
    b: u32,
    m: Metrics,

    fn init(w: u32, h: u32, m: Metrics) Geo {
        const dl = (w - 3 * m.light) / 2;
        const t = (h - 3 * m.light) / 2;
        return .{ .w = w, .h = h, .l = m.light, .dl = dl, .dr = dl + 2 * m.light, .t = t, .b = t + 2 * m.light, .m = m };
    }

    fn thick(g: Geo, wt: Weight) u32 {
        return if (wt == .heavy) g.m.heavy else g.m.light;
    }

    /// [x0, x1) of a vertical light or heavy stroke.
    fn vband(g: Geo, wt: Weight) [2]u32 {
        const t = g.thick(wt);
        const x0 = (g.w - t) / 2;
        return .{ x0, x0 + t };
    }

    /// [y0, y1) of a horizontal light or heavy stroke.
    fn hband(g: Geo, wt: Weight) [2]u32 {
        const t = g.thick(wt);
        const y0 = (g.h - t) / 2;
        return .{ y0, y0 + t };
    }
};

fn isSingle(wt: Weight) bool {
    return wt == .light or wt == .heavy;
}

/// How far a single-stroke arm reaches into the cell, measured along its axis from its own
/// edge: the far edge of the perpendicular structure it joins. `near`/`far` are the coordinate
/// ranges of the perpendicular double's strokes on this arm's side and the other side;
/// `band` maps a single weight to its perpendicular band.
fn singleReach(own: [2]u32, opposite: bool, pa: Weight, pb: Weight, near: [2]u32, far: [2]u32, band: anytype, g: Geo, toward_end: bool) u32 {
    const pick = struct {
        fn edge(r: [2]u32, end: bool) u32 {
            return if (end) r[1] else r[0];
        }
    };
    if (pa == .none and pb == .none) return pick.edge(own, toward_end);
    if (pa == .double or pb == .double) {
        // A line meeting a double one crosses its gap when it continues out the other side,
        // stops at the near stroke at a T, and reaches the far stroke to close a corner.
        if (opposite) return pick.edge(own, toward_end);
        if (pa == .double and pb == .double) return pick.edge(near, toward_end);
        return pick.edge(far, toward_end);
    }
    var r = pick.edge(own, toward_end);
    for ([2]Weight{ pa, pb }) |wt| {
        if (!isSingle(wt)) continue;
        const e = pick.edge(band(g, wt), toward_end);
        r = if (toward_end) @max(r, e) else @min(r, e);
    }
    return r;
}

/// Reach of one stroke of a double arm. `p` is the perpendicular arm on the stroke's side,
/// `q` the one on the other side.
fn doubleReach(p: Weight, q: Weight, near: [2]u32, far: [2]u32, band: anytype, g: Geo, toward_end: bool) u32 {
    const e = struct {
        fn f(r: [2]u32, end: bool) u32 {
            return if (end) r[1] else r[0];
        }
    }.f;
    if (p == .double) return e(near, toward_end);
    if (isSingle(p)) return e(band(g, p), toward_end);
    if (q == .double) return e(far, toward_end);
    if (isSingle(q)) return e(band(g, q), toward_end);
    return e(far, toward_end);
}

fn vbandOf(g: Geo, wt: Weight) [2]u32 {
    return g.vband(wt);
}

fn hbandOf(g: Geo, wt: Weight) [2]u32 {
    return g.hband(wt);
}

fn drawLines(c: Canvas, g: Geo, ln: Line) void {
    const L = g.l;
    const vl = [2]u32{ g.dl, g.dl + L };
    const vr = [2]u32{ g.dr, g.dr + L };
    const ht = [2]u32{ g.t, g.t + L };
    const hb = [2]u32{ g.b, g.b + L };

    // Left arm: from x = 0 to its reach.
    if (ln.left == .double) {
        c.rect(0, g.t, doubleReach(ln.up, ln.down, vl, vr, vbandOf, g, true), g.t + L, 255);
        c.rect(0, g.b, doubleReach(ln.down, ln.up, vl, vr, vbandOf, g, true), g.b + L, 255);
    } else if (isSingle(ln.left)) {
        const y = g.hband(ln.left);
        c.rect(0, y[0], singleReach(g.vband(ln.left), ln.right != .none, ln.up, ln.down, vl, vr, vbandOf, g, true), y[1], 255);
    }
    // Right arm: from its reach to x = w.
    if (ln.right == .double) {
        c.rect(doubleReach(ln.up, ln.down, vr, vl, vbandOf, g, false), g.t, g.w, g.t + L, 255);
        c.rect(doubleReach(ln.down, ln.up, vr, vl, vbandOf, g, false), g.b, g.w, g.b + L, 255);
    } else if (isSingle(ln.right)) {
        const y = g.hband(ln.right);
        c.rect(singleReach(g.vband(ln.right), ln.left != .none, ln.up, ln.down, vr, vl, vbandOf, g, false), y[0], g.w, y[1], 255);
    }
    // Up arm: from y = 0 to its reach.
    if (ln.up == .double) {
        c.rect(g.dl, 0, g.dl + L, doubleReach(ln.left, ln.right, ht, hb, hbandOf, g, true), 255);
        c.rect(g.dr, 0, g.dr + L, doubleReach(ln.right, ln.left, ht, hb, hbandOf, g, true), 255);
    } else if (isSingle(ln.up)) {
        const x = g.vband(ln.up);
        c.rect(x[0], 0, x[1], singleReach(g.hband(ln.up), ln.down != .none, ln.left, ln.right, ht, hb, hbandOf, g, true), 255);
    }
    // Down arm: from its reach to y = h.
    if (ln.down == .double) {
        c.rect(g.dl, doubleReach(ln.left, ln.right, hb, ht, hbandOf, g, false), g.dl + L, g.h, 255);
        c.rect(g.dr, doubleReach(ln.right, ln.left, hb, ht, hbandOf, g, false), g.dr + L, g.h, 255);
    } else if (isSingle(ln.down)) {
        const x = g.vband(ln.down);
        c.rect(x[0], singleReach(g.hband(ln.down), ln.up != .none, ln.left, ln.right, hb, ht, hbandOf, g, false), x[1], g.h, 255);
    }
}

/// `n` dashes per cell, the gap split so the pattern continues across cell edges. A whole line
/// where there is no room for a dash and a gap each.
fn drawDashes(c: Canvas, g: Geo, ln: Line, n: u32) void {
    const horizontal = ln.left != .none;
    const wt = if (horizontal) ln.left else ln.up;
    const len = if (horizontal) g.w else g.h;
    const whole = len <= n;
    const gap = @max(1, len / n / 3);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const s0 = if (whole) 0 else i * len / n + gap / 2;
        const s1 = if (whole) len else (i + 1) * len / n - (gap - gap / 2);
        if (horizontal) {
            const y = g.hband(wt);
            c.rect(s0, y[0], s1, y[1], 255);
        } else {
            const x = g.vband(wt);
            c.rect(x[0], s0, x[1], s1, 255);
        }
    }
}

/// A light quarter circle joining two arms, with straight light strokes from where it ends
/// to the cell edges, so the edges match a straight line's exactly.
fn drawArc(c: Canvas, g: Geo, ln: Line) void {
    const vb = g.vband(.light);
    const hb = g.hband(.light);
    const lf: f32 = @floatFromInt(g.l);
    const cx = @as(f32, @floatFromInt(vb[0])) + lf / 2;
    const cy = @as(f32, @floatFromInt(hb[0])) + lf / 2;
    const right = ln.right != .none;
    const down = ln.down != .none;
    const avail_x = if (right) @as(f32, @floatFromInt(g.w)) - cx else cx;
    const avail_y = if (down) @as(f32, @floatFromInt(g.h)) - cy else cy;
    const r = @max(lf, @floor(@min(avail_x, avail_y)) - 1);
    const ox = if (right) cx + r else cx - r;
    const oy = if (down) cy + r else cy - r;

    var y: u32 = 0;
    while (y < g.h) : (y += 1) {
        var x: u32 = 0;
        while (x < g.w) : (x += 1) {
            const px = @as(f32, @floatFromInt(x)) + 0.5;
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            const in_x = if (right) px <= ox else px >= ox;
            const in_y = if (down) py <= oy else py >= oy;
            if (!in_x or !in_y) continue;
            const dx = px - ox;
            const dy = py - oy;
            const d = @abs(@sqrt(dx * dx + dy * dy) - r);
            c.plot(x, y, lf / 2 + 0.5 - d);
        }
    }
    const oxi: u32 = @intFromFloat(if (right) @floor(ox) else @ceil(ox));
    const oyi: u32 = @intFromFloat(if (down) @floor(oy) else @ceil(oy));
    if (right) c.rect(oxi, hb[0], g.w, hb[1], 255) else c.rect(0, hb[0], oxi, hb[1], 255);
    if (down) c.rect(vb[0], oyi, vb[1], g.h, 255) else c.rect(vb[0], 0, vb[1], oyi, 255);
}

/// A light diagonal from corner to corner: rising (╱) or falling (╲).
fn drawDiagonal(c: Canvas, g: Geo, rising: bool) void {
    const w: f32 = @floatFromInt(g.w);
    const h: f32 = @floatFromInt(g.h);
    const len = @sqrt(w * w + h * h);
    const half = @as(f32, @floatFromInt(g.l)) / 2;
    var y: u32 = 0;
    while (y < g.h) : (y += 1) {
        var x: u32 = 0;
        while (x < g.w) : (x += 1) {
            const px = @as(f32, @floatFromInt(x)) + 0.5;
            const py = @as(f32, @floatFromInt(y)) + 0.5;
            // Distance to the line through (0, h)-(w, 0), or (0, 0)-(w, h).
            const d = if (rising) @abs(h * px + w * py - w * h) / len else @abs(h * px - w * py) / len;
            c.plot(x, y, half + 0.5 - d);
        }
    }
}

/// `e` eighths of `len`, rounded the same way everywhere so blocks tile.
fn eighth(len: u32, e: u32) u32 {
    return (len * e + 4) / 8;
}

fn drawBlock(c: Canvas, b: Block) void {
    switch (b) {
        .rect => |r| c.rect(eighth(c.w, r[0]), eighth(c.h, r[1]), eighth(c.w, r[2]), eighth(c.h, r[3]), 255),
        .shade => |n| c.rect(0, 0, c.w, c.h, @intCast((255 * @as(u32, n) + 2) / 4)),
        .quadrants => |q| {
            const mx = eighth(c.w, 4);
            const my = eighth(c.h, 4);
            if (q & 1 != 0) c.rect(0, 0, mx, my, 255);
            if (q & 2 != 0) c.rect(mx, 0, c.w, my, 255);
            if (q & 4 != 0) c.rect(0, my, mx, c.h, 255);
            if (q & 8 != 0) c.rect(mx, my, c.w, c.h, 255);
        },
    }
}

/// Draw `cp` in colour `c` into the cell whose corner is (`x`, `y`). `scratch` holds at least
/// `w * h` bytes.
pub fn draw(comptime impl: ops.Impl, dst: Surface, x: i32, y: i32, cp: u21, w: u32, h: u32, scale: u16, c: color.Pixel, clip: Rect, scratch: []u8) bool {
    if (!render(cp, w, h, scale, scratch)) return false;
    ops.maskBlend(impl, dst, x, y, .{ .data = scratch, .width = w, .height = h, .stride = w }, clip, c);
    return true;
}

// ---- tests ----------------------------------------------------------------------------

const testing = std.testing;

fn lineOf(cp: u21) Line {
    return table.lines[cp - first];
}

test "table spot checks against the Unicode chart" {
    const L = Weight.light;
    const H = Weight.heavy;
    const D = Weight.double;
    const N = Weight.none;
    try testing.expectEqual(Line{ .up = L, .right = L, .down = L, .left = L, .kind = .lines }, lineOf('┼'));
    try testing.expectEqual(Line{ .up = H, .right = H, .down = H, .left = H, .kind = .lines }, lineOf('╋'));
    try testing.expectEqual(Line{ .up = D, .right = D, .down = D, .left = D, .kind = .lines }, lineOf('╬'));
    try testing.expectEqual(Line{ .up = N, .right = H, .down = L, .left = N, .kind = .lines }, lineOf('┍'));
    try testing.expectEqual(Line{ .up = N, .right = D, .down = L, .left = N, .kind = .lines }, lineOf('╒'));
    try testing.expectEqual(Line{ .up = L, .right = N, .down = H, .left = N, .kind = .lines }, lineOf('╽'));
    try testing.expectEqual(Line{ .up = N, .right = L, .down = L, .left = N, .kind = .arc }, lineOf('╭'));
    try testing.expectEqual(Line{ .up = N, .right = L, .down = N, .left = L, .kind = .dash3 }, lineOf('┄'));
    try testing.expectEqual(Line{ .up = H, .right = N, .down = H, .left = N, .kind = .dash4 }, lineOf('┋'));
    try testing.expectEqual(Block{ .quadrants = 9 }, table.blocks['▚' - 0x2580]);
    try testing.expectEqual(Block{ .shade = 1 }, table.blocks['░' - 0x2580]);
    try testing.expectEqual(Block{ .rect = .{ 0, 5, 8, 8 } }, table.blocks['▃' - 0x2580]);
}

const cells = [_][3]u32{ .{ 8, 16, 1 }, .{ 9, 19, 1 }, .{ 7, 15, 1 }, .{ 10, 21, 1 }, .{ 16, 32, 2 }, .{ 18, 38, 2 }, .{ 24, 48, 3 } };

fn renderAlloc(cp: u21, w: u32, h: u32, s: u32) ![]u8 {
    const buf = try testing.allocator.alloc(u8, w * h);
    errdefer testing.allocator.free(buf);
    if (!render(cp, w, h, @intCast(s), buf)) return error.NotRendered;
    return buf;
}

test "weights follow the cell size and scale" {
    try testing.expectEqual(Metrics{ .light = 1, .heavy = 2 }, metrics(8, 16, 1));
    try testing.expectEqual(Metrics{ .light = 2, .heavy = 4 }, metrics(16, 32, 2));
    try testing.expectEqual(Metrics{ .light = 2, .heavy = 4 }, metrics(10, 20, 2));
    try testing.expectEqual(Metrics{ .light = 3, .heavy = 6 }, metrics(24, 48, 3));
    try testing.expectEqual(Metrics{ .light = 2, .heavy = 4 }, metrics(13, 26, 1));
}

test "every character in U+2500..U+259F renders something; others do not render" {
    for (cells) |c| {
        var cp: u21 = first;
        while (cp <= last) : (cp += 1) {
            const m = try renderAlloc(cp, c[0], c[1], c[2]);
            defer testing.allocator.free(m);
            var any = false;
            for (m) |v| any = any or v != 0;
            try testing.expect(any);
        }
    }
    var buf: [8 * 16]u8 = undefined;
    try testing.expect(!render('A', 8, 16, 1, &buf));
    try testing.expect(!render(0x25A0, 8, 16, 1, &buf));
    try testing.expect(!render('─', 2, 16, 1, &buf));
    try testing.expect(!render('─', 8, 16, 1, buf[0..10]));
}

test "small cells: every line renders something, whatever the size" {
    var buf: [40 * 40]u8 = undefined;
    for (3..41) |w| for (3..41) |h| for ([_]u16{ 1, 2, 3, 13 }) |scale| {
        for (first..0x2580) |cp| {
            const wide: u32 = @intCast(w);
            const high: u32 = @intCast(h);
            if (!render(@intCast(cp), wide, high, scale, &buf)) {
                try testing.expect(@min(wide, high) < 3 * metrics(wide, high, scale).light);
                continue;
            }
            try testing.expect(std.mem.indexOfNone(u8, buf[0 .. w * h], &.{0}) != null);
        }
    };
}

/// The pixels an arm of weight `wt` covers where it crosses a cell edge `len` long.
fn edgeProfile(wt: Weight, len: u32, m: Metrics, out: []u8) void {
    @memset(out[0..len], 0);
    const L = m.light;
    switch (wt) {
        .none => {},
        .light => @memset(out[(len - L) / 2 ..][0..L], 255),
        .heavy => @memset(out[(len - m.heavy) / 2 ..][0..m.heavy], 255),
        .double => {
            const s = (len - 3 * L) / 2;
            @memset(out[s..][0..L], 255);
            @memset(out[s + 2 * L ..][0..L], 255);
        },
    }
}

test "seams: every arm crosses the cell edge exactly where its neighbour's does" {
    var want: [64]u8 = undefined;
    var got: [64]u8 = undefined;
    for (cells) |c| {
        const w = c[0];
        const h = c[1];
        const mt = metrics(w, h, @intCast(c[2]));
        var cp: u21 = first;
        while (cp < 0x2580) : (cp += 1) {
            const ln = lineOf(cp);
            if (ln.kind != .lines and ln.kind != .arc) continue;
            const m = try renderAlloc(cp, w, h, c[2]);
            defer testing.allocator.free(m);
            // Left and right edge columns, top and bottom edge rows.
            edgeProfile(ln.left, h, mt, &want);
            for (0..h) |y| got[y] = m[y * w];
            try testing.expectEqualSlices(u8, want[0..h], got[0..h]);
            edgeProfile(ln.right, h, mt, &want);
            for (0..h) |y| got[y] = m[y * w + w - 1];
            try testing.expectEqualSlices(u8, want[0..h], got[0..h]);
            edgeProfile(ln.up, w, mt, &want);
            try testing.expectEqualSlices(u8, want[0..w], m[0..w]);
            edgeProfile(ln.down, w, mt, &want);
            try testing.expectEqualSlices(u8, want[0..w], m[(h - 1) * w ..][0..w]);
        }
    }
}

test "straight lines and blocks are crisp: whole pixels only" {
    for (cells) |c| {
        var cp: u21 = first;
        while (cp <= last) : (cp += 1) {
            if (cp < 0x2580 and lineOf(cp).kind != .lines and lineOf(cp).kind != .dash2 and
                lineOf(cp).kind != .dash3 and lineOf(cp).kind != .dash4) continue;
            if (cp >= 0x2591 and cp <= 0x2593) continue; // shades
            const m = try renderAlloc(cp, c[0], c[1], c[2]);
            defer testing.allocator.free(m);
            for (m) |v| try testing.expect(v == 0 or v == 255);
        }
    }
}

/// Number of 4-connected components of covered pixels, and whether each touches an edge.
fn components(m: []const u8, w: u32, h: u32) !struct { n: usize, floating: bool } {
    const seen = try testing.allocator.alloc(bool, m.len);
    defer testing.allocator.free(seen);
    @memset(seen, false);
    const stack = try testing.allocator.alloc(u32, m.len);
    defer testing.allocator.free(stack);
    var n: usize = 0;
    var floating = false;
    for (m, 0..) |v, start| {
        if (v == 0 or seen[start]) continue;
        n += 1;
        var touches = false;
        var sp: usize = 1;
        stack[0] = @intCast(start);
        seen[start] = true;
        while (sp > 0) {
            sp -= 1;
            const i = stack[sp];
            const x = i % w;
            const y = i / w;
            if (x == 0 or y == 0 or x == w - 1 or y == h - 1) touches = true;
            const nbrs = [_]?u32{
                if (x > 0) i - 1 else null,
                if (x + 1 < w) i + 1 else null,
                if (y > 0) i - w else null,
                if (y + 1 < h) i + w else null,
            };
            for (nbrs) |nb| if (nb) |j| if (m[j] != 0 and !seen[j]) {
                seen[j] = true;
                stack[sp] = j;
                sp += 1;
            };
        }
        if (!touches) floating = true;
    }
    return .{ .n = n, .floating = floating };
}

test "joins: single-weight glyphs are one piece; double strokes never float" {
    for (cells) |c| {
        var cp: u21 = first;
        while (cp < 0x2580) : (cp += 1) {
            const ln = lineOf(cp);
            if (ln.kind != .lines and ln.kind != .arc) continue;
            const m = try renderAlloc(cp, c[0], c[1], c[2]);
            defer testing.allocator.free(m);
            const comp = try components(m, c[0], c[1]);
            const has_double = ln.up == .double or ln.down == .double or ln.left == .double or ln.right == .double;
            if (has_double) {
                try testing.expect(comp.n <= 4);
                try testing.expect(!comp.floating);
            } else {
                try testing.expectEqual(@as(usize, 1), comp.n);
            }
        }
    }
}

test "a single line crossing a double one runs through the gap" {
    for (cells) |c| {
        const m = try renderAlloc('╪', c[0], c[1], c[2]);
        defer testing.allocator.free(m);
        const L = metrics(c[0], c[1], @intCast(c[2])).light;
        const x = (c[0] - L) / 2;
        for (0..c[1]) |y| try testing.expectEqual(@as(u8, 255), m[y * c[0] + x]);
    }
}

test "corners of double lines: outer and inner strokes meet (╔)" {
    const m = try renderAlloc('╔', 16, 32, 2);
    defer testing.allocator.free(m);
    // L = 2: vertical strokes at x 5..7 and 9..11, horizontal at y 13..15 and 17..19.
    try testing.expectEqual(@as(u8, 255), m[13 * 16 + 5]); // outer corner
    try testing.expectEqual(@as(u8, 255), m[17 * 16 + 9]); // inner corner
    try testing.expectEqual(@as(u8, 0), m[13 * 16 + 4]); // nothing left of the outer stroke
    try testing.expectEqual(@as(u8, 0), m[17 * 16 + 8]); // the gap stays open
    try testing.expectEqual(@as(u8, 0), m[12 * 16 + 5]); // nothing above the outer corner
}

test "blocks: halves, eighths and quadrants tile the cell; shades are uniform" {
    for (cells) |c| {
        const w = c[0];
        const h = c[1];
        const half_h = (h * 4 + 4) / 8;
        const half_w = (w * 4 + 4) / 8;
        const upper = try renderAlloc('▀', w, h, c[2]);
        defer testing.allocator.free(upper);
        const lower = try renderAlloc('▄', w, h, c[2]);
        defer testing.allocator.free(lower);
        const full = try renderAlloc('█', w, h, c[2]);
        defer testing.allocator.free(full);
        const ul = try renderAlloc('▘', w, h, c[2]);
        defer testing.allocator.free(ul);
        const three = try renderAlloc('▙', w, h, c[2]);
        defer testing.allocator.free(three);
        const left = try renderAlloc('▌', w, h, c[2]);
        defer testing.allocator.free(left);
        for (0..h) |y| for (0..w) |x| {
            const i = y * w + x;
            try testing.expectEqual(@as(u8, if (y < half_h) 255 else 0), upper[i]);
            try testing.expectEqual(255 - upper[i], lower[i]);
            try testing.expectEqual(@as(u8, 255), full[i]);
            try testing.expectEqual(@as(u8, if (x < half_w) 255 else 0), left[i]);
            try testing.expectEqual(@as(u8, if (x < half_w and y < half_h) 255 else 0), ul[i]);
            try testing.expectEqual(@as(u8, if (x < half_w or y >= half_h) 255 else 0), three[i]);
        };
        // One eighth from the bottom and seven from the top tile the cell.
        const e1 = try renderAlloc('▁', w, h, c[2]);
        defer testing.allocator.free(e1);
        const upper7 = (h * 7 + 4) / 8;
        for (0..h) |y| try testing.expectEqual(@as(u8, if (y >= upper7) 255 else 0), e1[y * w]);
        inline for (.{ .{ '░', 64 }, .{ '▒', 128 }, .{ '▓', 191 } }) |sh| {
            const m = try renderAlloc(sh[0], w, h, c[2]);
            defer testing.allocator.free(m);
            for (m) |v| try testing.expectEqual(@as(u8, sh[1]), v);
        }
    }
}

test "arcs and diagonals are anti-aliased and reach their corners" {
    const arc = try renderAlloc('╭', 16, 32, 2);
    defer testing.allocator.free(arc);
    var partial = false;
    for (arc) |v| partial = partial or (v != 0 and v != 255);
    try testing.expect(partial);
    const rise = try renderAlloc('╱', 16, 32, 2);
    defer testing.allocator.free(rise);
    try testing.expect(rise[31 * 16 + 0] > 0); // bottom left
    try testing.expect(rise[0 * 16 + 15] > 0); // top right
    try testing.expectEqual(@as(u8, 0), rise[0]); // top left clear
    const fall = try renderAlloc('╲', 16, 32, 2);
    defer testing.allocator.free(fall);
    try testing.expect(fall[0] > 0 and fall[31 * 16 + 15] > 0);
    const cross = try renderAlloc('╳', 16, 32, 2);
    defer testing.allocator.free(cross);
    for (cross, rise, fall) |x, r, f| try testing.expectEqual(@max(r, f), x);
}

test "dashes leave gaps along the line" {
    for (cells) |c| {
        inline for (.{ .{ '╌', 2 }, .{ '┄', 3 }, .{ '┈', 4 } }) |d| {
            // n dashes and n gaps need at least 2n pixels.
            if (c[0] >= 2 * d[1]) try expectDashRuns(d[0], d[1], c);
        }
    }
}

fn expectDashRuns(cp: u21, n: usize, c: [3]u32) !void {
    const m = try renderAlloc(cp, c[0], c[1], c[2]);
    defer testing.allocator.free(m);
    const L = metrics(c[0], c[1], @intCast(c[2])).light;
    const row = m[((c[1] - L) / 2) * c[0] ..][0..c[0]];
    var runs: usize = 0;
    var prev: u8 = 0;
    for (row) |v| {
        if (v != 0 and prev == 0) runs += 1;
        prev = v;
    }
    try testing.expectEqual(n, runs);
}

test "draw blends a glyph into a surface" {
    var s = try Surface.init(testing.allocator, 16, 16);
    defer s.deinit(testing.allocator);
    var scratch: [8 * 16]u8 = undefined;
    try testing.expect(draw(.simd, s, 8, 0, '█', 8, 16, 1, color.rgb(0xffffff), s.bounds(), &scratch));
    try testing.expectEqual(color.rgb(0xffffff), s.get(8, 0));
    try testing.expectEqual(@as(color.Pixel, 0), s.get(7, 0));
    try testing.expect(!draw(.simd, s, 0, 0, 'x', 8, 16, 1, color.rgb(0xffffff), s.bounds(), &scratch));
}
