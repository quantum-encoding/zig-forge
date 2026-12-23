//! Table layout: the cell grid with its spans, column widths from content and from the
//! widths pages ask for, row heights, and captions.
//!
//! Collapsed borders are drawn by letting neighbouring cells overlap by one border, which
//! looks the same wherever the borders of a table are alike.

const std = @import("std");
const Allocator = std.mem.Allocator;
const box = @import("box.zig");
const flow = @import("flow.zig");
const BoxId = box.BoxId;
const none = box.none;
const Flow = flow.Flow;

pub const limits = struct {
    pub const max_cols = 1000;
};

const Cell = struct { id: BoxId, row: usize, col: usize, cols: usize, rows: usize };
const Row = struct { id: BoxId, group: BoxId };

const Column = struct {
    min: f32 = 0,
    max: f32 = 0,
    fixed: ?f32 = null,
    pct: f32 = 0,
    w: f32 = 0,

    fn target(c: Column, total: f32) f32 {
        if (c.pct > 0) return @max(c.min, c.pct * total);
        return @max(c.min, c.fixed orelse c.max);
    }
};

const Grid = struct {
    rows: []Row,
    cells: []Cell,
    cols: []Column,
    /// Space between columns and rows; negative where borders overlap.
    sx: f32,
    sy: f32,
    /// The same at the table's edges.
    ex: f32,
    ey: f32,

    fn spacing(g: *const Grid) f32 {
        return if (g.cols.len == 0) 0 else 2 * g.ex + g.sx * @as(f32, @floatFromInt(g.cols.len - 1));
    }
};

fn build(f: *Flow, id: BoxId) Allocator.Error!Grid {
    const a = f.scratch.allocator();
    const t = f.t;
    var rows: std.ArrayList(Row) = .empty;
    // Header groups come first and footers last, wherever they are written.
    for ([_]u2{ 0, 1, 2 }) |pass| {
        var g = t.get(id).first;
        while (g != none) : (g = t.get(g).next) {
            const b = t.get(g);
            if (b.kind != .row_group) continue;
            const want: u2 = switch (b.style.display) {
                .table_header_group => 0,
                .table_footer_group => 2,
                else => 1,
            };
            if (want != pass) continue;
            var r = b.first;
            while (r != none) : (r = t.get(r).next) if (t.get(r).kind == .row) try rows.append(a, .{ .id = r, .group = g });
        }
    }

    var cells: std.ArrayList(Cell) = .empty;
    // For each column, the first row it is free again below a spanning cell.
    var free_at: std.ArrayList(usize) = .empty;
    for (rows.items, 0..) |r, y| {
        var x: usize = 0;
        var c = t.get(r.id).first;
        while (c != none) : (c = t.get(c).next) {
            const b = t.get(c);
            if (b.kind != .cell or b.isAbsolute()) continue;
            while (x < free_at.items.len and free_at.items[x] > y) x += 1;
            if (x >= limits.max_cols) break;
            const cols = @min(b.colspan, limits.max_cols - x);
            const spans = @min(b.rowspan, rows.items.len - y);
            while (free_at.items.len < x + cols) try free_at.append(a, 0);
            for (free_at.items[x..][0..cols]) |*v| v.* = @max(v.*, y + spans);
            try cells.append(a, .{ .id = c, .row = y, .col = x, .cols = cols, .rows = spans });
            f.work += cols + 1;
            x += cols;
        }
    }

    const cols = try a.alloc(Column, free_at.items.len);
    @memset(cols, .{});
    var g: Grid = .{ .rows = rows.items, .cells = cells.items, .cols = cols, .sx = 0, .sy = 0, .ex = 0, .ey = 0 };
    const s = t.get(id).style;
    for (cells.items) |c| f.edges(c.id, 0);
    if (s.collapse) {
        var bx: f32 = 0;
        var by: f32 = 0;
        for (cells.items) |c| {
            const b = t.get(c.id);
            bx = @max(bx, @min(b.border[1], b.border[3]));
            by = @max(by, @min(b.border[0], b.border[2]));
        }
        const e = t.get(id).border;
        g.sx = -bx;
        g.sy = -by;
        g.ex = -@min(bx, @min(e[1], e[3]));
        g.ey = -@min(by, @min(e[0], e[2]));
    } else {
        g.sx = s.spacing_x;
        g.sy = s.spacing_y;
        g.ex = g.sx;
        g.ey = g.sy;
    }
    try measure(f, id, &g);
    return g;
}

/// Content widths of the columns.
fn measure(f: *Flow, id: BoxId, g: *Grid) Allocator.Error!void {
    const t = f.t;
    var c = t.get(id).first;
    var at: usize = 0;
    while (c != none) : (c = t.get(c).next) if (t.get(c).kind == .column) {
        const w = t.get(c).style.width;
        for (0..t.get(c).colspan) |_| {
            if (at >= g.cols.len) break;
            if (w.kind == .len) {
                if (w.hasPct()) g.cols[at].pct = @max(g.cols[at].pct, @min(1, w.pct)) else if (w.px > 0) g.cols[at].fixed = w.resolve(0);
            }
            at += 1;
        }
    };
    var spans = false;
    for (g.cells) |x| {
        if (f.over()) return;
        if (x.cols > 1) {
            spans = true;
            continue;
        }
        const col = &g.cols[x.col];
        const w = try f.outerIntrinsic(x.id);
        col.min = @max(col.min, (try f.intrinsic(x.id))[0]);
        col.max = @max(col.max, w[1]);
        const sw = t.get(x.id).style.width;
        if (sw.kind == .len) {
            if (sw.hasPct()) col.pct = @max(col.pct, @min(1, sw.pct)) else if (sw.px > 0) col.fixed = @max(col.fixed orelse 0, w[1]);
        }
    }
    if (!spans) return;
    for (g.cells) |x| {
        if (x.cols <= 1) continue;
        if (f.over()) return;
        f.work += x.cols;
        const w = try f.outerIntrinsic(x.id);
        const cols = g.cols[x.col..][0..x.cols];
        const inner = g.sx * @as(f32, @floatFromInt(x.cols - 1));
        var min: f32 = inner;
        var max: f32 = inner;
        for (cols) |k| {
            min += k.min;
            max += @max(k.max, k.fixed orelse 0);
        }
        const n: f32 = @floatFromInt(x.cols);
        // A spanning cell widens its columns in proportion to what they hold already.
        const base = max - inner;
        for (cols) |*k| {
            const share = if (base > 0) @max(k.max, k.fixed orelse 0) / base else 1 / n;
            if (w[0] > min) k.min += (w[0] - min) * share;
            if (w[1] > max) k.max += (w[1] - max) * share;
            k.max = @max(k.max, k.min);
        }
    }
}

pub fn intrinsic(f: *Flow, id: BoxId) Allocator.Error![2]f32 {
    f.edges(id, 0);
    const g = try build(f, id);
    var min: f32 = 0;
    var max: f32 = 0;
    var pct: f32 = 0;
    var rest: f32 = 0;
    var wide: f32 = 0;
    for (g.cols) |c| {
        min += c.min;
        const m = @max(c.min, c.fixed orelse c.max);
        max += m;
        if (c.pct > 0) {
            pct += c.pct;
            wide = @max(wide, m / c.pct);
        } else rest += m;
    }
    // Percentage columns want a table wide enough that their share holds their content.
    if (pct > 0 and rest > 0) wide = @max(wide, if (pct < 0.999) rest / (1 - pct) else 1e6);
    max = @max(max, wide);
    const extra = g.spacing() + f.frameX(id);
    var out: [2]f32 = .{ min + extra, @max(min, max) + extra };
    var c = f.t.get(id).first;
    while (c != none) : (c = f.t.get(c).next) if (f.t.get(c).kind == .caption) {
        const w = (try f.outerIntrinsic(c))[0];
        out = .{ @max(out[0], w), @max(out[1], w) };
    };
    return out;
}

fn widths(g: *Grid, total: f32, fixed_layout: bool) void {
    const room = total - g.spacing();
    if (fixed_layout) {
        // Widths of the columns and of the first row's cells; the others share what is left.
        var used: f32 = 0;
        var autos: f32 = 0;
        for (g.cols) |*c| {
            if (c.pct > 0) c.w = c.pct * room else if (c.fixed) |v| c.w = v else {
                autos += 1;
                continue;
            }
            used += c.w;
        }
        for (g.cols) |*c| {
            if (c.pct == 0 and c.fixed == null) c.w = @max(0, room - used) / autos else if (autos == 0 and used > 0) c.w *= room / used;
        }
        return;
    }
    var left = room;
    for (g.cols) |*c| {
        c.w = c.min;
        left -= c.min;
    }
    if (left <= 0) return;
    // Raise the columns to what they want, those with percentages first, then those with a
    // width, then the rest.
    for (0..3) |phase| {
        var need: f32 = 0;
        for (g.cols) |c| if (phaseOf(c) == phase) {
            need += @max(0, c.target(room) - c.w);
        };
        if (need <= 0) continue;
        const k = @min(1, left / need);
        for (g.cols) |*c| if (phaseOf(c.*) == phase) {
            c.w += @max(0, c.target(room) - c.w) * k;
        };
        left -= need * k;
        if (left <= 0.001) return;
    }
    // More room than anyone asked for goes to columns without a width, if there are any.
    var phase: usize = 3;
    while (phase > 0) {
        phase -= 1;
        var sum: f32 = 0;
        var n: f32 = 0;
        for (g.cols) |c| if (phaseOf(c) == phase) {
            sum += c.max;
            n += 1;
        };
        if (n == 0) continue;
        for (g.cols) |*c| if (phaseOf(c.*) == phase) {
            c.w += left * if (sum > 0) c.max / sum else 1 / n;
        };
        return;
    }
}

fn phaseOf(c: Column) usize {
    return if (c.pct > 0) 0 else if (c.fixed != null) 1 else 2;
}

/// Lay out the table's rows and captions in a content box `width` wide. Returns the content
/// height, captions included.
pub fn layout(f: *Flow, id: BoxId, width: f32, height: ?f32) Allocator.Error!f32 {
    const t = f.t;
    const a = f.scratch.allocator();
    var g = try build(f, id);
    {
        const s = t.get(id).style;
        widths(&g, width, s.table_fixed and !s.width.isAuto());
    }

    var above: f32 = 0;
    var below: f32 = 0;
    const outer = width + f.frameX(id);
    var c = t.get(id).first;
    while (c != none) : (c = t.get(c).next) {
        const b = t.get(c);
        if (b.isAbsolute()) {
            try f.absolutes.append(t.arena, c);
            continue;
        }
        if (b.kind != .caption) continue;
        f.edges(c, outer);
        _ = try f.place(c, @max(0, outer - b.margin[1] - b.margin[3]), null, null, null, 0, 0);
        const n = t.get(c);
        n.x = n.margin[3];
        const h = n.h + n.margin[0] + n.margin[2];
        if (n.style.caption_bottom) {
            n.y = below + n.margin[0];
            below += h;
        } else {
            n.y = above + n.margin[0];
            above += h;
        }
    }

    // Column edges.
    const xs = try a.alloc(f32, g.cols.len + 1);
    var x = g.ex;
    for (g.cols, 0..) |col, i| {
        xs[i] = x;
        x += col.w + g.sx;
    }
    xs[g.cols.len] = x;

    const heights = try a.alloc(f32, g.rows.len);
    const baselines = try a.alloc(f32, g.rows.len);
    @memset(baselines, 0);
    for (g.rows, heights) |r, *h| h.* = f.heightOf(r.id, t.get(r.id).style.height, null) orelse 0;
    for (g.cells) |x_| {
        if (f.over()) break;
        const w = xs[x_.col + x_.cols] - g.sx - xs[x_.col];
        f.edges(x_.id, w);
        _ = try f.place(x_.id, w, null, null, null, 0, 0);
        const b = t.get(x_.id);
        if (x_.rows == 1) heights[x_.row] = @max(heights[x_.row], b.h);
        if (b.style.vertical_align == .baseline and b.first_baseline >= 0) baselines[x_.row] = @max(baselines[x_.row], b.first_baseline);
    }
    for (g.cells) |x_| {
        const b = t.get(x_.id);
        if (b.style.vertical_align == .baseline and b.first_baseline >= 0 and x_.rows == 1)
            heights[x_.row] = @max(heights[x_.row], b.h + baselines[x_.row] - b.first_baseline);
    }
    for (g.cells) |x_| if (x_.rows > 1) {
        var sum: f32 = g.sy * @as(f32, @floatFromInt(x_.rows - 1));
        for (heights[x_.row..][0..x_.rows]) |h| sum += h;
        const h = t.get(x_.id).h;
        if (h > sum) heights[x_.row + x_.rows - 1] += h - sum;
    };

    var total: f32 = if (g.rows.len == 0) 0 else 2 * g.ey + g.sy * @as(f32, @floatFromInt(g.rows.len - 1));
    var sum: f32 = 0;
    for (heights) |h| sum += h;
    if (height) |want| if (g.rows.len > 0 and want > total + sum) {
        const extra = want - total - sum;
        for (heights) |*h| h.* += extra * if (sum > 0) h.* / sum else 1 / @as(f32, @floatFromInt(g.rows.len));
        sum += extra;
    };
    total += sum;

    const ys = try a.alloc(f32, g.rows.len + 1);
    var y = g.ey;
    for (heights, 0..) |h, i| {
        ys[i] = y;
        y += h + g.sy;
    }
    ys[g.rows.len] = y;

    // Groups and rows are placed around the cells they hold.
    const me = t.get(id);
    const left = me.border[3] + me.padding[3];
    const top = me.border[0] + me.padding[0] + above;
    const inner_w = xs[g.cols.len] - g.sx - xs[0];
    var i: usize = 0;
    while (i < g.rows.len) {
        const group = g.rows[i].group;
        var j = i;
        while (j < g.rows.len and g.rows[j].group == group) j += 1;
        const gb = t.get(group);
        gb.x = left + g.ex;
        gb.y = top + ys[i];
        gb.w = inner_w;
        gb.h = ys[j - 1] + heights[j - 1] - ys[i];
        gb.laid_out = true;
        for (i..j) |k| {
            const r = t.get(g.rows[k].id);
            r.x = 0;
            r.y = ys[k] - ys[i];
            r.w = inner_w;
            r.h = heights[k];
            r.laid_out = true;
        }
        i = j;
    }
    for (g.cells) |x_| {
        const b = t.get(x_.id);
        const h = ys[x_.row + x_.rows - 1] + heights[x_.row + x_.rows - 1] - ys[x_.row];
        const spare = h - b.h;
        b.x = xs[x_.col] - g.ex;
        b.y = 0;
        b.h = h;
        const dy = switch (b.style.vertical_align) {
            .middle => spare / 2,
            .bottom => spare,
            .baseline => if (b.first_baseline >= 0) baselines[x_.row] - b.first_baseline else 0,
            else => 0,
        };
        f.shiftContent(x_.id, std.math.clamp(dy, 0, @max(0, spare)));
    }
    if (g.rows.len > 0) {
        const n = t.get(id);
        n.first_baseline = top + ys[0] + if (baselines[0] > 0) baselines[0] else heights[0];
        n.last_baseline = n.first_baseline;
    }
    const n = t.get(id);
    n.caption_top = above;
    n.caption_bottom = below;
    if (below > 0) {
        c = n.first;
        while (c != none) : (c = t.get(c).next) {
            const b = t.get(c);
            if (b.kind == .caption and b.style.caption_bottom) b.y += above + total + f.frameY(id);
        }
    }
    return total + above + below;
}
