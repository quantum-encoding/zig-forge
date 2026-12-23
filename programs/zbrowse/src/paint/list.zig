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
    /// Copying puts a space, or a line break, after this run.
    space_after: bool = false,
    ends_line: bool = false,
    ends_block: bool = false,
    /// Not the page's own text: a list marker or generated content.
    generated: bool = false,
};

pub const Border = struct {
    widths: [4]f32,
    colors: [4]Color,
    styles: [4]props.Kw,
    radius: [4]f32,
};

pub const Background = struct {
    image: props.Image,
    repeat: props.Kw,
    fit: props.Kw,
    size: values.Length,
    pos: [2]values.Length,
    /// `currentcolor` in a gradient.
    current: Color,
};

pub const Item = struct {
    pub const Kind = union(enum) {
        /// Blurred outline of the box behind it, already moved and spread.
        /// `hole` is the box itself when it is see-through: a shadow shows only outside its box.
        shadow: struct { color: Color, radius: f32, blur: f32, hole: ?Rect },
        fill: struct { color: Color, radius: [4]f32 },
        border: *const Border,
        background: *const Background,
        text: Text,
        image: struct { node: dom.NodeId, fit: props.Kw, radius: [4]f32 },
        checkbox: struct { round: bool, checked: bool },
        /// Nothing to draw; a link's box, for the mouse.
        hit,
    };
    rect: Rect,
    kind: Kind,
    /// The element, or the text node, this belongs to.
    node: dom.NodeId = dom.none,
    /// Index of the clip it is drawn under.
    clip: u32 = 0,
    alpha: f32 = 1,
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
};

pub const List = struct {
    items: []const Item = &.{},
    /// Entry 0 is the whole page.
    clips: []const Clip = &.{},
    width: f32 = 0,
    height: f32 = 0,
    /// The page's background, behind everything.
    canvas: Color = Color.transparent,
    canvas_image: ?*const Background = null,
};

const Positioned = struct { id: BoxId, z: i32, order: usize };

const Builder = struct {
    arena: Allocator,
    gpa: Allocator,
    t: *const box.Tree,
    doc: *const dom.Document,
    fonts: *const text.Fonts,
    items: std.ArrayList(Item) = .empty,
    clips: std.ArrayList(Clip) = .empty,
    clip: u32 = 0,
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
        } else if (!c.fixed and k != .shadow) {
            const v = r.intersect(c.rect);
            if (v.w > 0 and v.h > 0) {
                b.right = @max(b.right, v.x + v.w);
                b.bottom = @max(b.bottom, v.y + v.h);
            }
        }
        try b.items.append(b.gpa, .{ .rect = r, .kind = k, .node = node, .clip = b.clip, .alpha = b.alpha });
    }

    fn positioned(b: *const Builder, id: BoxId) bool {
        const x = b.t.get(id);
        return !x.anonymous and x.kind != .@"inline" and x.kind != .text and x.style.isPositioned();
    }

    /// How far `position: relative` and `translate()` move a box. Sticky boxes stay where they are.
    fn relative(x: *const box.Box, parent: *const box.Box) [2]f32 {
        return offsetOf(x, parent);
    }

    // ---- one box's own decorations -------------------------------------------------------------

    fn radii(s: *const Style, w: f32, h: f32) [4]f32 {
        var out: [4]f32 = undefined;
        const side = @max(0, @min(w, h));
        for (&out, s.radius) |*o, r| o.* = std.math.clamp(r.resolve(side), 0, side / 2);
        return out;
    }

    fn backgroundOf(b: *Builder, s: *const Style) Allocator.Error!*const Background {
        const g = try b.arena.create(Background);
        g.* = .{ .image = s.background_image, .repeat = s.background_repeat, .fit = s.background_fit, .size = s.background_size, .pos = s.background_pos, .current = s.color };
        return g;
    }

    fn decorate(b: *Builder, id: BoxId, x: f32, y: f32) Allocator.Error!void {
        const n = b.t.get(id);
        const s = n.style;
        if (n.anonymous or n.kind == .text or n.kind == .column) return;
        const r: Rect = .{ .x = x, .y = y + n.caption_top, .w = n.w, .h = n.h - n.caption_top - n.caption_bottom };
        const visible = s.visibility == .visible;
        if (visible and n.node != b.canvas_from) try b.boxPaint(s, r, n.node);
        if (visible) try b.borders(n, s, r);
        if (n.node != dom.none and b.doc.isHtml(n.node, .a) and b.doc.attr(n.node, "href") != null) try b.add(r, .hit, n.node);
        if (n.has_marker and visible) try b.marker(n, x, y);
    }

    fn boxPaint(b: *Builder, s: *const Style, r: Rect, node: dom.NodeId) Allocator.Error!void {
        // Without its mask an icon would be a solid block, so it is left out.
        if (r.w <= 0 or r.h <= 0 or s.masked) return;
        var i = s.shadows.len;
        while (i > 0) {
            i -= 1;
            const q = s.shadows[i];
            const c = q.color orelse s.color;
            if (c.a == 0 or r.w + 2 * q.spread <= 0 or r.h + 2 * q.spread <= 0) continue;
            const radius = radii(s, r.w, r.h);
            try b.add(.{ .x = r.x + q.x - q.spread, .y = r.y + q.y - q.spread, .w = r.w + 2 * q.spread, .h = r.h + 2 * q.spread }, .{ .shadow = .{ .color = c, .radius = @max(@max(radius[0], radius[1]), @max(radius[2], radius[3])), .blur = q.blur, .hole = if (s.background_color.a < 255) r else null } }, node);
        }
        if (s.background_color.a != 0) try b.add(r, .{ .fill = .{ .color = s.background_color, .radius = radii(s, r.w, r.h) } }, node);
        if (s.background_image != .none) try b.add(r, .{ .background = try b.backgroundOf(s) }, node);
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
        const s = n.style;
        const f = b.fonts;
        const font = inline_.fontOf(s);
        const m = f.metrics(font, s.font_size);
        const w = f.width(font, s.font_size, n.text, 0);
        const base = y + if (n.first_baseline >= 0) n.first_baseline else m.ascent;
        // Browsers leave about half an em between the marker and the item.
        const at = x + n.border[3] + n.padding[3] - w - s.font_size * 0.45;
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
        const saved = .{ b.alpha, b.clip };
        defer {
            b.alpha = saved[0];
            b.clip = saved[1];
        }
        if (!n.anonymous) {
            if (s.opacity <= 0.001 or s.clip_hidden) return;
            b.alpha *= s.opacity;
        }
        try b.decorate(id, x, y);
        if (!try b.enter(id, x, y)) return;
        var above: std.ArrayList(Positioned) = .empty;
        defer above.deinit(b.gpa);
        try b.gather(id, &above);
        std.mem.sort(Positioned, above.items, {}, struct {
            fn less(_: void, p: Positioned, q: Positioned) bool {
                return if (p.z != q.z) p.z < q.z else p.order < q.order;
            }
        }.less);
        var i: usize = 0;
        while (i < above.items.len and above.items[i].z < 0) : (i += 1) try b.raised(above.items[i].id, id, x, y, depth);
        try b.backgrounds(id, x, y, depth);
        try b.floats(id, x, y, depth);
        try b.content(id, x, y, depth);
        while (i < above.items.len) : (i += 1) try b.raised(above.items[i].id, id, x, y, depth);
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
        try b.clips.append(b.gpa, .{
            .parent = b.clip,
            .node = n.node,
            .rect = if (cuts_x and cuts_y or sx or sy) r else if (cuts_x) .{ .x = r.x, .y = -far, .w = r.w, .h = 2 * far } else .{ .x = -far, .y = r.y, .w = 2 * far, .h = r.h },
            .scroller = if (sx or sy) n.node else dom.none,
            .scroll_x = sx,
            .scroll_y = sy,
        });
        b.clip = @intCast(b.clips.items.len - 1);
        return true;
    }

    /// Positioned descendants that paint after the rest, outermost ones only.
    fn gather(b: *Builder, id: BoxId, out: *std.ArrayList(Positioned)) Allocator.Error!void {
        var c = b.t.get(id).first;
        while (c != none) : (c = b.t.get(c).next) {
            const x = b.t.get(c);
            b.work += 1;
            if (b.positioned(c)) {
                try out.append(b.gpa, .{ .id = c, .z = x.style.z_index orelse 0, .order = out.items.len });
            } else if (!b.isUnit(c)) try b.gather(c, out);
        }
    }

    /// Boxes painted as a unit where they stand: floats, inline blocks, clipped boxes and
    /// see-through ones. Their positioned descendants stay inside them.
    fn isUnit(b: *const Builder, id: BoxId) bool {
        const x = b.t.get(id);
        if (x.kind == .text or x.kind == .@"inline" or x.anonymous) return false;
        return x.isFloat() or x.inline_level or x.style.clips() or x.style.opacity < 1 or x.style.clip_hidden;
    }

    /// Paint a positioned descendant of `from`, whose corner is at (`x`, `y`).
    fn raised(b: *Builder, id: BoxId, from: BoxId, x: f32, y: f32, depth: usize) Allocator.Error!void {
        var at: [2]f32 = .{ x, y };
        // Add up the offsets between the two.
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
            c = p;
        }
        const n = b.t.get(id);
        const saved = b.clip;
        defer b.clip = saved;
        if (n.style.position == .fixed) {
            try b.clips.append(b.gpa, .{ .parent = 0, .rect = .{ .x = -1e7, .y = -1e7, .w = 2e7, .h = 2e7 }, .fixed = true });
            b.clip = @intCast(b.clips.items.len - 1);
        }
        try b.context(id, at[0], at[1], depth + 1);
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
        for (lines, 0..) |*l, i| try b.line(l, x, y, depth, i + 1 == lines.len);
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

    fn line(b: *Builder, l: *const box.Line, x: f32, y: f32, depth: usize, last: bool) Allocator.Error!void {
        const frags = b.t.fragsOf(l);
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
                    try b.boxPaint(s, r, n.node);
                    var edge = n.*;
                    if (!f.starts) edge.border[3] = 0;
                    if (!f.ends) edge.border[1] = 0;
                    try b.borders(&edge, s, r);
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
        if (e.ns != .html) return;
        if (e.tag == .input) {
            const kind = b.doc.attr(n.node, "type") orelse "";
            const round = std.ascii.eqlIgnoreCase(kind, "radio");
            if (round or std.ascii.eqlIgnoreCase(kind, "checkbox")) {
                return b.add(r, .{ .checkbox = .{ .round = round, .checked = b.doc.attr(n.node, "checked") != null } }, n.node);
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
        try b.add(r, .{ .image = .{ .node = n.node, .fit = n.style.object_fit, .radius = radii(n.style, r.w, r.h) } }, n.node);
    }
};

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
pub fn build(arena: Allocator, gpa: Allocator, t: *const box.Tree, doc: *const dom.Document, fonts: *const text.Fonts, width: f32) Allocator.Error!List {
    var b: Builder = .{ .arena = arena, .gpa = gpa, .t = t, .doc = doc, .fonts = fonts };
    defer b.items.deinit(gpa);
    defer b.clips.deinit(gpa);
    try b.clips.append(gpa, .{ .rect = .{ .x = 0, .y = 0, .w = 1e7, .h = 1e7 } });

    // The background of `html`, or else of `body`, covers the whole page.
    var list: List = .{ .width = width };
    for ([_]dom.Tag{ .html, .body }) |tag| {
        const id = for (t.boxes.items, 0..) |*n, i| {
            if (n.node != dom.none and !n.anonymous and n.kind != .text and doc.isHtml(n.node, tag)) break i;
        } else continue;
        const s = t.boxes.items[id].style;
        if (s.background_color.a == 0 and s.background_image == .none) continue;
        list.canvas = s.background_color;
        if (s.background_image != .none) list.canvas_image = try b.backgroundOf(s);
        b.canvas_from = t.boxes.items[id].node;
        break;
    }

    try b.context(t.root, 0, 0, 0);
    list.items = try arena.dupe(Item, b.items.items);
    list.clips = try arena.dupe(Clip, b.clips.items);
    list.width = @max(width, @ceil(b.right - 0.01));
    list.height = @max(t.get(t.root).h, @ceil(b.bottom - 0.01));
    return list;
}
