//! `zbrowse check`: faults in a laid-out page, each tied to an element. Every rule leans towards
//! silence: what cannot be decided, such as text over a picture, is counted and not guessed.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("zbrowse_core");
const describe = @import("describe.zig");
const Session = @import("session.zig").Session;
const Outcome = @import("session.zig").Outcome;
const dom = core.dom;
const Rect = core.list.Rect;
const Color = core.values.Color;
const View = describe.View;
const Page = core.page.Page;

/// A note is worth knowing and no fault; it changes neither the verdict nor the exit code.
pub const Level = enum { @"error", warning, note };

pub const Finding = struct {
    rule: []const u8,
    level: Level,
    /// The tool's own words, never the page's.
    message: []const u8,
    /// From the page.
    selector: []const u8 = "",
    page_text: []const u8 = "",
    box: Rect = .{},
    line: usize = 0,
    /// Widths it was seen at, as bits.
    widths: u32 = 0,
    /// Findings of one rule with the same group are one design choice, told once with the number
    /// of elements it touches.
    group: []const u8 = "",
    count: usize = 1,
    /// Elements counted at the width being looked at.
    tally: usize = 1,
    tally_bit: u32 = 0,
};

pub const Gap = struct { what: []const u8, effect: []const u8, count: usize, selector: []const u8 = "", page_text: []const u8 = "" };

pub const limits = struct {
    pub const max_per_rule = 25;
    pub const max_links = 150;
};

pub const Checker = struct {
    a: Allocator,
    v: *const View,
    width: f32,
    bit: u32,
    out: *std.ArrayList(Finding),
    /// Text whose background is a picture or gradient, so its contrast is unknown.
    unjudged: usize = 0,

    fn add(c: *Checker, f_in: Finding) !void {
        var f = f_in;
        f.widths = c.bit;
        f.tally_bit = c.bit;
        var n: usize = 0;
        for (c.out.items) |*o| {
            if (!std.mem.eql(u8, o.rule, f.rule)) continue;
            if (f.group.len > 0 and std.mem.eql(u8, o.group, f.group)) {
                o.widths |= c.bit;
                o.tally = if (o.tally_bit == c.bit) o.tally + 1 else 1;
                o.tally_bit = c.bit;
                o.count = @max(o.count, o.tally);
                // The worst of them speaks for all.
                if (@intFromEnum(f.level) < @intFromEnum(o.level)) o.level = f.level;
                return;
            }
            if (f.group.len > 0) {
                n += 1;
                continue;
            }
            // One line for an element, whichever piece of its text showed the fault first.
            if (std.mem.eql(u8, o.selector, f.selector) and (f.selector.len > 0 or std.mem.eql(u8, o.page_text, f.page_text)) and (!std.mem.eql(u8, f.rule, "html") or std.mem.eql(u8, o.message, f.message))) {
                o.widths |= c.bit;
                return;
            }
            n += 1;
        }
        if (n < limits.max_per_rule) try c.out.append(c.a, f);
    }

    fn at(c: *Checker, node: dom.NodeId, rule: []const u8, level: Level, message: []const u8, text: []const u8) !void {
        try c.add(.{ .rule = rule, .level = level, .message = message, .selector = try c.v.selector(node), .page_text = text, .box = c.v.rect(node), .line = c.v.line(node) });
    }

    fn group(c: *Checker, node: dom.NodeId, rule: []const u8, level: Level, message: []const u8, text: []const u8, name: []const u8) !void {
        try c.add(.{ .rule = rule, .level = level, .message = message, .selector = try c.v.selector(node), .page_text = text, .box = c.v.rect(node), .line = c.v.line(node), .group = name });
    }

    /// What elements made alike have in common: their tag and classes, or, without any, those
    /// of the nearest element that has some.
    fn component(c: *Checker, node: dom.NodeId) ![]const u8 {
        const d = &c.v.p.doc;
        var out: []const u8 = d.get(node).data;
        var n = node;
        for (0..4) |_| {
            if (n == dom.none or d.get(n).kind != .element) break;
            const class = std.mem.trim(u8, d.attr(n, "class") orelse "", " \t\n");
            if (class.len > 0) return c.say("{s}.{s}", .{ out, class[0..@min(class.len, 300)] });
            n = d.get(n).parent;
            if (n != dom.none) out = try c.say("{s}<{s}", .{ out, d.get(n).data });
        }
        return out;
    }

    /// Sentences to be read, rather than labels, captions or the small print of a footer.
    fn isBodyText(c: *Checker, node: dom.NodeId) bool {
        const d = &c.v.p.doc;
        var n = node;
        while (n != dom.none and d.get(n).kind == .element) : (n = d.get(n).parent) {
            if (d.get(n).ns != .html) return false;
            switch (d.get(n).tag) {
                .footer, .nav, .aside, .small, .figcaption, .caption, .button, .label, .pre, .code, .table, .h1, .h2, .h3, .h4, .h5, .h6 => return false,
                else => {},
            }
        }
        const words = d.textContent(node, c.a) catch return false;
        const said = std.mem.trim(u8, words, " \t\n");
        return said.len >= 80 and std.mem.count(u8, said, " ") >= 12;
    }

    fn say(c: *Checker, comptime fmt: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(c.a, fmt, args);
    }

    fn tidy(c: *Checker, s: []const u8) ![]const u8 {
        return c.a.dupe(u8, s[0..@min(s.len, 400)]);
    }

    /// Faults that depend on the width.
    pub fn layout(c: *Checker) !void {
        try c.overflow();
        try c.clipped();
        try c.overlap();
        try c.reading();
    }

    /// The part of an item that shows, where it ends up on the page.
    fn clipOf(c: *const Checker, i: *const core.list.Item) Rect {
        const l = &c.v.p.display;
        var r = i.rect;
        var k = i.clip;
        var g = i.group;
        while (true) {
            const stop = l.groups[g].clip;
            while (k != stop and k != 0) : (k = l.clips[k].parent) if (!l.clips[k].fixed) {
                r = r.intersect(l.clips[k].rect);
            };
            if (g == 0) return r;
            if (l.groups[g].matrix) |m| r = core.list.mapped(m, r);
            g = l.groups[g].parent;
        }
    }

    /// Painted as it stands, not cut away, blurred or recoloured by a group around it.
    fn isPlain(c: *const Checker, i: *const core.list.Item) bool {
        const l = &c.v.p.display;
        var g = i.group;
        while (g != 0) : (g = l.groups[g].parent) {
            const x = &l.groups[g];
            if (x.cut or x.shape != null or x.filters.len > 0 or x.meet != .over) return false;
        }
        return true;
    }

    fn cut(c: *const Checker, node: dom.NodeId) bool {
        const d = &c.v.p.doc;
        var n = d.get(node).parent;
        while (n != dom.none) : (n = d.get(n).parent) {
            if (d.isHtml(n, .body) or d.isHtml(n, .html)) return false;
            const s = c.v.p.styles.of[n] orelse continue;
            if (s.clips() or s.clip_hidden or s.position == .fixed) return true;
        }
        return false;
    }

    /// Sideways scrolling, and text lost where the page forbids it. Only what a visitor would
    /// meet counts: nothing that any box around it clips, and no decoration.
    fn overflow(c: *Checker) !void {
        const d = &c.v.p.doc;
        const l = &c.v.p.display;
        const edge = c.width + 1;
        const hides = for ([_]dom.NodeId{ d.find(.body), d.find(.html) }) |n| {
            if (n != dom.none) if (c.v.p.styles.of[n]) |s| if (s.overflow_x == .hidden or s.overflow_x == .clip) break true;
        } else false;
        var told = false;
        if (!hides) for (d.nodes.items, 0..) |*n, i| {
            const id: dom.NodeId = @intCast(i);
            if (n.kind != .element) continue;
            const r = c.v.rects[i];
            const s = c.v.p.styles.of[i] orelse continue;
            if (r.w <= 0 or r.x + r.w <= edge or s.visibility != .visible or s.position == .fixed) continue;
            // The outermost element that sticks out is the one to fix.
            const up = n.parent;
            if (up != dom.none and d.get(up).kind == .element) {
                const q = c.v.rects[up];
                if (q.w > 0 and q.x + q.w > edge) continue;
            }
            if (c.cut(id)) continue;
            told = true;
            if (c.doubt(id)) {
                try c.group(id, "overflow", .note, unsure, "", "unsure");
                continue;
            }
            try c.at(id, "overflow", .@"error", try c.say("runs {d:.0} px past the right edge of a {d:.0} px wide page, so the page scrolls sideways", .{ r.x + r.w - c.width, c.width }), "");
        };
        var widest: ?*const core.list.Item = null;
        for (l.items) |*i| {
            if (i.clip != 0 or i.group != 0) continue;
            const right = i.rect.x + i.rect.w;
            if (right <= edge) continue;
            if (i.kind != .text or i.kind.text.generated) {
                switch (i.kind) {
                    .fill, .border, .background, .image, .svg => if (widest == null or right > widest.?.rect.x + widest.?.rect.w) {
                        widest = i;
                    },
                    else => {},
                }
                continue;
            }
            // Text put wholly outside is a drawer or a slide waiting its turn.
            if (hides and i.rect.x >= c.width - 2) continue;
            const e = c.v.element(i.node);
            const r = c.v.rects[e];
            if (!hides and r.x + r.w > edge or c.cut(e) or hides and c.placed(e)) continue;
            told = true;
            try c.at(e, "overflow", .@"error", try c.say("holds text that runs {d:.0} px past the right edge of a {d:.0} px wide page, {s}", .{ right - c.width, c.width, if (hides) "and is cut off there" else "so the page scrolls sideways" }), try c.tidy(i.kind.text.s));
        }
        // Decoration is no fault of the content, but it may still make the page wider.
        if (!told and !hides) if (widest) |i| {
            const e = c.v.element(i.node);
            if (e != dom.none and !c.cut(e)) try c.at(e, "wide-decoration", .note, try c.say("draws {d:.0} px past the right edge of a {d:.0} px wide page, by a ::before or ::after most likely; if nothing clips it the page scrolls sideways", .{ i.rect.x + i.rect.w - c.width, c.width }), "");
        };
    }

    /// Whether an element, or one around it, is taken out of the flow or moved: things put over
    /// the edge on purpose, as in marquees and sliders.
    fn placed(c: *const Checker, node: dom.NodeId) bool {
        const d = &c.v.p.doc;
        var n = node;
        while (n != dom.none) : (n = d.get(n).parent) if (c.v.p.styles.of[n]) |s| {
            if (s.outOfFlow() or s.transform != null or s.move != null) return true;
        };
        return false;
    }

    fn clipped(c: *Checker) !void {
        const l = &c.v.p.display;
        for (l.clips, 0..) |*k, n| {
            if (k.node == dom.none or k.scroller != dom.none) continue;
            const s = c.v.p.styles.get(k.node) orelse continue;
            if (s.ellipsis or s.clamp > 0) continue;
            switch (c.v.p.doc.get(k.node).tag) {
                .input, .select, .textarea, .button => continue,
                else => {},
            }
            var shown = false;
            var lost: ?*const core.list.Item = null;
            for (l.items) |*i| {
                if (i.clip != n or i.kind != .text or i.kind.text.generated or i.rect.w <= 0) continue;
                const r = i.rect.intersect(k.rect);
                // Descenders and line spacing may cross the edge unseen.
                const down = i.rect.y + i.rect.h * 0.82 > k.rect.y + k.rect.h;
                const side = r.w > 0 and i.rect.x + i.rect.w > k.rect.x + k.rect.w + 3;
                if (r.w > 0 and r.h > i.rect.h * 0.8 and !side) shown = true;
                if ((down or side) and lost == null) lost = i;
            }
            if (lost) |i| if (shown and !hidden(&c.v.p.doc, k.node)) {
                // Text cut by its own box is lost; a panel cropped by a window around it is
                // usually meant to be.
                var near = c.v.element(i.node);
                while (near != dom.none and near != k.node) : (near = c.v.p.doc.get(near).parent) if (c.v.p.styles.of[near]) |x| if (x.display != .@"inline") break;
                // A box as high as it need be up to some limit is a teaser.
                const cropped = s.max_height.kind == .len;
                try c.at(k.node, "clipped-text", if (cropped) .note else if (near == k.node) .@"error" else .warning, if (cropped) "is cropped to its `max-height`, on purpose most likely, and hides the rest of its text" else "hides part of its text: the box is too small for it and overflow is hidden", try c.tidy(i.kind.text.s));
            };
        }
    }

    fn opaquePicture(c: *const Checker, node: dom.NodeId, known: *std.AutoHashMapUnmanaged(dom.NodeId, bool)) bool {
        const g = known.getOrPut(c.a, node) catch return false;
        if (!g.found_existing) {
            const pics = c.v.p.pictures();
            g.value_ptr.* = if (pics.by_node(pics.ctx, node)) |img| img.isOpaque() else false;
        }
        return g.value_ptr.*;
    }

    fn overlap(c: *Checker) !void {
        const l = &c.v.p.display;
        const Spot = struct { i: usize, r: Rect, fixed: bool, noted: bool = false };
        var spots: std.ArrayList(Spot) = .empty;
        var covers: std.ArrayList(Spot) = .empty;
        var seen_through: std.AutoHashMapUnmanaged(dom.NodeId, bool) = .empty;
        for (l.items, 0..) |*i, n| {
            const alpha = l.alphaOf(i);
            if (alpha < 0.1) continue;
            const r = c.clipOf(i);
            // What lies past the right edge is the business of `overflow`.
            if (r.w < 2 or r.h < 4 or r.x + r.w <= 0 or r.y + r.h <= 0 or r.x >= c.width) continue;
            const fixed = l.clips[i.clip].fixed;
            switch (i.kind) {
                .text => |*t| if (!t.generated and !hidden(&c.v.p.doc, c.v.element(i.node)) and std.mem.indexOfNone(u8, t.s, " \t\n\u{A0}") != null) {
                    // The letters, without the room above and below them.
                    try spots.append(c.a, .{ .i = n, .fixed = fixed, .r = .{ .x = r.x, .y = r.y + r.h * 0.2, .w = r.w, .h = r.h * 0.6 } });
                },
                .fill => |*f| if (f.color.a > 240 and alpha > 0.9 and c.isPlain(i)) try covers.append(c.a, .{ .i = n, .r = r, .fixed = fixed }),
                .image => |m| if (alpha > 0.9 and c.isPlain(i) and c.opaquePicture(m.node, &seen_through)) try covers.append(c.a, .{ .i = n, .r = r, .fixed = fixed }),
                else => {},
            }
        }
        const screen = c.v.p.options.height;
        for (covers.items) |k| for (spots.items) |*t| {
            if (t.i >= k.i) break;
            if (t.noted) continue;
            const x = t.r.intersect(k.r);
            if (x.w * x.h < 0.5 * t.r.w * t.r.h) continue;
            // Something fixed low on the screen covers only what scrolls past it.
            if (k.fixed and !t.fixed and k.r.y > screen / 2) continue;
            const e = c.v.element(l.items[t.i].node);
            const top = c.v.element(l.items[k.i].node);
            if (inside(&c.v.p.doc, e, top)) continue;
            if (c.isDeck(e, top)) {
                t.noted = true;
                try c.group(e, "stacked", .note, "is one of several alike in the same place, of which the last shows: slides or tabs, most likely, that a script turns", try c.tidy(l.items[t.i].kind.text.s), "deck");
                continue;
            }
            if (c.doubt(e) or c.doubt(top)) {
                t.noted = true;
                try c.group(e, "covered-text", .note, unsure, try c.tidy(l.items[t.i].kind.text.s), "unsure");
                continue;
            }
            try c.add(.{ .rule = "covered-text", .level = .@"error", .message = try c.say("is hidden behind the element at {d:.0},{d:.0} {d:.0}x{d:.0} (line {d}), which is drawn on top", .{ k.r.x, k.r.y, k.r.w, k.r.h, c.v.line(top) }), .selector = try c.v.selector(e), .page_text = try c.tidy(l.items[t.i].kind.text.s), .box = c.v.rect(e), .line = c.v.line(e) });
        };
        std.mem.sort(Spot, spots.items, {}, struct {
            fn less(_: void, a: Spot, b: Spot) bool {
                return a.r.y < b.r.y;
            }
        }.less);
        for (spots.items, 0..) |p, n| for (spots.items[n + 1 ..]) |q| {
            if (q.r.y > p.r.y + p.r.h) break;
            if (p.fixed != q.fixed) continue;
            const x = p.r.intersect(q.r);
            if (x.w < 4 or x.h < 0.35 * @min(p.r.h, q.r.h)) continue;
            const a = c.v.element(l.items[p.i].node);
            const b = c.v.element(l.items[q.i].node);
            if (a == b) continue;
            // Covered text is reported above, once.
            const buried = for (covers.items) |k| {
                const m = @min(p.i, q.i);
                if (k.i > m and k.i < @max(p.i, q.i) and k.r.intersect(x).w >= x.w * 0.9) break true;
            } else false;
            if (buried) continue;
            const late = if (p.i > q.i) a else b;
            const early = if (p.i > q.i) b else a;
            if (c.isDeck(early, late)) continue;
            if (c.doubt(a) or c.doubt(b)) {
                try c.group(late, "overlapping-text", .note, unsure, try c.tidy(l.items[@max(p.i, q.i)].kind.text.s), "unsure");
                continue;
            }
            try c.add(.{ .rule = "overlapping-text", .level = .@"error", .message = try c.say("is drawn over other text, on line {d} of the source", .{c.v.line(early)}), .selector = try c.v.selector(late), .page_text = try c.tidy(l.items[@max(p.i, q.i)].kind.text.s), .box = c.v.rect(late), .line = c.v.line(late) });
        };
    }

    const unsure = "may overlap, be hidden or run out of the page, but an animation or a container's size decides it, which zbrowse does not work out; look in a browser";

    /// Whether where an element is, or what shows of it, hangs on something not worked out here.
    fn doubt(c: *const Checker, node: dom.NodeId) bool {
        const p = c.v.p;
        const sized = p.uses_container or p.uses_container_units;
        var n = node;
        while (n != dom.none) : (n = p.doc.get(n).parent) {
            const s = p.styles.of[n] orelse continue;
            if (s.animated or (sized and s.container)) return true;
        }
        return false;
    }

    /// Whether two elements lie in two siblings made alike and put in the same place.
    fn isDeck(c: *const Checker, below: dom.NodeId, above: dom.NodeId) bool {
        const d = &c.v.p.doc;
        var a = below;
        while (a != dom.none) : (a = d.get(a).parent) {
            const up = d.get(a).parent;
            if (up == dom.none or !inside(d, above, up)) continue;
            var b = above;
            while (d.get(b).parent != up) {
                b = d.get(b).parent;
                if (b == dom.none) return false;
            }
            if (a == b or !std.mem.eql(u8, d.get(a).data, d.get(b).data)) return false;
            const p = c.v.rects[a];
            const q = c.v.rects[b];
            if (p.w <= 0 or @abs(p.x - q.x) > 1 or @abs(p.y - q.y) > 1 or @abs(p.w - q.w) > 1) return false;
            return std.mem.eql(u8, firstClass(d, a), firstClass(d, b));
        }
        return false;
    }

    fn firstClass(d: *const dom.Document, n: dom.NodeId) []const u8 {
        var it = std.mem.tokenizeAny(u8, d.attr(n, "class") orelse "", " \t\n");
        return it.next() orelse "";
    }

    fn inside(d: *const dom.Document, node: dom.NodeId, top: dom.NodeId) bool {
        var n = node;
        while (n != dom.none) : (n = d.get(n).parent) if (n == top) return true;
        return false;
    }

    /// Size and contrast of the text.
    fn reading(c: *Checker) !void {
        const l = &c.v.p.display;
        const paper = if (l.canvas.a == 255) l.canvas else Color.white;
        var small_last = dom.none;
        var faint_last = dom.none;
        for (l.items, 0..) |*i, n| {
            if (i.kind != .text) continue;
            const t = &i.kind.text;
            const seen = c.clipOf(i);
            if (seen.x + seen.w <= 0 or seen.y + seen.h <= 0 or hidden(&c.v.p.doc, c.v.element(i.node))) continue;
            if (t.generated or l.alphaOf(i) < 0.05 or seen.w < 1 or seen.h < 1 or std.mem.indexOfNone(u8, t.s, " \t\n\u{A0}") == null) continue;
            const e = c.v.element(i.node);
            const d = &c.v.p.doc;
            const raised = d.isHtml(e, .sup) or d.isHtml(e, .sub) or (d.get(e).parent != dom.none and (d.isHtml(d.get(e).parent, .sup) or d.isHtml(d.get(e).parent, .sub)));
            if (t.size < 11.5 and !raised) {
                // Name the element that set the size, not every link inside it.
                var top = e;
                while (d.get(top).parent != dom.none) {
                    const up = d.get(top).parent;
                    const s = c.v.p.styles.of[up] orelse break;
                    if (s.font_size != t.size) break;
                    top = up;
                }
                if (small_last != top) {
                    small_last = top;
                    // Small labels, badges and small print are a choice; small reading matter
                    // is a fault.
                    const body = c.isBodyText(top);
                    try c.group(top, "small-text", if (!body) .note else if (t.size < 9.5) .@"error" else .warning, try c.say("{s} {d:.1} px high; 12 px is about the least that reads well", .{ if (body) "reading text" else "a small label", t.size }), try c.tidy(t.s), try c.say("{s} {d:.1} {}", .{ try c.component(top), t.size, body }));
                }
            }
            const x = seen.x + seen.w / 2;
            const y = seen.y + seen.h / 2;
            var under = paper;
            var known = l.canvas_images.len == 0;
            for (l.items[0..n]) |*b| {
                switch (b.kind) {
                    .fill, .background, .image, .checkbox => {},
                    else => continue,
                }
                if (!c.clipOf(b).contains(x, y)) continue;
                if (!c.isPlain(b)) {
                    known = false;
                    continue;
                }
                switch (b.kind) {
                    .fill => |f| {
                        under = mix(f.color, under, l.alphaOf(b));
                        if (f.color.a == 255 and l.alphaOf(b) > 0.99) known = true;
                    },
                    else => known = false,
                }
            }
            // Letters cut out of a picture or a gradient have no one colour.
            const see_through = t.color.a < 13 and if (c.v.p.styles.get(e)) |s| s.background_clip == .text else false;
            if (!known or see_through) {
                c.unjudged += 1;
                continue;
            }
            // Disabled controls are exempt.
            if (disabled(d, e)) continue;
            const bold = if (c.v.p.styles.get(e)) |s| s.weight >= 700 else false;
            const large = t.size >= 24 or (bold and t.size >= 18.66);
            const want: f32 = if (large) 3 else 4.5;
            const front = mix(t.color, under, l.alphaOf(i));
            const have = contrast(front, under);
            if (have >= want - 0.005) continue;
            // The same words again, drawn over these, are the ones that are read.
            const doubled = for (l.items[n + 1 ..]) |*o| {
                if (o.kind == .text and std.mem.eql(u8, o.kind.text.s, t.s) and @abs(o.rect.x - i.rect.x) < 2 and @abs(o.rect.y - i.rect.y) < 2) break true;
            } else false;
            if (doubled) continue;
            if (faint_last == e) continue;
            faint_last = e;
            try c.group(e, "low-contrast", if (have < 3) .@"error" else .warning, try c.say("has a contrast of {d:.2}:1 (#{x:0>2}{x:0>2}{x:0>2} on #{x:0>2}{x:0>2}{x:0>2}); WCAG AA asks for {d:.1}:1", .{ have, front.r, front.g, front.b, under.r, under.g, under.b, want }), try c.tidy(t.s), try c.say("{s} {x}{x}{x} {x}{x}{x}", .{ try c.component(e), front.r, front.g, front.b, under.r, under.g, under.b }));
        }
    }

    fn disabled(d: *const dom.Document, node: dom.NodeId) bool {
        var n = node;
        while (n != dom.none) : (n = d.get(n).parent) if (d.get(n).kind == .element and d.attr(n, "disabled") != null) return true;
        return false;
    }

    // ---- faults in the document itself -----------------------------------------------------------------

    pub fn document(c: *Checker) !void {
        const d = &c.v.p.doc;
        const html = d.find(.html);
        if (html != dom.none and std.mem.trim(u8, d.attr(html, "lang") orelse "", " ").len == 0) try c.at(html, "no-language", .warning, "has no lang attribute, so screen readers must guess how to pronounce the page", "");
        if (c.v.p.title.len == 0) try c.add(.{ .rule = "no-title", .level = .@"error", .message = "the page has no title", .line = 1 });
        var viewport = false;
        var seen: std.StringHashMapUnmanaged(dom.NodeId) = .empty;
        for (d.nodes.items, 0..) |*n, i| {
            if (n.kind != .element or n.ns != .html) continue;
            const id: dom.NodeId = @intCast(i);
            if (!attached(d, id)) continue;
            if (d.attr(id, "id")) |name| if (name.len > 0) {
                const e = try seen.getOrPut(c.a, name);
                if (e.found_existing) try c.at(id, "repeated-id", .@"error", try c.say("uses an id already used on line {d}; links and labels reach only the first", .{c.v.line(e.value_ptr.*)}), try c.tidy(name)) else e.value_ptr.* = id;
            };
            switch (n.tag) {
                .meta => if (std.ascii.eqlIgnoreCase(d.attr(id, "name") orelse "", "viewport")) {
                    viewport = true;
                },
                .img => if (d.attr(id, "alt") == null and d.attr(id, "aria-label") == null and !c.unseen(id)) try c.at(id, "no-alt", .@"error", "is a picture without an alt attribute; use alt=\"\" if it only decorates", try c.tidy(d.attr(id, "src") orelse "")),
                .input, .select, .textarea => try c.label(id),
                .button => if (!c.unseen(id) and !try c.named(id)) try c.at(id, "no-name", .@"error", "is a button with no text or label", ""),
                .a => if (d.attr(id, "href") != null and !c.unseen(id) and !try c.named(id)) try c.at(id, "no-name", .@"error", "is a link with no text or label", try c.tidy(d.attr(id, "href").?)),
                else => {},
            }
        }
        if (!viewport) try c.add(.{ .rule = "no-viewport", .level = .@"error", .message = "there is no <meta name=\"viewport\">, so phones lay the page out about 980 px wide and shrink it", .line = 1 });
        for (d.problems.items) |p| {
            const words = switch (p.kind) {
                .no_doctype => "there is no <!doctype html>, so browsers use quirks mode",
                .repeated_attribute => "gives an attribute twice; the second is ignored",
                .stray_end_tag => "is an end tag that closes nothing",
                .unclosed => "is never closed",
                .misnested => "is still open when an element around it is closed",
                .nested_link => "is a link inside a link; the outer one ends here",
                .nested_form => "is a form inside a form and is ignored",
                .text_in_table => "has text directly inside it, which browsers move out in front of the table",
                .end_p_without_p => "is a </p> with no open paragraph; often a block element inside a <p> closed it",
            };
            try c.add(.{ .rule = "html", .level = if (p.kind == .no_doctype) .@"error" else .warning, .message = words, .page_text = if (p.name.len > 0) try c.say("{s}", .{p.name}) else "", .line = c.v.p.lineOf(p.pos), .selector = try c.say("line {d}", .{c.v.p.lineOf(p.pos)}) });
        }
    }

    fn attached(d: *const dom.Document, node: dom.NodeId) bool {
        var n = node;
        while (d.get(n).parent != dom.none) n = d.get(n).parent;
        return n == dom.Document.root;
    }

    fn hidden(d: *const dom.Document, node: dom.NodeId) bool {
        var n = node;
        while (n != dom.none) : (n = d.get(n).parent) if (d.get(n).kind == .element) {
            if (d.attr(n, "hidden") != null or std.mem.eql(u8, d.attr(n, "aria-hidden") orelse "", "true") or std.mem.eql(u8, d.attr(n, "role") orelse "", "presentation")) return true;
        };
        return false;
    }

    fn has(d: *const dom.Document, n: dom.NodeId, name: []const u8) bool {
        return std.mem.trim(u8, d.attr(n, name) orelse "", " \t\n").len > 0;
    }

    /// Whether an element has a name a screen reader can say.
    fn named(c: *Checker, id: dom.NodeId) !bool {
        const d = &c.v.p.doc;
        if (has(d, id, "aria-label") or has(d, id, "aria-labelledby") or has(d, id, "title")) return true;
        if (std.mem.indexOfNone(u8, try d.textContent(id, c.a), " \t\n\r") != null) return true;
        var n = d.nextInTree(id, id);
        while (n != dom.none) : (n = d.nextInTree(n, id)) if (d.get(n).kind == .element) {
            if (has(d, n, "alt") or has(d, n, "aria-label") or has(d, n, "title")) return true;
        };
        return false;
    }

    /// Hidden from everyone, or from readers of the screen; it may be shown by a script later,
    /// with what it lacks filled in.
    fn unseen(c: *const Checker, id: dom.NodeId) bool {
        const s = c.v.p.styles.of[id] orelse return true;
        return s.display == .none or s.visibility != .visible or hidden(&c.v.p.doc, id);
    }

    fn label(c: *Checker, id: dom.NodeId) !void {
        const d = &c.v.p.doc;
        const kind = d.attr(id, "type") orelse "";
        inline for (.{ "hidden", "submit", "reset", "button", "image" }) |k| if (std.ascii.eqlIgnoreCase(kind, k)) return;
        if (c.unseen(id) or has(d, id, "aria-label") or has(d, id, "aria-labelledby") or has(d, id, "title")) return;
        var n = d.get(id).parent;
        while (n != dom.none) : (n = d.get(n).parent) if (d.isHtml(n, .label)) return;
        if (d.attr(id, "id")) |name| for (d.nodes.items, 0..) |*x, i| {
            if (x.kind == .element and x.tag == .label and std.mem.eql(u8, d.attr(@intCast(i), "for") orelse "", name)) return;
        };
        try c.at(id, "no-label", .@"error", "has no label; a placeholder is not one", "");
    }

    // ---- what the page asks for -------------------------------------------------------------------------

    pub fn resources(c: *Checker, s: *Session, external: bool, follow: bool) !void {
        const p = c.v.p;
        const d = &p.doc;
        for (s.outcomes.items) |o| {
            if (o.kind == .document or o.ok()) continue;
            const node = c.user(o);
            try c.add(.{ .rule = switch (o.kind) {
                .sheet => "missing-stylesheet",
                .font => "missing-font",
                else => "missing-image",
            }, .level = if (o.sure()) .@"error" else .warning, .message = try c.say("{s}: {s}", .{ if (o.sure()) failed else unknown, try o.why(c.a) }), .selector = if (node != dom.none) try c.v.selector(node) else "", .page_text = try c.tidy(o.url), .group = if (o.sure()) "" else try c.say("{s} {s}", .{ try o.why(c.a), hostPart(o.url) }), .box = c.v.rect(node), .line = c.v.line(node) });
        }
        var asks: std.ArrayList(Session.Ask) = .empty;
        const For = struct { node: dom.NodeId, rule: []const u8 };
        var why: std.ArrayList(For) = .empty;
        var known: std.StringHashMapUnmanaged(void) = .empty;
        for (s.outcomes.items) |o| if (o.kind == .font) try known.put(c.a, o.url, {});
        for (p.font_faces) |f| if (f.url) |u| if (!core.data_url.is(u)) if ((try known.getOrPut(c.a, u)).found_existing == false) {
            try asks.append(c.a, .{ .url = u, .kind = .image });
            try why.append(c.a, .{ .node = dom.none, .rule = "missing-font" });
        };
        for (d.nodes.items, 0..) |*n, i| {
            if (n.kind != .element or n.ns != .html or !attached(d, @intCast(i))) continue;
            const id: dom.NodeId = @intCast(i);
            const script = n.tag == .script and d.attr(id, "src") != null;
            if (n.tag != .a and !script) continue;
            const written = std.mem.trim(u8, d.attr(id, if (script) "src" else "href") orelse continue, " \t\n");
            if (std.ascii.startsWithIgnoreCase(written, "javascript:")) {
                try c.at(id, "script-link", .warning, "is a link that works only with JavaScript", "");
                continue;
            }
            const u = core.url.parse(c.a, written, &p.base) catch {
                try c.at(id, "broken-link", .@"error", "is not a valid address", try c.tidy(written));
                continue;
            };
            if (!u.isHttp()) continue;
            if (!script and u.sameDocument(&p.url)) {
                const f = u.fragment orelse continue;
                if (f.len == 0 or std.ascii.eqlIgnoreCase(f, "top") or p.anchor(f) != null) continue;
                // Text fragments and script routes are not ids.
                if (std.mem.startsWith(u8, f, ":~:") or std.mem.indexOfScalar(u8, f, '/') != null) continue;
                try c.at(id, "broken-link", .@"error", "points at an id that is not on the page", try c.tidy(written));
                continue;
            }
            // Put in by Cloudflare on the way out. Its own script turns them back into addresses.
            if (std.mem.indexOf(u8, written, "/cdn-cgi/")) |_| {
                if (std.mem.indexOf(u8, written, "/cdn-cgi/l/email-protection") != null) try c.group(id, "hidden-email", .note, "email hidden by Cloudflare: its script shows the address to visitors, so this link is not followed", try c.tidy(written), "cloudflare");
                continue;
            }
            if (!external and !u.sameOrigin(&p.url)) continue;
            if (asks.items.len >= limits.max_links) continue;
            const full = try u.requestString(c.a);
            if ((try known.getOrPut(c.a, full)).found_existing) continue;
            try asks.append(c.a, .{ .url = full, .kind = .document });
            try why.append(c.a, .{ .node = id, .rule = if (script) "missing-script" else "broken-link" });
        }
        if (!follow) return;
        const got = try s.all(c.a, asks.items);
        for (asks.items, got, why.items) |q, *g, w| {
            if (g.picture) |*x| x.deinit(s.gpa);
            var sure = true;
            const reason = switch (g.result) {
                .ok => |o| if (o.status < 400) continue else blk: {
                    sure = (Outcome{ .url = q.url, .kind = q.kind, .status = o.status }).sure();
                    break :blk try c.say("HTTP {d}", .{o.status});
                },
                // A page too large to load is there all the same.
                .failed => |f| if (f == .too_large) continue else blk: {
                    sure = (Outcome{ .url = q.url, .kind = q.kind, .failure = f }).sure();
                    break :blk try c.say("{t}", .{f});
                },
            };
            try c.add(.{ .rule = w.rule, .level = if (sure) .@"error" else .warning, .message = try c.say("{s}: {s}", .{ if (sure) failed else unknown, reason }), .selector = if (w.node != dom.none) try c.v.selector(w.node) else "", .page_text = try c.tidy(q.url), .box = c.v.rect(w.node), .line = c.v.line(w.node) });
        }
    }

    /// An address up to its path.
    fn hostPart(url: []const u8) []const u8 {
        const from = (std.mem.indexOf(u8, url, "://") orelse return url) + 3;
        return url[0 .. std.mem.indexOfScalarPos(u8, url, from, '/') orelse url.len];
    }

    const failed = "could not be loaded";
    const unknown = "could not be checked; a visitor may get it all the same";

    /// The element a sheet or picture was loaded for.
    fn user(c: *Checker, o: Outcome) dom.NodeId {
        const p = c.v.p;
        if (o.kind == .image) {
            var it = p.node_images.iterator();
            var first = dom.none;
            while (it.next()) |e| if (std.mem.eql(u8, e.value_ptr.*, o.url)) {
                first = @min(first, e.key_ptr.*);
            };
            return first;
        }
        for (p.doc.nodes.items, 0..) |*n, i| if (n.kind == .element and n.tag == .link) {
            const u = core.url.parse(c.a, p.doc.attr(@intCast(i), "href") orelse continue, &p.base) catch continue;
            if (std.mem.eql(u8, u.requestString(c.a) catch continue, o.url)) return @intCast(i);
        };
        return dom.none;
    }
};

fn mix(top: Color, under: Color, alpha: f32) Color {
    const k = @as(f32, @floatFromInt(top.a)) / 255 * alpha;
    const f = struct {
        fn f(a: u8, b: u8, t: f32) u8 {
            return @intFromFloat(@as(f32, @floatFromInt(a)) * t + @as(f32, @floatFromInt(b)) * (1 - t) + 0.5);
        }
    }.f;
    return .{ .r = f(top.r, under.r, k), .g = f(top.g, under.g, k), .b = f(top.b, under.b, k) };
}

pub fn contrast(a: Color, b: Color) f32 {
    const x = a.luminance();
    const y = b.luminance();
    return (@max(x, y) + 0.05) / (@min(x, y) + 0.05);
}

// ---- what zbrowse itself leaves out -----------------------------------------------------------------------

/// Properties with nothing to show in a still picture, or only for people using the page.
const silent = [_][]const u8{
    "transition",       "transition-duration", "transition-property", "transition-timing-function", "transition-delay",   "transition-behavior", "cursor",        "pointer-events",
    "user-select",      "will-change",         "scroll-behavior",     "scroll-margin",              "scroll-margin-top",  "scroll-padding",      "scroll-padding-top", "scroll-snap-type",
    "scroll-snap-align", "scrollbar-width",    "scrollbar-color",     "scrollbar-gutter",           "overscroll-behavior", "overscroll-behavior-y", "overscroll-behavior-x", "touch-action",
    "appearance",       "accent-color",        "caret-color",         "text-rendering",             "font-synthesis",     "font-optical-sizing", "font-feature-settings", "font-variant-ligatures",
    "font-variant-numeric", "font-kerning",    "print-color-adjust",  "color-adjust",               "page-break-inside",  "page-break-after",    "page-break-before", "break-inside",
    "break-after",      "break-before",        "contain",             "content-visibility",         "isolation",          "resize",              "outline-offset",  "outline-width",
    "outline-color",    "orphans",             "widows",              "speak",                      "size-adjust",        "text-size-adjust",    "hanging-punctuation", "container-type",
    "container-name",   "container",           "contain-intrinsic-size", "view-transition-name",    "forced-color-adjust", "field-sizing",       "interpolate-size", "text-underline-position",
    "animation-delay",  "animation-duration",  "animation-iteration-count", "animation-timing-function", "animation-direction", "animation-play-state", "backface-visibility", "perspective",
    "animation-timeline", "animation-range", "animation-fill-mode", "animation-composition", "timeline-scope", "view-timeline", "view-timeline-name", "scroll-timeline", "scroll-timeline-name",
    "color-scheme",     "transform-style",     "-webkit-box-orient", "perspective-origin", "mask-mode", "mask-type", "text-decoration-skip-ink",     "unicode-bidi",        "overflow-anchor",            "zoom",               "tab-size",            "font-display",    "text-wrap-style",
};

const effects = [_]struct { []const u8, []const u8 }{
    .{ "clip-path", "not cut to shape; only inset, circle, ellipse and polygon are" },
    .{ "animation", "drawn as before the animation starts" },
    .{ "animation-name", "drawn as before the animation starts" },
    .{ "columns", "drawn in one column" },                     .{ "column-count", "drawn in one column" },
    .{ "column-width", "drawn in one column" },
    .{ "mix-blend-mode", "drawn without blending" },
    .{ "background-attachment", "the background scrolls" },
    .{ "writing-mode", "text runs left to right" },            .{ "direction", "text runs left to right" },
    .{ "hyphens", "words are not hyphenated" },
    .{ "font-stretch", "normal width" },                       .{ "box-decoration-break", "a box broken over lines is drawn as one, cut" },
    .{ "font-variation-settings", "not applied" },             .{ "border-image", "drawn as a plain border" },
    .{ "shape-outside", "text runs around the box, not the shape" }, .{ "background-blend-mode", "drawn without blending" },
};

pub fn gaps(a: Allocator, v: *const View, s: *const Session) ![]const Gap {
    const p = v.p;
    var out: std.ArrayList(Gap) = .empty;
    var it = p.styles.gaps.iterator();
    outer: while (it.next()) |e| {
        const name = e.key_ptr.*;
        const g = e.value_ptr;
        for (silent) |x| if (std.mem.eql(u8, x, name)) continue :outer;
        // A value that changes nothing leaves no gap.
        const raw = std.mem.trim(u8, g.value, " ");
        inline for (.{ "none", "normal", "light dark",  "auto", "initial", "inherit", "unset", "0", "running" }) |n| if (std.ascii.eqlIgnoreCase(raw, n)) continue :outer;
        // `var(--x, normal)` with nothing set is `normal` too.
        if (std.mem.startsWith(u8, raw, "var(") and (std.mem.endsWith(u8, raw, ", normal)") or std.mem.endsWith(u8, raw, ",normal)"))) continue;
        const effect: ?[]const u8 = for (effects) |x| {
            if (std.mem.eql(u8, x[0], name)) break x[1];
        } else null;
        if (effect == null and name[0] == '-') continue;
        const known = effect != null or core.props.isKnown(name);
        try out.append(a, .{
            .what = if (known) try std.fmt.allocPrint(a, "css {s}", .{name}) else "css property zbrowse does not know",
            .effect = effect orelse if (known) "this value is not supported, so it was ignored" else "ignored; if no browser knows it either, it is a typing error",
            .count = g.count,
            .selector = try v.selector(g.node),
            .page_text = if (known) g.value else try std.fmt.allocPrint(a, "{s}: {s}", .{ name, g.value }),
        });
    }
    if (p.uses_container_units) try out.append(a, .{ .what = "css cqw and the like", .effect = "shares of a container are taken of the window, so sizes differ", .count = 1 });
    if (p.uses_container) try out.append(a, .{ .what = "css @container", .effect = "size queries are answered with the window's size", .count = 1 });
    var unread: usize = 0;
    var unread_name: []const u8 = "";
    for (p.font_faces) |*x| {
        const bad = if (x.url) |u| (if (p.files.get(u)) |q| q.failed and q.bytes != null else false) else x.unreadable;
        if (!bad) continue;
        unread += 1;
        unread_name = x.family;
    }
    if (unread > 0) try out.append(a, .{ .what = "web font", .effect = "of a kind that is not read (CFF outlines, or an old format), so another font stands in and widths differ", .count = unread, .page_text = unread_name });
    // Parts of pictures that are left out, by element name.
    var parts: std.StringArrayHashMapUnmanaged(struct { n: usize, first: dom.NodeId }) = .empty;
    for (p.doc.nodes.items, 0..) |*n, i| {
        if (n.kind != .element or n.ns != .svg or core.svg.isKnown(n.data)) continue;
        const g = try parts.getOrPut(a, n.data);
        if (!g.found_existing) g.value_ptr.* = .{ .n = 0, .first = @intCast(i) };
        g.value_ptr.n += 1;
    }
    for (parts.keys()[0..@min(parts.count(), 8)], parts.values()[0..@min(parts.count(), 8)]) |name, x| try out.append(a, .{ .what = "svg element", .effect = "left out of the picture", .count = x.n, .selector = try v.selector(x.first), .page_text = name });
    var undrawn: usize = 0;
    var example: []const u8 = "";
    for (s.outcomes.items) |o| if (o.undrawn) {
        undrawn += 1;
        if (example.len == 0) example = o.url;
    };
    if (undrawn > 0) try out.append(a, .{ .what = "picture format", .effect = "loaded but not drawn; only PNG, JPEG, GIF, WebP and SVG are, not AVIF", .count = undrawn, .page_text = example });
    var boxes: usize = 0;
    var sample: []const u8 = "";
    for (p.display.items) |*i| if (i.kind == .text) {
        var t = core.text.Iterator.init(p.fonts, i.kind.text.font, 16, i.kind.text.s, 0);
        while (t.next()) |g| if (g.g.gid == 0) {
            boxes += 1;
            if (sample.len == 0) sample = i.kind.text.s;
        };
    };
    if (boxes > 0) try out.append(a, .{ .what = "characters without a glyph", .effect = "drawn as empty boxes; emoji and most non-European scripts", .count = boxes, .page_text = sample });
    if (p.unsupported_encoding) |e| try out.append(a, .{ .what = "text encoding", .effect = "read as windows-1252, so letters are wrong", .count = 1, .page_text = e });
    // Content that waits for a script or an animation to fade it in.
    var faded: usize = 0;
    var faded_first = dom.none;
    for (p.doc.nodes.items, 0..) |*n, i| if (n.kind == .element) if (p.styles.of[i]) |x| if (x.opacity <= 0.05 and v.rects[i].w > 50 and v.rects[i].h > 10) {
        faded += 1;
        faded_first = @min(faded_first, @as(dom.NodeId, @intCast(i)));
    };
    if (faded > 0) try out.append(a, .{ .what = "content at opacity 0", .effect = "not visible in the picture; usually faded in by an animation or script", .count = faded, .selector = try v.selector(faded_first) });
    return out.items;
}
