//! Text: collected from its elements, shaped, laid out along a line or a path, and handed to the
//! renderer as outlines.
//!
//! SVG 2, 11: a `text` element is a list of characters, each with the innermost element it is in.
//! It falls into chunks, one for every absolute position; a chunk is shaped as a paragraph, and
//! its clusters are placed one after the other.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zf = @import("zfont");
const zs = @import("zig_shape");
const geom = @import("geom.zig");
const doc = @import("doc.zig");
const values = @import("values.zig");
const render = @import("render.zig");
const fonts = @import("fonts.zig");
const upright = @import("vertical.zig").upright;
const Path = @import("path.zig").Path;
const Style = @import("style.zig").Style;
const Point = geom.Point;
const Box = geom.Box;
const Matrix = geom.Matrix;
const Renderer = render.Renderer;
const State = render.State;
const Error = render.Error;
const Id = doc.Id;

/// Most characters in one `text` element.
pub const max_chars = 1 << 18;

/// Bytes set aside for a character, its cluster and glyph.
const char_memory = 1024;

/// The same for an element inside a text, and for a node of text.
const element_memory = 1024;

/// Most characters shaped at a time, which bounds what a font can make of them.
const max_run = 4096;

/// Most fonts tried for a character.
const max_tries = 8;

const none = std.math.maxInt(u32);

const Element = struct {
    id: Id,
    style: *Style,
    preserve: bool,
    /// Its characters count for positions and are not shown.
    hidden: bool = false,
    /// The `textPath` it is in.
    flow: ?*const Flow = null,
    face: ?fonts.Index = null,
    /// How far down its baselines move it.
    down: ?f64 = null,
    /// Whose paint underline, overline and line-through have.
    lines: [3]?*const Style = .{ null, null, null },
    shift: Shift = .{},
    /// The closest element with a `textLength`, itself included.
    sized: u32 = none,
    length: f64 = 0,
    squeeze: bool = false,
    /// Pieces at first, then characters.
    from: u32 = 0,
    to: u32 = 0,

    fn shown(e: *const Element) bool {
        return !e.hidden and e.style.font_size > 0;
    }
};

/// `baseline-shift` of the elements between the text and here.
const Shift = struct { by: f64 = 0, sub: f64 = 0, super: f64 = 0 };

/// Characters from one node of the document.
const Piece = struct { element: u32, depth: u16, from: u32, to: u32, solid: bool };

const Cluster = struct {
    /// Characters of the chunk.
    start: u32,
    end: u32,
    face: fonts.Index,
    glyphs: [2]u32,
    missing: bool,
    element: u32 = 0,
    width: f64 = 0,
    advance: f64 = 0,
    /// What `textLength` adds after it.
    extra: f64 = 0,
    ascent: f64 = 0,
    descent: f64 = 0,
    squeeze: f64 = 1,
    moved: bool = false,
    visible: bool = true,
    m: Matrix = .identity,
    turn: Matrix = .identity,
};

/// In font units.
const Glyph = struct { id: u32, dx: i32, dy: i32, advance: i32 };

const Span = struct {
    element: u32,
    /// In `order`.
    from: u32 = 0,
    to: u32 = 0,
    m: Matrix = .identity,
};

pub const PlanKey = struct { face: fonts.Index, script: zs.Script, rtl: bool, small_caps: bool, kerning: bool };

pub noinline fn draw(r: *Renderer, id: Id, st: State, t: render.Target) Error!void {
    const set = r.fonts orelse return;
    if (set.faces.items.len == 0) return;
    var arena: std.heap.ArenaAllocator = .init(r.gpa);
    defer arena.deinit();
    var l: Layout = .{ .r = r, .a = arena.allocator(), .set = set, .st = st, .buffer = .init(r.gpa) };
    defer l.buffer.deinit();
    defer r.memory.* += l.taken;
    try l.read(id);
    if (l.pieces.items.len == 0) return;
    l.trim();
    try l.compact();
    if (l.chars.items.len == 0) return;
    try l.positions();
    try l.chunks();
    if (l.box.isEmpty()) return;
    try l.paint(t);
}

const Layout = struct {
    r: *Renderer,
    a: Allocator,
    set: *const fonts.Fonts,
    st: State,
    buffer: zs.Buffer,
    /// Bytes counted against the drawing's.
    taken: u64 = 0,
    elements: std.ArrayList(Element) = .empty,
    pieces: std.ArrayList(Piece) = .empty,
    chars: std.ArrayList(u32) = .empty,
    /// The element of each character.
    owner: []u32 = &.{},
    /// x, y, dx, dy; not a number where nothing is given.
    at: [4][]f64 = @splat(&.{}),
    rotate: []f64 = &.{},
    clusters: std.ArrayList(Cluster) = .empty,
    glyphs: std.ArrayList(Glyph) = .empty,
    spans: std.ArrayList(Span) = .empty,
    /// Clusters by span, and within one from left to right.
    order: std.ArrayList(u32) = .empty,
    box: Box = .{},

    fn take(l: *Layout, bytes: u64) Error!void {
        if (bytes > l.r.memory.*) return error.TooComplex;
        l.r.memory.* -= bytes;
        l.taken += bytes;
    }

    // ---- characters -----------------------------------------------------------------------------

    noinline fn read(l: *Layout, id: Id) Error!void {
        const d = l.r.d;
        const style = try l.a.create(Style);
        style.* = l.st.style.*;
        l.plain(style);
        var e: Element = .{
            .id = id,
            .style = style,
            .preserve = false,
        };
        var up = id;
        while (up != doc.none) : (up = d.parent(up)) {
            try l.r.work.spend(50);
            const v = d.get(up, .space) orelse continue;
            e.preserve = std.mem.eql(u8, v, "preserve");
            break;
        }
        for (&e.lines, [_]bool{ style.lines.underline, style.lines.overline, style.lines.through }) |*x, on| if (on) {
            x.* = style;
        };
        try l.sizes(&e, 0);
        try l.take(element_memory);
        try l.elements.append(l.a, e);
        try l.collect(0, l.st, 0);
    }

    /// What the outlines of glyphs do not take from the element.
    fn plain(l: *const Layout, s: *Style) void {
        s.fill_rule = .nonzero;
        s.clip_rule = .nonzero;
        s.smooth = l.st.style.smooth_text;
        s.markers = .{ null, null, null };
    }

    fn sizes(l: *Layout, e: *Element, at: u32) Error!void {
        e.squeeze = if (l.r.d.get(e.id, .lengthAdjust)) |v| std.mem.eql(u8, v, "spacingAndGlyphs") else false;
        const v = l.r.length(e.id, .textLength, l.within(e.style)) orelse return;
        if (v < 0) return;
        e.sized = at;
        e.length = v;
    }

    fn within(l: *const Layout, style: *const Style) State {
        var st = l.st;
        st.style = style;
        return st;
    }

    fn collect(l: *Layout, up: u32, st_up: State, depth: u16) Error!void {
        const r = l.r;
        const d = r.d;
        const nodes = d.tree.nodes;
        const from = l.elements.items[up].id;
        l.elements.items[up].from = @intCast(l.pieces.items.len);
        defer l.elements.items[up].to = @intCast(l.pieces.items.len);
        var at = nodes[from].first_child;
        while (at != doc.none) : (at = nodes[at].next) {
            try r.work.spend(20);
            if (nodes[at].kind == .text) {
                try l.piece(up, depth, &.{nodes[at].text});
                continue;
            }
            const tag = d.tags[at];
            switch (tag) {
                .tspan, .a, .tref => {},
                .textPath => if (d.tags[from] != .text) continue,
                else => continue,
            }
            const st = try r.below(st_up);
            try r.visit(at);
            try l.take(element_memory);
            const parent = l.elements.items[up];
            // Neither shown nor counted.
            if (d.get(at, .display)) |v| if (std.mem.eql(u8, v, "none")) continue;
            if (!r.conditions(at)) continue;
            const style = try l.a.create(Style);
            style.* = parent.style.*;
            style.apply(d, at, l.st.viewport);
            l.plain(style);
            var e: Element = .{ .id = at, .style = style, .preserve = parent.preserve, .hidden = parent.hidden, .flow = parent.flow, .lines = parent.lines, .shift = parent.shift, .sized = parent.sized };
            if (d.get(at, .space)) |v| e.preserve = std.mem.eql(u8, v, "preserve");
            if (d.get(at, .@"text-decoration")) |v| {
                const own: Style.Lines = .of(v);
                for (&e.lines, [_]bool{ own.underline, own.overline, own.through }) |*x, on| if (on) {
                    x.* = style;
                };
            }
            if (d.get(at, .@"baseline-shift")) |v| {
                if (std.mem.eql(u8, v, "sub")) {
                    e.shift.sub += 1;
                } else if (std.mem.eql(u8, v, "super")) {
                    e.shift.super += 1;
                } else if (d.lengthOf(v)) |n| e.shift.by += n.resolve(style.font_size, style.font_size);
            }
            const index: u32 = @intCast(l.elements.items.len);
            try l.sizes(&e, index);
            if (tag == .textPath) {
                e.flow = try Flow.of(l, at, l.within(style));
                if (e.flow == null) e.hidden = true;
            }
            try l.elements.append(l.a, e);
            if (tag == .tref) {
                l.elements.items[index].from = @intCast(l.pieces.items.len);
                try l.referred(index, depth + 1);
                l.elements.items[index].to = @intCast(l.pieces.items.len);
            } else try l.collect(index, st, depth + 1);
        }
    }

    /// All the text in the element that a `tref` names.
    fn referred(l: *Layout, e: u32, depth: u16) Error!void {
        const d = l.r.d;
        const nodes = d.tree.nodes;
        const top = d.target(l.elements.items[e].id) orelse return;
        if (d.tags[top] == .other) return;
        var texts: std.ArrayList([]const u8) = .empty;
        var at = top;
        walk: while (true) {
            try l.r.work.spend(20);
            if (nodes[at].kind == .text) {
                try l.r.work.spend(nodes[at].text.len);
                try texts.append(l.a, nodes[at].text);
            }
            if (nodes[at].first_child != doc.none) {
                at = nodes[at].first_child;
                continue;
            }
            while (at == top or nodes[at].next == doc.none) {
                if (at == top) break :walk;
                at = nodes[at].parent;
            }
            at = nodes[at].next;
        }
        try l.piece(e, depth, texts.items);
    }

    fn piece(l: *Layout, e: u32, depth: u16, texts: []const []const u8) Error!void {
        const preserve = l.elements.items[e].preserve;
        try l.take(@sizeOf(Piece) * 3);
        const from = l.chars.items.len;
        var solid = false;
        for (texts) |text| {
            try l.r.work.spend(text.len * 20);
            var it: std.unicode.Utf8Iterator = .{ .bytes = text, .i = 0 };
            while (it.nextCodepoint()) |c| {
                const space = switch (c) {
                    ' ', '\t', '\r', '\n' => true,
                    // What ends a paragraph would end the shaping of the chunk.
                    0x1C...0x1E, 0x85, 0x2029 => true,
                    else => false,
                };
                const n = l.chars.items.len;
                if (space and !preserve and n > from and l.chars.items[n - 1] == ' ') continue;
                if (n == max_chars) return error.TooComplex;
                if (n % 1024 == 0) try l.take(1024 * char_memory);
                try l.chars.append(l.a, if (space) ' ' else c);
                if (!space) solid = true;
            }
        }
        try l.pieces.append(l.a, .{ .element = e, .depth = depth, .from = @intCast(from), .to = @intCast(l.chars.items.len), .solid = solid });
    }

    fn first(l: *const Layout, p: *const Piece) bool {
        return p.from < p.to and l.chars.items[p.from] == ' ';
    }

    fn last(l: *const Layout, p: *const Piece) bool {
        return p.from < p.to and l.chars.items[p.to - 1] == ' ';
    }

    /// `xml:space="default"`: no space at either end, and one where elements meet.
    noinline fn trim(l: *Layout) void {
        const all = l.pieces.items;
        const keeps = struct {
            fn f(x: *const Layout, p: *const Piece) bool {
                return x.elements.items[p.element].preserve;
            }
        }.f;
        // The last piece with a character left; a space may follow only one that is not a space.
        var before: ?*Piece = null;
        for (all) |*p| {
            if (!keeps(l, p) and l.first(p)) {
                if (before) |b| {
                    // The space inside the outer element stays.
                    if (l.last(b)) if (b.depth < p.depth or keeps(l, b)) {
                        p.from += 1;
                    } else {
                        b.to -= 1;
                    };
                } else p.from += 1;
            }
            if (p.from < p.to) before = p;
        }
        if (before) |b| if (!keeps(l, b) and l.last(b)) {
            b.to -= 1;
        };
    }

    /// Only the characters that are left, and each element's range of them.
    noinline fn compact(l: *Layout) Error!void {
        const starts = try l.a.alloc(u32, l.pieces.items.len + 1);
        l.owner = try l.a.alloc(u32, l.chars.items.len);
        var n: u32 = 0;
        for (l.pieces.items, starts[0..l.pieces.items.len]) |p, *s| {
            s.* = n;
            for (p.from..p.to) |i| {
                l.chars.items[n] = l.chars.items[i];
                l.owner[n] = p.element;
                n += 1;
            }
        }
        starts[l.pieces.items.len] = n;
        l.chars.items.len = n;
        l.owner = l.owner[0..n];
        for (l.elements.items) |*e| {
            e.from = starts[e.from];
            e.to = starts[e.to];
        }
    }

    noinline fn positions(l: *Layout) Error!void {
        const n = l.chars.items.len;
        for (&l.at) |*list| {
            list.* = try l.a.alloc(f64, n);
            @memset(list.*, std.math.nan(f64));
        }
        l.rotate = try l.a.alloc(f64, n);
        @memset(l.rotate, 0);
        const d = l.r.d;
        for (l.elements.items) |*e| {
            if (d.tags[e.id] != .textPath) {
                for (l.at, [_]doc.Attr{ .x, .y, .dx, .dy }, 0..) |list, name, i| {
                    var s: values.Scanner = .{ .s = d.get(e.id, name) orelse continue };
                    for (list[e.from..e.to]) |*v| {
                        if (s.done()) break;
                        v.* = (s.length() orelse break).resolve(l.st.viewport[i % 2], e.style.font_size);
                        _ = s.separator();
                    }
                }
            }
            var s: values.Scanner = .{ .s = d.get(e.id, .rotate) orelse continue };
            try l.r.work.spend(s.s.len * 8);
            var whole = s;
            while (!whole.done()) : (_ = whole.separator()) _ = whole.number() orelse break;
            if (!whole.done()) continue;
            var angle: ?f64 = null;
            for (l.rotate[e.from..e.to]) |*v| {
                if (!s.done()) if (s.number()) |a| {
                    angle = a;
                    _ = s.separator();
                };
                v.* = angle orelse break;
            }
        }
    }

    // ---- chunks ---------------------------------------------------------------------------------

    fn given(v: f64) ?f64 {
        return if (std.math.isNan(v)) null else v;
    }

    noinline fn chunks(l: *Layout) Error!void {
        const n = l.chars.items.len;
        var text: std.ArrayList(u32) = .empty;
        var where: std.ArrayList(u32) = .empty;
        var pen: Point = .{ .x = 0, .y = 0 };
        var i: usize = 0;
        while (i < n) {
            const e = &l.elements.items[l.owner[i]];
            if (!e.shown()) {
                i += 1;
                continue;
            }
            text.clearRetainingCapacity();
            where.clearRetainingCapacity();
            const start = i;
            while (i < n) : (i += 1) {
                const o = &l.elements.items[l.owner[i]];
                if (!o.shown()) continue;
                if (i > start and (given(l.at[0][i]) != null or given(l.at[1][i]) != null or o.flow != e.flow)) break;
                try text.append(l.a, l.chars.items[i]);
                try where.append(l.a, @intCast(i));
            }
            var c: Chunk = .{ .l = l, .text = text.items, .where = where.items, .first = l.clusters.items.len, .style = e.style };
            pen = try c.place(pen, e.flow);
        }
    }

    fn faceOf(l: *Layout, e: u32) Error!fonts.Index {
        const el = &l.elements.items[e];
        if (el.face) |f| return f;
        try l.r.work.spend((el.style.font.families.len + 100) * (l.set.faces.items.len + 1));
        // There is at least one.
        el.face = l.set.choose(el.style.font).?;
        return el.face.?;
    }

    fn face(l: *const Layout, i: fonts.Index) *const fonts.Face {
        return l.set.faces.items[i];
    }

    // ---- painting -------------------------------------------------------------------------------

    noinline fn paint(l: *Layout, t: render.Target) Error!void {
        const r = l.r;
        if (t == .measure) t.measure.box = t.measure.box.join(l.st.m.box(l.box));
        var outline: zf.Outline = try .init(r.gpa);
        defer outline.deinit(r.gpa);
        for (l.spans.items) |s| {
            const e = &l.elements.items[s.element];
            const f = l.face(try l.faceOf(s.element));
            const k = e.style.font_size / @as(f64, @floatFromInt(f.shape.upem));
            const vertical = l.st.style.vertical;
            const tall = (f.ascent - f.descent) * k;
            if (e.lines[0]) |style| try l.line(s, style, if (vertical) tall / 2 else -f.underline * k, f.thickness * k, t);
            if (e.lines[1]) |style| try l.line(s, style, if (vertical) -tall / 2 else -f.ascent * k, f.thickness * k, t);
            var p: Path = .{};
            defer p.deinit(r.gpa);
            for (l.order.items[s.from..s.to]) |at| {
                const c = &l.clusters.items[at];
                if (!c.visible) continue;
                const own = l.face(c.face);
                const scale = e.style.font_size / @as(f64, @floatFromInt(own.shape.upem));
                const m = s.m.mul(c.m).mul(c.turn).mul(.scale(scale * c.squeeze, -scale));
                var x: f64 = 0;
                for (l.glyphs.items[c.glyphs[0]..c.glyphs[1]]) |g| {
                    const to = m.mul(.translate(x + @as(f64, @floatFromInt(g.dx)), @floatFromInt(g.dy)));
                    x += @floatFromInt(g.advance);
                    if (t == .measure) {
                        const b = own.shape.extents(g.id) orelse continue;
                        if (b.width == 0 or b.height == 0) continue;
                        try r.work.spend(100);
                        const x0: f64 = @floatFromInt(b.x_bearing);
                        const y1: f64 = @floatFromInt(b.y_bearing);
                        // Outlines may start elsewhere than the side bearing says.
                        const slack: f64 = @floatFromInt(@abs(b.x_bearing) + 1);
                        const ink = to.box(.{ .x0 = x0 - slack, .x1 = x0 + @as(f64, @floatFromInt(b.width)) + slack, .y0 = y1 + @as(f64, @floatFromInt(b.height)), .y1 = y1 });
                        render.reach(l.st.m.box(ink), l.within(e.style), t.measure);
                        continue;
                    }
                    try r.work.spend(3000);
                    if (g.id > std.math.maxInt(u16)) continue;
                    own.outlines.outline(@intCast(g.id), &outline) catch continue;
                    try r.work.spend(outline.np * 30);
                    try addOutline(r.gpa, &p, &outline, to);
                    // Not all of a long text in memory at once.
                    if (p.points.items.len > 1 << 18) {
                        try r.paintIn(e.id, &p, l.box, l.within(e.style), t);
                        p.deinit(r.gpa);
                    }
                }
            }
            if (t == .draw and p.verbs.items.len > 0) try r.paintIn(e.id, &p, l.box, l.within(e.style), t);
            if (e.lines[2]) |style| try l.line(s, style, if (vertical) 0 else -f.strike * k, f.thickness * k, t);
        }
    }

    /// A line along a span, broken where glyphs are turned or moved.
    noinline fn line(l: *Layout, s: Span, style: *const Style, dy: f64, thickness: f64, t: render.Target) Error!void {
        const gpa = l.r.gpa;
        var p: Path = .{};
        defer p.deinit(gpa);
        const order = l.order.items[s.from..s.to];
        var i: usize = 0;
        while (i < order.len) {
            const c = &l.clusters.items[order[i]];
            var width = c.advance;
            i += 1;
            while (i < order.len and order[i] == order[i - 1] + 1 and !l.clusters.items[order[i]].moved) : (i += 1) width += l.clusters.items[order[i]].advance;
            if (!c.visible or !(width > 0 and thickness > 0)) continue;
            const m = s.m.mul(c.m);
            const b: Box = .xywh(0, dy - thickness / 2, width, thickness);
            for (b.corners(), 0..) |q, k| if (k == 0) try p.move(gpa, m.apply(q)) else try p.line(gpa, m.apply(q));
            try p.close(gpa);
        }
        if (p.verbs.items.len == 0) return;
        var own = style.*;
        own.visible = l.elements.items[s.element].style.visible;
        const st = l.within(&own);
        if (t == .measure) return render.reach(p.bounds(st.m), st, t.measure);
        try l.r.paintIn(l.elements.items[s.element].id, &p, l.box, st, t);
    }
};

/// TrueType outlines: a point off the curve controls a quadratic, and between two of those lies
/// one on it.
noinline fn addOutline(gpa: Allocator, p: *Path, o: *const zf.Outline, m: Matrix) !void {
    const Q = struct {
        m: Matrix,
        fn at(q: @This(), v: zf.truetype.Point) Point {
            return q.m.apply(.{ .x = v.x, .y = v.y });
        }
    };
    const q: Q = .{ .m = m };
    var from: usize = 0;
    for (o.contourEnds()) |end| {
        const pts = o.pointSlice()[from .. @as(usize, end) + 1];
        from = @as(usize, end) + 1;
        if (pts.len < 2) continue;
        const begin: usize = for (pts, 0..) |v, i| {
            if (v.on) break i;
        } else 0;
        const start = if (pts[begin].on) q.at(pts[begin]) else q.at(pts[0]).lerp(q.at(pts[pts.len - 1]), 0.5);
        try p.move(gpa, start);
        var control: ?Point = null;
        // A contour without a point on the curve goes through all of its points.
        for (@intFromBool(pts[begin].on)..pts.len) |i| {
            const v = pts[(begin + i) % pts.len];
            const to = q.at(v);
            if (v.on) {
                if (control) |c| try p.quad(gpa, c, to) else try p.line(gpa, to);
                control = null;
            } else {
                if (control) |c| try p.quad(gpa, c, c.lerp(to, 0.5));
                control = to;
            }
        }
        if (control) |c| try p.quad(gpa, c, start);
        try p.close(gpa);
    }
}

// ---- a chunk ----------------------------------------------------------------------------------

const Chunk = struct {
    l: *Layout,
    text: []const u32,
    /// Each character's place in the whole text.
    where: []const u32,
    /// Its first cluster.
    first: usize,
    /// Of its first character.
    style: *const Style,

    fn elementAt(c: *const Chunk, i: u32) u32 {
        return c.l.owner[c.where[i]];
    }

    /// Returns where the next chunk starts if it does not say so itself.
    fn place(c: *Chunk, pen: Point, flow: ?*const Flow) Error!Point {
        const l = c.l;
        try c.shape();
        const clusters = l.clusters.items[c.first..];
        const x = Layout.given(l.at[0][c.where[0]]);
        const y = Layout.given(l.at[1][c.where[0]]);
        const from: Point = if (flow != null) .{ .x = 0, .y = 0 } else .{ .x = x orelse pen.x, .y = y orelse pen.y };
        if (clusters.len == 0) return from;
        const vertical = l.st.style.vertical;
        for (clusters) |*k| c.measure(k, vertical);
        c.spacing(clusters);
        try c.lengths(clusters);
        const shifts = try c.offsets(clusters);
        const end = if (flow) |f| try c.along(f, (if (vertical) y else x) orelse 0, clusters, shifts) else c.straight(clusters, shifts);
        var base: Matrix = .translate(from.x, from.y);
        if (vertical and flow == null) base = base.mul(.rotate(90));
        try c.spansOf(clusters, base, flow == null);
        return .{ .x = from.x + (if (vertical and flow == null) end.y else end.x), .y = from.y + (if (vertical and flow == null) end.x else end.y) };
    }

    // ---- shaping --------------------------------------------------------------------------------

    const Want = struct {
        face: fonts.Index,
        small_caps: bool,
        kerning: bool,
    };

    fn want(c: *const Chunk, i: u32) Error!Want {
        const e = c.elementAt(i);
        const s = c.l.elements.items[e].style;
        return .{ .face = try c.l.faceOf(e), .small_caps = s.small_caps, .kerning = s.kerning };
    }

    /// Clusters from left to right.
    fn shape(c: *Chunk) Error!void {
        const l = c.l;
        try l.r.work.spend(c.text.len * 300 + 2000);
        const items = zs.paragraph.itemize(l.a, c.text, .ltr) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.TooComplex,
        };
        // Cut again where the font changes; the shaper still sees what stands around a run.
        const Run = struct { item: zs.paragraph.Item, want: Want };
        var runs: std.ArrayList(Run) = .empty;
        for (items.items) |item| {
            var from = item.start;
            var now = try c.want(@intCast(from));
            for (item.start + 1..item.end + 1) |i| {
                const other = if (i < item.end) try c.want(@intCast(i)) else null;
                if (other) |o| if (std.meta.eql(o, now)) continue;
                try runs.append(l.a, .{ .item = .{ .start = from, .end = i, .level = item.level, .script = item.script }, .want = now });
                from = i;
                if (other) |o| now = o;
            }
        }
        zs.bidi.reorder(Run, runs.items, struct {
            fn level(r: Run) u8 {
                return r.item.level;
            }
        }.level);
        for (runs.items) |run| {
            const from = l.clusters.items.len;
            var used: [max_tries]fonts.Index = undefined;
            used[0] = run.want.face;
            try c.shapeRun(run.item.start, run.item.end, run.item, run.want, &used, 1);
            std.mem.sort(Cluster, l.clusters.items[from..], run.item.rtl(), struct {
                fn less(rtl: bool, a: Cluster, b: Cluster) bool {
                    return if (rtl) b.start < a.start else a.start < b.start;
                }
            }.less);
        }
    }

    fn shapeRun(c: *Chunk, start: usize, end: usize, item: zs.paragraph.Item, w: Want, used: *[max_tries]fonts.Index, tries: usize) Error!void {
        var from = start;
        while (from < end) {
            var to = @min(end, from + max_run);
            if (to < end) {
                var i = to;
                while (i > from) : (i -= 1) if (c.text[i - 1] == ' ') {
                    to = i;
                    break;
                };
            }
            try c.shapePart(from, to, item, w, used, tries);
            from = to;
        }
    }

    fn shapePart(c: *Chunk, start: usize, end: usize, item: zs.paragraph.Item, w: Want, used: *[max_tries]fonts.Index, tries: usize) Error!void {
        const l = c.l;
        const r = l.r;
        const index = used[tries - 1];
        const f = l.face(index);
        const plan = try planFor(r, f, .{ .face = index, .script = item.script, .rtl = item.rtl(), .small_caps = w.small_caps, .kerning = w.kerning });
        const b = &l.buffer;
        b.clear();
        for (c.text[start..end], start..) |cp, i| try b.add(cp, @intCast(i));
        b.setContext(c.text, start, end);
        try r.work.spend(2000 + (end - start) * 400);
        const font: zs.Font = .init(&f.shape);
        const allowed = std.math.clamp((end - start) * 8192, 1 << 19, 1 << 30);
        const result = zs.shape(plan, &font, b);
        try r.work.spend(@intCast(@max(0, @as(i64, @intCast(allowed)) - b.ops) * 10));
        try result;

        const info = b.text();
        const pos = b.positions();
        if (info.len > (end - start) * 16 + 64) try l.take(info.len * @sizeOf(Glyph) * 2);
        const first = l.clusters.items.len;
        var i: usize = 0;
        var before = end;
        while (i < info.len) {
            const at = info[i].cluster;
            const g0: u32 = @intCast(l.glyphs.items.len);
            var missing = false;
            while (i < info.len and info[i].cluster == at) : (i += 1) {
                if (info[i].glyph == 0) missing = true;
                try l.glyphs.append(l.a, .{ .id = info[i].glyph, .dx = pos[i].x_offset, .dy = pos[i].y_offset, .advance = pos[i].x_advance });
            }
            const next = if (item.rtl()) before else if (i < info.len) info[i].cluster else end;
            before = at;
            try l.clusters.append(l.a, .{ .start = at, .end = @intCast(@max(next, at + 1)), .face = index, .glyphs = .{ g0, @intCast(l.glyphs.items.len) }, .missing = missing });
        }
        if (tries == max_tries) return;

        // What this font does not have goes to others, as much at a time as one of them has.
        const Rest = struct { start: usize, end: usize, face: fonts.Index };
        var rest: std.ArrayList(Rest) = .empty;
        var kept = first;
        for (first..l.clusters.items.len) |k| {
            const x = l.clusters.items[k];
            const other = if (x.missing) blk: {
                try r.work.spend(l.set.faces.items.len * 60);
                break :blk l.set.instead(c.text[x.start], used[0..tries]);
            } else null;
            if (other) |o| {
                if (rest.items.len > 0) {
                    const p = &rest.items[rest.items.len - 1];
                    if (p.face == o and (p.end == x.start or x.end == p.start)) {
                        p.start = @min(p.start, x.start);
                        p.end = @max(p.end, x.end);
                        continue;
                    }
                }
                try rest.append(l.a, .{ .start = x.start, .end = x.end, .face = o });
            } else {
                l.clusters.items[kept] = x;
                kept += 1;
            }
        }
        l.clusters.items.len = kept;
        for (rest.items) |p| {
            used[tries] = p.face;
            try c.shapePart(p.start, p.end, item, w, used, tries + 1);
        }
    }

    // ---- measuring ------------------------------------------------------------------------------

    fn measure(c: *const Chunk, k: *Cluster, vertical: bool) void {
        const l = c.l;
        k.element = c.elementAt(k.start);
        const f = l.face(k.face);
        const s = l.elements.items[k.element].style.font_size / @as(f64, @floatFromInt(f.shape.upem));
        for (l.glyphs.items[k.glyphs[0]..k.glyphs[1]]) |g| {
            const w = @as(f64, @floatFromInt(g.advance)) * s;
            k.advance += w;
            k.width = @max(k.width, w);
        }
        k.ascent = f.ascent * s;
        k.descent = f.descent * s;
        if (!vertical) return;
        const middle = (k.ascent + k.descent) / 2;
        if (upright(c.text[k.start])) {
            k.turn = Matrix.translate(0, middle).mul(.translate(k.width / 2, -middle)).mul(.rotate(-90)).mul(.translate(-k.width / 2, middle));
            k.ascent = k.width / 2;
            k.descent = -k.width / 2;
        } else k.m = .translate(0, middle);
    }

    fn spacing(c: *const Chunk, clusters: []Cluster) void {
        for (clusters, 0..) |*k, i| {
            const s = c.l.elements.items[k.element].style;
            const cp = c.text[k.start];
            if (s.letter_spacing != 0 and spaced(zs.script.of(cp))) {
                if (i + 1 < clusters.len) k.advance += s.letter_spacing;
                if (!(k.advance > 0)) {
                    k.width = 0;
                    k.advance = 0;
                    k.glyphs[1] = k.glyphs[0];
                }
            }
            if (s.word_spacing != 0) switch (cp) {
                0x20, 0xA0, 0x1361, 0x10100, 0x10101, 0x1039F, 0x1091F => k.advance += s.word_spacing,
                else => {},
            };
        }
    }

    /// `textLength`, by space between the clusters or by the width of everything.
    fn lengths(c: *const Chunk, clusters: []Cluster) Error!void {
        const l = c.l;
        const all = l.elements.items;
        for (clusters) |k| {
            if (all[k.element].sized != none) break;
        } else return;
        const Sum = struct { width: f64 = 0, count: f64 = 0 };
        var sums: std.AutoHashMapUnmanaged(u32, Sum) = .empty;
        for (clusters) |k| {
            const e = all[k.element].sized;
            if (e == none) continue;
            const s = try sums.getOrPut(l.a, e);
            if (!s.found_existing) s.value_ptr.* = .{};
            s.value_ptr.width += if (all[e].squeeze) k.advance else k.width;
            s.value_ptr.count += 1;
        }
        for (clusters) |*k| {
            const e = all[k.element].sized;
            if (e == none) continue;
            const s = sums.get(e).?;
            if (all[e].squeeze) {
                const by = all[e].length / s.width;
                if (!(by >= 0.001 and by < values.huge)) continue;
                k.squeeze = by;
                k.advance *= by;
                k.width *= by;
            } else {
                k.extra = if (s.count > 1) (all[e].length - s.width) / (s.count - 1) else 0;
                k.advance = k.width + k.extra;
            }
        }
    }

    // ---- placing --------------------------------------------------------------------------------

    /// The sums of dx and dy up to each cluster, in the order of the text.
    fn offsets(c: *const Chunk, clusters: []const Cluster) Error![]Point {
        const l = c.l;
        const out = try l.a.alloc(Point, clusters.len);
        const at = try l.a.alloc(u32, c.text.len);
        @memset(at, none);
        for (clusters, 0..) |k, i| at[k.start] = @intCast(i);
        var sum: Point = .{ .x = 0, .y = 0 };
        for (at, c.where) |k, w| if (k != none) {
            sum.x += Layout.given(l.at[2][w]) orelse 0;
            sum.y += Layout.given(l.at[3][w]) orelse 0;
            out[k] = sum;
        };
        return out;
    }

    fn anchored(c: *const Chunk, width: f64) f64 {
        return switch (c.style.anchor) {
            .start => 0,
            .middle => -width / 2,
            .end => -width,
        };
    }

    /// One after the other. Returns the end, along and across.
    fn straight(c: *const Chunk, clusters: []Cluster, shifts: []Point) Point {
        const l = c.l;
        if (l.st.style.vertical) for (shifts) |*s| {
            const right = s.x;
            s.x = s.y;
            s.y = -right;
        };
        var from = std.math.inf(f64);
        var to = -std.math.inf(f64);
        var advance: f64 = 0;
        // Whatever the direction, the text starts and ends with these.
        var low: usize = 0;
        var high: usize = 0;
        for (clusters, shifts, 0..) |*k, s, i| {
            if (i > 0 and !s.eql(shifts[i - 1])) k.moved = true;
            const a = advance + s.x;
            const b = a + k.advance - k.extra;
            from = @min(from, a, b);
            to = @max(to, a, b);
            advance += k.advance;
            if (k.start < clusters[low].start) low = i;
            if (k.start > clusters[high].start) high = i;
        }
        var x = shifts[low].x - from + c.anchored(to - from);
        for (clusters, shifts) |*k, s| {
            k.m = k.m.mul(.translate(x + s.x, s.y));
            const angle = l.rotate[c.where[k.start]];
            if (angle != 0) {
                k.m = k.m.mul(.rotate(angle));
                k.moved = true;
            }
            x += k.advance;
        }
        return .{ .x = x + shifts[high].x, .y = shifts[high].y };
    }

    fn along(c: *const Chunk, f: *const Flow, start: f64, clusters: []Cluster, shifts: []const Point) Error!Point {
        const l = c.l;
        try l.r.work.spend(clusters.len * 1000);
        var width: f64 = 0;
        for (clusters) |k| width += k.advance;
        var at = start + f.start + c.anchored(width);
        var end: Point = .{ .x = 0, .y = 0 };
        for (clusters, shifts) |*k, s| {
            const half = k.width / 2;
            const spot = f.spot(at + s.x + half);
            at += k.advance;
            const p = spot orelse {
                k.visible = false;
                continue;
            };
            k.moved = true;
            var m = Matrix.translate(p.at.x, p.at.y).mul(.rotate(p.angle)).mul(.translate(-half, s.y + c.baseline(k.element)));
            const angle = l.rotate[c.where[k.start]];
            if (angle != 0) m = m.mul(.rotate(angle));
            k.m = m.mul(k.m);
            end = .{ .x = p.at.x + k.advance, .y = p.at.y };
        }
        return end;
    }

    fn baseline(c: *const Chunk, element: u32) f64 {
        const e = &c.l.elements.items[element];
        if (e.down == null) e.down = c.downOf(e);
        return e.down.?;
    }

    fn downOf(c: *const Chunk, e: *const Element) f64 {
        const l = c.l;
        // Chosen when the text was shaped.
        const f = l.face(e.face.?);
        const k = e.style.font_size / @as(f64, @floatFromInt(f.shape.upem));
        const down = e.shift.sub * f.subscript * k - e.shift.super * f.superscript * k - e.shift.by;
        if (l.st.style.vertical) return down;
        const own = l.r.d.get(e.id, .@"alignment-baseline") orelse "auto";
        const base = std.meta.stringToEnum(Style.Baseline, own) orelse .auto;
        return down + k * @as(f64, switch (if (base == .auto or base == .baseline) e.style.baseline else base) {
            .auto, .baseline, .alphabetic => 0,
            .@"before-edge", .@"text-before-edge", .@"text-top" => f.ascent,
            .@"after-edge", .@"text-after-edge", .@"text-bottom", .ideographic => f.descent,
            .middle => f.x_height / 2,
            .central => (f.ascent + f.descent) / 2,
            .hanging => f.ascent * 0.8,
            .mathematical => f.ascent / 2,
        });
    }

    /// Clusters sorted by the elements they belong to, in the order of the text.
    fn spansOf(c: *const Chunk, clusters: []Cluster, base: Matrix, shifted: bool) Error!void {
        const l = c.l;
        const span = try l.a.alloc(u32, c.text.len);
        const from = l.spans.items.len;
        for (span, 0..) |*s, i| {
            const e = c.elementAt(@intCast(i));
            if (i == 0 or e != l.spans.items[l.spans.items.len - 1].element) {
                try l.spans.append(l.a, .{ .element = e, .m = if (shifted) base.mul(.translate(0, c.baseline(e))) else base });
            }
            s.* = @intCast(l.spans.items.len - 1);
        }
        const spans = l.spans.items[from..];
        for (clusters) |k| l.spans.items[span[k.start]].to += 1;
        var n: u32 = @intCast(l.order.items.len);
        for (spans) |*s| {
            const count = s.to;
            s.from = n;
            s.to = n;
            n += count;
        }
        _ = try l.order.addManyAsSlice(l.a, clusters.len);
        for (clusters, c.first..) |*k, i| {
            const s = &l.spans.items[span[k.start]];
            l.order.items[s.to] = @intCast(i);
            s.to += 1;
            if (!k.visible) continue;
            const b: Box = .xywh(0, -k.ascent, if (k.advance > 0) k.advance else 1, k.ascent - k.descent);
            const m = s.m.mul(k.m).mul(k.turn);
            if (b.solid() and m.finite()) l.box = l.box.join(m.box(b));
        }
    }
};

/// Letters of these scripts join, or hang from a common line.
fn spaced(s: zs.Script) bool {
    return switch (s) {
        .arab, .syrc, .nkoo, .mani, .phlp, .mand, .mong, .phag, .deva, .beng, .guru, .modi, .shrd, .sylo, .tirh, .ogam => false,
        else => true,
    };
}

fn planFor(r: *Renderer, f: *const fonts.Face, key: PlanKey) Error!*zs.Plan {
    if (r.plans.get(key)) |p| return p;
    try r.work.spend(100_000 + (f.shape.gsub.b.len + f.shape.gpos.b.len) / 2);
    var features: [2]zs.Feature = undefined;
    var n: usize = 0;
    if (key.small_caps) {
        features[n] = .{ .tag = zs.tag("smcp") };
        n += 1;
    }
    if (!key.kerning) {
        features[n] = .{ .tag = zs.tag("kern"), .value = 0 };
        n += 1;
    }
    const p = try r.arena.create(zs.Plan);
    p.* = try .init(r.gpa, &f.shape, .{ .script = key.script, .direction = if (key.rtl) .rtl else .ltr }, features[0..n], &.{});
    errdefer p.deinit();
    var bytes: u64 = 4096;
    for (p.lookups, p.ready) |a, b| bytes += std.mem.sliceAsBytes(a).len + std.mem.sliceAsBytes(b).len;
    // Kept as long as the renderer.
    if (bytes > r.memory.*) return error.TooComplex;
    try r.plans.put(r.gpa, key, p);
    r.memory.* -= bytes;
    r.plan_memory += bytes;
    return p;
}

// ---- text on a path ---------------------------------------------------------------------------

const Flow = struct {
    segments: []const Segment,
    total: f64,
    start: f64,

    const Segment = struct {
        from: Point,
        c1: Point,
        c2: Point,
        to: Point,
        begins: f64,
        length: f64,

        fn point(s: *const Segment, t: f64) Point {
            const a = s.from.lerp(s.c1, t);
            const b = s.c1.lerp(s.c2, t);
            const c = s.c2.lerp(s.to, t);
            return a.lerp(b, t).lerp(b.lerp(c, t), t);
        }
    };
    const steps = 64;
    const Spot = struct { at: Point, angle: f64 };

    /// Null if there is no path to follow.
    fn of(l: *Layout, id: Id, st: State) Error!?*const Flow {
        const r = l.r;
        const d = r.d;
        var p: Path = .{};
        defer p.deinit(r.gpa);
        var m: Matrix = .identity;
        var claimed: ?f64 = null;
        if (d.get(id, .path)) |text| {
            try r.work.spend(text.len * 4);
            try values.pathData(r.gpa, text, &p);
        }
        if (p.verbs.items.len < 2) {
            p.deinit(r.gpa);
            const to = d.target(id) orelse return null;
            if (!d.tags[to].shape()) return null;
            try r.visit(to);
            var other = st;
            other.style = try r.styleAt(to, st.viewport);
            if (!try r.outline(to, d.tags[to], other, &p)) return null;
            m = r.transform(to, .transform, st.viewport, other.style.font_size) orelse return null;
            claimed = d.number(to, .pathLength);
        }
        try r.work.spend(p.verbs.items.len * steps * 10);
        var list: std.ArrayList(Segment) = .empty;
        var total: f64 = 0;
        try l.take(p.verbs.items.len * @sizeOf(Segment) * 2);
        var it = p.segments();
        while (it.next()) |s| {
            if (s.verb == .move) continue;
            var x: Segment = .{ .from = m.apply(s.from), .to = m.apply(s.to), .c1 = undefined, .c2 = undefined, .begins = total, .length = 0 };
            const line = s.verb != .cubic;
            x.c1 = if (line) x.from.lerp(x.to, 1.0 / 3.0) else m.apply(s.c1);
            x.c2 = if (line) x.from.lerp(x.to, 2.0 / 3.0) else m.apply(s.c2);
            var at = x.from;
            for (1..steps + 1) |i| {
                const q = x.point(@as(f64, @floatFromInt(i)) / steps);
                x.length += q.sub(at).length();
                at = q;
            }
            if (!std.math.isFinite(x.length)) return null;
            if (x.length == 0) continue;
            total += x.length;
            try list.append(l.a, x);
        }
        if (list.items.len == 0) return null;
        const f = try l.a.create(Flow);
        f.* = .{ .segments = list.items, .total = total, .start = 0 };
        if (d.length(id, .startOffset)) |o| {
            f.start = o.resolve(total, st.style.font_size);
            // Counted in what the author takes the length to be.
            if (o.unit != .percent) if (claimed) |c| {
                if (c > 0) f.start *= total / c else if (c == 0 and f.start != 0) {
                    f.start = std.math.copysign(@as(f64, values.huge), f.start);
                }
            };
        }
        return f;
    }

    /// The point so far along, and the way the path goes there.
    fn spot(f: *const Flow, along: f64) ?Spot {
        if (!(along >= 0 and along <= f.total)) return null;
        var lo: usize = 0;
        var hi = f.segments.len;
        while (hi - lo > 1) {
            const mid = lo + (hi - lo) / 2;
            if (f.segments[mid].begins <= along) lo = mid else hi = mid;
        }
        const s = &f.segments[lo];
        var left = along - s.begins;
        var at = s.from;
        for (1..steps + 1) |i| {
            const t = @as(f64, @floatFromInt(i)) / steps;
            const q = s.point(t);
            const way = q.sub(at);
            const length = way.length();
            if (left <= length or i == steps) {
                const k = if (length > 0) @min(1, left / length) else 0;
                const u = 1 - (t - (1 - k) / steps);
                const v = 1 - u;
                var dir = s.c1.sub(s.from).mul(u * u).add(s.c2.sub(s.c1).mul(2 * u * v)).add(s.to.sub(s.c2).mul(v * v));
                if (!(dir.length() > 0)) dir = way;
                return .{ .at = at.lerp(q, k), .angle = std.math.radiansToDegrees(std.math.atan2(dir.y, dir.x)) };
            }
            left -= length;
            at = q;
        }
        unreachable;
    }
};

test "a contour without a point on the curve runs through the middles" {
    const gpa = std.testing.allocator;
    var o: zf.Outline = try .init(gpa);
    defer o.deinit(gpa);
    // As around a circle: the corners of a square, all off the curve.
    for ([_][2]f32{ .{ 0, 0 }, .{ 0, 8 }, .{ 8, 8 }, .{ 8, 0 } }, 0..) |c, i| o.points[i] = .{ .x = c[0], .y = c[1], .on = false };
    o.ends[0] = 3;
    o.np = 4;
    o.nc = 1;
    var p: Path = .{};
    defer p.deinit(gpa);
    try addOutline(gpa, &p, &o, .identity);
    try std.testing.expectEqualSlices(@TypeOf(p.verbs.items[0]), &.{ .move, .cubic, .cubic, .cubic, .cubic, .close }, p.verbs.items);
    for ([_]usize{ 0, 3, 6, 9, 12 }, [_][2]f64{ .{ 4, 0 }, .{ 0, 4 }, .{ 4, 8 }, .{ 8, 4 }, .{ 4, 0 } }) |i, want| {
        try std.testing.expectEqual(want, .{ p.points.items[i].x, p.points.items[i].y });
    }
}
