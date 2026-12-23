//! Grid layout: named areas, line numbers and spans, automatic placement, and track sizes
//! from lengths, percentages, content and `fr`. Line names are not supported.

const std = @import("std");
const Allocator = std.mem.Allocator;
const box = @import("box.zig");
const flow = @import("flow.zig");
const flex = @import("flex.zig");
const props = @import("../css/props.zig");
const values = @import("../css/values.zig");
const BoxId = box.BoxId;
const none = box.none;
const Flow = flow.Flow;
const Track = props.Track;

pub const limits = struct {
    pub const max_cols = 200;
    pub const max_rows = 4000;
};

const Item = struct { id: BoxId, row: ?usize = null, col: ?usize = null, rows: usize = 1, cols: usize = 1 };

const Span = struct { at: ?usize, n: usize };

/// Turn a pair of `grid-column` lines into a start and a length. `n` is the number of
/// explicit tracks, which negative numbers count back from.
fn span(pair: [2]props.Line, areas: props.Areas, n: usize, is_col: bool) Span {
    const start = lineOf(pair[0], areas, n, is_col, false);
    const end = lineOf(pair[1], areas, n, is_col, true);
    const len: usize = if (pair[0] == .span) pair[0].span else if (pair[1] == .span) pair[1].span else 1;
    if (start) |s| {
        if (end) |e| return if (e > s) .{ .at = s, .n = e - s } else if (s > e) .{ .at = e, .n = s - e } else .{ .at = s, .n = 1 };
        return .{ .at = s, .n = len };
    }
    if (end) |e| return .{ .at = e -| len, .n = @min(len, @max(1, e)) };
    return .{ .at = null, .n = len };
}

fn lineOf(l: props.Line, areas: props.Areas, n: usize, is_col: bool, end: bool) ?usize {
    switch (l) {
        .auto, .span => return null,
        .line => |v| {
            if (v > 0) return @min(@as(usize, @intCast(v)) - 1, limits.max_cols);
            const back: usize = @intCast(-v);
            return (n + 1) -| back;
        },
        .name => |name_in| {
            // `header-start` and `header-end` are the edges of the area `header`.
            var name = name_in;
            var far = end;
            if (std.mem.endsWith(u8, name, "-start")) {
                name = name[0 .. name.len - 6];
                far = false;
            } else if (std.mem.endsWith(u8, name, "-end")) {
                name = name[0 .. name.len - 4];
                far = true;
            }
            if (areas.cols == 0) return null;
            var lo: ?usize = null;
            var hi: usize = 0;
            for (areas.cells, 0..) |c, i| if (std.mem.eql(u8, c, name)) {
                const at = if (is_col) i % areas.cols else i / areas.cols;
                lo = @min(lo orelse at, at);
                hi = @max(hi, at + 1);
            };
            return if (lo) |x| (if (far) hi else x) else null;
        },
    }
}

const Plan = struct { items: []Item, cols: usize, rows: usize, tracks: []const Track };

fn lengthOf(s: Track.Size, ctx: values.LengthContext, base: f32) ?f32 {
    return switch (s) {
        .len => |d| if (d.unit == .pct and base <= 0) null else values.dimToLength(d, ctx).resolve(base),
        .expr => |e| values.evalLength(e, ctx).resolve(base),
        else => null,
    };
}

fn context(f: *const Flow, s: *const @import("../css/style.zig").Style) values.LengthContext {
    return .{ .em = s.font_size, .vw = f.vw, .vh = f.vh };
}

/// Place every item in a cell.
fn plan(f: *Flow, id: BoxId, width: f32) Allocator.Error!Plan {
    const a = f.scratch.allocator();
    const t = f.t;
    const s = t.get(id).style;
    const gap = s.column_gap.resolve(width);
    const ctx = context(f, s);

    // Expand `auto-fill`: as many repeats as fit.
    var tracks: std.ArrayList(Track) = .empty;
    var fixed: f32 = 0;
    var unit: f32 = 0;
    var repeats: usize = 0;
    for (s.grid_columns) |x| {
        const w = lengthOf(x.min, ctx, width) orelse lengthOf(x.max, ctx, width) orelse 0;
        if (x.repeat_auto) {
            unit += w + gap;
            repeats += 1;
        } else fixed += w + gap;
    }
    const count: usize = if (repeats == 0) 1 else if (unit <= 0 or width <= 0) 1 else @intFromFloat(std.math.clamp(@floor((width + gap - fixed + 0.01) / unit), 1, limits.max_cols));
    var i: usize = 0;
    while (i < s.grid_columns.len) {
        if (!s.grid_columns[i].repeat_auto) {
            try tracks.append(a, s.grid_columns[i]);
            i += 1;
            continue;
        }
        var j = i;
        while (j < s.grid_columns.len and s.grid_columns[j].repeat_auto) j += 1;
        for (0..count) |_| for (s.grid_columns[i..j]) |x| {
            if (tracks.items.len < limits.max_cols) try tracks.append(a, x);
        };
        i = j;
    }

    const explicit_cols = @max(1, @max(tracks.items.len, s.grid_areas.cols));
    const area_rows = if (s.grid_areas.cols > 0) s.grid_areas.cells.len / s.grid_areas.cols else 0;
    const explicit_rows = @max(1, @max(s.grid_rows.len, area_rows));
    var items: std.ArrayList(Item) = .empty;
    var cols = explicit_cols;
    var c = t.get(id).first;
    while (c != none) : (c = t.get(c).next) {
        const b = t.get(c);
        if (b.isAbsolute()) continue;
        var item: Item = .{ .id = c };
        if (!b.anonymous) {
            const x = span(b.style.grid_column, s.grid_areas, explicit_cols, true);
            const y = span(b.style.grid_row, s.grid_areas, explicit_rows, false);
            item.col = x.at;
            item.cols = std.math.clamp(x.n, 1, limits.max_cols);
            item.row = if (y.at) |v| @min(v, limits.max_rows) else null;
            item.rows = std.math.clamp(y.n, 1, limits.max_cols);
            if (item.col) |v| cols = @max(cols, @min(limits.max_cols, v + item.cols)) else cols = @max(cols, item.cols);
        }
        try items.append(a, item);
    }
    std.mem.sort(Item, items.items, f, struct {
        fn less(fl: *Flow, x: Item, y: Item) bool {
            const p = fl.t.get(x.id);
            const q = fl.t.get(y.id);
            return (if (p.anonymous) 0 else p.style.order) < (if (q.anonymous) 0 else q.style.order);
        }
    }.less);

    // Occupied cells, row by row.
    var used: std.ArrayList(bool) = .empty;
    const Used = struct {
        fn grow(list: *std.ArrayList(bool), al: Allocator, rows: usize, n: usize) Allocator.Error!void {
            while (list.items.len < rows * n) try list.append(al, false);
        }
        fn fits(list: *const std.ArrayList(bool), n: usize, r: usize, col: usize, h: usize, w: usize) bool {
            for (r..r + h) |y| for (col..col + w) |x| {
                if (y * n + x < list.items.len and list.items[y * n + x]) return false;
            };
            return true;
        }
        fn mark(list: *std.ArrayList(bool), al: Allocator, n: usize, r: usize, col: usize, h: usize, w: usize) Allocator.Error!void {
            try grow(list, al, r + h, n);
            for (r..r + h) |y| for (col..@min(n, col + w)) |x| {
                list.items[y * n + x] = true;
            };
        }
    };
    var rows: usize = 0;
    for (items.items) |*x| if (x.row != null and x.col != null) {
        x.col = @min(x.col.?, cols - 1);
        x.cols = @min(x.cols, cols - x.col.?);
        try Used.mark(&used, a, cols, x.row.?, x.col.?, x.rows, x.cols);
    };
    var cr: usize = 0;
    var cc: usize = 0;
    for (items.items) |*x| {
        if (f.over()) break;
        if (x.row != null and x.col != null) continue;
        x.cols = @min(x.cols, cols);
        if (s.grid_column_flow and x.row == null and x.col == null and s.grid_rows.len == 0) {
            // A column flow without rows is one long row.
            x.row = 0;
        }
        var r = x.row orelse cr;
        var col = x.col orelse if (x.row != null) 0 else cc;
        while (true) {
            f.work += x.cols * x.rows;
            if (r >= limits.max_rows) break;
            if (col + x.cols <= cols and Used.fits(&used, cols, r, col, x.rows, x.cols)) break;
            if (x.col != null) {
                r += 1;
            } else if (x.row != null) {
                col += 1;
                if (col + x.cols > cols) {
                    if (cols >= limits.max_cols) break;
                    // The row is full: it grows an implicit column.
                    const wider = cols + 1;
                    const old = try a.dupe(bool, used.items);
                    used.clearRetainingCapacity();
                    for (0..old.len / cols) |q| {
                        try used.appendSlice(a, old[q * cols ..][0..cols]);
                        try used.append(a, false);
                    }
                    cols = wider;
                }
            } else {
                col += 1;
                if (col + x.cols > cols) {
                    col = 0;
                    r += 1;
                }
            }
        }
        x.row = r;
        x.col = @min(col, cols - 1);
        if (r < limits.max_rows) try Used.mark(&used, a, cols, r, x.col.?, x.rows, x.cols);
        if (x.row != null and !s.grid_column_flow) {
            cr = r;
            cc = col;
        }
    }
    for (items.items) |x| rows = @max(rows, (x.row orelse 0) + x.rows);
    return .{ .items = items.items, .cols = cols, .rows = @max(rows, if (s.grid_rows.len > 0 or area_rows > 0) explicit_rows else 0), .tracks = tracks.items };
}

const Size = struct { base: f32 = 0, limit: f32 = 0, fr: f32 = 0, auto: bool = false };

/// The least an item asks of a column that sizes itself: its content's least width, unless a
/// width or `min-width` of its own says otherwise, or it clips what does not fit.
fn least(f: *Flow, id: BoxId, content: f32) Allocator.Error!f32 {
    const b = f.t.get(id);
    const s = b.style;
    if (b.anonymous or s.width.kind == .len and !s.width.hasPct()) return content;
    if (s.min_width.kind == .len and !s.min_width.hasPct()) return @min(content, (try f.widthOf(id, s.min_width, 0)).? + @max(0, b.margin[1] + b.margin[3]));
    return if (s.clips()) 0 else content;
}

/// Column widths for a container `width` wide; `null` gives the content widths.
fn columnSizes(f: *Flow, id: BoxId, p: *const Plan, width: ?f32) Allocator.Error![]Size {
    const a = f.scratch.allocator();
    const s = f.t.get(id).style;
    const ctx = context(f, s);
    const base = width orelse 0;
    const sizes = try a.alloc(Size, p.cols);
    for (sizes, 0..) |*z, i| {
        z.* = .{};
        const tr: Track = if (i < p.tracks.len) p.tracks[i] else if (s.grid_auto_columns.len > 0) s.grid_auto_columns[(i - p.tracks.len) % s.grid_auto_columns.len] else .{ .min = .auto, .max = .auto };
        const lo = lengthOf(tr.min, ctx, base);
        const hi = lengthOf(tr.max, ctx, base);
        z.auto = tr.max == .auto;
        if (tr.max == .fr) z.fr = tr.max.fr;
        if (lo) |v| z.base = v;
        z.limit = @max(z.base, hi orelse 0);
        if (lo != null and hi != null) continue;
        for (p.items) |x| {
            if (x.cols != 1 or x.col.? != i) continue;
            const w = try f.outerIntrinsic(x.id);
            const min = if (width != null and tr.min == .auto) try least(f, x.id, w[0]) else if (f.t.get(x.id).style.clips()) 0 else w[0];
            if (lo == null) z.base = @max(z.base, if (tr.min == .max_content) w[1] else min);
            if (hi == null and tr.max != .fr) z.limit = @max(z.limit, if (tr.max == .min_content) w[0] else w[1]);
            if (width == null and tr.max == .fr) z.limit = @max(z.limit, w[1]);
        }
        z.limit = @max(z.limit, z.base);
    }
    // Items across several columns widen the ones without a fixed size.
    for (p.items) |x| {
        if (x.cols < 2) continue;
        f.work += x.cols;
        const w = try f.outerIntrinsic(x.id);
        const min = if (width != null) try least(f, x.id, w[0]) else w[0];
        const part = sizes[x.col.?..][0..x.cols];
        var have: f32 = s.column_gap.resolve(base) * @as(f32, @floatFromInt(x.cols - 1));
        var have_max = have;
        var open: f32 = 0;
        var has_fr = false;
        for (part) |z| {
            have += z.base;
            have_max += z.limit;
            if (z.auto) open += 1;
            if (z.fr > 0) has_fr = true;
        }
        if (open == 0 or has_fr) continue;
        for (part) |*z| if (z.auto) {
            z.base += @max(0, min - have) / open;
            z.limit = @max(z.base, z.limit + @max(0, w[1] - have_max) / open);
        };
    }
    return sizes;
}

pub fn intrinsic(f: *Flow, id: BoxId) Allocator.Error![2]f32 {
    const p = try plan(f, id, 0);
    const sizes = try columnSizes(f, id, &p, null);
    const gaps = f.t.get(id).style.column_gap.resolve(0) * @as(f32, @floatFromInt(p.cols - 1));
    var out: [2]f32 = .{ gaps, gaps };
    for (sizes) |z| {
        out[0] += z.base;
        out[1] += z.limit;
    }
    return out;
}

fn expand(sizes: []Size, room: f32, stretch: bool) void {
    var free = room;
    var fr: f32 = 0;
    for (sizes) |z| {
        free -= z.base;
        fr += z.fr;
    }
    // Grow towards the limits, evenly.
    var round: usize = 0;
    while (free > 0.01 and round < 32) : (round += 1) {
        var open: f32 = 0;
        for (sizes) |z| if (z.fr == 0 and z.base < z.limit - 0.001) {
            open += 1;
        };
        if (open == 0) break;
        const each = free / open;
        for (sizes) |*z| if (z.fr == 0 and z.base < z.limit - 0.001) {
            const add = @min(each, z.limit - z.base);
            z.base += add;
            free -= add;
        };
    }
    if (fr > 0) {
        // Flexible tracks share what the rest leave; one whose content needs more than its
        // share keeps its content's width.
        var left = room;
        for (sizes) |z| if (z.fr == 0) {
            left -= z.base;
        };
        var sum = fr;
        var unit: f32 = 0;
        round = 0;
        while (round <= sizes.len) : (round += 1) {
            unit = @max(0, left) / @max(sum, 1);
            var changed = false;
            for (sizes) |*z| if (z.fr > 0 and z.base > unit * z.fr + 0.001) {
                left -= z.base;
                sum -= z.fr;
                z.fr = -z.fr;
                changed = true;
            };
            if (!changed or sum <= 0) break;
        }
        for (sizes) |*z| if (z.fr > 0) {
            z.base = unit * z.fr;
        };
    } else if (stretch and free > 0.01) {
        var autos: f32 = 0;
        for (sizes) |z| if (z.auto) {
            autos += 1;
        };
        if (autos > 0) for (sizes) |*z| if (z.auto) {
            z.base += free / autos;
        };
    }
}

pub fn layout(f: *Flow, id: BoxId, left: f32, top: f32, width: f32, height: ?f32) Allocator.Error!f32 {
    const t = f.t;
    const a = f.scratch.allocator();
    const s = t.get(id).style;
    var c = t.get(id).first;
    while (c != none) : (c = t.get(c).next) if (t.get(c).isAbsolute()) {
        t.get(c).static_x = left;
        t.get(c).static_y = top;
        try f.absolutes.append(t.arena, c);
    };
    const p = try plan(f, id, width);
    if (p.items.len == 0 and p.rows == 0) return 0;
    const gap_x = s.column_gap.resolve(width);
    const gap_y = s.row_gap.resolve(height orelse 0);
    const sizes = try columnSizes(f, id, &p, width);
    const room = width - gap_x * @as(f32, @floatFromInt(p.cols - 1));
    expand(sizes, room, s.justify_content == .normal or s.justify_content == .stretch);
    var used: f32 = 0;
    for (sizes) |z| used += z.base;
    const dx = flex.distribute(s.justify_content, room - used, p.cols);
    const xs = try a.alloc(f32, p.cols + 1);
    var x = dx[0];
    for (sizes, 0..) |z, i| {
        xs[i] = x;
        x += z.base + gap_x + dx[1];
    }
    xs[p.cols] = x;

    const ctx = context(f, s);
    const rows = try a.alloc(Size, p.rows);
    for (rows, 0..) |*z, i| {
        z.* = .{};
        const tr: Track = if (i < s.grid_rows.len) s.grid_rows[i] else if (s.grid_auto_rows.len > 0) s.grid_auto_rows[(i - s.grid_rows.len) % s.grid_auto_rows.len] else .{ .min = .auto, .max = .auto };
        z.base = lengthOf(tr.min, ctx, height orelse 0) orelse 0;
        z.auto = lengthOf(tr.max, ctx, height orelse 0) == null;
        if (tr.max == .fr) z.fr = tr.max.fr;
    }

    for (p.items) |i| {
        if (f.over()) break;
        f.edges(i.id, width);
        const b = t.get(i.id);
        const area = xs[i.col.? + i.cols - 1] + sizes[i.col.? + i.cols - 1].base - xs[i.col.?];
        const how = flex.alignOf(if (b.anonymous) .auto else b.style.justify_self, s.justify_items);
        const w = if (how == .stretch and b.kind != .replaced) try f.blockWidth(i.id, area, area) else try f.shrinkWidth(i.id, area);
        _ = try f.place(i.id, w, null, null, null, 0, 0);
        const n = t.get(i.id);
        const free = area - w - n.margin[1] - n.margin[3];
        const la = !n.anonymous and n.style.margin[3].isAuto();
        const ra = !n.anonymous and n.style.margin[1].isAuto();
        n.x = left + xs[i.col.?] + n.margin[3] + if (la and ra) @max(0, free / 2) else if (la) @max(0, free) else switch (how) {
            .center => free / 2,
            .end => free,
            else => 0,
        };
        if (i.rows == 1 and rows[i.row.?].auto) rows[i.row.?].base = @max(rows[i.row.?].base, n.h + n.margin[0] + n.margin[2]);
    }
    for (p.items) |i| if (i.rows > 1) {
        const n = t.get(i.id);
        const part = rows[i.row.?..][0..i.rows];
        var have = gap_y * @as(f32, @floatFromInt(i.rows - 1));
        var last: ?*Size = null;
        for (part) |*z| {
            have += z.base;
            // The room goes to the last row that may grow, a flexible one if there is one.
            if (z.auto and (last == null or z.fr > 0 or last.?.fr == 0)) last = z;
        }
        const need = n.h + n.margin[0] + n.margin[2] - have;
        if (need > 0) if (last) |z| {
            z.base += need;
        };
    };
    if (height) |h| {
        for (rows) |*z| z.limit = z.base;
        expand(rows, h - gap_y * @as(f32, @floatFromInt(p.rows -| 1)), s.align_content == .normal or s.align_content == .stretch);
    }
    const ys = try a.alloc(f32, p.rows + 1);
    var y: f32 = 0;
    for (rows, 0..) |z, i| {
        ys[i] = y;
        y += z.base + gap_y;
    }
    ys[p.rows] = y;
    for (p.items) |i| {
        const n = t.get(i.id);
        const area = ys[i.row.? + i.rows - 1] + rows[i.row.? + i.rows - 1].base - ys[i.row.?];
        n.y = top + ys[i.row.?] + n.margin[0];
        const free = area - n.h - n.margin[0] - n.margin[2];
        if (free <= 0) continue;
        switch (flex.alignOf(if (n.anonymous) .auto else n.style.align_self, s.align_items)) {
            .center => n.y += free / 2,
            .end => n.y += free,
            .stretch => if (n.kind != .replaced and (n.anonymous or n.style.height.isAuto())) flex.stretchTo(f, i.id, f.clampHeight(i.id, n.h + free, null)),
            else => {},
        }
    }
    if (p.items.len > 0) {
        const n = t.get(id);
        const first = t.get(p.items[0].id);
        n.first_baseline = first.y + if (first.first_baseline >= 0) first.first_baseline else first.h;
        n.last_baseline = n.first_baseline;
    }
    return @max(0, y - gap_y);
}
