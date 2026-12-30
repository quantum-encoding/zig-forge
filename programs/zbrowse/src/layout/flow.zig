//! Layout: the size and place of every box. Blocks with collapsing margins, floats, and
//! absolute positioning are here; lines, tables, flex and grid have files of their own.
//!
//! Each box is laid out once, at a width decided beforehand from cached content widths, so
//! nesting cannot multiply the work. What work there is counts against a budget; past it the
//! remaining boxes are left empty.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../html/dom.zig");
const box = @import("box.zig");
const inline_ = @import("inline.zig");
const table = @import("table.zig");
const flex = @import("flex.zig");
const grid = @import("grid.zig");
const values = @import("../css/values.zig");
const css = @import("../css/style.zig");
const props = @import("../css/props.zig");
const Fonts = @import("../text.zig").Fonts;
const Style = css.Style;
const Length = values.Length;
const BoxId = box.BoxId;
const none = box.none;

/// Margins that meet collapse into the largest positive plus the most negative.
pub const Margin = struct {
    pos: f32 = 0,
    neg: f32 = 0,

    pub fn of(v: f32) Margin {
        return if (v >= 0) .{ .pos = v } else .{ .neg = v };
    }

    pub fn with(a: Margin, b: Margin) Margin {
        return .{ .pos = @max(a.pos, b.pos), .neg = @min(a.neg, b.neg) };
    }

    pub fn sum(m: Margin) f32 {
        return m.pos + m.neg;
    }
};

/// The floats of one block formatting context, in its coordinates.
pub const Floats = struct {
    const Item = struct { left: bool, x0: f32, x1: f32, y0: f32, y1: f32 };
    list: std.ArrayList(Item) = .empty,
    f: *Flow,
    /// No float may start above an earlier one.
    top: f32 = -std.math.inf(f32),

    /// The free span between `x0` and `x1` for the height `y0` to `y1`.
    pub fn bounds(s: *Floats, y0: f32, y1: f32, x0: f32, x1: f32) [2]f32 {
        var l = x0;
        var r = x1;
        s.f.work += s.list.items.len;
        for (s.list.items) |i| {
            if (i.y1 <= y0 or i.y0 >= @max(y1, y0 + 0.01)) continue;
            if (i.left) l = @max(l, i.x1) else r = @min(r, i.x0);
        }
        return .{ l, @max(l, r) };
    }

    /// The nearest float bottom below `y`.
    pub fn nextBottom(s: *Floats, y: f32) ?f32 {
        var out: ?f32 = null;
        s.f.work += s.list.items.len;
        for (s.list.items) |i| if (i.y1 > y + 0.001) {
            out = if (out) |o| @min(o, i.y1) else i.y1;
        };
        return out;
    }

    /// Where a box with this `clear` may start, or null when there is nothing to clear.
    pub fn clearance(s: *Floats, clear: props.Kw) ?f32 {
        var out: ?f32 = null;
        for (s.list.items) |i| {
            const hit = switch (clear) {
                .left => i.left,
                .right => !i.left,
                .both => true,
                else => false,
            };
            if (hit) out = @max(out orelse i.y1, i.y1);
        }
        return out;
    }

    pub fn bottom(s: *const Floats) f32 {
        var b: f32 = -std.math.inf(f32);
        for (s.list.items) |i| b = @max(b, i.y1);
        return b;
    }
};

/// What a laid-out block hands back to the one around it.
pub const Result = struct {
    /// Margin at the bottom, collapsed with that of the last child where they meet.
    bottom: Margin = .{},
    /// The box has no height of its own; its margins collapse through it.
    through: bool = false,
};

pub const limits = struct {
    pub const max_work: u64 = 600_000_000;
};

pub const Flow = struct {
    t: *box.Tree,
    doc: *const dom.Document,
    fonts: *const Fonts,
    images: box.Images,
    vw: f32,
    vh: f32,
    scratch: std.heap.ArenaAllocator,
    absolutes: std.ArrayList(BoxId) = .empty,
    /// Lines of the block now in inline layout.
    lines: std.ArrayList(box.Line) = .empty,
    work: u64 = 0,

    pub fn over(f: *const Flow) bool {
        return f.work > limits.max_work;
    }

    /// Fill in margins, borders and padding. Percentages are of `base`, the width of the
    /// containing block; automatic margins read 0.
    pub fn edges(f: *Flow, id: BoxId, base: f32) void {
        const b = f.t.get(id);
        if (b.kind == .text or b.kind == .br) return;
        const s = b.style;
        for (0..4) |i| {
            b.margin[i] = if (b.anonymous or s.margin[i].isAuto()) 0 else s.margin[i].resolve(base);
            b.padding[i] = if (b.anonymous) 0 else @max(0, s.padding[i].resolve(base));
            const side = s.border[i];
            b.border[i] = if (b.anonymous or side.style == .none or side.style == .hidden) 0 else side.width;
        }
        switch (b.kind) {
            .row, .row_group => {
                b.margin = @splat(0);
                b.padding = @splat(0);
                b.border = @splat(0);
            },
            .cell => b.margin = @splat(0),
            .table => if (s.collapse) {
                b.padding = @splat(0);
            },
            else => {},
        }
    }

    fn sum2(e: [4]f32, a: usize, b: usize) f32 {
        return e[a] + e[b];
    }

    /// Borders and padding on the left and right.
    pub fn frameX(f: *const Flow, id: BoxId) f32 {
        const b = f.t.get(id);
        return sum2(b.border, 1, 3) + sum2(b.padding, 1, 3);
    }

    pub fn frameY(f: *const Flow, id: BoxId) f32 {
        const b = f.t.get(id);
        return sum2(b.border, 0, 2) + sum2(b.padding, 0, 2);
    }

    // ---- widths --------------------------------------------------------------------------------

    /// A width property as a border-box width, or null when it is automatic.
    pub fn widthOf(f: *Flow, id: BoxId, l: Length, base: f32) Allocator.Error!?f32 {
        const b = f.t.get(id);
        switch (l.kind) {
            .auto, .none => return null,
            .len => {
                const v = @max(0, l.resolve(base));
                return if (b.style.border_box) @max(v, f.frameX(id)) else v + f.frameX(id);
            },
            .min_content => return (try f.intrinsic(id))[0],
            .max_content => return (try f.intrinsic(id))[1],
            .fit_content => {
                const w = try f.intrinsic(id);
                return @max(w[0], @min(w[1], base - sum2(b.margin, 1, 3)));
            },
        }
    }

    pub fn clampWidth(f: *Flow, id: BoxId, w_in: f32, base: f32) Allocator.Error!f32 {
        const s = f.t.get(id).style;
        if (f.t.get(id).anonymous) return w_in;
        var w = w_in;
        if (try f.widthOf(id, s.max_width, base)) |m| w = @min(w, m);
        if (try f.widthOf(id, s.min_width, base)) |m| w = @max(w, m);
        return @max(w, 0);
    }

    fn specified(f: *Flow, id: BoxId, base: f32) Allocator.Error!?f32 {
        const b = f.t.get(id);
        if (b.anonymous) return null;
        if (b.kind == .replaced) return (try f.replacedSize(id, base, null))[0];
        if (try f.widthOf(id, b.style.width, base)) |w| return w;
        // A height and a ratio decide the width.
        if (b.style.aspect_ratio > 0) if (b.style.height.kind == .len and !b.style.height.hasPct())
            return b.style.height.resolve(0) * b.style.aspect_ratio + f.frameX(id);
        return null;
    }

    /// Border-box width of a block in a container `base` wide with `room` free.
    pub fn blockWidth(f: *Flow, id: BoxId, base: f32, room: f32) Allocator.Error!f32 {
        const b = f.t.get(id);
        const w = try f.specified(id, base) orelse if (b.kind == .table) blk: {
            const i = try f.intrinsic(id);
            break :blk @max(i[0], @min(i[1], room - sum2(b.margin, 1, 3)));
        } else @max(f.frameX(id), room - sum2(b.margin, 1, 3));
        const c = try f.clampWidth(id, w, base);
        return if (b.kind == .table) @max(c, (try f.intrinsic(id))[0]) else c;
    }

    /// Border-box width of a box sized to its content: inline blocks, floats, absolutes.
    pub fn shrinkWidth(f: *Flow, id: BoxId, base: f32) Allocator.Error!f32 {
        const b = f.t.get(id);
        const w = try f.specified(id, base) orelse blk: {
            const i = try f.intrinsic(id);
            break :blk @max(i[0], @min(i[1], base - sum2(b.margin, 1, 3)));
        };
        return f.clampWidth(id, w, base);
    }

    pub fn floatWidth(f: *Flow, id: BoxId, base: f32) Allocator.Error!f32 {
        f.edges(id, base);
        return f.shrinkWidth(id, base);
    }

    /// Border-box widths of the box when its content breaks everywhere it can and nowhere.
    pub fn intrinsic(f: *Flow, id: BoxId) Allocator.Error![2]f32 {
        const b = f.t.get(id);
        if (b.max_content >= 0) return .{ b.min_content, b.max_content };
        f.work += 1;
        var w: [2]f32 = switch (b.kind) {
            .replaced => blk: {
                const x = (try f.replacedSize(id, 0, null))[0];
                // A percentage width can shrink to nothing.
                break :blk .{ if (b.style.width.hasPct() or b.style.max_width.hasPct()) 0 else x, x };
            },
            .table => try table.intrinsic(f, id),
            .flex => try flex.intrinsic(f, id),
            .grid => try grid.intrinsic(f, id),
            else => if (f.isInline(id)) try inline_.intrinsic(f, id) else try f.blockIntrinsic(id),
        };
        if (b.kind == .block and !b.anonymous and !b.pseudo and b.node != dom.none and f.doc.isHtml(b.node, .select)) w = f.menuWidth(id, w);
        // A container's width is the same whatever it holds, or `@container` would chase itself.
        if (!b.anonymous and b.style.container != .none and b.kind != .replaced) w = .{ 0, 0 };
        if (b.kind != .replaced and b.kind != .table) {
            const x = f.frameX(id);
            w = .{ w[0] + x, w[1] + x };
        }
        // Text scrolled or cut off sideways does not hold its box open.
        const n = f.t.get(id);
        n.min_content = w[0];
        n.max_content = w[1];
        return w;
    }

    /// A drop-down list is as wide as the widest of its options, whichever is chosen.
    fn menuWidth(f: *Flow, id: BoxId, own: [2]f32) [2]f32 {
        const b = f.t.get(id);
        const s = b.style;
        var most: f32 = 0;
        var c = f.doc.nextInTree(b.node, b.node);
        while (c != dom.none) : (c = f.doc.nextInTree(c, b.node)) {
            f.work += 1;
            if (f.over()) break;
            if (!f.doc.isHtml(c, .option)) continue;
            const t = f.doc.get(c).first;
            if (t == dom.none or f.doc.get(t).kind != .text) continue;
            most = @max(most, f.fonts.width(inline_.fontOf(s), s.font_size, std.mem.trim(u8, f.doc.get(t).data, " \t\r\n"), s.letter_spacing));
        }
        if (s.native) most += box.menu_room[0] + box.menu_room[1];
        return .{ @max(own[0], most), @max(own[1], most) };
    }

    fn blockIntrinsic(f: *Flow, id: BoxId) Allocator.Error![2]f32 {
        var out: [2]f32 = .{ 0, 0 };
        var floats: f32 = 0;
        var c = f.t.get(id).first;
        while (c != none) : (c = f.t.get(c).next) {
            if (f.t.get(c).isAbsolute()) continue;
            const w = try f.outerIntrinsic(c);
            out[0] = @max(out[0], w[0]);
            if (f.t.get(c).isFloat()) {
                floats += w[1];
                out[1] = @max(out[1], floats);
            } else {
                floats = 0;
                out[1] = @max(out[1], w[1]);
            }
        }
        return out;
    }

    /// What a child adds to its parent's content widths: its own, or the width it asks for,
    /// with its margins.
    pub fn outerIntrinsic(f: *Flow, id: BoxId) Allocator.Error![2]f32 {
        f.edges(id, 0);
        const b = f.t.get(id);
        const m = sum2(b.margin, 1, 3);
        const s = b.style;
        var w: [2]f32 = undefined;
        const fixed = !b.anonymous and s.width.kind == .len and !s.width.hasPct() and b.kind != .replaced;
        if (fixed) {
            const v = (try f.widthOf(id, s.width, 0)).?;
            w = .{ v, v };
        } else w = try f.intrinsic(id);
        if (!b.anonymous) {
            if (s.max_width.kind == .len and !s.max_width.hasPct()) {
                const v = (try f.widthOf(id, s.max_width, 0)).?;
                w = .{ @min(w[0], v), @min(w[1], v) };
            }
            if (s.min_width.kind == .len and !s.min_width.hasPct()) {
                const v = (try f.widthOf(id, s.min_width, 0)).?;
                w = .{ @max(w[0], v), @max(w[1], v) };
            }
        }
        return .{ @max(0, w[0] + m), @max(0, w[1] + m) };
    }

    /// The first in-flow child is inline-level.
    pub fn isInline(f: *const Flow, id: BoxId) bool {
        var c = f.t.get(id).first;
        while (c != none) : (c = f.t.get(c).next) {
            const b = f.t.get(c);
            if (b.inFlow()) return b.inline_level;
        }
        return false;
    }

    // ---- heights -------------------------------------------------------------------------------

    /// A height property as a border-box height; null when automatic, or a percentage of
    /// something automatic.
    pub fn heightOf(f: *Flow, id: BoxId, l: Length, base: ?f32) ?f32 {
        const b = f.t.get(id);
        if (b.anonymous or l.kind != .len) return null;
        if (l.hasPct() and base == null) return null;
        const v = @max(0, l.resolve(base orelse 0));
        return if (b.style.border_box) @max(v, f.frameY(id)) else v + f.frameY(id);
    }

    pub fn clampHeight(f: *Flow, id: BoxId, h_in: f32, base: ?f32) f32 {
        const s = f.t.get(id).style;
        var h = h_in;
        if (f.heightOf(id, s.max_height, base)) |m| h = @min(h, m);
        if (f.heightOf(id, s.min_height, base)) |m| h = @max(h, m);
        return h;
    }

    // ---- replaced boxes --------------------------------------------------------------------------

    /// Border-box size of an image. `width` is the border-box width when already decided.
    pub fn replacedSize(f: *Flow, id: BoxId, base: f32, width: ?f32) Allocator.Error![2]f32 {
        const b = f.t.get(id);
        const s = b.style;
        const fx = f.frameX(id);
        const fy = f.frameY(id);
        const natural: ?[2]f32 = if (b.node != dom.none) f.naturalSize(b.node) else null;
        const ratio: f32 = if (natural) |n| (if (n[0] > 0 and n[1] > 0) n[0] / n[1] else 0) else s.aspect_ratio;

        const sw = s.width.get(base);
        // A percentage height has no base here and counts as automatic.
        const sh: ?f32 = if (s.height.kind == .len and !s.height.hasPct()) s.height.resolve(0) else null;
        const inner = struct {
            fn w(v: f32, frame: f32, bb: bool) f32 {
                return @max(0, if (bb) v - frame else v);
            }
        }.w;
        var w: f32 = undefined;
        var h: f32 = undefined;
        var w_auto = false;
        if (width) |x| {
            w = @max(0, x - fx);
        } else if (sw) |x| {
            w = inner(x, fx, s.border_box);
        } else if (sh != null and ratio > 0) {
            w = inner(sh.?, fy, s.border_box) * ratio;
            w_auto = true;
        } else if (base > fx and natural != null and f.isUnsized(b.node)) {
            // A picture that knows its shape but not its size takes the room there is.
            w = base - fx;
            w_auto = true;
        } else {
            w = if (natural) |n| n[0] else 0;
            w_auto = true;
        }
        const lim = struct {
            fn get(l: Length, bs: f32, frame: f32, bb: bool) ?f32 {
                return if (l.kind == .len) @max(0, if (bb) l.resolve(bs) - frame else l.resolve(bs)) else null;
            }
        }.get;
        if (width == null) {
            if (!(base == 0 and s.max_width.hasPct())) if (lim(s.max_width, base, fx, s.border_box)) |m| {
                w = @min(w, m);
            };
            if (lim(s.min_width, base, fx, s.border_box)) |m| w = @max(w, m);
        }
        if (sh) |x| {
            h = inner(x, fy, s.border_box);
        } else h = if (ratio > 0) w / ratio else if (natural) |n| n[1] else 0;
        const before = h;
        if (!s.max_height.hasPct()) if (lim(s.max_height, 0, fy, s.border_box)) |m| {
            h = @min(h, m);
        };
        if (!s.min_height.hasPct()) if (lim(s.min_height, 0, fy, s.border_box)) |m| {
            h = @max(h, m);
        };
        // Limiting the height of an image with a free width keeps its shape.
        if (h != before and w_auto and sh == null and ratio > 0) w = h * ratio;
        return .{ w + fx, h + fy };
    }

    fn naturalSize(f: *const Flow, node: dom.NodeId) ?[2]f32 {
        if (f.images.get(node)) |n| return n;
        // Before an image arrives its attributes give the shape of the room to keep.
        const n = f.doc.get(node);
        if (n.ns == .svg) return svgSize(f.doc, node);
        const w = attrNumber(f.doc.attr(node, "width")) orelse return null;
        const h = attrNumber(f.doc.attr(node, "height")) orelse return null;
        return .{ w, h };
    }

    fn isUnsized(f: *const Flow, node: dom.NodeId) bool {
        return node != dom.none and f.doc.get(node).ns == .svg and attrNumber(f.doc.attr(node, "width")) == null and attrNumber(f.doc.attr(node, "height")) == null;
    }

    fn svgSize(doc: *const dom.Document, node: dom.NodeId) ?[2]f32 {
        const w = attrNumber(doc.attr(node, "width"));
        const h = attrNumber(doc.attr(node, "height"));
        if (w != null and h != null) return .{ w.?, h.? };
        for (doc.get(node).attrs) |a| if (std.ascii.eqlIgnoreCase(a.name, "viewbox")) {
            var it = std.mem.tokenizeAny(u8, a.value, " ,\t\n");
            var v: [4]f32 = undefined;
            for (&v) |*x| x.* = std.fmt.parseFloat(f32, it.next() orelse return null) catch return null;
            if (!(v[2] > 0 and v[3] > 0 and v[2] < 1e5 and v[3] < 1e5)) return null;
            if (w) |x| return .{ x, x * v[3] / v[2] };
            if (h) |x| return .{ x * v[2] / v[3], x };
            return .{ v[2], v[3] };
        };
        return null;
    }

    fn attrNumber(v: ?[]const u8) ?f32 {
        const s = std.mem.trim(u8, v orelse return null, " \t\n");
        var n: usize = 0;
        while (n < s.len and (std.ascii.isDigit(s[n]) or s[n] == '.')) n += 1;
        if (n == 0 or n > 16 or (n < s.len and s[n] == '%')) return null;
        const x = std.fmt.parseFloat(f32, s[0..n]) catch return null;
        return if (x > 0 and x < 1e5) x else null;
    }

    // ---- laying out ------------------------------------------------------------------------------

    /// Whether the box starts a block formatting context: floats stay in, and out.
    pub fn isolates(f: *const Flow, id: BoxId) bool {
        const b = f.t.get(id);
        switch (b.kind) {
            .table, .flex, .grid, .cell, .caption, .replaced => return true,
            else => {},
        }
        if (b.parent == none) return true;
        const p = f.t.get(b.parent);
        if (p.kind == .flex or p.kind == .grid) return true;
        if (b.anonymous) return false;
        return b.inline_level or b.isFloat() or b.isAbsolute() or b.style.clips() or b.style.display == .flow_root or b.style.container != .none;
    }

    /// Lay out a box whose edges are filled in, at border-box width `w`. `base_h` is the height
    /// percentages refer to; `force_h` a border-box height already decided. `bfc` is the
    /// surrounding formatting context and (`ox`, `oy`) the box's border-box corner in it.
    pub fn place(f: *Flow, id: BoxId, w: f32, base_h: ?f32, force_h: ?f32, bfc: ?*Floats, ox: f32, oy: f32) Allocator.Error!Result {
        f.work += 1;
        const b = f.t.get(id);
        b.w = w;
        b.laid_out = true;
        if (f.over()) return .{};
        const kind = b.kind;
        if (kind == .replaced) {
            b.h = force_h orelse (try f.replacedSize(id, w, w))[1];
            return .{ .bottom = .of(b.margin[2]) };
        }

        var own_floats: Floats = .{ .f = f };
        const isolated = bfc == null or f.isolates(id);
        const floats = if (isolated) &own_floats else bfc.?;
        const fx = if (isolated) 0 else ox;
        const fy = if (isolated) 0 else oy;

        const left = b.border[3] + b.padding[3];
        const top = b.border[0] + b.padding[0];
        const inner_w = @max(0, w - f.frameX(id));
        var set_h = force_h orelse f.heightOf(id, b.style.height, base_h);
        if (set_h == null and b.style.aspect_ratio > 0 and !b.anonymous) set_h = inner_w / b.style.aspect_ratio + f.frameY(id);
        const inner_h: ?f32 = if (set_h) |h| @max(0, f.clampHeight(id, h, base_h) - f.frameY(id)) else null;

        var result: Result = .{};
        var content_h: f32 = 0;
        switch (kind) {
            .table => content_h = try table.layout(f, id, inner_w, inner_h),
            .flex => content_h = try flex.layout(f, id, left, top, inner_w, inner_h),
            .grid => content_h = try grid.layout(f, id, left, top, inner_w, inner_h),
            else => if (f.isInline(id)) {
                content_h = try inline_.layout(f, id, left, top, inner_w, floats, fx, fy);
                result.through = f.t.get(id).line_count == 0;
            } else {
                // The root is as tall as its content, but percentages in it are of the screen.
                const r = try f.blockChildren(id, left, top, inner_w, if (id == f.t.root) f.vh else inner_h, floats, fx, fy, isolated);
                content_h = r.height;
                result = r.result;
            },
        }

        const n = f.t.get(id);
        if (!n.anonymous and n.style.container == .both and kind != .table) content_h = 0;
        if (isolated and kind != .table and kind != .flex and kind != .grid) {
            const floats_h = own_floats.bottom() - top;
            if (floats_h > content_h and (n.anonymous or n.style.container != .both)) content_h = floats_h;
        }
        n.scroll_h = content_h + f.frameY(id);
        n.scroll_w = w;
        // A table is never shorter than its rows.
        const grown = kind == .table and set_h != null and content_h + f.frameY(id) > set_h.?;
        const h = if (set_h != null and !grown) set_h.? else content_h + f.frameY(id);
        n.h = if (force_h != null) h else f.clampHeight(id, h, base_h);
        if (kind == .flex and set_h == null and n.h > h) {
            // `min-height` gives the items room to centre and stretch in.
            const tall = n.h;
            n.h = h;
            flex.stretchTo(f, id, tall);
        }
        // Buttons and one-line fields centre what is in them.
        if (n.node != dom.none and kind == .block and f.doc.get(n.node).ns == .html) switch (f.doc.get(n.node).tag) {
            .button, .input, .select => if (!f.doc.isToggle(n.node)) f.shiftContent(id, (n.h - content_h - f.frameY(id)) / 2),
            else => {},
        };

        const margin_bottom: Margin = .of(n.margin[2]);
        const open_bottom = !isolated and n.border[2] + n.padding[2] == 0 and set_h == null and n.h == h;
        result.through = !isolated and n.h == 0 and n.line_count == 0 and result.through and f.frameY(id) == 0;
        result.bottom = if (open_bottom) result.bottom.with(margin_bottom) else margin_bottom;
        if (result.through) result.bottom = result.bottom.with(.of(n.margin[0]));
        return result;
    }

    /// Whether the top margin of the first child joins that of `id`.
    fn openTop(f: *const Flow, id: BoxId) bool {
        const b = f.t.get(id);
        return b.kind == .block and b.border[0] + b.padding[0] == 0 and !f.isolates(id);
    }

    /// The margin above a block, collapsed with those of the first children it meets.
    fn topMargin(f: *Flow, id: BoxId, base: f32) Margin {
        f.work += 1;
        const b = f.t.get(id);
        var m: Margin = .of(b.margin[0]);
        if (!f.openTop(id) or f.isInline(id) or f.over()) return m;
        const inner = base - f.frameX(id) - sum2(b.margin, 1, 3);
        var c = b.first;
        while (c != none) : (c = f.t.get(c).next) {
            const x = f.t.get(c);
            if (!x.inFlow()) continue;
            f.edges(c, inner);
            if (x.style.clear != .none and !x.anonymous) break;
            m = m.with(f.topMargin(c, inner));
            if (!f.vanishes(c)) break;
            m = m.with(.of(f.t.get(c).margin[2]));
        }
        return m;
    }

    /// An empty block, which margins pass straight through.
    fn vanishes(f: *const Flow, id: BoxId) bool {
        const b = f.t.get(id);
        if (b.kind != .block or f.isolates(id) or f.frameY(id) != 0) return false;
        const s = b.style;
        if (!b.anonymous and (s.height.kind == .len and s.height.px != 0 or s.min_height.kind == .len and s.min_height.px > 0 or s.aspect_ratio > 0)) return false;
        var c = b.first;
        while (c != none) : (c = f.t.get(c).next) {
            const x = f.t.get(c);
            if (!x.inFlow()) continue;
            if (x.kind == .text and std.mem.indexOfNone(u8, x.text, " \t\n") == null) continue;
            if (!f.vanishes(c)) return false;
        }
        return true;
    }

    /// Move everything inside a box down by `dy`, the box itself staying.
    pub fn shiftContent(f: *Flow, id: BoxId, dy: f32) void {
        if (dy == 0) return;
        const b = f.t.get(id);
        for (f.t.linesOf(id)) |*l| {
            l.y += dy;
            l.baseline += dy;
            for (f.t.fragsOf(l)) |*g| {
                g.y += dy;
                g.baseline += dy;
            }
            f.work += l.count;
        }
        if (b.first_baseline >= 0) {
            b.first_baseline += dy;
            b.last_baseline += dy;
        }
        f.shiftBoxes(b.first, dy);
    }

    fn shiftBoxes(f: *Flow, first: BoxId, dy: f32) void {
        var c = first;
        while (c != none) : (c = f.t.get(c).next) {
            const b = f.t.get(c);
            f.work += 1;
            if (b.kind == .@"inline") f.shiftBoxes(b.first, dy) else {
                b.y += dy;
                b.static_y += dy;
            }
        }
    }

    const BlockResult = struct { height: f32, result: Result };

    fn blockChildren(f: *Flow, id: BoxId, left: f32, top: f32, width: f32, height: ?f32, floats: *Floats, ox: f32, oy: f32, isolated: bool) Allocator.Error!BlockResult {
        const t = f.t;
        var y: f32 = 0;
        var gap: Margin = .{};
        const joins = f.openTop(id);
        var at_top = true;
        var c = t.get(id).first;
        while (c != none) : (c = t.get(c).next) {
            if (f.over()) break;
            const b = t.get(c);
            const here = y + if (at_top and joins) 0 else gap.sum();
            if (b.isAbsolute()) {
                b.static_x = left;
                b.static_y = top + here;
                try f.absolutes.append(t.arena, c);
                continue;
            }
            if (b.isFloat()) {
                const w = try f.floatWidth(c, width);
                try f.placeFloat(c, w, top + here, left, width, floats, ox, oy);
                continue;
            }
            f.edges(c, width);
            const above = f.topMargin(c, width);
            // Measuring the margin filled in the edges of descendants only; this box's stand.
            var pos = if (at_top and joins) y else y + gap.with(above).sum();
            var cleared = false;
            if (b.style.clear != .none and !b.anonymous) if (floats.clearance(b.style.clear)) |cy| {
                const local = cy - oy - top;
                if (local > pos) {
                    pos = local;
                    cleared = true;
                }
            };

            var room_l: f32 = 0;
            var room_r: f32 = width;
            if (floats.list.items.len > 0 and f.isolates(c)) {
                // A box with its own formatting context goes beside the floats, or below them.
                const need = if (b.style.width.isAuto() and b.kind != .replaced) (try f.outerIntrinsic(c))[0] else blk: {
                    f.edges(c, width);
                    break :blk try f.blockWidth(c, width, width) + sum2(b.margin, 1, 3);
                };
                f.edges(c, width);
                while (true) {
                    const r = floats.bounds(oy + top + pos, oy + top + pos + 1, ox + left, ox + left + width);
                    room_l = r[0] - ox - left;
                    room_r = r[1] - ox - left;
                    if (room_r - room_l + 0.01 >= @min(need, width)) break;
                    pos = (floats.nextBottom(oy + top + pos) orelse break) - oy - top;
                }
            }
            const w = try f.blockWidth(c, width, room_r - room_l);
            const s = b.style;
            var x = room_l + b.margin[3];
            const spare = room_r - room_l - w - sum2(b.margin, 1, 3);
            if (!b.anonymous and spare > 0) {
                const la = s.margin[3].isAuto();
                const ra = s.margin[1].isAuto();
                if (la and ra) {
                    x += spare / 2;
                } else if (la) x += spare;
            }
            const r = try f.place(c, w, height, null, floats, ox + left + x, oy + top + pos);
            const n = t.get(c);
            n.x = left + x;
            n.y = top + pos;
            if (r.through and !cleared) {
                if (!(at_top and joins)) gap = gap.with(above).with(r.bottom);
                continue;
            }
            y = pos + n.h;
            gap = r.bottom;
            at_top = false;
            const p = t.get(id);
            if (n.first_baseline >= 0) {
                if (p.first_baseline < 0) p.first_baseline = n.y + n.first_baseline;
                p.last_baseline = n.y + n.last_baseline;
            }
        }
        const p = t.get(id);
        const open_bottom = !isolated and p.border[2] + p.padding[2] == 0 and height == null;
        if (at_top and joins) return .{ .height = 0, .result = .{ .bottom = gap, .through = true } };
        if (open_bottom) return .{ .height = y, .result = .{ .bottom = gap, .through = y == 0 and at_top } };
        return .{ .height = @max(0, y + gap.sum()), .result = .{} };
    }

    /// Place a float no higher than `y` (from the container's border box) and lay it out.
    pub fn placeFloat(f: *Flow, id: BoxId, w: f32, y_in: f32, left: f32, width: f32, floats: *Floats, ox: f32, oy: f32) Allocator.Error!void {
        const b = f.t.get(id);
        const s = b.style;
        _ = try f.place(id, w, null, null, null, 0, 0);
        const n = f.t.get(id);
        const mw = w + sum2(n.margin, 1, 3);
        const mh = n.h + sum2(n.margin, 0, 2);
        const x0 = ox + left;
        const x1 = x0 + width;
        var y = @max(oy + y_in, floats.top);
        if (floats.clearance(s.clear)) |c| y = @max(y, c);
        var span = floats.bounds(y, y + @max(mh, 1), x0, x1);
        while (span[1] - span[0] + 0.01 < mw) {
            y = floats.nextBottom(y) orelse break;
            span = floats.bounds(y, y + @max(mh, 1), x0, x1);
            if (f.over()) break;
        }
        const is_left = s.float == .left;
        const x = if (is_left) span[0] else @max(span[0], span[1] - mw);
        floats.top = y;
        if (mw > 0 and mh > 0) try floats.list.append(f.scratch.allocator(), .{ .left = is_left, .x0 = x, .x1 = x + mw, .y0 = y, .y1 = y + mh });
        n.x = x - ox + n.margin[3];
        n.y = y - oy + n.margin[0];
    }

    // ---- positioning ---------------------------------------------------------------------------------

    /// The box whose border box `x` and `y` of `id` are relative to.
    pub fn frameOf(f: *const Flow, id: BoxId) BoxId {
        var p = f.t.get(id).parent;
        while (p != none and f.t.get(p).kind == .@"inline") p = f.t.get(p).parent;
        return p;
    }

    /// Border-box corner of `id` on the page.
    pub fn pageOffset(f: *Flow, id: BoxId) [2]f32 {
        var x: f32 = 0;
        var y: f32 = 0;
        var at = id;
        while (at != none) : (at = f.frameOf(at)) {
            const b = f.t.get(at);
            x += b.x;
            y += b.y;
            f.work += 1;
        }
        return .{ x, y };
    }

    /// Where an inline box is on the page, over all its lines: corner and size.
    fn inlineArea(f: *Flow, id: BoxId) [4]f32 {
        const frame = f.frameOf(id);
        var lo: [2]f32 = @splat(std.math.inf(f32));
        var hi: [2]f32 = @splat(-std.math.inf(f32));
        for (f.t.linesOf(frame)) |*l| for (f.t.fragsOf(l)) |g| {
            f.work += 1;
            if (g.kind != .inline_box or g.box != id) continue;
            lo = .{ @min(lo[0], g.x), @min(lo[1], g.y) };
            hi = .{ @max(hi[0], g.x + g.w), @max(hi[1], g.y + g.h) };
        };
        const at = f.pageOffset(frame);
        if (hi[0] < lo[0]) return .{ at[0], at[1], 0, 0 };
        return .{ at[0] + lo[0], at[1] + lo[1], hi[0] - lo[0], hi[1] - lo[1] };
    }

    fn positionAll(f: *Flow) Allocator.Error!void {
        // Laying one out can add more, which end up later in the list.
        var i: usize = 0;
        while (i < f.absolutes.items.len) : (i += 1) {
            if (f.over()) return;
            try f.positionOne(f.absolutes.items[i]);
        }
    }

    fn positionOne(f: *Flow, id: BoxId) Allocator.Error!void {
        const t = f.t;
        const b = t.get(id);
        const s = b.style;
        // The containing block: the nearest positioned box around it, or the first screen.
        var cb: BoxId = t.root;
        if (s.position == .absolute) {
            var p = b.parent;
            while (p != none) : (p = t.get(p).parent) {
                const x = t.get(p);
                if (!x.anonymous and x.style.isPositioned() and x.kind != .text) {
                    cb = p;
                    break;
                }
            }
        }
        const c = t.get(cb);
        const frame = f.frameOf(id);
        const frame_at = f.pageOffset(frame);
        var origin: [2]f32 = .{ 0, 0 };
        var cw = f.vw;
        var ch = f.vh;
        if (cb != t.root) {
            var size: [2]f32 = .{ c.w, c.h };
            if (c.kind == .@"inline") {
                const r = f.inlineArea(cb);
                origin = .{ r[0], r[1] };
                size = .{ r[2], r[3] };
            } else origin = f.pageOffset(cb);
            origin[0] += c.border[3];
            origin[1] += c.border[0];
            cw = @max(0, size[0] - sum2(c.border, 1, 3));
            ch = @max(0, size[1] - sum2(c.border, 0, 2));
        }
        f.edges(id, cw);
        const l = s.inset[3].get(cw);
        const r = s.inset[1].get(cw);
        const tp = s.inset[0].get(ch);
        const bt = s.inset[2].get(ch);

        var w: f32 = undefined;
        if (l != null and r != null and s.width.isAuto() and b.kind != .replaced and b.kind != .table) {
            w = try f.clampWidth(id, @max(f.frameX(id), cw - l.? - r.? - sum2(b.margin, 1, 3)), cw);
        } else {
            const room = @max(0, cw - (l orelse 0) - (r orelse 0));
            w = try f.specified(id, cw) orelse blk: {
                const i = try f.intrinsic(id);
                break :blk @max(i[0], @min(i[1], room - sum2(b.margin, 1, 3)));
            };
            w = try f.clampWidth(id, w, cw);
        }
        var force: ?f32 = f.heightOf(id, s.height, ch);
        if (force == null and tp != null and bt != null and b.kind != .replaced) force = @max(0, ch - tp.? - bt.? - sum2(b.margin, 0, 2));
        if (force) |h| force = f.clampHeight(id, h, ch);
        _ = try f.place(id, w, ch, force, null, 0, 0);

        const n = t.get(id);
        const share = flex.staticShare(f, id);
        const holder = t.get(frame);
        const inside: [2]f32 = .{ holder.w - f.frameX(frame), holder.h - f.frameY(frame) };
        var x: f32 = undefined;
        var y: f32 = undefined;
        if (l) |v| {
            x = origin[0] + v + n.margin[3];
            if (r != null and !s.width.isAuto() and s.margin[1].isAuto() and s.margin[3].isAuto())
                x = origin[0] + v + @max(0, (cw - v - r.? - w) / 2);
        } else if (r) |v| {
            x = origin[0] + cw - v - n.margin[1] - w;
        } else x = frame_at[0] + n.static_x + n.margin[3] + share[0] * (inside[0] - w - sum2(n.margin, 1, 3));
        if (tp) |v| {
            y = origin[1] + v + n.margin[0];
            if (bt != null and !s.height.isAuto() and s.margin[0].isAuto() and s.margin[2].isAuto())
                y = origin[1] + v + @max(0, (ch - v - bt.? - n.h) / 2);
        } else if (bt) |v| {
            y = origin[1] + ch - v - n.margin[2] - n.h;
        } else y = frame_at[1] + n.static_y + n.margin[0] + share[1] * (inside[1] - n.h - sum2(n.margin, 0, 2));
        n.x = x - frame_at[0];
        n.y = y - frame_at[1];
    }
};

pub const Options = struct {
    width: f32,
    height: f32,
    images: box.Images = .empty,
};

/// Lay out the whole tree for a viewport. Returns the height of the page.
pub fn run(t: *box.Tree, gpa: Allocator, doc: *const dom.Document, fonts: *const Fonts, o: Options) Allocator.Error!f32 {
    var f: Flow = .{ .t = t, .doc = doc, .fonts = fonts, .images = o.images, .vw = o.width, .vh = o.height, .scratch = .init(gpa) };
    defer f.scratch.deinit();
    f.edges(t.root, o.width);
    const r = try f.place(t.root, o.width, o.height, null, null, 0, 0);
    _ = r;
    try f.positionAll();
    return t.get(t.root).h;
}
