//! Drawing SVG: shapes, strokes, gradients, patterns, clips, masks, markers, `use` and plain
//! text. The elements come from the HTML parser, their styles from the CSS cascade, so an
//! icon in a page takes its colour from the page. Nothing here fetches anything: references
//! work only within the document. Scripts, animation, `foreignObject` and filter elements
//! are left out.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zr = @import("zraster");
const zfont = @import("zfont");
const dom = @import("html/dom.zig");
const css = @import("css/style.zig");
const values = @import("css/values.zig");
const effects = @import("css/effects.zig");
const path = @import("paint/path.zig");
const gradients = @import("paint/gradient.zig");
const layer = @import("paint/layer.zig");
const text = @import("text.zig");
const data_url = @import("data_url.zig");
const decode = @import("image/decode.zig");
const image = @import("image/image.zig");
const Matrix = effects.Matrix;
const Rect = zr.Rect;
const Style = css.Style;
const NodeId = dom.NodeId;
const Color = values.Color;
const Error = Allocator.Error;

pub const limits = struct {
    /// Elements drawn, those repeated by `use` counted each time.
    pub const max_elements = 50_000;
    pub const max_depth = 64;
    /// Pixel steps one picture may cost, about a nanosecond each.
    pub const max_work: u64 = 1_500_000_000;
};

const Tag = enum { svg, g, a, @"switch", use, symbol, defs, path, rect, circle, ellipse, line, polyline, polygon, text, tspan, linearGradient, radialGradient, stop, pattern, clipPath, mask, marker, image };
const tags = std.StaticStringMap(Tag).initComptime(blk: {
    const all = std.enums.values(Tag);
    var kvs: [all.len]struct { []const u8, Tag } = undefined;
    for (all, 0..) |t, i| kvs[i] = .{ @tagName(t), t };
    break :blk kvs;
});

/// Whether elements of this name are acted on, or have nothing to show.
pub fn isKnown(name: []const u8) bool {
    if (tags.has(name)) return true;
    inline for (.{ "title", "desc", "metadata", "style", "script" }) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

// ---- reading attributes -------------------------------------------------------------------------

/// Numbers as SVG writes them: apart by spaces, commas, or nothing where a sign or a second
/// point makes the break clear.
pub const Numbers = struct {
    s: []const u8,
    i: usize = 0,

    pub fn skip(n: *Numbers) void {
        while (n.i < n.s.len) switch (n.s[n.i]) {
            ' ', '\t', '\n', '\r', '\x0c', ',' => n.i += 1,
            else => return,
        };
    }

    pub fn next(n: *Numbers) ?f32 {
        n.skip();
        const b = n.i;
        var i = b;
        const s = n.s;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
        const digits = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        var any = i > digits;
        if (i < s.len and s[i] == '.') {
            const dot = i;
            i += 1;
            while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
            if (i == dot + 1 and !any) return null;
            any = true;
        }
        if (!any) return null;
        if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
            var k = i + 1;
            if (k < s.len and (s[k] == '+' or s[k] == '-')) k += 1;
            if (k < s.len and std.ascii.isDigit(s[k])) {
                while (k < s.len and std.ascii.isDigit(s[k])) k += 1;
                i = k;
            }
        }
        // Digits past what a float can tell apart are of no use, however many are written.
        const v = std.fmt.parseFloat(f32, s[b..@min(i, b + 400)]) catch return null;
        n.i = i;
        return std.math.clamp(v, -1e9, 1e9);
    }

    /// An arc's flag: one digit, which may run into the next number.
    fn flag(n: *Numbers) ?bool {
        n.skip();
        if (n.i >= n.s.len or (n.s[n.i] != '0' and n.s[n.i] != '1')) return null;
        n.i += 1;
        return n.s[n.i - 1] == '1';
    }
};

/// Add the `d` of a path. What follows a mistake is dropped, as the standard asks.
pub fn addPathData(p: *path.Path, gpa: Allocator, d: []const u8) Error!void {
    var n: Numbers = .{ .s = d };
    var c: u8 = 0;
    var last: u8 = 0;
    var control: path.Point = .{ 0, 0 };
    while (true) {
        n.skip();
        if (n.i >= d.len) return;
        if (std.ascii.isAlphabetic(d[n.i])) {
            c = d[n.i];
            n.i += 1;
        } else if (c == 0 or c == 'z' or c == 'Z') return;
        if (last == 0 and c != 'M' and c != 'm') return;
        const low = std.ascii.toLower(c);
        const o: path.Point = if (c == low) p.at else .{ 0, 0 };
        const at = p.at;
        const pair = struct {
            fn f(q: *Numbers, from: path.Point) ?path.Point {
                const x = q.next() orelse return null;
                const y = q.next() orelse return null;
                return .{ from[0] + x, from[1] + y };
            }
        }.f;
        const mirrored: path.Point = .{ 2 * at[0] - control[0], 2 * at[1] - control[1] };
        switch (low) {
            'm' => {
                const q = pair(&n, o) orelse return;
                try p.moveTo(gpa, q);
                // Further pairs are lines.
                last = low;
                c = if (c == 'm') 'l' else 'L';
                continue;
            },
            'z' => try p.close(gpa),
            'l' => try p.lineTo(gpa, pair(&n, o) orelse return),
            'h' => try p.lineTo(gpa, .{ o[0] + (n.next() orelse return), at[1] }),
            'v' => try p.lineTo(gpa, .{ at[0], o[1] + (n.next() orelse return) }),
            'c' => {
                const a = pair(&n, o) orelse return;
                control = pair(&n, o) orelse return;
                try p.cubicTo(gpa, a, control, pair(&n, o) orelse return);
            },
            's' => {
                const a = if (last == 'c' or last == 's') mirrored else at;
                control = pair(&n, o) orelse return;
                try p.cubicTo(gpa, a, control, pair(&n, o) orelse return);
            },
            'q' => {
                control = pair(&n, o) orelse return;
                try p.quadTo(gpa, control, pair(&n, o) orelse return);
            },
            't' => {
                control = if (last == 'q' or last == 't') mirrored else at;
                try p.quadTo(gpa, control, pair(&n, o) orelse return);
            },
            'a' => {
                const rx = n.next() orelse return;
                const ry = n.next() orelse return;
                const turn = n.next() orelse return;
                const large = n.flag() orelse return;
                const sweep = n.flag() orelse return;
                try p.arcTo(gpa, rx, ry, turn, large, sweep, pair(&n, o) orelse return);
            },
            else => return,
        }
        last = low;
        if (p.points.items.len >= path.limits.max_points) return;
    }
}

/// The `transform` attribute, whose functions take plain numbers.
pub fn transformAttr(s: []const u8) Matrix {
    var m = effects.identity;
    var i: usize = 0;
    var count: usize = 0;
    while (count < 32) : (count += 1) {
        while (i < s.len and !std.ascii.isAlphabetic(s[i])) i += 1;
        const b = i;
        while (i < s.len and std.ascii.isAlphabetic(s[i])) i += 1;
        const name = s[b..i];
        const open = std.mem.indexOfScalarPos(u8, s, i, '(') orelse return m;
        const close = std.mem.indexOfScalarPos(u8, s, open, ')') orelse return m;
        var n: Numbers = .{ .s = s[open + 1 .. close] };
        i = close + 1;
        var v: [6]f32 = @splat(0);
        var k: usize = 0;
        while (k < 6) : (k += 1) v[k] = n.next() orelse break;
        if (k == 0) continue;
        const eq = std.mem.eql;
        const rad = std.math.pi / 180.0;
        const one: Matrix = if (eq(u8, name, "translate"))
            .{ 1, 0, 0, 1, v[0], v[1] }
        else if (eq(u8, name, "scale"))
            .{ v[0], 0, 0, if (k > 1) v[1] else v[0], 0, 0 }
        else if (eq(u8, name, "rotate")) blk: {
            const a = @mod(v[0], 360) * rad;
            const r: Matrix = .{ @cos(a), @sin(a), -@sin(a), @cos(a), 0, 0 };
            break :blk effects.multiply(effects.multiply(.{ 1, 0, 0, 1, v[1], v[2] }, r), .{ 1, 0, 0, 1, -v[1], -v[2] });
        } else if (eq(u8, name, "skewX"))
            .{ 1, 0, @tan(std.math.clamp(@rem(v[0], 180), -89.9, 89.9) * rad), 1, 0, 0 }
        else if (eq(u8, name, "skewY"))
            .{ 1, @tan(std.math.clamp(@rem(v[0], 180), -89.9, 89.9) * rad), 0, 1, 0, 0 }
        else if (eq(u8, name, "matrix") and k == 6)
            v
        else
            continue;
        m = effects.multiply(m, one);
    }
    return m;
}

/// A length in user units. Null when it is not one.
fn lengthOf(s: []const u8, em: f32, whole: f32) ?f32 {
    return lengthIn(s, .{ .em = em }, whole);
}

fn lengthIn(s: []const u8, ctx: values.LengthContext, whole: f32) ?f32 {
    var n: Numbers = .{ .s = s };
    const v = n.next() orelse return null;
    const unit = std.mem.trim(u8, s[n.i..], " \t\n\r");
    if (unit.len == 0) return v;
    if (unit[0] == '%') return v / 100 * whole;
    const u = values.unitOf(unit) orelse return null;
    return values.dimToPx(.{ .v = v * u[1], .unit = u[0] }, ctx);
}

const Fit = struct { x: f32 = 0.5, y: f32 = 0.5, slice: bool = false, stretch: bool = false };

fn fitOf(s: []const u8) Fit {
    var f: Fit = .{};
    if (std.mem.indexOf(u8, s, "none") != null) f.stretch = true;
    if (std.mem.indexOf(u8, s, "slice") != null) f.slice = true;
    if (std.mem.indexOf(u8, s, "xMin") != null) f.x = 0;
    if (std.mem.indexOf(u8, s, "xMax") != null) f.x = 1;
    if (std.mem.indexOf(u8, s, "YMin") != null) f.y = 0;
    if (std.mem.indexOf(u8, s, "YMax") != null) f.y = 1;
    return f;
}

pub fn viewBox(doc: *const dom.Document, node: NodeId) ?[4]f32 {
    var n: Numbers = .{ .s = doc.attr(node, "viewBox") orelse return null };
    var b: [4]f32 = undefined;
    for (&b) |*v| v.* = n.next() orelse return null;
    return if (b[2] > 0 and b[3] > 0) b else null;
}

/// The size a picture asks for: its width and height, or the shape of its view box.
pub fn naturalSize(doc: *const dom.Document, node: NodeId) [2]f32 {
    const box = viewBox(doc, node);
    const side = struct {
        fn f(d: *const dom.Document, n: NodeId, name: []const u8) ?f32 {
            const s = d.attr(n, name) orelse return null;
            if (std.mem.indexOfScalar(u8, s, '%') != null) return null;
            const v = lengthOf(s, 16, 0) orelse return null;
            return if (v > 0) @min(v, 16384) else null;
        }
    }.f;
    const w = side(doc, node, "width");
    const h = side(doc, node, "height");
    if (box) |b| {
        if (w) |x| return .{ x, h orelse @min(16384, x * b[3] / b[2]) };
        if (h) |y| return .{ @min(16384, y * b[2] / b[3]), y };
        const k = @min(1, 16384 / @max(b[2], b[3]));
        return .{ @max(1, b[2] * k), @max(1, b[3] * k) };
    }
    return .{ w orelse 300, h orelse 150 };
}

// ---- drawing ---------------------------------------------------------------------------------------

/// Pictures written into SVG as `data:`, decoded once. They are told apart by where the text
/// stands in memory, so a cache must be emptied before its documents go.
pub const Embedded = struct {
    map: std.AutoHashMapUnmanaged(usize, ?image.Image) = .empty,

    pub fn deinit(e: *Embedded, gpa: Allocator) void {
        e.clear(gpa);
        e.map.deinit(gpa);
    }

    pub fn clear(e: *Embedded, gpa: Allocator) void {
        var it = e.map.valueIterator();
        while (it.next()) |v| if (v.*) |*x| x.deinit(gpa);
        e.map.clearRetainingCapacity();
    }

    fn get(e: *Embedded, gpa: Allocator, href: []const u8) ?*const image.Image {
        if (!data_url.is(href)) return null;
        const g = e.map.getOrPut(gpa, @intFromPtr(href.ptr)) catch return null;
        if (!g.found_existing) {
            g.value_ptr.* = null;
            const bytes = (data_url.read(gpa, href) catch null) orelse return null;
            defer gpa.free(bytes);
            const v = decode.decode(gpa, bytes) catch null;
            // Decoding may have used this cache's memory, not its map.
            g.value_ptr.* = v;
        }
        return if (g.value_ptr.*) |*x| x else null;
    }
};

pub const Source = struct {
    doc: *const dom.Document,
    styles: *const css.Styles,
};

/// Draw the `svg` element `root` into the part of `target` inside `clip`. `to_device` takes the
/// picture's own box, `size` CSS pixels large with its corner at the origin, to device pixels.
pub fn draw(gpa: Allocator, src: Source, fonts: *const text.Fonts, raster: *path.Raster, embedded: *Embedded, root: NodeId, root_style: *const Style, target: zr.Surface, clip: Rect, to_device: Matrix, size: [2]f32) void {
    const seen = clip.intersect(target.bounds());
    if (seen.isEmpty() or !(size[0] > 0) or !(size[1] > 0)) return;
    var d: Drawer = .{ .gpa = gpa, .src = src, .fonts = fonts, .raster = raster, .embedded = embedded, .surface = target, .clip = seen, .rem = root_style.font_size };
    defer d.deinit();
    d.viewport(root, root_style, 0, to_device, size, 0) catch {};
}

const Paint = union(enum) { none, color: Color, server: NodeId };

const Drawer = struct {
    gpa: Allocator,
    src: Source,
    fonts: *const text.Fonts,
    raster: *path.Raster,
    embedded: *Embedded,
    rem: f32,
    surface: zr.Surface,
    clip: Rect,
    /// Size of the nearest view, which percentages are of.
    view: [2]f32 = .{ 100, 100 },
    elements: usize = 0,
    work: u64 = 0,
    shape: path.Path = .{},
    line: path.Path = .{},
    outline: ?zfont.truetype.Outline = null,
    /// Inside a clip path only the shapes count, all of them solid.
    solid: bool = false,
    /// The size a `use` gives the symbol it shows.
    given: [2]?f32 = .{ null, null },
    /// Clips and masks being drawn, so that none is used inside itself.
    active: [16]NodeId = undefined,
    active_count: usize = 0,
    /// Whose paint `context-fill` and `context-stroke` mean.
    context: ?*const Style = null,

    fn deinit(d: *Drawer) void {
        d.shape.deinit(d.gpa);
        d.line.deinit(d.gpa);
        if (d.outline) |*o| o.deinit(d.gpa);
    }

    fn attr(d: *const Drawer, n: NodeId, name: []const u8) ?[]const u8 {
        return d.src.doc.attr(n, name);
    }

    fn tagOf(d: *const Drawer, n: NodeId) ?Tag {
        const e = d.src.doc.get(n);
        return if (e.kind == .element and e.ns == .svg) tags.get(e.data) else null;
    }

    fn styleOf(d: *const Drawer, instance: u32, n: NodeId) ?*const Style {
        return d.src.styles.svg.get(.{ .instance = instance, .node = n });
    }

    /// Which way a percentage runs: across, down, or along the diagonal.
    const Axis = enum { x, y, both };

    fn len(d: *const Drawer, n: NodeId, name: []const u8, s: *const Style, axis: Axis) ?f32 {
        return lengthIn(d.attr(n, name) orelse return null, d.measures(s), switch (axis) {
            .x => d.view[0],
            .y => d.view[1],
            .both => d.diagonal(),
        });
    }

    /// A radius; a negative one counts as not given.
    fn radius(d: *const Drawer, n: NodeId, name: []const u8, s: *const Style, axis: Axis) ?f32 {
        const v = d.len(n, name, s, axis) orelse return null;
        return if (v >= 0) v else null;
    }

    fn measures(d: *const Drawer, s: *const Style) values.LengthContext {
        return .{ .em = s.font_size, .rem = d.rem, .vw = d.view[0], .vh = d.view[1], .line_height = s.font_size * 1.2 };
    }

    fn diagonal(d: *const Drawer) f32 {
        return @sqrt((d.view[0] * d.view[0] + d.view[1] * d.view[1]) / 2);
    }

    fn affords(d: *Drawer, r: Rect, steps: u64) bool {
        if (r.isEmpty()) return true;
        d.work += @as(u64, @intCast(r.w)) * @as(u64, @intCast(r.h)) * steps;
        return d.work < limits.max_work;
    }

    // ---- structure -----------------------------------------------------------------------------

    /// The contents of an `svg`, or of anything else with a view box, fitted to `size`.
    fn viewport(d: *Drawer, node: NodeId, s: *const Style, instance: u32, m_in: Matrix, size: [2]f32, depth: usize) Error!void {
        const saved = .{ d.view, d.clip };
        defer d.view, d.clip = saved;
        var m = m_in;
        d.view = size;
        if (viewBox(d.src.doc, node)) |b| {
            m = effects.multiply(m, boxFit(b, size, fitOf(d.attr(node, "preserveAspectRatio") orelse "")));
            d.view = .{ b[2], b[3] };
        }
        // The outermost picture is cut to its box by whoever placed it, if at all.
        if (depth > 0 and (s.overflow_x == .hidden or s.overflow_x == .scroll or s.overflow_x == .clip)) d.clip = d.clip.intersect(deviceBox(m_in, .{ 0, 0, size[0], size[1] }));
        try d.children(node, instance, m, depth);
    }

    fn boxFit(b: [4]f32, size: [2]f32, f: Fit) Matrix {
        const kx = size[0] / b[2];
        const ky = size[1] / b[3];
        if (f.stretch) return .{ kx, 0, 0, ky, -b[0] * kx, -b[1] * ky };
        const k = if (f.slice) @max(kx, ky) else @min(kx, ky);
        return .{ k, 0, 0, k, (size[0] - b[2] * k) * f.x - b[0] * k, (size[1] - b[3] * k) * f.y - b[1] * k };
    }

    fn deviceBox(m: Matrix, b: [4]f32) Rect {
        var lo: [2]f32 = @splat(1e8);
        var hi: [2]f32 = @splat(-1e8);
        for ([4][2]f32{ .{ b[0], b[1] }, .{ b[2], b[1] }, .{ b[0], b[3] }, .{ b[2], b[3] } }) |c| {
            const p = effects.point(m, c[0], c[1]);
            for (0..2) |i| {
                const v = if (std.math.isNan(p[i])) 0 else std.math.clamp(p[i], -1e8, 1e8);
                lo[i] = @min(lo[i], v);
                hi[i] = @max(hi[i], v);
            }
        }
        return Rect.fromEdges(@intFromFloat(@floor(lo[0])), @intFromFloat(@floor(lo[1])), @intFromFloat(@ceil(hi[0])), @intFromFloat(@ceil(hi[1])));
    }

    fn children(d: *Drawer, node: NodeId, instance: u32, m: Matrix, depth: usize) Error!void {
        var c = d.src.doc.get(node).first;
        while (c != dom.none) : (c = d.src.doc.get(c).next) try d.element(c, instance, m, depth + 1);
    }

    fn matrixOf(d: *const Drawer, node: NodeId, s: *const Style, m: Matrix) Matrix {
        return effects.multiply(m, d.ownMatrix(s, d.attr(node, "transform")));
    }

    /// An element's transform, about its origin: the corner of the view unless it says.
    fn ownMatrix(d: *const Drawer, s: *const Style, written: ?[]const u8) Matrix {
        const o: [2]f32 = if (s.origin) |x| .{ x[0].resolve(d.view[0]), x[1].resolve(d.view[1]) } else .{ 0, 0 };
        var m = effects.identity;
        // A CSS transform wins over the attribute.
        if (s.transform) |t| {
            const fixed: css.Transform = .{ .ops = t.ops, .origin = .{ .zero, .zero } };
            m = fixed.matrix(0, 0, d.view[0], d.view[1]);
        } else if (s.move) |v| m = .{ 1, 0, 0, 1, v[0].resolve(d.view[0]), v[1].resolve(d.view[1]) } else if (written) |t| m = transformAttr(t) else return m;
        return effects.multiply(.{ 1, 0, 0, 1, o[0], o[1] }, effects.multiply(m, .{ 1, 0, 0, 1, -o[0], -o[1] }));
    }

    /// The same for a gradient or pattern, where one that flattens everything is ignored.
    fn paintMatrix(d: *const Drawer, s: *const Style, written: ?[]const u8) Matrix {
        const m = d.ownMatrix(s, written);
        return if (effects.invert(m) == null) effects.identity else m;
    }

    fn element(d: *Drawer, node: NodeId, instance: u32, m_in: Matrix, depth: usize) Error!void {
        const tag = d.tagOf(node) orelse return;
        d.elements += 1;
        if (depth > limits.max_depth or d.elements > limits.max_elements or d.work > limits.max_work or d.clip.isEmpty()) return;
        switch (tag) {
            .defs, .linearGradient, .radialGradient, .stop, .pattern, .clipPath, .mask, .marker, .tspan => return,
            // Shown only by `use`, which gives it an instance.
            .symbol => if (instance == 0) return,
            else => {},
        }
        const s = d.styleOf(instance, node) orelse return;
        if (s.display == .none) return;
        const m = d.matrixOf(node, s, m_in);

        const cut = d.reference(d.attr(node, "clip-path"), .clipPath);
        const mask = if (d.solid) null else d.reference(d.attr(node, "mask"), .mask);
        const filters = if (d.solid) &.{} else s.filters;
        const opacity = if (d.solid) 1 else s.opacity;
        const blend = if (d.solid) effects.Blend.normal else s.blend;
        if (opacity >= 0.999 and cut == null and mask == null and filters.len == 0 and blend == .normal and !s.isolated) return d.contents(node, tag, s, instance, m, depth);
        if (opacity <= 0.001) return;

        // Everything inside goes on a layer of its own first.
        const area = d.clip;
        if (!d.affords(area, 12 + 24 * filters.len)) return;
        var own = zr.Surface.init(d.gpa, @intCast(area.w), @intCast(area.h)) catch return;
        defer own.deinit(d.gpa);
        @memset(own.pixels, 0);
        const saved = .{ d.surface, d.clip };
        const shift: Matrix = .{ 1, 0, 0, 1, @floatFromInt(-area.x), @floatFromInt(-area.y) };
        const moved = effects.multiply(shift, m);
        d.surface = own;
        d.clip = own.bounds();
        defer d.surface, d.clip = saved;
        try d.contents(node, tag, s, instance, moved, depth);
        const k = scaleOf(m);
        for (filters) |f| switch (f) {
            .blur => |b| try layer.blur(d.gpa, own, b * k),
            .color => |c| layer.recolor(own, c),
            .opacity => |o| layer.fade(own, o),
            .shadow => {},
        };
        const box = if (cut != null or mask != null) try d.boundsOf(node, s) else @as([4]f32, @splat(0));
        if (cut) |c| try d.within(c, box, moved, own, depth, false);
        if (mask) |c| try d.within(c, box, moved, own, depth, true);
        layer.fade(own, opacity);
        layer.layBlended(saved[0], area, area.x, area.y, own, blend);
    }

    /// Keep of `own` only what a clip path or a mask lets through. `box` is the box of what
    /// they are applied to.
    fn within(d: *Drawer, by: NodeId, box: [4]f32, m: Matrix, own: zr.Surface, depth: usize, is_mask: bool) Error!void {
        if (depth + 1 > limits.max_depth or d.active_count == d.active.len) return;
        for (d.active[0..d.active_count]) |a| if (a == by) return;
        d.active[d.active_count] = by;
        d.active_count += 1;
        defer d.active_count -= 1;
        if (!d.affords(own.bounds(), 10)) return layer.fade(own, 0);
        var stencil = zr.Surface.init(d.gpa, own.width, own.height) catch return;
        defer stencil.deinit(d.gpa);
        @memset(stencil.pixels, 0);
        const units = d.attr(by, if (is_mask) "maskContentUnits" else "clipPathUnits") orelse "";
        const s = d.styleOf(0, by) orelse &Style.initial;
        var to = if (is_mask) m else effects.multiply(m, d.ownMatrix(s, d.attr(by, "transform")));
        const boxed: Matrix = .{ box[2] - box[0], 0, 0, box[3] - box[1], box[0], box[1] };
        const empty = !(box[2] > box[0]) or !(box[3] > box[1]);
        if (std.mem.eql(u8, units, "objectBoundingBox")) {
            if (empty) return layer.fade(own, 0);
            to = effects.multiply(to, boxed);
        }
        {
            const saved = .{ d.surface, d.solid, d.clip };
            defer d.surface, d.solid, d.clip = saved;
            d.surface = stencil;
            d.clip = stencil.bounds();
            d.solid = !is_mask;
            if (is_mask) {
                try d.children(by, 0, to, depth);
            } else {
                var c = d.src.doc.get(by).first;
                while (c != dom.none) : (c = d.src.doc.get(c).next) if (d.canClip(c)) try d.element(c, 0, to, depth + 1);
            }
        }
        if (is_mask) {
            const kind = d.attr(by, "mask-type") orelse if (std.mem.indexOf(u8, d.attr(by, "style") orelse "", "mask-type") != null) (if (std.mem.indexOf(u8, d.attr(by, "style").?, "alpha") != null) "alpha" else "") else "";
            if (!std.mem.eql(u8, kind, "alpha")) {
                // A mask lets through as much as it is bright.
                for (stencil.pixels) |*p| {
                    const c = p.*;
                    const l = (@as(u32, zr.color.red(c)) * 54 + @as(u32, zr.color.green(c)) * 183 + @as(u32, zr.color.blue(c)) * 19 + 128) >> 8;
                    p.* = zr.color.scale(0xffffffff, @intCast(@min(255, l)));
                }
            }
            // It reaches a tenth past the box on every side unless it says otherwise.
            const user = std.mem.eql(u8, d.attr(by, "maskUnits") orelse "", "userSpaceOnUse");
            if (!user and empty) return layer.fade(own, 0);
            const whole: [2]f32 = if (user) d.view else .{ 1, 1 };
            const ctx = d.measures(s);
            const x = lengthIn(d.attr(by, "x") orelse "-10%", ctx, whole[0]) orelse -0.1 * whole[0];
            const y = lengthIn(d.attr(by, "y") orelse "-10%", ctx, whole[1]) orelse -0.1 * whole[1];
            const w = lengthIn(d.attr(by, "width") orelse "120%", ctx, whole[0]) orelse 1.2 * whole[0];
            const h = lengthIn(d.attr(by, "height") orelse "120%", ctx, whole[1]) orelse 1.2 * whole[1];
            if (!(w > 0) or !(h > 0)) return layer.fade(own, 0);
            d.line.clear();
            try d.line.rounded(d.gpa, x, y, w, h, @splat(.{ 0, 0 }));
            d.line.transform(if (user) m else effects.multiply(m, boxed));
            const c = try d.raster.fill(d.gpa, &d.line, .non_zero, stencil.bounds());
            layer.cut(stencil, if (c) |q| q.rect else .{}, if (c) |q| q.mask else null);
        }
        // Clips and masks may themselves be clipped and masked.
        if (d.reference(d.attr(by, if (is_mask) "mask" else "clip-path"), if (is_mask) .mask else .clipPath)) |outer| try d.within(outer, box, m, stencil, depth + 1, is_mask);
        layer.lay(own, own.bounds(), 0, 0, stencil, .keep);
    }

    /// Shapes, text, and `use` of either; groups do not clip.
    fn canClip(d: *const Drawer, node: NodeId) bool {
        return switch (d.tagOf(node) orelse return false) {
            .path, .rect, .circle, .ellipse, .line, .polyline, .polygon, .text => true,
            .use => if (d.src.styles.uses.get(.{ .instance = 0, .node = node })) |x| switch (d.tagOf(x.node) orelse return false) {
                .path, .rect, .circle, .ellipse, .line, .polyline, .polygon, .text => true,
                else => false,
            } else false,
            else => false,
        };
    }

    fn contents(d: *Drawer, node: NodeId, tag: Tag, s: *const Style, instance: u32, m: Matrix, depth: usize) Error!void {
        switch (tag) {
            .g, .a => try d.children(node, instance, m, depth),
            .@"switch" => {
                // The first child whose conditions hold.
                var c = d.src.doc.get(node).first;
                while (c != dom.none) : (c = d.src.doc.get(c).next) {
                    if (d.tagOf(c) == null or !d.suits(c)) continue;
                    return d.element(c, instance, m, depth + 1);
                }
            },
            .svg, .symbol => {
                const given = d.given;
                d.given = .{ null, null };
                const x = d.len(node, "x", s, .x) orelse 0;
                const y = d.len(node, "y", s, .y) orelse 0;
                const w = given[0] orelse d.len(node, "width", s, .x) orelse d.view[0];
                const h = given[1] orelse d.len(node, "height", s, .y) orelse d.view[1];
                if (w > 0 and h > 0) try d.viewport(node, s, instance, effects.multiply(m, .{ 1, 0, 0, 1, x, y }), .{ w, h }, depth);
            },
            .use => {
                const to = d.src.styles.uses.get(.{ .instance = instance, .node = node }) orelse return;
                const at = effects.multiply(m, .{ 1, 0, 0, 1, d.len(node, "x", s, .x) orelse 0, d.len(node, "y", s, .y) orelse 0 });
                const kind = d.tagOf(to.node) orelse return;
                d.given = if (kind == .symbol or kind == .svg) .{ d.len(node, "width", s, .x), d.len(node, "height", s, .y) } else .{ null, null };
                defer d.given = .{ null, null };
                const saved = d.context;
                defer d.context = saved;
                d.context = s;
                try d.element(to.node, to.instance, at, depth + 1);
            },
            .image => if (!d.solid and s.visibility == .visible) try d.picture(node, s, m),
            .text => try d.textElement(node, s, instance, m, depth),
            .path, .rect, .circle, .ellipse, .line, .polyline, .polygon => {
                if (s.visibility != .visible) return;
                d.shape.clear();
                d.shape.tolerance = 0.12 / @max(scaleOf(m), 1e-6);
                try d.geometry(node, tag, s, &d.shape);
                try d.paint(s, m, tag != .line);
                if (!d.solid) try d.markers(node, tag, s, m, depth);
            },
            else => {},
        }
    }

    /// Whether an element's conditions hold: English, and no extensions.
    fn suits(d: *const Drawer, node: NodeId) bool {
        if (d.attr(node, "requiredExtensions") != null) return false;
        const l = d.attr(node, "systemLanguage") orelse return true;
        var it = std.mem.tokenizeAny(u8, l, ", \t\n");
        while (it.next()) |x| if (std.ascii.eqlIgnoreCase(x, "en") or std.ascii.startsWithIgnoreCase(x, "en-")) return true;
        return false;
    }

    /// A picture written into the document. Ones elsewhere are not fetched.
    fn picture(d: *Drawer, node: NodeId, s: *const Style, m: Matrix) Error!void {
        const href = d.attr(node, "href") orelse for (d.src.doc.get(node).attrs) |a| {
            if (a.ns == .xlink and std.mem.eql(u8, a.name, "href") or std.mem.eql(u8, a.name, "xlink:href")) break a.value;
        } else return;
        const img = d.embedded.get(d.gpa, href) orelse return;
        const n = img.size();
        if (!(n[0] > 0) or !(n[1] > 0)) return;
        const gw = d.len(node, "width", s, .x);
        const gh = d.len(node, "height", s, .y);
        const w = gw orelse if (gh) |h| h * n[0] / n[1] else n[0];
        const h = gh orelse if (gw) |x| x * n[1] / n[0] else n[1];
        if (!(w > 0) or !(h > 0)) return;
        const frame = effects.multiply(m, .{ 1, 0, 0, 1, d.len(node, "x", s, .x) orelse 0, d.len(node, "y", s, .y) orelse 0 });
        const fit = boxFit(.{ 0, 0, n[0], n[1] }, .{ w, h }, fitOf(d.attr(node, "preserveAspectRatio") orelse ""));
        const to = effects.multiply(frame, fit);
        const clip = d.clip.intersect(deviceBox(frame, .{ 0, 0, w, h }));
        if (clip.isEmpty() or !d.affords(clip, 12)) return;
        // Brought close to its final size first, since sampling skips pixels when shrinking.
        const kx = @sqrt(to[0] * to[0] + to[1] * to[1]);
        const ky = @sqrt(to[2] * to[2] + to[3] * to[3]);
        const pw: u32 = @intFromFloat(std.math.clamp(@ceil(n[0] * kx), 1, 4096));
        const ph: u32 = @intFromFloat(std.math.clamp(@ceil(n[1] * ky), 1, 4096));
        var made: ?zr.Surface = null;
        defer if (made) |*x| x.deinit(d.gpa);
        if (img.vector) |v| {
            if (d.active_count == d.active.len or !d.affords(Rect.init(0, 0, @intCast(pw), @intCast(ph)), 8)) return;
            made = v.drawPlain(d.gpa, d.fonts, pw, ph) catch return;
        } else if (pw <= img.surface.width and ph <= img.surface.height and (pw < img.surface.width or ph < img.surface.height)) {
            made = image.shrink(d.gpa, img.surface, pw, ph) catch return;
        }
        const src = made orelse img.surface;
        const back: Matrix = .{ n[0] / @as(f32, @floatFromInt(src.width)), 0, 0, n[1] / @as(f32, @floatFromInt(src.height)), 0, 0 };
        layer.layThrough(d.surface, clip, effects.multiply(to, back), src, .over);
    }

    // ---- shapes ------------------------------------------------------------------------------------

    fn geometry(d: *const Drawer, node: NodeId, tag: Tag, s: *const Style, p: *path.Path) Error!void {
        const gpa = d.gpa;
        switch (tag) {
            .path => if (d.attr(node, "d")) |v| try addPathData(p, gpa, v),
            .rect => {
                const w = d.len(node, "width", s, .x) orelse 0;
                const h = d.len(node, "height", s, .y) orelse 0;
                if (!(w > 0) or !(h > 0)) return;
                const x = d.len(node, "x", s, .x) orelse 0;
                const y = d.len(node, "y", s, .y) orelse 0;
                const a = d.radius(node, "rx", s, .x);
                const b = d.radius(node, "ry", s, .y);
                const rx = std.math.clamp(a orelse b orelse 0, 0, w / 2);
                const ry = std.math.clamp(b orelse a orelse 0, 0, h / 2);
                try p.rounded(gpa, x, y, w, h, @splat(.{ rx, ry }));
            },
            .circle => {
                const r = d.len(node, "r", s, .both) orelse 0;
                try p.ellipse(gpa, d.len(node, "cx", s, .x) orelse 0, d.len(node, "cy", s, .y) orelse 0, r, r);
            },
            .ellipse => {
                const rx = d.radius(node, "rx", s, .x);
                const ry = d.radius(node, "ry", s, .y);
                try p.ellipse(gpa, d.len(node, "cx", s, .x) orelse 0, d.len(node, "cy", s, .y) orelse 0, rx orelse ry orelse 0, ry orelse rx orelse 0);
            },
            .line => {
                try p.moveTo(gpa, .{ d.len(node, "x1", s, .x) orelse 0, d.len(node, "y1", s, .y) orelse 0 });
                try p.lineTo(gpa, .{ d.len(node, "x2", s, .x) orelse 0, d.len(node, "y2", s, .y) orelse 0 });
            },
            .polyline, .polygon => {
                var n: Numbers = .{ .s = d.attr(node, "points") orelse return };
                var first = true;
                while (n.next()) |x| {
                    const y = n.next() orelse break;
                    if (first) try p.moveTo(gpa, .{ x, y }) else try p.lineTo(gpa, .{ x, y });
                    first = false;
                }
                if (tag == .polygon and !first) try p.close(gpa);
            },
            else => {},
        }
    }

    /// The box around an element's shapes, in its own units.
    fn boundsOf(d: *Drawer, node: NodeId, s: *const Style) Error![4]f32 {
        var p: path.Path = .{};
        defer p.deinit(d.gpa);
        try d.collect(node, s, effects.identity, &p, 0);
        return p.bounds() orelse .{ 0, 0, 0, 0 };
    }

    fn collect(d: *Drawer, node: NodeId, s: *const Style, m: Matrix, out: *path.Path, depth: usize) Error!void {
        d.elements += 1;
        if (depth > limits.max_depth or d.elements > limits.max_elements) return;
        const tag = d.tagOf(node) orelse return;
        if (tag == .g or tag == .a) {
            var c = d.src.doc.get(node).first;
            while (c != dom.none) : (c = d.src.doc.get(c).next) if (d.styleOf(0, c)) |x| try d.collect(c, x, d.matrixOf(c, x, m), out, depth + 1);
            return;
        }
        if (tag == .text) {
            // The first line's letters, as tall as the font.
            const face = d.fonts.metrics(fontOf(s), s.font_size);
            var space = true;
            const w = try d.measure(node, s, 0, &space, 0);
            const x = (d.len(node, "x", s, .x) orelse 0) - switch (s.ink.anchor) {
                .middle => w / 2,
                .end => w,
                else => 0,
            };
            const y = d.len(node, "y", s, .y) orelse 0;
            for ([2]path.Point{ .{ x, y - face.ascent }, .{ x + w, y + face.descent } }) |q| try out.points.append(d.gpa, effects.point(m, q[0], q[1]));
            return;
        }
        var p: path.Path = .{ .tolerance = 0.5 };
        defer p.deinit(d.gpa);
        try d.geometry(node, tag, s, &p);
        p.transform(m);
        for (p.points.items) |q| if (out.points.items.len < path.limits.max_points) try out.points.append(d.gpa, q);
    }

    fn scaleOf(m: Matrix) f32 {
        const k = @sqrt(@abs(m[0] * m[3] - m[1] * m[2]));
        return if (std.math.isFinite(k)) k else 1;
    }

    /// Fill and stroke `d.shape`, which is in user units.
    fn paint(d: *Drawer, s: *const Style, m: Matrix, filled: bool) Error!void {
        const ink = s.ink;
        const k = scaleOf(m);
        const across = d.diagonal();
        const width = @max(0, ink.width.resolve(across));
        var dash: [32]f32 = undefined;
        const n = @min(ink.dash.len, dash.len);
        for (dash[0..n], ink.dash[0..n]) |*o, l| o.* = l.resolve(across);
        const pen: path.Pen = .{
            .width = if (ink.fixed_width) width / @max(k, 1e-6) else width,
            .cap = ink.cap,
            .join = ink.join,
            .miter_limit = ink.miter_limit,
            .dash = dash[0..n],
            .dash_offset = ink.dash_offset.resolve(across),
        };
        const stroke = if (d.solid) Paint.none else d.paintOf(ink.stroke, s);
        d.line.clear();
        d.line.tolerance = d.shape.tolerance;
        if (stroke != .none and pen.width * k > 0.01) try d.shape.stroke(d.gpa, pen, &d.line);
        const box = d.shape.bounds() orelse return;
        d.shape.transform(m);
        d.line.transform(m);
        const fill = if (d.solid) Paint{ .color = Color.black } else d.fitting(ink.fill, d.paintOf(ink.fill, s), s, box);
        const line = d.fitting(ink.stroke, stroke, s, box);
        for ([2]bool{ ink.stroke_first, !ink.stroke_first }) |stroke_now| {
            if (stroke_now) {
                if (d.line.points.items.len > 0) try d.pour(&d.line, .non_zero, line, ink.stroke_opacity, s, m, box);
            } else if (filled) {
                if (fill != .none) try d.pour(&d.shape, if (d.solid) ink.clip_rule else ink.fill_rule, fill, if (d.solid) 1 else ink.fill_opacity, s, m, box);
            }
        }
    }

    /// A straight line has no box to fit a gradient or pattern to: the colour given beside it
    /// is used, if there is one.
    fn fitting(d: *const Drawer, asked: css.Ink.Paint, p: Paint, s: *const Style, box: [4]f32) Paint {
        if (p != .server or asked != .server or box[2] > box[0] and box[3] > box[1]) return p;
        const units = d.borrowed(p.server, if (d.tagOf(p.server) == .pattern) "patternUnits" else "gradientUnits") orelse "";
        return if (std.mem.eql(u8, units, "userSpaceOnUse")) p else d.paintOf(asked.server.fallback.*, s);
    }

    fn paintOf(d: *const Drawer, p: css.Ink.Paint, s: *const Style) Paint {
        return switch (p) {
            .none => .none,
            .context_fill, .context_stroke => if (d.context) |c| switch (if (p == .context_fill) c.ink.fill else c.ink.stroke) {
                .context_fill, .context_stroke => .none,
                else => |x| d.paintOf(x, c),
            } else .none,
            .color => |c| .{ .color = c orelse s.color },
            .server => |x| if (d.byId(x.id)) |n| switch (d.tagOf(n) orelse .g) {
                .linearGradient, .radialGradient, .pattern => .{ .server = n },
                else => d.paintOf(x.fallback.*, s),
            } else d.paintOf(x.fallback.*, s),
        };
    }

    fn byId(d: *const Drawer, id: []const u8) ?NodeId {
        return d.src.styles.ids.get(id);
    }

    /// The element of kind `want` that `url(#name)` points at.
    fn reference(d: *const Drawer, value: ?[]const u8, want: Tag) ?NodeId {
        const v = value orelse return null;
        const b = std.mem.indexOfScalar(u8, v, '#') orelse return null;
        const e = std.mem.indexOfAnyPos(u8, v, b, ")\"' ") orelse v.len;
        const n = d.byId(v[b + 1 .. e]) orelse return null;
        return if (d.tagOf(n) == want) n else null;
    }

    /// Put paint wherever `p`, now in device pixels, covers.
    fn pour(d: *Drawer, p: *path.Path, rule: path.Rule, what: Paint, opacity: f32, s: *const Style, m: Matrix, box: [4]f32) Error!void {
        const b = p.bounds() orelse return;
        const reach = Rect.fromEdges(@intFromFloat(@floor(b[0])), @intFromFloat(@floor(b[1])), @intFromFloat(@ceil(b[2])), @intFromFloat(@ceil(b[3]))).intersect(d.clip);
        if (reach.isEmpty() or !d.affords(reach, if (what == .color) 4 else 16)) return;
        const c = try d.raster.fill(d.gpa, p, rule, d.clip) orelse return;
        switch (what) {
            .none => {},
            .color => |x| zr.Canvas.init(d.surface).mask(c.rect.x, c.rect.y, c.mask, pixel(x, opacity)),
            .server => |n| if (d.tagOf(n) == .pattern) try d.pattern(n, c, opacity, m, box) else try d.gradient(n, c, opacity, s, m, box),
        }
    }

    fn pixel(c: Color, opacity: f32) zr.Pixel {
        return zr.color.premultiply(c.r, c.g, c.b, @intFromFloat(@as(f32, @floatFromInt(c.a)) * std.math.clamp(opacity, 0, 1) + 0.5));
    }

    // ---- gradients and patterns -----------------------------------------------------------------------

    /// An attribute of a gradient or pattern, or of the ones it refers to.
    fn borrowed(d: *const Drawer, node: NodeId, name: []const u8) ?[]const u8 {
        var n = node;
        const shape_of = for ([_][]const u8{ "x1", "y1", "x2", "y2", "cx", "cy", "r", "fx", "fy", "x", "y", "width", "height" }) |g| {
            if (std.mem.eql(u8, g, name)) break true;
        } else false;
        for (0..8) |_| {
            // A radial gradient has no use for a linear one's ends.
            if (!shape_of or d.tagOf(n) == d.tagOf(node)) if (d.attr(n, name)) |v| return v;
            n = d.linked(n) orelse return null;
        }
        return null;
    }

    fn linked(d: *const Drawer, n: NodeId) ?NodeId {
        const to = d.byId(css.localHref(d.src.doc, n) orelse return null) orelse return null;
        const from = d.tagOf(n) orelse return null;
        // Gradients borrow from gradients, patterns from patterns.
        return switch (d.tagOf(to) orelse return null) {
            .linearGradient, .radialGradient => if (from == .linearGradient or from == .radialGradient) to else null,
            .pattern => if (from == .pattern) to else null,
            else => null,
        };
    }

    fn gradient(d: *Drawer, node: NodeId, c: path.Raster.Covered, opacity: f32, s: *const Style, m: Matrix, box: [4]f32) Error!void {
        const user = std.mem.eql(u8, d.borrowed(node, "gradientUnits") orelse "", "userSpaceOnUse");
        var to = m;
        if (!user) {
            // A shape with no width or height has no box to fit a gradient to.
            if (!(box[2] > box[0]) or !(box[3] > box[1])) return;
            to = effects.multiply(to, .{ box[2] - box[0], 0, 0, box[3] - box[1], box[0], box[1] });
        }
        to = effects.multiply(to, d.paintMatrix(d.styleOf(0, node) orelse &Style.initial, d.borrowed(node, "gradientTransform")));
        const back = effects.invert(to) orelse return;

        var ramp: gradients.Ramp = .{ .apart = true };
        var from = node;
        for (0..8) |_| {
            var k = d.src.doc.get(from).first;
            while (k != dom.none) : (k = d.src.doc.get(k).next) {
                if (d.tagOf(k) != .stop) continue;
                const x = d.styleOf(0, k) orelse continue;
                var col = x.ink.stop_color orelse x.color;
                col.a = @intFromFloat(@as(f32, @floatFromInt(col.a)) * std.math.clamp(x.ink.stop_opacity * opacity, 0, 1) + 0.5);
                ramp.add(std.math.clamp(lengthOf(d.attr(k, "offset") orelse "0", 16, 1) orelse 0, 0, 1), col);
                if (ramp.n >= 256) break;
            }
            if (ramp.n > 0) break;
            from = d.linked(from) orelse break;
        }
        if (ramp.n == 0) return;

        const Get = struct {
            fn f(q: *const Drawer, n: NodeId, name: []const u8, whole: f32, otherwise: f32, st: *const Style) f32 {
                return lengthOf(q.borrowed(n, name) orelse return otherwise, st.font_size, whole) orelse otherwise;
            }
        };
        const w: f32 = if (user) d.view[0] else 1;
        const h: f32 = if (user) d.view[1] else 1;
        const across = @sqrt((w * w + h * h) / 2);
        const linear = d.tagOf(node) == .linearGradient;
        const x1 = if (linear) Get.f(d, node, "x1", w, 0, s) else Get.f(d, node, "cx", w, w / 2, s);
        const y1 = if (linear) Get.f(d, node, "y1", h, 0, s) else Get.f(d, node, "cy", h, h / 2, s);
        const x2 = if (linear) Get.f(d, node, "x2", w, w, s) else Get.f(d, node, "fx", w, x1, s);
        const y2 = if (linear) Get.f(d, node, "y2", h, 0, s) else Get.f(d, node, "fy", h, y1, s);
        const r = if (linear) 0 else @max(0, Get.f(d, node, "r", across, across / 2, s));
        const spread = d.borrowed(node, "spreadMethod") orelse "pad";
        const reflect = std.mem.eql(u8, spread, "reflect");
        const repeat = std.mem.eql(u8, spread, "repeat");
        const dx = x2 - x1;
        const dy = y2 - y1;
        const l2 = dx * dx + dy * dy;
        // The focus stays inside the circle.
        const pull = if (!linear and l2 > r * r * 0.98 and l2 > 0) r * 0.99 / @sqrt(l2) else 1;
        const fx = dx * pull;
        const fy = dy * pull;
        const a = r * r - fx * fx - fy * fy;
        var hint: usize = 0;
        for (0..@intCast(c.rect.h)) |j| {
            const y = c.rect.y + @as(i32, @intCast(j));
            const row = d.surface.row(@intCast(y))[@intCast(c.rect.x)..][0..@intCast(c.rect.w)];
            for (row, c.mask.row(@intCast(j))[0..row.len], 0..) |*o, cover, i| {
                if (cover == 0) continue;
                const q = effects.point(back, @as(f32, @floatFromInt(c.rect.x + @as(i32, @intCast(i)))) + 0.5, @as(f32, @floatFromInt(y)) + 0.5);
                const px = q[0] - x1;
                const py = q[1] - y1;
                var t: f32 = 1;
                if (linear) {
                    if (l2 > 0) t = (px * dx + py * dy) / l2;
                } else if (r > 0) {
                    // Where a line from the focus through the point meets the circle.
                    const ux = px - fx;
                    const uy = py - fy;
                    const b = ux * fx + uy * fy;
                    t = (b + @sqrt(@max(0, b * b + a * (ux * ux + uy * uy)))) / @max(a, 1e-9);
                }
                if (std.math.isNan(t)) t = 0;
                if (repeat) t = @mod(t, 1) else if (reflect) {
                    t = @mod(t, 2);
                    if (t > 1) t = 2 - t;
                }
                o.* = zr.color.over(zr.color.scale(ramp.look(t, &hint), cover), o.*);
            }
        }
    }

    fn pattern(d: *Drawer, node: NodeId, c: path.Raster.Covered, opacity: f32, m: Matrix, box: [4]f32) Error!void {
        const s = d.styleOf(0, node) orelse return;
        if (d.active_count == d.active.len) return;
        for (d.active[0..d.active_count]) |a| if (a == node) return;
        d.active[d.active_count] = node;
        d.active_count += 1;
        defer d.active_count -= 1;
        const user = std.mem.eql(u8, d.borrowed(node, "patternUnits") orelse "", "userSpaceOnUse");
        const bw = box[2] - box[0];
        const bh = box[3] - box[1];
        const get = struct {
            fn f(q: *const Drawer, n: NodeId, name: []const u8, whole: f32) f32 {
                return lengthOf(q.borrowed(n, name) orelse "0", 16, whole) orelse 0;
            }
        }.f;
        var x = get(d, node, "x", if (user) d.view[0] else 1);
        var y = get(d, node, "y", if (user) d.view[1] else 1);
        var w = get(d, node, "width", if (user) d.view[0] else 1);
        var h = get(d, node, "height", if (user) d.view[1] else 1);
        if (!user) {
            x = box[0] + x * bw;
            y = box[1] + y * bh;
            w *= bw;
            h *= bh;
        }
        if (!(w > 0) or !(h > 0)) return;
        var to = m;
        to = effects.multiply(to, d.paintMatrix(s, d.borrowed(node, "patternTransform")));
        const back = effects.invert(to) orelse return;
        const kx = std.math.clamp(@sqrt(to[0] * to[0] + to[1] * to[1]), 1e-3, 1e4);
        const ky = std.math.clamp(@sqrt(to[2] * to[2] + to[3] * to[3]), 1e-3, 1e4);
        // One tile, drawn at twice the size it will be seen, since it may be turned.
        const tw: u32 = @intFromFloat(std.math.clamp(@ceil(w * kx * 2), 1, 2048));
        const th: u32 = @intFromFloat(std.math.clamp(@ceil(h * ky * 2), 1, 2048));
        if (!d.affords(Rect.init(0, 0, @intCast(tw), @intCast(th)), 4)) return;
        var tile = zr.Surface.init(d.gpa, tw, th) catch return;
        defer tile.deinit(d.gpa);
        @memset(tile.pixels, 0);
        const sx = @as(f32, @floatFromInt(tw)) / w;
        const sy = @as(f32, @floatFromInt(th)) / h;
        var holder = node;
        for (0..8) |_| {
            if (d.src.doc.get(holder).first != dom.none) break;
            holder = d.linked(holder) orelse break;
        }
        // The coverage to paint through is in the shared raster, which the tile will use too.
        const cover = try d.gpa.dupe(u8, c.mask.data[0 .. c.mask.stride * c.mask.height]);
        defer d.gpa.free(cover);
        {
            const saved = .{ d.surface, d.clip, d.view, d.shape, d.line };
            d.surface = tile;
            d.clip = tile.bounds();
            d.shape = .{};
            d.line = .{};
            defer {
                d.shape.deinit(d.gpa);
                d.line.deinit(d.gpa);
                d.surface, d.clip, d.view, d.shape, d.line = saved;
            }
            var framed = node;
            for (0..8) |_| {
                if (d.attr(framed, "viewBox") != null) break;
                framed = d.linked(framed) orelse break;
            }
            if (viewBox(d.src.doc, framed)) |b| {
                const fit = boxFit(b, .{ w, h }, fitOf(d.borrowed(node, "preserveAspectRatio") orelse ""));
                try d.children(holder, 0, effects.multiply(.{ sx, 0, 0, sy, 0, 0 }, fit), limits.max_depth / 2);
            } else if (std.mem.eql(u8, d.borrowed(node, "patternContentUnits") orelse "", "objectBoundingBox")) {
                try d.children(holder, 0, .{ sx * bw, 0, 0, sy * bh, 0, 0 }, limits.max_depth / 2);
            } else try d.children(holder, 0, .{ sx, 0, 0, sy, 0, 0 }, limits.max_depth / 2);
        }
        const fade: u8 = @intFromFloat(std.math.clamp(opacity, 0, 1) * 255 + 0.5);
        for (0..@intCast(c.rect.h)) |j| {
            const py = c.rect.y + @as(i32, @intCast(j));
            const row = d.surface.row(@intCast(py))[@intCast(c.rect.x)..][0..@intCast(c.rect.w)];
            for (row, cover[j * c.mask.stride ..][0..row.len], 0..) |*o, k, i| {
                if (k == 0) continue;
                const q = effects.point(back, @as(f32, @floatFromInt(c.rect.x + @as(i32, @intCast(i)))) + 0.5, @as(f32, @floatFromInt(py)) + 0.5);
                if (std.math.isNan(q[0]) or std.math.isNan(q[1])) continue;
                const p = sampleTile(tile, @mod((q[0] - x) / w, 1), @mod((q[1] - y) / h, 1), .{ back[0] / w, back[1] / h, back[2] / w, back[3] / h });
                o.* = zr.color.over(zr.color.scale(zr.color.scale(p, fade), k), o.*);
            }
        }
    }

    /// The average of four places in the pixel; `step` is how far one pixel goes in the tile.
    fn sampleTile(t: zr.Surface, u: f32, v: f32, step: [4]f32) zr.Pixel {
        var sum: @Vector(4, u32) = @splat(2);
        for ([4][2]f32{ .{ -0.25, -0.25 }, .{ 0.25, -0.25 }, .{ -0.25, 0.25 }, .{ 0.25, 0.25 } }) |o| {
            const x = @mod(u + o[0] * step[0] + o[1] * step[2], 1) * @as(f32, @floatFromInt(t.width));
            const y = @mod(v + o[0] * step[1] + o[1] * step[3], 1) * @as(f32, @floatFromInt(t.height));
            if (std.math.isNan(x) or std.math.isNan(y)) return 0;
            const p = t.get(@min(t.width - 1, @as(u32, @intFromFloat(x))), @min(t.height - 1, @as(u32, @intFromFloat(y))));
            sum += .{ zr.color.alpha(p), zr.color.red(p), zr.color.green(p), zr.color.blue(p) };
        }
        sum >>= @splat(2);
        return zr.color.pack(@intCast(sum[0]), @intCast(sum[1]), @intCast(sum[2]), @intCast(sum[3]));
    }

    // ---- markers ---------------------------------------------------------------------------------------

    fn markers(d: *Drawer, node: NodeId, tag: Tag, s: *const Style, m: Matrix, depth: usize) Error!void {
        var which: [3]?NodeId = @splat(null);
        var any = false;
        for (&which, s.ink.markers) |*o, id| if (id) |x| {
            const n = d.byId(x) orelse continue;
            if (d.tagOf(n) != .marker) continue;
            o.* = n;
            any = true;
        };
        // A marker's own shapes carry none.
        if (!any or d.active_count == d.active.len) return;
        for (d.active[0..d.active_count]) |a| if (d.tagOf(a) == .marker) return;
        // The shape again, since painting has moved it to device pixels.
        var p: path.Path = .{ .tolerance = 0.1, .track = true };
        defer p.deinit(d.gpa);
        try d.geometry(node, tag, s, &p);
        const q = p.knots.items;
        for (q, 0..) |k, i| {
            const at: usize = if (i == 0) 0 else if (i + 1 == q.len) 2 else 1;
            // A single point has both a start and an end.
            for ([_]usize{ at, 2 }, 0..) |w, again| {
                if (again == 1 and (q.len != 1 or at == 2)) break;
                try d.marker(which[w] orelse continue, k, w == 0, s, m, depth);
            }
            if (d.elements > limits.max_elements) return;
        }
    }

    fn marker(d: *Drawer, node: NodeId, knot: path.Knot, start: bool, s: *const Style, m: Matrix, depth: usize) Error!void {
        const style = d.styleOf(0, node) orelse return;
        const orient = d.attr(node, "orient") orelse "0";
        const at = knot.at;
        var a: f32 = 0;
        if (std.mem.startsWith(u8, orient, "auto")) {
            // Half way between the way in and the way out.
            const in = unit(knot.in orelse knot.out orelse .{ 1, 0 });
            const out = unit(knot.out orelse knot.in orelse .{ 1, 0 });
            const x = in[0] + out[0];
            const y = in[1] + out[1];
            a = if (@abs(x) + @abs(y) < 1e-4) std.math.atan2(out[0], -out[1]) else std.math.atan2(y, x);
        } else {
            var n: Numbers = .{ .s = orient };
            const v = n.next() orelse 0;
            const of = orient[n.i..];
            const k: f32 = if (std.mem.startsWith(u8, of, "turn")) 360 else if (std.mem.startsWith(u8, of, "rad")) 180.0 / std.math.pi else if (std.mem.startsWith(u8, of, "grad")) 0.9 else 1;
            a = @mod(v * k, 360) * std.math.pi / 180;
        }
        if (start and std.mem.eql(u8, orient, "auto-start-reverse")) a += std.math.pi;
        const k = if (std.mem.eql(u8, d.attr(node, "markerUnits") orelse "", "userSpaceOnUse")) 1 else s.ink.width.resolve(d.diagonal());
        const w = d.len(node, "markerWidth", style, .x) orelse 3;
        const h = d.len(node, "markerHeight", style, .y) orelse 3;
        if (!(w > 0) or !(h > 0)) return;
        const fit = if (viewBox(d.src.doc, node)) |b| boxFit(b, .{ w, h }, fitOf(d.attr(node, "preserveAspectRatio") orelse "")) else effects.identity;
        const ref = effects.point(fit, d.len(node, "refX", style, .x) orelse 0, d.len(node, "refY", style, .y) orelse 0);
        const turn: Matrix = .{ @cos(a) * k, @sin(a) * k, -@sin(a) * k, @cos(a) * k, at[0], at[1] };
        const to = effects.multiply(m, effects.multiply(turn, .{ 1, 0, 0, 1, -ref[0], -ref[1] }));
        const saved = d.clip;
        defer d.clip = saved;
        const outer = d.context;
        defer d.context = outer;
        d.context = s;
        d.active[d.active_count] = node;
        d.active_count += 1;
        defer d.active_count -= 1;
        if (style.overflow_x == .hidden or style.overflow_x == .scroll or style.overflow_x == .clip) d.clip = d.clip.intersect(deviceBox(to, .{ 0, 0, w, h }));
        try d.children(node, 0, effects.multiply(to, fit), depth + 1);
    }

    fn unit(v: path.Point) path.Point {
        const l = @max(1e-9, @sqrt(v[0] * v[0] + v[1] * v[1]));
        return .{ v[0] / l, v[1] / l };
    }

    // ---- text ---------------------------------------------------------------------------------------------

    /// Text a run at a time; runs that follow an x or y of their own start a new anchor.
    fn textElement(d: *Drawer, node: NodeId, s: *const Style, instance: u32, m: Matrix, depth: usize) Error!void {
        var pen: path.Point = .{ d.len(node, "x", s, .x) orelse 0, d.len(node, "y", s, .y) orelse 0 };
        pen[0] += d.len(node, "dx", s, .x) orelse 0;
        pen[1] += d.len(node, "dy", s, .y) orelse 0;
        var space = true;
        pen[0] -= try d.anchorShift(node, s, instance);
        try d.run(node, s, instance, m, &pen, &space, depth);
    }

    fn anchorShift(d: *Drawer, node: NodeId, s: *const Style, instance: u32) Error!f32 {
        if (s.ink.anchor == .start) return 0;
        var space = true;
        const w = try d.measure(node, s, instance, &space, 0);
        return if (s.ink.anchor == .middle) w / 2 else w;
    }

    fn placed(d: *const Drawer, n: NodeId) bool {
        return d.attr(n, "x") != null or d.attr(n, "y") != null;
    }

    fn measure(d: *Drawer, node: NodeId, s: *const Style, instance: u32, space: *bool, depth: usize) Error!f32 {
        var w: f32 = 0;
        if (depth > limits.max_depth) return 0;
        var c = d.src.doc.get(node).first;
        while (c != dom.none) : (c = d.src.doc.get(c).next) {
            const e = d.src.doc.get(c);
            if (e.kind == .text) {
                var buf: std.ArrayList(u8) = .empty;
                defer buf.deinit(d.gpa);
                try collapse(d.gpa, e.data, &buf, space);
                w += d.fonts.width(fontOf(s), s.font_size, buf.items, s.letter_spacing);
            } else if (d.tagOf(c) == .tspan or d.tagOf(c) == .a) {
                if (d.placed(c)) break;
                const x = d.styleOf(instance, c) orelse continue;
                w += (d.len(c, "dx", x, .x) orelse 0) + try d.measure(c, x, instance, space, depth + 1);
            }
        }
        return w;
    }

    fn collapse(gpa: Allocator, s: []const u8, out: *std.ArrayList(u8), space: *bool) Error!void {
        for (s) |b| {
            const white = b == ' ' or b == '\t' or b == '\n' or b == '\r';
            if (white and space.*) continue;
            try out.append(gpa, if (white) ' ' else b);
            space.* = white;
        }
    }

    fn fontOf(s: *const Style) text.FontId {
        return text.fontId(text.familyOf(s.families), s.weight >= 600, s.italic);
    }

    fn run(d: *Drawer, node: NodeId, s: *const Style, instance: u32, m: Matrix, pen: *path.Point, space: *bool, depth: usize) Error!void {
        if (depth > limits.max_depth) return;
        var c = d.src.doc.get(node).first;
        while (c != dom.none) : (c = d.src.doc.get(c).next) {
            const e = d.src.doc.get(c);
            if (e.kind == .text) {
                var buf: std.ArrayList(u8) = .empty;
                defer buf.deinit(d.gpa);
                try collapse(d.gpa, e.data, &buf, space);
                try d.letters(buf.items, s, m, pen);
            } else if (d.tagOf(c) == .tspan or d.tagOf(c) == .a) {
                const x = d.styleOf(instance, c) orelse continue;
                if (x.display == .none) continue;
                if (d.len(c, "x", x, .x)) |v| pen[0] = v;
                if (d.len(c, "y", x, .y)) |v| pen[1] = v;
                pen[0] += d.len(c, "dx", x, .x) orelse 0;
                pen[1] += d.len(c, "dy", x, .y) orelse 0;
                if (d.placed(c)) {
                    space.* = true;
                    pen[0] -= try d.anchorShift(c, x, instance);
                }
                try d.run(c, x, instance, m, pen, space, depth + 1);
            }
        }
    }

    fn letters(d: *Drawer, words: []const u8, s: *const Style, m: Matrix, pen: *path.Point) Error!void {
        if (words.len == 0) return;
        const id = fontOf(s);
        const size = s.font_size;
        const face = d.fonts.metrics(id, size);
        const base = pen[1] + switch (s.ink.baseline) {
            .middle => face.ascent * 0.27,
            .central => (face.ascent - face.descent) / 2,
            .hanging, .text_before_edge => face.ascent * 0.8,
            .text_after_edge => -face.descent,
            else => @as(f32, 0),
        };
        if (d.outline == null) d.outline = zfont.truetype.Outline.init(d.gpa) catch return error.OutOfMemory;
        const o = &d.outline.?;
        d.shape.clear();
        d.shape.tolerance = 0.12 / @max(scaleOf(m), 1e-6);
        var it = text.Iterator.init(d.fonts, id, size, words, s.letter_spacing);
        while (it.next()) |g| {
            d.elements += 1;
            if (d.elements > limits.max_elements) break;
            o.clear();
            const font = d.fonts.outlines(g.g.font) orelse continue;
            font.outline(g.g.gid, o) catch continue;
            try addGlyph(&d.shape, d.gpa, o, pen[0] + g.x, base, size / @as(f32, @floatFromInt(font.units_per_em)));
        }
        pen[0] += it.x;
        if (s.visibility == .visible) try d.paint(s, m, true);
    }
};

/// Add a TrueType outline, whose curves are quadratic and whose y runs up.
fn addGlyph(p: *path.Path, gpa: Allocator, o: *const zfont.truetype.Outline, x: f32, y: f32, k: f32) Error!void {
    const points = o.pointSlice();
    var from: usize = 0;
    for (o.contourEnds()) |last| {
        const to = @as(usize, last) + 1;
        if (to > points.len or to < from) return;
        const q = points[from..to];
        from = to;
        if (q.len < 2) continue;
        const at = struct {
            fn f(t: zfont.truetype.Point, ox: f32, oy: f32, s: f32) path.Point {
                return .{ ox + t.x * s, oy - t.y * s };
            }
        }.f;
        const half = struct {
            fn f(a: path.Point, b: path.Point) path.Point {
                return .{ (a[0] + b[0]) / 2, (a[1] + b[1]) / 2 };
            }
        }.f;
        // Start on the curve: at a point of it, or half way between two control points.
        const first = for (q, 0..) |t, i| {
            if (t.on) break i;
        } else null;
        const start = if (first) |i| at(q[i], x, y, k) else half(at(q[0], x, y, k), at(q[q.len - 1], x, y, k));
        try p.moveTo(gpa, start);
        var control: ?path.Point = null;
        const skip = if (first) |i| i + 1 else 0;
        const count = if (first != null) q.len - 1 else q.len;
        for (0..count) |i| {
            const t = q[(skip + i) % q.len];
            const v = at(t, x, y, k);
            if (t.on) {
                if (control) |c| try p.quadTo(gpa, c, v) else try p.lineTo(gpa, v);
                control = null;
            } else {
                if (control) |c| try p.quadTo(gpa, c, half(c, v));
                control = v;
            }
        }
        if (control) |c| try p.quadTo(gpa, c, start);
        try p.close(gpa);
    }
}

// ---- tests --------------------------------------------------------------------------------------------

const testing = std.testing;

fn boundsOfData(s: []const u8) !?[4]f32 {
    var p: path.Path = .{ .tolerance = 0.001 };
    defer p.deinit(testing.allocator);
    try addPathData(&p, testing.allocator, s);
    return p.bounds();
}

test "path data: every command, packed numbers, and where mistakes stop it" {
    const cases = .{
        .{ "M10 20h30v40H5z", [4]f32{ 5, 20, 40, 60 } },
        .{ "m10-20.5.5.5l1,1e1", [4]f32{ 10, -20.5, 11.5, -10.0 } },
        .{ "M0 0 10 0 10 10", [4]f32{ 0, 0, 10, 10 } },
        // A cubic from 0 to 0 with both controls at 100 rises to three quarters of it.
        .{ "M0 0C0 100 50 100 50 0", [4]f32{ 0, 0, 50, 75 } },
        .{ "M0 0C0 100 50 100 50 0S100-100 100 0", [4]f32{ 0, -75, 100, 75 } },
        // A quadratic reaches half way to its control; `t` mirrors it.
        .{ "M0 0Q25 100 50 0T100 0", [4]f32{ 0, -50, 100, 50 } },
        // Half a circle of radius 50, the flags run together with what follows.
        .{ "M0 0a50 50 0 01100 0", [4]f32{ 0, -50, 100, 0 } },
        .{ "M0 0A50 50 0 0 0 100 0", [4]f32{ 0, 0, 100, 50 } },
        .{ "M0 0L10 10L oops 99 99", [4]f32{ 0, 0, 10, 10 } },
    };
    inline for (cases) |c| {
        const b = (try boundsOfData(c[0])).?;
        for (b, c[1]) |got, want| try testing.expectApproxEqAbs(want, got, 0.05);
    }
    for ([_][]const u8{ "", "10 10", "L5 5", "Z", "M", "M1" }) |s| try testing.expect(try boundsOfData(s) == null);
}

test "transform attributes" {
    const cases = .{
        .{ "translate(5)", [2]f32{ 1, 2 }, [2]f32{ 6, 2 } },
        .{ "rotate(90 10 10)", [2]f32{ 20, 10 }, [2]f32{ 10, 20 } },
        .{ "translate(10,0) scale(2)", [2]f32{ 3, 4 }, [2]f32{ 16, 8 } },
        .{ "matrix(1 2 3 4 5 6)", [2]f32{ 1, 1 }, [2]f32{ 9, 12 } },
        .{ "skewX(45),bogus(3)", [2]f32{ 1, 2 }, [2]f32{ 3, 2 } },
        .{ "rotate(", [2]f32{ 1, 2 }, [2]f32{ 1, 2 } },
    };
    inline for (cases) |c| {
        const p = effects.point(transformAttr(c[0]), c[1][0], c[1][1]);
        try testing.expectApproxEqAbs(c[2][0], p[0], 1e-4);
        try testing.expectApproxEqAbs(c[2][1], p[1], 1e-4);
    }
}
