//! The display list: what to draw, in CSS painting order (Appendix E of CSS 2), with
//! positions on the page in CSS pixels. It is built once per layout; scrolling only draws it
//! again at another offset.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("../html/dom.zig");
const box = @import("../layout/box.zig");
const inline_ = @import("../layout/inline.zig");
const css = @import("../css/style.zig");
const props = @import("../css/props.zig");
const values = @import("../css/values.zig");
const effects = @import("../css/effects.zig");
const text = @import("../text.zig");
const BoxId = box.BoxId;
const Color = values.Color;
const Style = css.Style;
const none = box.none;

pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,

    pub fn contains(r: Rect, x: f32, y: f32) bool {
        return x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h;
    }

    pub fn intersect(a: Rect, b: Rect) Rect {
        const x = @max(a.x, b.x);
        const y = @max(a.y, b.y);
        return .{ .x = x, .y = y, .w = @max(0, @min(a.x + a.w, b.x + b.w) - x), .h = @max(0, @min(a.y + a.h, b.y + b.h) - y) };
    }
};

/// The horizontal and vertical radius of each corner, clockwise from the top left.
pub const Radii = [4][2]f32;

pub const Text = struct {
    s: []const u8,
    font: text.FontId,
    size: f32,
    color: Color,
    baseline: f32,
    /// Extra room after each character, and after each space.
    spacing: f32 = 0,
    space_extra: f32 = 0,
    decoration: u8 = 0,
    decoration_color: Color = .{},
    decoration_thick: ?f32 = null,
    decoration_style: props.Kw = .solid,
    underline_offset: ?f32 = null,
    /// Copying puts a space, or a line break, after this run.
    space_after: bool = false,
    ends_line: bool = false,
    ends_block: bool = false,
    /// Not the page's own text: a list marker or generated content.
    generated: bool = false,
};

/// What the browser draws of a form control by itself.
pub const Control = struct {
    kind: enum { check, radio, arrow },
    state: enum { off, on, mixed } = .off,
    disabled: bool = false,
    dark: bool = false,
    accent: ?Color = null,
    /// The colour of the arrow.
    ink: Color = Color.black,
};

pub const Border = struct {
    widths: [4]f32,
    colors: [4]Color,
    styles: [4]props.Kw,
    radius: Radii,
};

/// One picture layer of a background or mask. The item's box is where it may be painted.
pub const Background = struct {
    layer: css.Layer,
    /// The box it is sized and placed in.
    origin: Rect,
    radius: Radii = @splat(.{ 0, 0 }),
    /// `currentcolor` in a gradient.
    current: Color,
};

/// Items painted together on a layer of their own, which then meets the page through some
/// effect. The items stand between a `push` and a `pop`; groups nest.
pub const Group = struct {
    parent: u32 = 0,
    /// The `pop` item that ends it.
    end: u32 = 0,
    /// The clip the finished layer is laid under.
    clip: u32 = 0,
    /// Where its contents reach on the page, before the transform.
    bounds: Rect = .{},
    /// The box the effects belong to.
    box: Rect = .{},
    radius: Radii = @splat(.{ 0, 0 }),
    /// Cut to `box`, or to a shape within it.
    round: bool = false,
    /// Groups inside take parts of this one away, so it cannot do without its layer.
    cut: bool = false,
    shape: ?effects.Shape = null,
    matrix: ?effects.Matrix = null,
    opacity: f32 = 1,
    filters: []const effects.Filter = &.{},
    backdrop: []const effects.Filter = &.{},
    /// `currentcolor` in a drop shadow.
    current: Color = .{},
    meet: Meet = .over,
    blend: effects.Blend = .normal,

    pub const Meet = enum { over, keep, drop };
};

/// What a shadow must not show through.
pub const Hole = struct { rect: Rect, radius: Radii };

pub const Item = struct {
    pub const Kind = union(enum) {
        /// Blurred outline of the box behind it, already moved and spread.
        /// `hole` is the box itself when it is see-through: a shadow shows only outside its box.
        shadow: struct { color: Color, radius: f32, blur: f32, hole: ?Hole },
        /// The inside of the box except for a rounded hole: a shadow falling inwards.
        ring: struct { color: Color, hole: Rect, radius: Radii },
        fill: struct { color: Color, radius: Radii },
        border: *const Border,
        background: *const Background,
        text: Text,
        /// Letters that are a shape, not words of the page: a text shadow, or a cut-out.
        stencil: Text,
        image: struct { node: dom.NodeId, fit: props.Kw, radius: Radii, pos: [2]values.Length = .{ .{ .pct = 0.5 }, .{ .pct = 0.5 } } },
        /// An `svg` element of the page.
        svg: struct { node: dom.NodeId, style: *const Style },
        control: Control,
        /// Nothing to draw; a link's box, for the mouse.
        hit,
        push: u32,
        pop: u32,
    };
    rect: Rect,
    kind: Kind,
    /// The element, or the text node, this belongs to.
    node: dom.NodeId = dom.none,
    /// Index of the clip it is drawn under.
    clip: u32 = 0,
    alpha: f32 = 1,
    /// The group it is painted in.
    group: u32 = 0,
};

/// A box that stays in sight while the box around it scrolls past.
pub const Sticky = struct {
    top: ?f32 = null,
    bottom: ?f32 = null,
    box: Rect,
    /// It never leaves this.
    within: Rect,

    /// How far down it moves when `seen_top` to `seen_bottom` is in sight.
    pub fn shift(s: Sticky, seen_top: f32, seen_bottom: f32) f32 {
        var d: f32 = 0;
        if (s.bottom) |b| d = @min(0, seen_bottom - b - (s.box.y + s.box.h));
        if (s.top) |t| {
            const down = seen_top + t - s.box.y;
            if (down > d and (s.bottom == null or down > 0)) d = @max(down, 0);
        }
        const lowest = @max(0, s.within.y + s.within.h - s.box.y - s.box.h);
        const highest = @min(0, s.within.y - s.box.y);
        return std.math.clamp(d, highest, lowest);
    }
};

pub const Clip = struct {
    parent: u32 = 0,
    /// The element that clips.
    node: dom.NodeId = dom.none,
    rect: Rect,
    /// The element whose content scrolls inside this clip, and the content's size.
    scroller: dom.NodeId = dom.none,
    content_w: f32 = 0,
    content_h: f32 = 0,
    scroll_x: bool = false,
    scroll_y: bool = false,
    /// Drawn at a fixed place on the screen.
    fixed: bool = false,
    sticky: ?Sticky = null,
};

pub const List = struct {
    items: []const Item = &.{},
    /// Entry 0 is the whole page.
    clips: []const Clip = &.{},
    /// Entry 0 is the page itself.
    groups: []const Group = &.{},
    width: f32 = 0,
    height: f32 = 0,
    /// The page's background, behind everything.
    canvas: Color = Color.transparent,
    /// The page itself, for the pictures written into it.
    doc: ?*const dom.Document = null,
    styles: ?*const css.Styles = null,
    canvas_images: []const *const Background = &.{},

    /// An item's opacity with that of the groups around it.
    pub fn alphaOf(l: *const List, i: *const Item) f32 {
        var a = i.alpha;
        var g = i.group;
        while (g != 0) : (g = l.groups[g].parent) a *= l.groups[g].opacity;
        return a;
    }
};

/// A box that paints after the rest of the box `owner`, or before it when `z` is negative.
const Positioned = struct {
    owner: BoxId,
    id: BoxId,
    z: i32,
    order: u32,

    fn less(_: void, p: Positioned, q: Positioned) bool {
        if (p.owner != q.owner) return p.owner < q.owner;
        return if (p.z != q.z) p.z < q.z else p.order < q.order;
    }
};

const Builder = struct {
    arena: Allocator,
    gpa: Allocator,
    t: *const box.Tree,
    doc: *const dom.Document,
    fonts: *const text.Fonts,
    /// The browser's own colours are the dark ones.
    dark: bool = false,
    items: std.ArrayList(Item) = .empty,
    /// Sorted by owner, then by the order they paint in.
    owned: std.ArrayList(Positioned) = .empty,
    /// The clip each clipping box got.
    entered: std.AutoHashMapUnmanaged(BoxId, u32) = .empty,
    clips: std.ArrayList(Clip) = .empty,
    groups: std.ArrayList(Group) = .empty,
    clip: u32 = 0,
    group: u32 = 0,
    alpha: f32 = 1,
    /// Element whose background became the canvas's.
    canvas_from: dom.NodeId = dom.none,
    right: f32 = 0,
    bottom: f32 = 0,
    work: u64 = 0,

    fn add(b: *Builder, r: Rect, k: Item.Kind, node: dom.NodeId) Allocator.Error!void {
        const c = &b.clips.items[b.clip];
        if (c.scroller != dom.none) {
            c.content_w = @max(c.content_w, r.x + r.w - c.rect.x);
            c.content_h = @max(c.content_h, r.y + r.h - c.rect.y);
        } else if (!c.fixed and k != .shadow and k != .stencil) {
            const v = r.intersect(c.rect);
            if (v.w > 0 and v.h > 0) {
                b.right = @max(b.right, v.x + v.w);
                b.bottom = @max(b.bottom, v.y + v.h);
            }
        }
        try b.items.append(b.gpa, .{ .rect = r, .kind = k, .node = node, .clip = b.clip, .alpha = b.alpha, .group = b.group });
    }

    // ---- groups --------------------------------------------------------------------------------

    const Opened = struct { group: u32, right: f32, bottom: f32, item: usize };

    fn push(b: *Builder, g_in: Group) Allocator.Error!Opened {
        var g = g_in;
        g.parent = b.group;
        g.clip = b.clip;
        const n: u32 = @intCast(b.groups.items.len);
        try b.groups.append(b.gpa, g);
        const at = b.items.items.len;
        try b.items.append(b.gpa, .{ .rect = g.box, .kind = .{ .push = n }, .clip = b.clip, .group = b.group });
        b.group = n;
        return .{ .group = n, .right = b.right, .bottom = b.bottom, .item = at };
    }

    fn pop(b: *Builder, o: Opened) Allocator.Error!void {
        const g = &b.groups.items[o.group];
        b.group = g.parent;
        const plain = g.matrix == null and g.blend == .normal and !g.cut and !g.round and g.shape == null and g.filters.len == 0 and g.backdrop.len == 0 and g.meet == .over;
        const inside = b.items.items.len - o.item - 1;
        if (plain and inside <= 1) {
            // One thing alone fades without a layer. The group stays, holding nothing.
            if (inside == 1) {
                const i = &b.items.items[o.item + 1];
                if (i.kind != .pop and i.group == o.group) {
                    i.alpha *= g.opacity;
                    i.group = g.parent;
                }
            }
            std.mem.copyForwards(Item, b.items.items[o.item .. b.items.items.len - 1], b.items.items[o.item + 1 ..]);
            _ = b.items.pop();
            return;
        }
        g.end = @intCast(b.items.items.len);
        g.bounds = b.reachOf(o.item + 1, g.clip);
        if (g.backdrop.len > 0) g.bounds = join(g.bounds, g.box);
        if (g.matrix) |m| {
            // What moved away no longer makes the page larger; where it went may.
            b.right = o.right;
            b.bottom = o.bottom;
            const c = &b.clips.items[b.clip];
            const v = mapped(m, g.bounds);
            if (c.scroller != dom.none) {
                c.content_w = @max(c.content_w, v.x + v.w - c.rect.x);
                c.content_h = @max(c.content_h, v.y + v.h - c.rect.y);
            } else if (!c.fixed) {
                const x = v.intersect(c.rect);
                if (x.w > 0 and x.h > 0) {
                    b.right = @max(b.right, x.x + x.w);
                    b.bottom = @max(b.bottom, x.y + x.h);
                }
            }
        }
        try b.items.append(b.gpa, .{ .rect = g.box, .kind = .{ .pop = o.group }, .clip = b.clip, .group = b.group });
    }

    /// The box around everything from item `from` on, soft edges included.
    fn reachOf(b: *Builder, from: usize, clip: u32) Rect {
        var out: Rect = .{};
        var i = from;
        while (i < b.items.items.len) : (i += 1) {
            const x = &b.items.items[i];
            var r = x.rect;
            switch (x.kind) {
                .push => |n| {
                    const g = &b.groups.items[n];
                    r = if (g.matrix) |m| mapped(m, g.bounds) else g.bounds;
                    for (g.filters) |f| switch (f) {
                        .blur => |q| r = grown(r, q * 3 + 2),
                        .shadow => |q| r = join(r, grown(.{ .x = r.x + q.x, .y = r.y + q.y, .w = r.w, .h = r.h }, q.blur * 3 + 2)),
                        else => {},
                    };
                    i = g.end;
                },
                .shadow => |q| r = grown(r, q.blur * 1.6 + 2),
                .text, .stencil => |*t| r = grown(r, t.size * 0.5),
                .hit => continue,
                else => r = grown(r, 1),
            }
            var c = x.clip;
            while (c != clip and c != 0) : (c = b.clips.items[c].parent) {
                const k = &b.clips.items[c];
                b.work += 1;
                if (k.sticky) |s| r = join(r, s.within) else if (k.fixed) r = k.rect else if (k.scroller != dom.none) r = k.rect else r = r.intersect(k.rect);
            }
            out = join(out, r);
        }
        return out;
    }

    fn grown(r: Rect, d: f32) Rect {
        return .{ .x = r.x - d, .y = r.y - d, .w = r.w + 2 * d, .h = r.h + 2 * d };
    }

    fn join(p: Rect, q: Rect) Rect {
        if (p.w <= 0 or p.h <= 0) return q;
        if (q.w <= 0 or q.h <= 0) return p;
        const x = @min(p.x, q.x);
        const y = @min(p.y, q.y);
        return .{ .x = x, .y = y, .w = @max(p.x + p.w, q.x + q.w) - x, .h = @max(p.y + p.h, q.y + q.h) - y };
    }

    fn positioned(b: *const Builder, id: BoxId) bool {
        const x = b.t.get(id);
        if (x.anonymous or x.kind == .@"inline" or x.kind == .text) return false;
        if (x.style.isPositioned()) return true;
        // Flex and grid items keep to `z-index` without being positioned.
        if (x.style.z_index == null or x.parent == none) return false;
        const p = b.t.get(x.parent).kind;
        return p == .flex or p == .grid;
    }

    /// How far `position: relative` and `translate()` move a box. Sticky boxes stay where they are.
    fn relative(x: *const box.Box, parent: *const box.Box) [2]f32 {
        return offsetOf(x, parent);
    }

    // ---- one box's own decorations -------------------------------------------------------------

    /// Corners as asked for, all shrunk alike when two would meet on a side.
    fn radii(s: *const Style, w: f32, h: f32) Radii {
        var out: Radii = undefined;
        for (&out, s.radius) |*o, r| o.* = .{ @max(0, r.resolve(w)), @max(0, r.resolve(h)) };
        var k: f32 = 1;
        for ([4][3]f32{
            .{ w, out[0][0], out[1][0] }, .{ h, out[1][1], out[2][1] },
            .{ w, out[2][0], out[3][0] }, .{ h, out[3][1], out[0][1] },
        }) |x| if (x[1] + x[2] > x[0]) {
            k = @min(k, @max(0, x[0]) / (x[1] + x[2]));
        };
        for (&out) |*o| for (o) |*v| {
            v.* *= k;
        };
        return out;
    }

    fn isRound(r: Radii) bool {
        for (r) |c| if (c[0] > 0.3 and c[1] > 0.3) return true;
        return false;
    }

    /// The corners of a box `by` further in on each side.
    fn inner(r: Radii, by: [4]f32) Radii {
        const side = [4][2]usize{ .{ 3, 0 }, .{ 1, 0 }, .{ 1, 2 }, .{ 3, 2 } };
        var out: Radii = undefined;
        for (&out, r, side) |*o, c, e| o.* = .{ @max(0, c[0] - by[e[0]]), @max(0, c[1] - by[e[1]]) };
        return out;
    }

    fn shrunk(r: Rect, by: [4]f32) Rect {
        return .{ .x = r.x + by[3], .y = r.y + by[0], .w = @max(0, r.w - by[1] - by[3]), .h = @max(0, r.h - by[0] - by[2]) };
    }

    /// The boxes one box is made of.
    const Frame = struct {
        border: Rect,
        widths: [4]f32 = @splat(0),
        padding: [4]f32 = @splat(0),
        radius: Radii,

        fn at(f: *const Frame, k: props.Kw) struct { Rect, Radii } {
            if (k != .padding_box and k != .content_box) return .{ f.border, f.radius };
            var by = f.widths;
            if (k == .content_box) for (&by, f.padding) |*o, p| {
                o.* += p;
            };
            return .{ shrunk(f.border, by), inner(f.radius, by) };
        }
    };

    fn picture(b: *Builder, l: *const css.Layer, f: *const Frame, current: Color, node: dom.NodeId) Allocator.Error!void {
        const area = f.at(l.clip);
        if (area[0].w <= 0 or area[0].h <= 0) return;
        const g = try b.arena.create(Background);
        g.* = .{ .layer = l.*, .origin = f.at(l.origin)[0], .radius = area[1], .current = current };
        try b.add(area[0], .{ .background = g }, node);
    }

    fn decorate(b: *Builder, id: BoxId, x: f32, y: f32) Allocator.Error!void {
        const n = b.t.get(id);
        const s = n.style;
        if (n.anonymous or n.kind == .text or n.kind == .column) return;
        var r: Rect = .{ .x = x, .y = y + n.caption_top, .w = n.w, .h = n.h - n.caption_top - n.caption_bottom };
        const legend = b.legendOf(n);
        if (legend) |l| {
            // The upper border runs through the middle of the legend.
            const down = @max(0, (l.h - n.border[0]) / 2);
            r.y += down;
            r.h -= down;
        }
        const visible = s.visibility == .visible;
        if (visible and n.node != b.canvas_from) {
            const f: Frame = .{ .border = r, .widths = n.border, .padding = n.padding, .radius = radii(s, r.w, r.h) };
            if (s.background_clip == .text and (s.background_color.a != 0 or s.background_layers.len > 0)) {
                const whole = try b.push(.{ .box = r, .cut = true });
                try b.boxPaint(s, &f, n.node);
                const shapes = try b.push(.{ .box = r, .meet = .keep });
                try b.stencils(id, x, y, 0);
                try b.pop(shapes);
                try b.pop(whole);
            } else try b.boxPaint(s, &f, n.node);
        }
        if (legend) |l| {
            if (visible) try b.bordersAround(n, s, r, .{ .x = x + l.x, .y = y + l.y, .w = l.w, .h = l.h });
        } else if (visible) try b.borders(n, s, r);
        if (visible and n.kind == .block and s.native and !n.pseudo and n.node != dom.none and b.doc.isHtml(n.node, .select) and b.doc.attr(n.node, "multiple") == null) {
            const room = box.menu_room[1];
            const in: Rect = .{ .x = r.x + r.w - n.border[1] - room, .y = r.y + n.border[0], .w = room, .h = r.h - n.border[0] - n.border[2] };
            if (in.h > 0 and r.w > room) try b.add(in, .{ .control = .{ .kind = .arrow, .disabled = b.doc.isDisabled(n.node), .dark = b.dark, .ink = s.color } }, n.node);
        }
        if (visible) try b.outline(s, r, n.node);
        // With scripts, anything may be waiting for a click.
        if (n.node != dom.none and visible and (b.doc.heap != null or b.doc.isHtml(n.node, .a) and b.doc.attr(n.node, "href") != null)) try b.add(r, .hit, n.node);
        if (n.has_marker and visible) try b.marker(n, x, y);
    }

    /// The box of the legend on the border of a fieldset, relative to the fieldset.
    fn legendOf(b: *const Builder, n: *const box.Box) ?Rect {
        if (n.first == none or !b.t.get(n.first).legend) return null;
        const holder = b.t.get(n.first);
        if (holder.first == none) return null;
        const l = b.t.get(holder.first);
        return .{ .x = holder.x + l.x, .y = holder.y + l.y, .w = l.w, .h = l.h };
    }

    /// The borders with a gap where `gap` stands: what lies left of it, right of it and below.
    fn bordersAround(b: *Builder, n: *const box.Box, s: *const Style, r: Rect, gap: Rect) Allocator.Error!void {
        const end = r.y + r.h;
        const under = gap.y + gap.h;
        const saved = b.clip;
        defer b.clip = saved;
        for ([_]Rect{
            .{ .x = r.x, .y = r.y, .w = gap.x - r.x, .h = r.h },
            .{ .x = gap.x + gap.w, .y = r.y, .w = r.x + r.w - gap.x - gap.w, .h = r.h },
            .{ .x = gap.x, .y = under, .w = gap.w, .h = end - under },
        }) |part| {
            if (part.w <= 0 or part.h <= 0) continue;
            try b.clips.append(b.gpa, .{ .parent = saved, .rect = part });
            b.clip = @intCast(b.clips.items.len - 1);
            try b.borders(n, s, r);
        }
    }

    fn boxPaint(b: *Builder, s: *const Style, f: *const Frame, node: dom.NodeId) Allocator.Error!void {
        const r = f.border;
        if (r.w <= 0 or r.h <= 0) return;
        var i = s.shadows.len;
        while (i > 0) {
            i -= 1;
            const q = s.shadows[i];
            const c = q.color orelse s.color;
            if (q.inset or c.a == 0 or r.w + 2 * q.spread <= 0 or r.h + 2 * q.spread <= 0) continue;
            var most: f32 = 0;
            for (f.radius) |x| most = @max(most, @max(x[0], x[1]));
            if (most > 0) most = @max(0, most + q.spread);
            try b.add(.{ .x = r.x + q.x - q.spread, .y = r.y + q.y - q.spread, .w = r.w + 2 * q.spread, .h = r.h + 2 * q.spread }, .{ .shadow = .{ .color = c, .radius = most, .blur = q.blur, .hole = if (s.background_color.a < 255) .{ .rect = r, .radius = f.radius } else null } }, node);
        }
        if (s.background_color.a != 0) {
            const at = f.at(s.background_clip);
            if (at[0].w > 0 and at[0].h > 0) try b.add(at[0], .{ .fill = .{ .color = s.background_color, .radius = at[1] } }, node);
        }
        i = s.background_layers.len;
        while (i > 0) {
            i -= 1;
            try b.picture(&s.background_layers[i], f, s.color, node);
        }
        i = s.shadows.len;
        while (i > 0) {
            i -= 1;
            const q = s.shadows[i];
            const c = q.color orelse s.color;
            if (!q.inset or c.a == 0) continue;
            const in = f.at(.padding_box);
            if (in[0].w <= 0 or in[0].h <= 0) continue;
            const cut = try b.push(.{ .box = in[0], .radius = in[1], .round = true });
            const blurs = [1]effects.Filter{.{ .blur = q.blur / 2 }};
            const soft = if (q.blur > 0) try b.push(.{ .box = in[0], .filters = try b.arena.dupe(effects.Filter, &blurs) }) else null;
            var hole = shrunk(in[0], @splat(q.spread));
            hole.x += q.x;
            hole.y += q.y;
            // The blur needs paint to draw from beyond the box.
            try b.add(grown(in[0], q.blur * 2), .{ .ring = .{ .color = c, .hole = hole, .radius = inner(in[1], @splat(q.spread)) } }, node);
            if (soft) |o| try b.pop(o);
            try b.pop(cut);
        }
    }

    /// The letters inside a box, wherever they fall, as shapes.
    fn stencils(b: *Builder, id: BoxId, x: f32, y: f32, depth: usize) Allocator.Error!void {
        if (depth > 200) return;
        const lines = b.t.linesOf(id);
        for (lines) |*l| for (b.t.fragsOf(l)) |f| {
            b.work += 1;
            const n = b.t.get(f.box);
            const o = b.inlineOffset(if (f.kind == .atomic) n.parent else f.box);
            switch (f.kind) {
                .text => if (n.style.visibility == .visible) try b.letters(n.style, f, x, y, o, Color.black, .{ 0, 0 }),
                .atomic => try b.stencils(f.box, x + f.x + o[0], y + f.y + o[1], depth + 1),
                .inline_box => {},
            }
        };
        if (lines.len > 0) return;
        var c = b.t.get(id).first;
        while (c != none) : (c = b.t.get(c).next) {
            const k = b.t.get(c);
            if (k.kind == .text or k.kind == .column or k.inline_level) continue;
            try b.stencils(c, x + k.x, y + k.y, depth + 1);
        }
    }

    fn letters(b: *Builder, s: *const Style, f: box.Frag, x: f32, y: f32, o: [2]f32, c: Color, by: [2]f32) Allocator.Error!void {
        try b.add(.{ .x = x + f.x + o[0] + by[0], .y = y + f.y + o[1] + by[1], .w = f.w, .h = f.h }, .{ .stencil = .{
            .s = f.text,
            .font = inline_.fontOf(s),
            .size = s.font_size,
            .color = c,
            .baseline = y + f.baseline + o[1] + by[1],
            .spacing = s.letter_spacing,
            .space_extra = f.space_extra + s.word_spacing,
            .generated = true,
        } }, dom.none);
    }

    /// The outline of a box, which takes no room and does not make the page any larger. Only pages
    /// with scripts have a focus to show.
    fn outline(b: *Builder, s: *const Style, r: Rect, node: dom.NodeId) Allocator.Error!void {
        const o = s.outline;
        if (b.doc.heap == null or o.style == .none or r.w <= 0 or r.h <= 0) return;
        const auto = o.style == .auto;
        const width = if (auto) @max(2, o.width) else o.width;
        const color = o.color orelse if (auto) (if (b.dark) Color.hex(0x99c8ff) else Color.hex(0x005fcc)) else s.color;
        if (width <= 0 or color.a == 0) return;
        // The browser's ring lies half on the box's own edge.
        const by = width + @max(if (auto) o.offset - 1 else o.offset, -@min(r.w, r.h) / 2);
        const e = try b.arena.create(Border);
        e.* = .{ .widths = @splat(width), .colors = @splat(color), .styles = @splat(if (auto) .solid else o.style), .radius = radii(s, r.w, r.h) };
        for (&e.radius) |*c| for (c) |*v| {
            if (v.* > 0) v.* = @max(0, v.* + by);
        };
        const c = b.clips.items[b.clip];
        const size = [2]f32{ b.right, b.bottom };
        try b.add(grown(r, by), .{ .border = e }, node);
        b.clips.items[b.clip].content_w = c.content_w;
        b.clips.items[b.clip].content_h = c.content_h;
        b.right, b.bottom = size;
    }

    fn borders(b: *Builder, n: *const box.Box, s: *const Style, r: Rect) Allocator.Error!void {
        var widths = n.border;
        if (n.kind == .row or n.kind == .row_group) {
            // Row borders exist only in tables with collapsed borders.
            if (!s.collapse) return;
            for (&widths, s.border) |*w, e| w.* = if (e.style == .none or e.style == .hidden) 0 else e.width;
        }
        // A table held shorter than its captions has no room left for a border.
        if (r.w <= 0 or r.h <= 0 or widths[0] + widths[1] + widths[2] + widths[3] <= 0) return;
        const e = try b.arena.create(Border);
        e.* = .{ .widths = widths, .colors = undefined, .styles = undefined, .radius = radii(s, r.w, r.h) };
        for (0..4) |i| {
            e.colors[i] = s.borderColor(i);
            e.styles[i] = s.border[i].style;
        }
        try b.add(r, .{ .border = e }, n.node);
    }

    fn marker(b: *Builder, n: *const box.Box, x: f32, y: f32) Allocator.Error!void {
        const s = n.marker_style orelse n.style;
        const f = b.fonts;
        const font = inline_.fontOf(s);
        const m = f.metrics(font, s.font_size);
        const w = f.width(font, s.font_size, n.text, 0);
        const base = y + if (n.first_baseline >= 0) n.first_baseline else m.ascent;
        // Where browsers put them: a dot by the size of the font, a number a space away.
        const symbol = switch (s.list_type) {
            .disc, .circle, .square, .disclosure_open, .disclosure_closed => s.list_string == null,
            else => false,
        };
        const gap = if (symbol) m.ascent / 2 + 7.75 + w / 2 else w + f.width(font, s.font_size, " ", 0);
        const at = x + n.border[3] + n.padding[3] - gap;
        try b.add(.{ .x = at, .y = base - m.ascent, .w = w, .h = m.ascent + m.descent }, .{ .text = .{ .s = n.text, .font = font, .size = s.font_size, .color = s.color, .baseline = base, .generated = true } }, n.node);
    }

    // ---- painting order ----------------------------------------------------------------------------

    /// Paint a box and everything in it as a unit, its border box at (`x`, `y`).
    fn context(b: *Builder, id: BoxId, x: f32, y: f32, depth: usize) Allocator.Error!void {
        b.work += 1;
        if (depth > 600) return;
        const n = b.t.get(id);
        if (!n.laid_out) return;
        const s = n.style;
        const saved = b.clip;
        defer b.clip = saved;
        if (n.anonymous) return b.inOrder(id, x, y, depth);
        if (s.opacity <= 0.001 or s.clip_hidden) return;
        if (!s.isolates()) return b.inOrder(id, x, y, depth);
        const r: Rect = .{ .x = x, .y = y, .w = n.w, .h = n.h };
        const f: Frame = .{ .border = r, .widths = n.border, .padding = n.padding, .radius = radii(s, r.w, r.h) };
        const whole = try b.push(.{
            .box = r,
            .radius = f.radius,
            .shape = s.shape,
            .matrix = if (s.transform) |t| t.matrix(x, y, r.w, r.h) else null,
            .opacity = s.opacity,
            .cut = s.masks.len > 0,
            .blend = s.blend,
            .filters = s.filters,
            .backdrop = s.backdrop,
            .current = s.color,
        });
        try b.inOrder(id, x, y, depth);
        b.clip = saved;
        try b.mask(s.masks, &f);
        try b.pop(whole);
    }

    /// Cut what the current group holds so far down to its masks.
    fn mask(b: *Builder, layers: []const css.Layer, f: *const Frame) Allocator.Error!void {
        if (layers.len == 0) return;
        const together = for (layers) |*l| {
            if (l.composite != .add) break false;
        } else true;
        if (together) {
            const o = try b.push(.{ .box = f.border, .meet = .keep });
            var i = layers.len;
            while (i > 0) {
                i -= 1;
                try b.picture(&layers[i], f, Color.black, dom.none);
            }
            return b.pop(o);
        }
        // Bottom to top, each says how it combines with those below.
        var i = layers.len;
        while (i > 0) {
            i -= 1;
            const drop = i + 1 < layers.len and (layers[i].composite == .exclude or layers[i].composite == .subtract);
            const o = try b.push(.{ .box = f.border, .meet = if (drop) .drop else .keep });
            try b.picture(&layers[i], f, Color.black, dom.none);
            try b.pop(o);
        }
    }

    fn inOrder(b: *Builder, id: BoxId, x: f32, y: f32, depth: usize) Allocator.Error!void {
        try b.decorate(id, x, y);
        const n = b.t.get(id);
        const s = n.style;
        const before = b.clip;
        if (!try b.enter(id, x, y)) return;
        // Contents are cut to the curve of the corners, not only to the box.
        const f: Frame = .{ .border = .{ .x = x, .y = y, .w = n.w, .h = n.h }, .widths = n.border, .radius = if (n.anonymous) @splat(.{ 0, 0 }) else radii(s, n.w, n.h) };
        const in = f.at(.padding_box);
        const cut = if (b.clip != before and n.first != none and isRound(in[1])) try b.push(.{ .box = in[0], .radius = in[1], .round = true }) else null;
        try b.layered(id, x, y, depth);
        if (cut) |o| try b.pop(o);
    }

    fn layered(b: *Builder, id: BoxId, x: f32, y: f32, depth: usize) Allocator.Error!void {
        const above = b.ownedBy(id);
        var i: usize = 0;
        while (i < above.len and above[i].z < 0) : (i += 1) try b.raised(above[i].id, id, x, y, depth);
        try b.backgrounds(id, x, y, depth);
        try b.floats(id, x, y, depth);
        try b.content(id, x, y, depth);
        while (i < above.len) : (i += 1) try b.raised(above[i].id, id, x, y, depth);
    }

    /// Set the clip for the contents of `id`. False when nothing of them can show.
    fn enter(b: *Builder, id: BoxId, x: f32, y: f32) Allocator.Error!bool {
        const n = b.t.get(id);
        const s = n.style;
        if (n.anonymous or !s.clips() or n.kind == .@"inline") return true;
        // Overflow of the page itself is the window's to scroll.
        if (n.node != dom.none and (b.doc.isHtml(n.node, .html) or b.doc.isHtml(n.node, .body))) return true;
        const r: Rect = .{ .x = x + n.border[3], .y = y + n.border[0], .w = @max(0, n.w - n.border[1] - n.border[3]), .h = @max(0, n.h - n.border[0] - n.border[2]) };
        const cuts_x = s.overflow_x != .visible;
        const cuts_y = s.overflow_y != .visible;
        // The usual way to hide text from sight but not from screen readers.
        if (cuts_x and cuts_y and (r.w <= 1.5 or r.h <= 1.5)) return false;
        const far: f32 = 1e7;
        const scrolls = struct {
            fn f(k: props.Kw) bool {
                return k == .auto or k == .scroll;
            }
        }.f;
        const sx = scrolls(s.overflow_x);
        const sy = scrolls(s.overflow_y);
        const made: Clip = .{
            .parent = b.clip,
            .node = n.node,
            .rect = if (cuts_x and cuts_y or sx or sy) r else if (cuts_x) .{ .x = r.x, .y = -far, .w = r.w, .h = 2 * far } else .{ .x = -far, .y = r.y, .w = 2 * far, .h = r.h },
            .scroller = if (sx or sy) n.node else dom.none,
            .scroll_x = sx,
            .scroll_y = sy,
        };
        // Boxes painted later in the same scroller share its clip, and so its content's size.
        const known = try b.entered.getOrPut(b.gpa, id);
        if (known.found_existing) {
            const k = &b.clips.items[known.value_ptr.*];
            if (k.parent == b.clip and std.meta.eql(k.rect, made.rect)) {
                b.clip = known.value_ptr.*;
                return true;
            }
        }
        try b.clips.append(b.gpa, made);
        b.clip = @intCast(b.clips.items.len - 1);
        known.value_ptr.* = b.clip;
        return true;
    }

    /// Give every positioned box to the box it paints with.
    fn assign(b: *Builder) Allocator.Error!void {
        const t = b.t;
        var c = t.root;
        while (c != none) {
            if (c != t.root and b.positioned(c)) {
                const o = b.ownerOf(c);
                try b.owned.append(b.gpa, .{ .owner = o, .id = c, .z = t.get(c).style.z_index orelse 0, .order = @intCast(b.owned.items.len) });
            }
            if (t.get(c).first != none) {
                c = t.get(c).first;
                continue;
            }
            while (c != none and t.get(c).next == none) c = if (c == t.root) none else t.get(c).parent;
            if (c != none) c = if (c == t.root) none else t.get(c).next;
        }
        std.mem.sort(Positioned, b.owned.items, {}, Positioned.less);
    }

    fn ownedBy(b: *const Builder, id: BoxId) []const Positioned {
        const all = b.owned.items;
        const from = std.sort.lowerBound(Positioned, all, id, struct {
            fn f(want: BoxId, p: Positioned) std.math.Order {
                return std.math.order(want, p.owner);
            }
        }.f);
        var to = from;
        while (to < all.len and all[to].owner == id) to += 1;
        return all[from..to];
    }

    /// The box `id` paints with. With a `z-index` other than 0 that is the nearest stacking
    /// context. Otherwise the nearest box painted as a whole does, since the order comes out the
    /// same, unless that box clips and `id` hangs from something outside it.
    fn ownerOf(b: *Builder, id: BoxId) BoxId {
        const s = b.t.get(id).style;
        var hangs = Hangs.from(s);
        var p = b.t.get(id).parent;
        while (p != none and p != b.t.root) : (p = b.t.get(p).parent) {
            b.work += 1;
            const x = b.t.get(p);
            if (x.anonymous or x.kind == .text) continue;
            if (hangs.endsAt(x.style)) hangs = .no;
            if (x.kind == .@"inline") continue;
            if (b.stacks(p)) return p;
            if ((s.z_index orelse 0) != 0) continue;
            if (b.positioned(p) or (b.isUnit(p) and hangs == .no)) return p;
        }
        return b.t.root;
    }

    /// Whether `z-index` counts only within this box.
    fn stacks(b: *const Builder, id: BoxId) bool {
        const s = b.t.get(id).style;
        return s.isolates() or s.move != null or s.position == .fixed or s.position == .sticky or (s.z_index != null and b.positioned(id));
    }

    /// Which box around it an absolute or fixed box is placed, and so clipped, by.
    const Hangs = enum {
        no,
        positioned,
        window,

        fn from(s: *const Style) Hangs {
            return switch (s.position) {
                .absolute => .positioned,
                .fixed => .window,
                else => .no,
            };
        }

        fn endsAt(h: Hangs, s: *const Style) bool {
            return h == .positioned and s.isPositioned();
        }
    };

    /// Boxes painted as a unit where they stand: floats, inline blocks, items of a flex box
    /// or a grid, clipped boxes and see-through ones. Positioned boxes in them stay in them
    /// unless `ownerOf` says otherwise.
    fn isUnit(b: *const Builder, id: BoxId) bool {
        const x = b.t.get(id);
        if (x.kind == .text or x.kind == .@"inline" or x.anonymous) return false;
        if (x.isFloat() or x.inline_level or x.style.clips() or x.style.isolates() or x.style.clip_hidden) return true;
        if (x.parent == none) return false;
        const p = b.t.get(x.parent).kind;
        return p == .flex or p == .grid;
    }

    /// Paint a positioned descendant of `from`, whose corner is at (`x`, `y`).
    fn raised(b: *Builder, id: BoxId, from: BoxId, x: f32, y: f32, depth: usize) Allocator.Error!void {
        const saved = b.clip;
        defer b.clip = saved;
        // Boxes between the two that cut this one, innermost first, and how far each is from it.
        const Cut = struct { id: BoxId, back: [2]f32 };
        var cuts: std.ArrayList(Cut) = .empty;
        defer cuts.deinit(b.gpa);
        var hangs = Hangs.from(b.t.get(id).style);
        // Add up the offsets between the two.
        var at: [2]f32 = .{ 0, 0 };
        var c = id;
        while (c != from and c != none) {
            const n = b.t.get(c);
            b.work += 1;
            var p = n.parent;
            while (p != none and p != from and b.t.get(p).kind == .@"inline") p = b.t.get(p).parent;
            at[0] += n.x;
            at[1] += n.y;
            if (p != none) {
                const r = relative(n, b.t.get(p));
                at[0] += r[0];
                at[1] += r[1];
            }
            var q = n.parent;
            while (q != p and q != none) : (q = b.t.get(q).parent) {
                if (hangs.endsAt(b.t.get(q).style)) hangs = .no;
            }
            c = p;
            if (p == none or p == from) break;
            const s = b.t.get(p).style;
            if (b.t.get(p).anonymous) continue;
            if (hangs.endsAt(s)) hangs = .no;
            if (hangs != .no) continue;
            if (s.clip_hidden) return;
            if (s.clips()) try cuts.append(b.gpa, .{ .id = p, .back = at });
        }
        const span = at;
        at = .{ x + at[0], y + at[1] };
        var round: std.ArrayList(Opened) = .empty;
        defer round.deinit(b.gpa);
        while (cuts.pop()) |k| {
            const q = [2]f32{ x + span[0] - k.back[0], y + span[1] - k.back[1] };
            const before = b.clip;
            if (!try b.enter(k.id, q[0], q[1])) {
                while (round.pop()) |o| try b.pop(o);
                return;
            }
            const m = b.t.get(k.id);
            const f: Frame = .{ .border = .{ .x = q[0], .y = q[1], .w = m.w, .h = m.h }, .widths = m.border, .radius = radii(m.style, m.w, m.h) };
            const in = f.at(.padding_box);
            if (b.clip != before and isRound(in[1])) try round.append(b.gpa, try b.push(.{ .box = in[0], .radius = in[1], .round = true }));
        }
        const n = b.t.get(id);
        if (n.style.position == .sticky and n.parent != none) {
            const p = b.t.get(n.parent);
            const s = n.style;
            const top = s.inset[0].get(p.h);
            const bottom = s.inset[2].get(p.h);
            if (top != null or bottom != null) {
                const within: Rect = .{ .x = at[0] - n.x, .y = at[1] - n.y + p.border[0] + p.padding[0], .w = p.w, .h = p.h - p.border[0] - p.border[2] - p.padding[0] - p.padding[2] };
                try b.clips.append(b.gpa, .{ .parent = b.clip, .rect = .{ .x = -1e7, .y = -1e7, .w = 2e7, .h = 2e7 }, .sticky = .{ .top = top, .bottom = bottom, .box = .{ .x = at[0], .y = at[1], .w = n.w, .h = n.h }, .within = within } });
                b.clip = @intCast(b.clips.items.len - 1);
            }
        }
        if (n.style.position == .fixed) {
            try b.clips.append(b.gpa, .{ .parent = 0, .rect = .{ .x = -1e7, .y = -1e7, .w = 2e7, .h = 2e7 }, .fixed = true });
            b.clip = @intCast(b.clips.items.len - 1);
        }
        try b.context(id, at[0], at[1], depth + 1);
        while (round.pop()) |o| try b.pop(o);
    }

    fn skip(b: *const Builder, id: BoxId) bool {
        const x = b.t.get(id);
        return x.isAbsolute() or b.positioned(id);
    }

    fn backgrounds(b: *Builder, id: BoxId, x: f32, y: f32, depth: usize) Allocator.Error!void {
        var c = b.t.get(id).first;
        while (c != none) : (c = b.t.get(c).next) {
            const n = b.t.get(c);
            b.work += 1;
            if (b.skip(c) or n.isFloat() or n.inline_level or n.kind == .column or !n.laid_out) continue;
            if (b.isUnit(c)) {
                try b.context(c, x + n.x, y + n.y, depth + 1);
                continue;
            }
            try b.decorate(c, x + n.x, y + n.y);
            if (depth < 1200) try b.backgrounds(c, x + n.x, y + n.y, depth + 1);
        }
    }

    fn floats(b: *Builder, id: BoxId, x: f32, y: f32, depth: usize) Allocator.Error!void {
        var c = b.t.get(id).first;
        while (c != none) : (c = b.t.get(c).next) {
            const n = b.t.get(c);
            if (b.skip(c)) continue;
            if (n.isFloat()) {
                try b.context(c, x + n.x, y + n.y, depth + 1);
            } else if (n.kind == .@"inline") {
                try b.floats(c, x, y, depth + 1);
            } else if (!b.isUnit(c) and n.kind != .text and n.kind != .column and depth < 1200) try b.floats(c, x + n.x, y + n.y, depth + 1);
        }
    }

    fn content(b: *Builder, id: BoxId, x: f32, y: f32, depth: usize) Allocator.Error!void {
        const n = b.t.get(id);
        if (n.kind == .replaced) return b.replaced(id, x, y);
        const lines = b.t.linesOf(id);
        const s = n.style;
        const edge: ?f32 = if (!n.anonymous and s.ellipsis and s.overflow_x != .visible) n.w - n.border[1] - n.padding[1] else null;
        for (lines, 0..) |*l, i| {
            const right = l.x + l.w;
            const short = if (edge) |e| right > e + 0.5 else false;
            if (short or l.cut) try b.shortened(l, n, if (short) edge.? else n.w - n.border[1] - n.padding[1], x, y, depth, i + 1 == lines.len) else try b.line(l, b.t.fragsOf(l), x, y, depth, i + 1 == lines.len);
        }
        if (lines.len > 0) return;
        var c = n.first;
        while (c != none) : (c = b.t.get(c).next) {
            const k = b.t.get(c);
            if (b.skip(c) or k.isFloat() or k.inline_level or b.isUnit(c) or k.kind == .column) continue;
            if (depth < 1200) try b.content(c, x + k.x, y + k.y, depth + 1);
        }
    }

    /// How far relatively positioned inline boxes around `id` move it.
    fn inlineOffset(b: *Builder, id: BoxId) [2]f32 {
        var out: [2]f32 = .{ 0, 0 };
        var p = id;
        while (p != none) : (p = b.t.get(p).parent) {
            const n = b.t.get(p);
            if (n.kind == .text) continue;
            if (n.kind != .@"inline") break;
            b.work += 1;
            const r = relative(n, n);
            out[0] += r[0];
            out[1] += r[1];
        }
        return out;
    }

    /// A line that ends in an ellipsis, cut to end before `edge`.
    fn shortened(b: *Builder, l: *const box.Line, n: *const box.Box, edge: f32, x: f32, y: f32, depth: usize, last: bool) Allocator.Error!void {
        const s = n.style;
        const font = inline_.fontOf(s);
        const dots = "\u{2026}";
        const w = b.fonts.width(font, s.font_size, dots, 0);
        const room = edge - w;
        var kept: std.ArrayList(box.Frag) = .empty;
        defer kept.deinit(b.gpa);
        var end = l.x;
        for (b.t.fragsOf(l)) |f_in| {
            var f = f_in;
            if (f.kind == .inline_box) {
                f.w = @min(f.w, edge - f.x);
                if (f.w > 0) try kept.append(b.gpa, f);
                continue;
            }
            if (f.x + f.w > room) {
                if (f.kind == .atomic or f.x >= room) continue;
                const t = b.t.get(f.box).style;
                var it = text.Iterator.init(b.fonts, inline_.fontOf(t), t.font_size, f.text, t.letter_spacing);
                var fits: usize = 0;
                var wide: f32 = 0;
                while (it.next()) |g| {
                    if (f.x + it.x > room) break;
                    fits = it.utf8.i;
                    if (g.cp != ' ') wide = it.x;
                }
                f.text = std.mem.trimEnd(u8, f.text[0..fits], " ");
                f.w = wide;
                if (f.text.len == 0) continue;
            }
            end = @max(end, f.x + f.w);
            try kept.append(b.gpa, f);
        }
        try b.line(l, kept.items, x, y, depth, last);
        const m = b.fonts.metrics(font, s.font_size);
        if (s.visibility == .visible) try b.add(.{ .x = x + end, .y = y + l.baseline - m.ascent, .w = w, .h = m.ascent + m.descent }, .{ .text = .{ .s = dots, .font = font, .size = s.font_size, .color = s.color, .baseline = y + l.baseline, .generated = true } }, n.node);
    }

    fn line(b: *Builder, l: *const box.Line, frags: []const box.Frag, x: f32, y: f32, depth: usize, last: bool) Allocator.Error!void {
        var last_text: ?usize = null;
        for (frags) |f| {
            b.work += 1;
            const n = b.t.get(f.box);
            const s = n.style;
            switch (f.kind) {
                .atomic => {
                    if (b.skip(f.box)) continue;
                    const o = b.inlineOffset(n.parent);
                    try b.context(f.box, x + f.x + o[0], y + f.y + o[1], depth + 1);
                },
                .inline_box => {
                    if (s.visibility != .visible) continue;
                    const o = b.inlineOffset(f.box);
                    const r: Rect = .{ .x = x + f.x + o[0], .y = y + f.y + o[1], .w = f.w, .h = f.h };
                    const frame: Frame = .{ .border = r, .widths = n.border, .padding = n.padding, .radius = radii(s, r.w, r.h) };
                    if (s.background_clip == .text and (s.background_color.a != 0 or s.background_layers.len > 0)) {
                        const whole = try b.push(.{ .box = r, .cut = true });
                        try b.boxPaint(s, &frame, n.node);
                        const letters_ = try b.push(.{ .box = r, .meet = .keep });
                        for (frags) |k| {
                            if (k.kind != .text or !b.isWithin(k.box, f.box)) continue;
                            const i = b.t.get(k.box);
                            if (i.style.visibility == .visible) try b.letters(i.style, k, x, y, b.inlineOffset(k.box), Color.black, .{ 0, 0 });
                        }
                        try b.pop(letters_);
                        try b.pop(whole);
                    } else try b.boxPaint(s, &frame, n.node);
                    var edge = n.*;
                    if (!f.starts) edge.border[3] = 0;
                    if (!f.ends) edge.border[1] = 0;
                    try b.borders(&edge, s, r);
                    try b.outline(s, r, n.node);
                },
                .text => {
                    if (s.visibility != .visible) continue;
                    if (s.opacity <= 0.001) continue;
                    const o = b.inlineOffset(f.box);
                    // Opacity of an inline element fades its text.
                    const saved = b.alpha;
                    defer b.alpha = saved;
                    const p = b.t.get(n.parent);
                    if (p.kind == .@"inline") b.alpha *= p.style.opacity;
                    if (b.alpha <= 0.001 or (p.kind == .@"inline" and p.style.clip_hidden)) continue;
                    var q = s.text_shadows.len;
                    while (q > 0) {
                        q -= 1;
                        const d = s.text_shadows[q];
                        const c = d.color orelse s.color;
                        if (c.a == 0) continue;
                        const blurs = [1]effects.Filter{.{ .blur = d.blur / 2 }};
                        const soft = if (d.blur > 0) try b.push(.{ .box = .{ .x = x + f.x, .y = y + f.y, .w = f.w, .h = f.h }, .filters = try b.arena.dupe(effects.Filter, &blurs) }) else null;
                        try b.letters(s, f, x, y, o, c, .{ d.x, d.y });
                        if (soft) |g| try b.pop(g);
                    }
                    last_text = b.items.items.len;
                    try b.add(.{ .x = x + f.x + o[0], .y = y + f.y + o[1], .w = f.w, .h = f.h }, .{ .text = .{
                        .s = f.text,
                        .font = inline_.fontOf(s),
                        .size = s.font_size,
                        .color = s.color,
                        .baseline = y + f.baseline + o[1],
                        .spacing = s.letter_spacing,
                        .space_extra = f.space_extra + s.word_spacing,
                        .decoration = s.decoration,
                        .decoration_color = s.decoration_color orelse s.color,
                        .decoration_thick = s.decoration_thick,
                        .decoration_style = s.decoration_style,
                        .underline_offset = s.underline_offset,
                        .space_after = f.space_after,
                        .generated = n.node == dom.none,
                    } }, if (n.node != dom.none) n.node else p.node);
                },
            }
        }
        if (last_text) |i| {
            const t = &b.items.items[i].kind.text;
            t.ends_line = l.hard;
            t.ends_block = last;
        }
    }

    fn isWithin(b: *Builder, id: BoxId, outer: BoxId) bool {
        var p = id;
        while (p != none) : (p = b.t.get(p).parent) {
            b.work += 1;
            if (p == outer) return true;
            const k = b.t.get(p).kind;
            if (k != .@"inline" and k != .text) return false;
        }
        return false;
    }

    fn mixed(d: *const dom.Document, id: dom.NodeId) bool {
        return if (d.controls.get(id)) |c| c.indeterminate else false;
    }

    fn replaced(b: *Builder, id: BoxId, x: f32, y: f32) Allocator.Error!void {
        const n = b.t.get(id);
        if (n.style.visibility != .visible or n.node == dom.none) return;
        const r: Rect = .{
            .x = x + n.border[3] + n.padding[3],
            .y = y + n.border[0] + n.padding[0],
            .w = n.w - n.border[1] - n.border[3] - n.padding[1] - n.padding[3],
            .h = n.h - n.border[0] - n.border[2] - n.padding[0] - n.padding[2],
        };
        if (r.w <= 0 or r.h <= 0) return;
        const e = b.doc.get(n.node);
        if (e.ns == .svg) return b.add(r, .{ .svg = .{ .node = n.node, .style = n.style } }, n.node);
        if (e.ns != .html) return;
        if (e.tag == .input) {
            const kind = b.doc.attr(n.node, "type") orelse "";
            const round = std.ascii.eqlIgnoreCase(kind, "radio");
            if (round or std.ascii.eqlIgnoreCase(kind, "checkbox")) {
                return b.add(r, .{ .control = .{
                    .kind = if (round) .radio else .check,
                    .state = if (!round and mixed(b.doc, n.node)) .mixed else if (b.doc.isChecked(n.node)) .on else .off,
                    .disabled = b.doc.isDisabled(n.node),
                    .dark = b.dark,
                    .accent = n.style.accent,
                } }, n.node);
            }
        }
        if (n.text.len > 0) {
            // The picture is missing: its alternative text goes in the room kept for it.
            const s = n.style;
            const font = inline_.fontOf(s);
            // Shrunk to fit, so a missing logo still reads as its name.
            const wide = b.fonts.width(font, s.font_size, n.text, 0);
            const size = @max(6, s.font_size * @min(1, @min(r.w / @max(1, wide), r.h / (s.font_size * 1.2))));
            const m = b.fonts.metrics(font, size);
            try b.clips.append(b.gpa, .{ .parent = b.clip, .rect = r });
            const saved = b.clip;
            b.clip = @intCast(b.clips.items.len - 1);
            defer b.clip = saved;
            return b.add(r, .{ .text = .{ .s = n.text, .font = font, .size = size, .color = s.color, .baseline = r.y + m.ascent, .generated = true } }, n.node);
        }
        try b.add(r, .{ .image = .{ .node = n.node, .fit = n.style.object_fit, .pos = n.style.object_pos, .radius = inner(radii(n.style, n.w, n.h), .{ n.border[0] + n.padding[0], n.border[1] + n.padding[1], n.border[2] + n.padding[2], n.border[3] + n.padding[3] }) } }, n.node);
    }
};

/// The upright box around `r` once `m` has moved it.
pub fn mapped(m: effects.Matrix, r: Rect) Rect {
    if (r.w <= 0 or r.h <= 0) return .{};
    var lo: [2]f32 = @splat(std.math.inf(f32));
    var hi: [2]f32 = @splat(-std.math.inf(f32));
    for ([4][2]f32{ .{ r.x, r.y }, .{ r.x + r.w, r.y }, .{ r.x, r.y + r.h }, .{ r.x + r.w, r.y + r.h } }) |c| {
        const p = effects.point(m, c[0], c[1]);
        for (0..2) |i| {
            lo[i] = @min(lo[i], values.limit(p[i]));
            hi[i] = @max(hi[i], values.limit(p[i]));
        }
    }
    return .{ .x = lo[0], .y = lo[1], .w = hi[0] - lo[0], .h = hi[1] - lo[1] };
}

/// How far `position: relative` and `translate()` move a box from where layout put it.
pub fn offsetOf(x: *const box.Box, parent: *const box.Box) [2]f32 {
    if (x.anonymous or x.kind == .text) return .{ 0, 0 };
    const s = x.style;
    const move: [2]f32 = if (s.move) |m| .{ m[0].resolve(x.w), m[1].resolve(x.h) } else .{ 0, 0 };
    if (s.position != .relative) return move;
    const dx = if (s.inset[3].get(parent.w)) |l| l else if (s.inset[1].get(parent.w)) |r| -r else 0;
    const dy = if (s.inset[0].get(parent.h)) |tp| tp else if (s.inset[2].get(parent.h)) |bt| -bt else 0;
    return .{ dx + move[0], dy + move[1] };
}

/// Build the display list of a laid-out page. Its memory comes from `arena`.
pub fn build(arena: Allocator, gpa: Allocator, t: *const box.Tree, doc: *const dom.Document, fonts: *const text.Fonts, width: f32, dark: bool) Allocator.Error!List {
    var b: Builder = .{ .arena = arena, .gpa = gpa, .t = t, .doc = doc, .fonts = fonts, .dark = dark };
    defer b.items.deinit(gpa);
    defer b.clips.deinit(gpa);
    defer b.groups.deinit(gpa);
    try b.groups.append(gpa, .{});
    try b.clips.append(gpa, .{ .rect = .{ .x = 0, .y = 0, .w = 1e7, .h = 1e7 } });

    // The background of `html`, or else of `body`, covers the whole page.
    var list: List = .{ .width = width };
    for ([_]dom.Tag{ .html, .body }) |tag| {
        const id = for (t.boxes.items, 0..) |*n, i| {
            if (n.node != dom.none and !n.anonymous and n.kind != .text and doc.isHtml(n.node, tag)) break i;
        } else continue;
        const s = t.boxes.items[id].style;
        if (s.background_color.a == 0 and s.background_layers.len == 0) continue;
        list.canvas = s.background_color;
        const images = try arena.alloc(*const Background, s.background_layers.len);
        for (images, 0..) |*o, i| {
            const g = try arena.create(Background);
            // The renderer fits it to the page, whose size is not known yet.
            g.* = .{ .layer = s.background_layers[images.len - 1 - i], .origin = .{}, .current = s.color };
            o.* = g;
        }
        list.canvas_images = images;
        b.canvas_from = t.boxes.items[id].node;
        break;
    }

    defer b.owned.deinit(gpa);
    defer b.entered.deinit(gpa);
    try b.assign();
    try b.context(t.root, 0, 0, 0);
    list.items = try arena.dupe(Item, b.items.items);
    list.clips = try arena.dupe(Clip, b.clips.items);
    list.groups = try arena.dupe(Group, b.groups.items);
    list.width = @max(width, @ceil(b.right - 0.01));
    list.height = @max(t.get(t.root).h, @ceil(b.bottom - 0.01));
    return list;
}
