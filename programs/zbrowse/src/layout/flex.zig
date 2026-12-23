//! Flexible boxes. Items are laid out once, at the width flexing gives them; stretching and
//! growing downwards afterwards only moves and enlarges what is already laid out.

const std = @import("std");
const Allocator = std.mem.Allocator;
const box = @import("box.zig");
const flow = @import("flow.zig");
const props = @import("../css/props.zig");
const dom = @import("../html/dom.zig");
const Kw = props.Kw;
const BoxId = box.BoxId;
const none = box.none;
const Flow = flow.Flow;

const Item = struct {
    id: BoxId,
    order: i32,
    /// Flex base size and the limits on it, as border-box widths.
    base: f32 = 0,
    min: f32 = 0,
    max: f32 = std.math.inf(f32),
    size: f32 = 0,
    margins: f32 = 0,
    frozen: bool = false,

    fn less(_: void, a: Item, b: Item) bool {
        return a.order < b.order;
    }
};

fn isRow(d: Kw) bool {
    return d == .row or d == .row_reverse;
}

fn reversed(d: Kw) bool {
    return d == .row_reverse or d == .column_reverse;
}

pub fn alignOf(item: Kw, container: Kw) Kw {
    const v = if (item == .auto) container else item;
    return switch (v) {
        .normal, .stretch => .stretch,
        .flex_start, .self_start, .start, .left, .top => .start,
        .flex_end, .self_end, .end, .right, .bottom => .end,
        .center => .center,
        .baseline => .baseline,
        else => .stretch,
    };
}

/// Items in `order`; absolute children are set aside with their static position.
fn collect(f: *Flow, id: BoxId, left: f32, top: f32, record: bool) Allocator.Error![]Item {
    var out: std.ArrayList(Item) = .empty;
    var c = f.t.get(id).first;
    var sorted = true;
    while (c != none) : (c = f.t.get(c).next) {
        const b = f.t.get(c);
        if (b.isAbsolute()) {
            if (!record) continue;
            b.static_x = left;
            b.static_y = top;
            try f.absolutes.append(f.t.arena, c);
            continue;
        }
        const order = if (b.anonymous) 0 else b.style.order;
        if (out.items.len > 0 and order < out.items[out.items.len - 1].order) sorted = false;
        try out.append(f.scratch.allocator(), .{ .id = c, .order = order });
    }
    if (!sorted) std.mem.sort(Item, out.items, {}, Item.less);
    return out.items;
}

pub fn intrinsic(f: *Flow, id: BoxId) Allocator.Error![2]f32 {
    const s = f.t.get(id).style;
    const items = try collect(f, id, 0, 0, false);
    var out: [2]f32 = .{ 0, 0 };
    for (items) |i| {
        var w = try f.outerIntrinsic(i.id);
        const b = f.t.get(i.id);
        if (isRow(s.flex_direction)) {
            // A basis stands in for the width.
            if (!b.anonymous and b.style.flex_basis.kind == .len and !b.style.flex_basis.hasPct() and b.style.flex_basis.px > 0)
                w[1] = @max(w[0], b.style.flex_basis.px + b.margin[1] + b.margin[3]);
            out[1] += w[1];
            out[0] = if (s.flex_wrap == .nowrap) out[0] + w[0] else @max(out[0], w[0]);
        } else {
            out[0] = @max(out[0], w[0]);
            out[1] = @max(out[1], w[1]);
        }
    }
    if (isRow(s.flex_direction) and items.len > 1) {
        const gaps = s.column_gap.resolve(0) * @as(f32, @floatFromInt(items.len - 1));
        out[1] += gaps;
        if (s.flex_wrap == .nowrap) out[0] += gaps;
    }
    return .{ out[0], @max(out[0], out[1]) };
}

/// Offsets for `justify-content` and `align-content`: the start, and the extra between items.
pub fn distribute(how: Kw, free: f32, n: usize) [2]f32 {
    const count: f32 = @floatFromInt(n);
    if (free <= 0) return switch (how) {
        .center => .{ free / 2, 0 },
        .end, .flex_end, .right => .{ free, 0 },
        else => .{ 0, 0 },
    };
    return switch (how) {
        .center => .{ free / 2, 0 },
        .end, .flex_end, .right => .{ free, 0 },
        .space_between => if (n > 1) .{ 0, free / (count - 1) } else .{ 0, 0 },
        .space_around => .{ free / count / 2, free / count },
        .space_evenly => .{ free / (count + 1), free / (count + 1) },
        else => .{ 0, 0 },
    };
}

pub fn layout(f: *Flow, id: BoxId, left: f32, top: f32, width: f32, height: ?f32) Allocator.Error!f32 {
    const items = try collect(f, id, left, top, true);
    if (items.len == 0) return 0;
    if (reversed(f.t.get(id).style.flex_direction)) std.mem.reverse(Item, items);
    return if (isRow(f.t.get(id).style.flex_direction))
        rows(f, id, items, left, top, width, height)
    else
        columns(f, id, items, left, top, width, height);
}

fn rows(f: *Flow, id: BoxId, items: []Item, left: f32, top: f32, width: f32, height: ?f32) Allocator.Error!f32 {
    const t = f.t;
    const s = t.get(id).style;
    const gap = s.column_gap.resolve(width);
    const row_gap = s.row_gap.resolve(height orelse 0);
    for (items) |*i| {
        f.edges(i.id, width);
        const b = t.get(i.id);
        const st = b.style;
        const content = try f.intrinsic(i.id);
        i.margins = b.margin[1] + b.margin[3];
        const frame = f.frameX(i.id);
        const own: ?f32 = if (b.anonymous or st.width.kind != .len) null else if (st.border_box) @max(frame, st.width.resolve(width)) else st.width.resolve(width) + frame;
        i.base = if (!b.anonymous and st.flex_basis.kind == .len)
            (if (st.border_box) @max(frame, st.flex_basis.resolve(width)) else st.flex_basis.resolve(width) + frame)
        else if (b.kind == .replaced)
            try f.shrinkWidth(i.id, width)
        else
            own orelse content[1];
        // The automatic minimum keeps an item from shrinking below its content.
        if (!b.anonymous and st.min_width.kind == .len) {
            i.min = if (st.border_box) st.min_width.resolve(width) else st.min_width.resolve(width) + frame;
        } else if (!b.anonymous and (st.min_width.kind == .min_content or st.min_width.kind == .max_content or st.min_width.kind == .fit_content)) {
            i.min = (try f.widthOf(i.id, st.min_width, width)).?;
        } else if (st.clips() and !b.anonymous) {
            i.min = frame;
        } else {
            i.min = @min(content[0], own orelse content[0]);
            if (b.kind == .replaced) i.min = @min(i.min, i.base);
        }
        if (!b.anonymous and st.max_width.kind == .len) i.max = if (st.border_box) st.max_width.resolve(width) else st.max_width.resolve(width) + frame;
        i.min = @max(i.min, frame);
        i.max = @max(i.max, i.min);
        i.size = std.math.clamp(i.base, i.min, i.max);
    }

    var y: f32 = 0;
    var line_count: u32 = 0;
    var start: usize = 0;
    const Line = struct { first: usize, end: usize, y: f32, h: f32 };
    var lines: std.ArrayList(Line) = .empty;
    while (start < items.len) {
        if (f.over()) break;
        var end = start;
        var used: f32 = 0;
        while (end < items.len) : (end += 1) {
            const w = items[end].size + items[end].margins + if (end > start) gap else 0;
            if (s.flex_wrap != .nowrap and end > start and used + w > width + 0.02) break;
            used += w;
        }
        const line = items[start..end];
        const gaps = gap * @as(f32, @floatFromInt(line.len - 1));
        try resolve(f, line, width - gaps);

        var tall: f32 = 0;
        var above: f32 = 0;
        var under: f32 = 0;
        for (line) |i| {
            _ = try f.place(i.id, i.size, height, null, null, 0, 0);
            const b = t.get(i.id);
            const outer = b.h + b.margin[0] + b.margin[2];
            tall = @max(tall, outer);
            if (alignOf(if (b.anonymous) .auto else b.style.align_self, s.align_items) == .baseline) {
                const base = b.margin[0] + if (b.first_baseline >= 0) b.first_baseline else b.h;
                above = @max(above, base);
                under = @max(under, outer - base);
            }
        }
        tall = @max(tall, above + under);
        if (s.flex_wrap == .nowrap) if (height) |h| {
            tall = h;
        };

        // Along the line: automatic margins take the free room before `justify-content`.
        var free = width - gaps;
        var autos: usize = 0;
        for (line) |i| {
            free -= i.size + i.margins;
            const b = t.get(i.id);
            if (!b.anonymous) autos += @as(usize, @intFromBool(b.style.margin[1].isAuto())) + @intFromBool(b.style.margin[3].isAuto());
        }
        const each = if (autos > 0 and free > 0) free / @as(f32, @floatFromInt(autos)) else 0;
        const how: Kw = if (reversed(s.flex_direction)) switch (s.justify_content) {
            // Reversed rows were turned around above, so their start is the far end.
            .flex_end => .start,
            .normal, .flex_start, .stretch => .end,
            else => s.justify_content,
        } else s.justify_content;
        const d = if (each > 0) [2]f32{ 0, 0 } else distribute(how, free, line.len);
        var x = d[0];
        for (line) |i| {
            const b = t.get(i.id);
            if (!b.anonymous and b.style.margin[3].isAuto()) x += each;
            x += b.margin[3];
            b.x = left + x;
            x += i.size + b.margin[1] + gap + d[1];
            if (!b.anonymous and b.style.margin[1].isAuto()) x += each;
            alignCross(f, i.id, s.align_items, top + y, tall, above);
        }
        try lines.append(f.scratch.allocator(), .{ .first = start, .end = end, .y = y, .h = tall });
        y += tall + row_gap;
        line_count += 1;
        start = end;
    }
    y -= row_gap;
    // Several lines in a taller container are spread over it.
    if (height) |h| if (lines.items.len > 0 and s.flex_wrap != .nowrap and h > y) {
        const d = distribute(s.align_content, h - y, lines.items.len);
        const grow = if (s.align_content == .normal or s.align_content == .stretch) (h - y) / @as(f32, @floatFromInt(lines.items.len)) else 0;
        for (lines.items, 0..) |l, k| {
            const n: f32 = @floatFromInt(k);
            for (items[l.first..l.end]) |i| {
                t.get(i.id).y += d[0] + n * (d[1] + grow);
                if (grow > 0) realign(f, i.id, s.align_items, grow);
            }
        }
    };
    const n = t.get(id);
    n.flex_lines = line_count;
    const first = t.get(items[0].id);
    n.first_baseline = first.y + if (first.first_baseline >= 0) first.first_baseline else first.h;
    n.last_baseline = n.first_baseline;
    return @max(0, y);
}

/// Give the items of a line their final widths.
fn resolve(f: *Flow, line: []Item, width: f32) Allocator.Error!void {
    const t = f.t;
    var sum: f32 = 0;
    for (line) |i| sum += i.size + i.margins;
    const growing = sum < width;
    for (line) |*i| {
        const b = t.get(i.id);
        const k = if (b.anonymous) (if (growing) @as(f32, 0) else 1) else if (growing) b.style.flex_grow else b.style.flex_shrink;
        i.frozen = k == 0 or (growing and i.base > i.size) or (!growing and i.base < i.size);
        if (!i.frozen) i.size = i.base;
    }
    var round: usize = 0;
    while (round <= line.len) : (round += 1) {
        f.work += line.len;
        var free = width;
        var factors: f32 = 0;
        var weights: f32 = 0;
        for (line) |i| {
            const b = t.get(i.id);
            free -= i.margins + if (i.frozen) i.size else i.base;
            if (i.frozen) continue;
            factors += if (growing) b.style.flex_grow else shrinkOf(b);
            weights += if (growing) b.style.flex_grow else shrinkOf(b) * i.base;
        }
        if (factors == 0) return;
        if (factors < 1) free *= factors;
        if ((growing and free <= 0) or (!growing and free >= 0) or weights == 0) {
            for (line) |*i| if (!i.frozen) {
                i.size = std.math.clamp(i.base, i.min, i.max);
            };
            return;
        }
        var violation: f32 = 0;
        for (line) |*i| if (!i.frozen) {
            const b = t.get(i.id);
            const share = (if (growing) b.style.flex_grow else shrinkOf(b) * i.base) / weights;
            const want = i.base + free * share;
            i.size = std.math.clamp(want, i.min, i.max);
            violation += i.size - want;
        };
        if (@abs(violation) < 0.01 or f.over()) return;
        for (line) |*i| if (!i.frozen) {
            if ((violation > 0 and i.size == i.min) or (violation < 0 and i.size == i.max)) i.frozen = true;
        };
    }
}

fn shrinkOf(b: *const box.Box) f32 {
    return if (b.anonymous) 1 else b.style.flex_shrink;
}

/// Set an item's vertical place in a line at `y` that is `tall` high.
fn alignCross(f: *Flow, id: BoxId, items: Kw, y: f32, tall: f32, baseline: f32) void {
    const b = f.t.get(id);
    const free = tall - b.h - b.margin[0] - b.margin[2];
    const top_auto = !b.anonymous and b.style.margin[0].isAuto();
    const bottom_auto = !b.anonymous and b.style.margin[2].isAuto();
    b.y = y + b.margin[0];
    if (top_auto or bottom_auto) {
        if (free > 0) b.y += if (top_auto and bottom_auto) free / 2 else if (top_auto) free else 0;
        return;
    }
    switch (alignOf(if (b.anonymous) .auto else b.style.align_self, items)) {
        .center => b.y += free / 2,
        .end => b.y += free,
        .baseline => b.y = y + baseline - if (b.first_baseline >= 0) b.first_baseline else b.h,
        .stretch => if (free > 0 and b.kind != .replaced and (b.anonymous or b.style.height.isAuto())) stretchTo(f, id, f.clampHeight(id, b.h + free, null)),
        else => {},
    }
}

/// An item's line grew by `extra` after the item was placed.
fn realign(f: *Flow, id: BoxId, items: Kw, extra: f32) void {
    const b = f.t.get(id);
    switch (alignOf(if (b.anonymous) .auto else b.style.align_self, items)) {
        .center => b.y += extra / 2,
        .end => b.y += extra,
        .stretch => if (b.kind != .replaced and (b.anonymous or b.style.height.isAuto())) stretchTo(f, id, f.clampHeight(id, b.h + extra, null)),
        else => {},
    }
}

/// A block whose height has become known gives children a share of it where they ask for one:
/// `height: 100%` counts from here on, as it could not while the height hung on the content.
fn spread(f: *Flow, id: BoxId) void {
    const b = f.t.get(id);
    const room = @max(0, b.h - f.frameY(id));
    var shift: f32 = 0;
    var c = b.first;
    while (c != none) : (c = f.t.get(c).next) {
        const x = f.t.get(c);
        if (x.kind == .text or x.kind == .@"inline" or x.isAbsolute() or x.isFloat() or x.inline_level) continue;
        x.y += shift;
        if (x.anonymous) continue;
        const own = x.style.height;
        const least = x.style.min_height;
        if (!own.hasPct() and !least.hasPct()) continue;
        const frame = if (x.style.border_box) 0 else f.frameY(c);
        const want = @max(if (own.hasPct()) own.resolve(room) + frame else 0, if (least.hasPct()) least.resolve(room) + frame else 0);
        const was = x.h;
        if (want <= was) continue;
        if (x.kind == .replaced) {
            // Its width would follow its height, unless that is set.
            if (x.style.width.isAuto()) continue;
            x.h = want;
        } else stretchTo(f, c, f.clampHeight(c, want, room));
        shift += x.h - was;
    }
}

/// How far along the free space a box without offsets starts, by its container's alignment:
/// 0 at the start, 1 at the end.
pub fn staticShare(f: *const Flow, id: BoxId) [2]f32 {
    const b = f.t.get(id);
    if (b.parent == none) return .{ 0, 0 };
    const p = f.t.get(b.parent);
    const s = p.style;
    const of = struct {
        fn share(k: Kw) f32 {
            return switch (k) {
                .center => 0.5,
                .end => 1,
                else => 0,
            };
        }
    }.share;
    if (p.kind == .grid) return .{ of(alignOf(b.style.justify_self, s.justify_items)), of(alignOf(b.style.align_self, s.align_items)) };
    if (p.kind != .flex) return .{ 0, 0 };
    var main: f32 = switch (s.justify_content) {
        .center, .space_around, .space_evenly => 0.5,
        .end, .flex_end, .right => 1,
        else => 0,
    };
    if (s.flex_direction == .row_reverse or s.flex_direction == .column_reverse) main = 1 - main;
    const cross = of(alignOf(b.style.align_self, s.align_items));
    return if (isRow(s.flex_direction)) .{ main, cross } else .{ cross, main };
}

/// Make a laid-out box taller, letting flex containers inside spread into the room.
pub fn stretchTo(f: *Flow, id: BoxId, h: f32) void {
    const b = f.t.get(id);
    const extra = h - b.h;
    f.work += 1;
    if (extra <= 0 or f.over()) return;
    b.h = h;
    if (b.kind == .block and b.node != dom.none and f.doc.isHtml(b.node, .button)) f.shiftContent(id, extra / 2);
    if (b.kind == .block) return spread(f, id);
    if (b.kind != .flex) return;
    const s = b.style;
    if (isRow(s.flex_direction)) {
        if (b.flex_lines != 1) return;
        var c = b.first;
        while (c != none) : (c = f.t.get(c).next) {
            if (!f.t.get(c).isAbsolute()) realign(f, c, s.align_items, extra);
        }
        return;
    }
    var n: usize = 0;
    var grow: f32 = 0;
    var c = b.first;
    while (c != none) : (c = f.t.get(c).next) {
        const x = f.t.get(c);
        if (x.isAbsolute()) continue;
        n += 1;
        if (!x.anonymous) grow += x.style.flex_grow;
    }
    if (n == 0) return;
    const d = if (grow > 0) [2]f32{ 0, 0 } else distribute(s.justify_content, extra, n);
    var shift = d[0];
    c = b.first;
    while (c != none) : (c = f.t.get(c).next) {
        const x = f.t.get(c);
        if (x.isAbsolute()) continue;
        x.y += shift;
        shift += d[1];
        if (grow > 0 and !x.anonymous and x.style.flex_grow > 0) {
            const more = extra * x.style.flex_grow / grow;
            stretchTo(f, c, x.h + more);
            shift += more;
        }
    }
}

fn columns(f: *Flow, id: BoxId, items: []Item, left: f32, top: f32, width: f32, height: ?f32) Allocator.Error!f32 {
    const t = f.t;
    const s = t.get(id).style;
    const gap = s.row_gap.resolve(height orelse 0);
    var y: f32 = 0;
    var grow: f32 = 0;
    var autos: usize = 0;
    for (items) |*i| {
        if (f.over()) break;
        f.edges(i.id, width);
        const b = t.get(i.id);
        const how = alignOf(if (b.anonymous) .auto else b.style.align_self, s.align_items);
        const stretch = how == .stretch and b.kind != .replaced and !b.style.margin[1].isAuto() and !b.style.margin[3].isAuto();
        const w = if (stretch) try f.blockWidth(i.id, width, width) else try f.shrinkWidth(i.id, width);
        const basis = if (b.anonymous) null else f.heightOf(i.id, b.style.flex_basis, height);
        _ = try f.place(i.id, w, height, null, null, 0, 0);
        const n = t.get(i.id);
        if (basis) |v| if (v > n.h) stretchTo(f, i.id, v);
        const free = width - w - n.margin[1] - n.margin[3];
        const la = !n.anonymous and n.style.margin[3].isAuto();
        const ra = !n.anonymous and n.style.margin[1].isAuto();
        n.x = left + n.margin[3] + if (la and ra) @max(0, free / 2) else if (la) free else if (ra) 0 else switch (how) {
            .center => free / 2,
            .end => free,
            else => 0,
        };
        y += n.margin[0];
        n.y = top + y;
        y += n.h + n.margin[2] + gap;
        if (!n.anonymous) {
            grow += n.style.flex_grow;
            autos += @as(usize, @intFromBool(n.style.margin[0].isAuto())) + @intFromBool(n.style.margin[2].isAuto());
        }
    }
    y -= gap;
    if (height) |h| if (h > y) {
        const free = h - y;
        const d = if (grow > 0 or autos > 0) [2]f32{ 0, 0 } else distribute(s.justify_content, free, items.len);
        var shift = d[0];
        for (items) |i| {
            const b = t.get(i.id);
            const auto = if (grow == 0 and autos > 0 and !b.anonymous) free / @as(f32, @floatFromInt(autos)) else 0;
            if (auto > 0 and b.style.margin[0].isAuto()) shift += auto;
            b.y += shift;
            shift += d[1];
            if (auto > 0 and b.style.margin[2].isAuto()) shift += auto;
            if (grow > 0 and !b.anonymous and b.style.flex_grow > 0) {
                const more = free * b.style.flex_grow / grow;
                stretchTo(f, i.id, b.h + more);
                shift += more;
            }
        }
    };
    const n = t.get(id);
    n.flex_lines = 1;
    const first = t.get(items[0].id);
    n.first_baseline = first.y + if (first.first_baseline >= 0) first.first_baseline else first.h;
    n.last_baseline = n.first_baseline;
    return @max(0, y);
}
