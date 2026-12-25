//! Drawing a document: a walk over its elements that either paints or only measures.
//!
//! The walk follows references (`use`, clips, masks, patterns, markers) as it meets them. What
//! may loop is kept off the path by `active`; what may multiply is paid for from `work`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zr = @import("zraster");
const geom = @import("geom.zig");
const doc = @import("doc.zig");
const values = @import("values.zig");
const path = @import("path.zig");
const raster = @import("raster.zig");
const shader = @import("shader.zig");
const server = @import("server.zig");
const picture = @import("picture.zig");
const marker = @import("marker.zig");
const letters = @import("text.zig");
const filters = @import("filter.zig");
const zs = @import("zig_shape");
const styles = @import("style.zig");
const Style = styles.Style;
const Fonts = @import("fonts.zig").Fonts;
const Work = @import("work.zig").Work;
const Point = geom.Point;
const Box = geom.Box;
const Matrix = geom.Matrix;
const Path = path.Path;
const Clip = raster.Clip;
const Id = doc.Id;
const Tag = doc.Tag;

pub const Error = error{ OutOfMemory, TooComplex };
pub const around = Clip.around;

/// Default for elements inside elements, those reached by reference counted on top.
pub const max_depth = 128;

/// Pixels to draw on. `clip` is in the coordinates of the whole picture, and inside the surface.
pub const Canvas = struct {
    surface: zr.Surface,
    x: i32,
    y: i32,
    clip: Clip,

    pub fn row(c: *const Canvas, y: i32, x0: i32, x1: i32) []zr.Pixel {
        return c.surface.row(@intCast(y - c.y))[@intCast(x0 - c.x)..@intCast(x1 - c.x)];
    }
};

pub const Extent = struct {
    /// Around the shapes themselves: the "object bounding box".
    box: Box = .{},
    /// Around everything drawn, strokes included; it may be too large.
    ink: Box = .{},
};

pub const Target = union(enum) { draw: *const Canvas, measure: *Extent };

/// Where a paint server's coordinates come from.
pub const Space = struct { m: Matrix, box: Box, viewport: [2]f64 };

pub const Ink = union(enum) {
    none,
    color: values.Color,
    server: struct { id: Id, fallback: values.Paint.Fallback, current: values.Color, space: ?Space },
};

/// What `context-fill` and `context-stroke` mean.
pub const Context = struct { fill: Ink, stroke: Ink };

pub const State = struct {
    style: *const Style,
    m: Matrix,
    /// What percentages refer to.
    viewport: [2]f64,
    context: ?*const Context = null,
    depth: u16 = 0,
    /// Inside a `clipPath`: only outlines count.
    clip: bool = false,
    /// Width and height that a `use` gives to the `svg` it names.
    size: [2]?f64 = .{ null, null },
};

pub const Renderer = struct {
    gpa: Allocator,
    /// For what lives as long as the renderer.
    arena: Allocator,
    d: *const doc.Document,
    work: *Work,
    languages: []const []const u8,
    /// Font size where none is given.
    font_size: f64,
    /// Bytes that layers and pictures may still take.
    memory: *u64,
    image_limits: picture.Limits,
    /// Pictures inside pictures.
    nesting: u8 = 0,
    /// Bounds the stack, since every way down adds to `State.depth`.
    max_depth: u16 = max_depth,
    /// Pixels beyond those that are seen from which a filter may still take something.
    reach: i64 = 0,
    active: std.ArrayList(Id) = .empty,
    styles: std.AutoHashMapUnmanaged(Id, *const Style) = .empty,
    pictures: std.AutoHashMapUnmanaged(Id, ?*picture.Picture) = .empty,
    fonts: ?*const Fonts = null,
    /// What fonts do to text, worked out once for each script and setting.
    plans: std.AutoHashMapUnmanaged(letters.PlanKey, *zs.Plan) = .empty,
    plan_memory: u64 = 0,

    pub fn deinit(r: *Renderer) void {
        r.active.deinit(r.gpa);
        r.styles.deinit(r.gpa);
        var it = r.pictures.valueIterator();
        while (it.next()) |p| if (p.*) |q| q.deinit(r.gpa);
        r.pictures.deinit(r.gpa);
        var plans = r.plans.valueIterator();
        while (plans.next()) |p| p.*.deinit();
        r.plans.deinit(r.gpa);
        r.memory.* += r.plan_memory;
    }

    /// One level further down.
    pub fn below(r: *const Renderer, st: State) error{TooComplex}!State {
        if (st.depth >= r.max_depth) return error.TooComplex;
        var next = st;
        next.depth += 1;
        return next;
    }

    /// Pay for reading the attributes of an element, once for each time it is come across.
    pub fn visit(r: *Renderer, id: Id) error{TooComplex}!void {
        return r.work.spend(r.d.costs[id]);
    }

    /// False if `id` is being drawn already. There are no more of these than levels.
    pub fn enter(r: *Renderer, id: Id) Error!bool {
        if (std.mem.indexOfScalar(Id, r.active.items, id) != null) return false;
        try r.active.append(r.gpa, id);
        return true;
    }

    pub fn leave(r: *Renderer) void {
        _ = r.active.pop();
    }

    // ---- layers ---------------------------------------------------------------------------------

    /// An empty canvas for the pixels of `clip`, which is not empty.
    pub fn layer(r: *Renderer, clip: Clip) Error!Canvas {
        const bytes = @as(u64, clip.width()) * clip.height() * 4;
        if (bytes > r.memory.*) return error.TooComplex;
        try r.work.spend(bytes / 16 + 200);
        const s = zr.Surface.init(r.gpa, clip.width(), clip.height()) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.TooComplex,
        };
        r.memory.* -= bytes;
        return .{ .surface = s, .x = clip.x0, .y = clip.y0, .clip = clip };
    }

    pub fn drop(r: *Renderer, c: *Canvas) void {
        r.memory.* += c.surface.pixels.len * 4;
        c.surface.deinit(r.gpa);
    }

    pub fn composite(r: *Renderer, from: *const Canvas, to: *const Canvas, opacity: f64, mode: shader.Blend) Error!void {
        const area = from.clip.intersect(to.clip);
        if (area.isEmpty()) return;
        try r.work.spend(@as(u64, area.width()) * area.height() * @as(u64, if (mode == .normal) 1 else 16));
        const alpha: u8 = values.byte(opacity * 255);
        var y = area.y0;
        while (y < area.y1) : (y += 1) {
            const src = from.row(y, area.x0, area.x1);
            const dst = to.row(y, area.x0, area.x1);
            if (mode == .normal and alpha == 255) {
                zr.ops.blitRow(.simd, dst, src, .over);
            } else for (src, dst) |s, *d| {
                if (s != 0) d.* = shader.blend(mode, zr.color.scale(s, alpha), d.*);
            }
        }
    }

    /// How much of each pixel of `clip` an outline covers. The caller frees it.
    pub noinline fn coverage(r: *Renderer, p: *const Path, m: Matrix, clip: Clip) Error![]u8 {
        const size = @as(usize, clip.width()) * clip.height();
        try r.work.spend(size / 16);
        const out = try r.gpa.alloc(u8, size);
        errdefer r.gpa.free(out);
        @memset(out, 0);
        var lines: path.Lines = .{ .work = r.work };
        defer lines.deinit(r.gpa);
        try path.flatten(r.gpa, p, m, 0.1, &lines);
        const Sink = struct {
            out: []u8,
            clip: Clip,
            pub fn row(s: @This(), y: i32, x: i32, c: []const u8) !void {
                const at = @as(usize, @intCast(y - s.clip.y0)) * s.clip.width() + @as(usize, @intCast(x - s.clip.x0));
                @memcpy(s.out[at..][0..c.len], c);
            }
        };
        try raster.fill(r.gpa, r.work, &lines, .nonzero, clip, true, Sink{ .out = out, .clip = clip });
        return out;
    }

    pub fn multiply(r: *Renderer, c: *const Canvas, mask: []const u8) Error!void {
        const w = c.clip.width();
        try r.work.spend(mask.len);
        for (0..c.clip.height()) |i| {
            const y = c.clip.y0 + @as(i32, @intCast(i));
            for (c.row(y, c.clip.x0, c.clip.x1), mask[i * w ..][0..w]) |*p, k| p.* = zr.color.scale(p.*, k);
        }
    }

    // ---- elements -------------------------------------------------------------------------------

    /// The style of an element by its place in the document, for what is only referred to.
    pub noinline fn styleAt(r: *Renderer, id: Id, viewport: [2]f64) Error!*const Style {
        if (r.styles.get(id)) |s| return s;
        var chain: std.ArrayList(Id) = .empty;
        defer chain.deinit(r.gpa);
        var at = id;
        while (at != doc.none) : (at = r.d.parent(at)) try chain.append(r.gpa, at);
        const s = try r.arena.create(Style);
        s.* = .{ .font_size = r.font_size };
        while (chain.pop()) |i| {
            try r.work.spend(50 + @as(u64, r.d.costs[i]));
            if (r.d.tags[i] != .other) s.apply(r.d, i, viewport);
        }
        try r.styles.put(r.gpa, id, s);
        return s;
    }

    pub fn length(r: *const Renderer, id: Id, name: doc.Attr, st: State) ?f64 {
        const l = r.d.length(id, name) orelse return null;
        const percent = switch (name) {
            .x, .x1, .x2, .cx, .dx, .fx, .rx, .width, .refX, .markerWidth => st.viewport[0],
            .y, .y1, .y2, .cy, .dy, .fy, .ry, .height, .refY, .markerHeight => st.viewport[1],
            else => @sqrt((st.viewport[0] * st.viewport[0] + st.viewport[1] * st.viewport[1]) / 2),
        };
        return l.resolve(percent, st.style.font_size);
    }

    /// The transform an attribute gives, around its origin; null if it cannot be undone, which
    /// means that there is nothing to see.
    pub fn transform(r: *const Renderer, id: Id, name: doc.Attr, viewport: [2]f64, font_size: f64) ?Matrix {
        const text = r.d.get(id, name) orelse return .identity;
        const m = values.transform(text) orelse return .identity;
        if (m.invert() == null) return null;
        const o = origin(r.d.get(id, .@"transform-origin") orelse return m, viewport, font_size) orelse return m;
        return Matrix.translate(o.x, o.y).mul(m).mul(.translate(-o.x, -o.y));
    }

    pub fn conditions(r: *const Renderer, id: Id) bool {
        if (r.d.has(id, .requiredExtensions)) return false;
        if (r.d.get(id, .requiredFeatures)) |list| {
            var it = std.mem.splitScalar(u8, list, ' ');
            while (it.next()) |f| if (!feature(f)) return false;
        }
        const list = r.d.get(id, .systemLanguage) orelse return true;
        var it = std.mem.splitScalar(u8, list, ',');
        while (it.next()) |item| {
            const l = values.trim(item);
            for (r.languages) |want| {
                if (std.mem.startsWith(u8, l, want) and (l.len == want.len or l[want.len] == '-')) return true;
            }
        }
        return false;
    }

    pub fn children(r: *Renderer, id: Id, st: State, t: Target) Error!void {
        var it = r.d.children(id);
        while (it.next()) |c| try r.element(c, st, t);
    }

    pub fn element(r: *Renderer, id: Id, up: State, t: Target) Error!void {
        var st = try r.below(up);
        try r.visit(id);
        const tag = r.d.tags[id];
        switch (tag) {
            .rect, .circle, .ellipse, .line, .polyline, .polygon, .path, .text, .use => {},
            .g, .a, .svg, .@"switch", .image => if (up.clip) return,
            else => return,
        }
        if (r.d.get(id, .display)) |v| if (std.mem.eql(u8, v, "none")) return;
        if (!r.conditions(id)) return;
        var style = up.style.*;
        style.apply(r.d, id, up.viewport);
        const m = r.transform(id, .transform, up.viewport, style.font_size) orelse return;
        st.style = &style;
        st.m = up.m.mul(m);
        if (!st.m.finite()) return;
        try r.group(id, tag, st, t);
    }

    /// An element's content, through a layer of its own if opacity, blending, a clip or a mask
    /// ask for one.
    pub fn group(r: *Renderer, id: Id, tag: Tag, st: State, t: Target) Error!void {
        const d = r.d;
        const opacity = if (st.clip) 1 else if (d.get(id, .opacity)) |v| values.opacity(v) orelse 1 else 1;
        const mode: shader.Blend = if (st.clip) .normal else std.meta.stringToEnum(shader.Blend, d.get(id, .@"mix-blend-mode") orelse "normal") orelse .normal;
        const isolate = if (d.get(id, .isolation)) |v| std.mem.eql(u8, v, "isolate") else false;
        var clip = d.link(id, .@"clip-path");
        if (clip) |c| if (d.tags[c] != .clipPath) {
            clip = null;
        };
        const mask = if (st.clip) null else d.link(id, .mask);
        const filtered = !st.clip and d.has(id, .filter);
        if (mask) |k| if (d.tags[k] != .mask) return;
        if (t == .measure and filtered) return r.measureFiltered(id, tag, st, t.measure);
        if (t == .measure or (opacity == 1 and mode == .normal and !isolate and clip == null and mask == null and !filtered)) return r.content(id, tag, st, t);
        if (opacity == 0) return;
        const canvas = t.draw;
        // Its own coordinates are those of the object bounding box.
        var extent: Extent = .{};
        var plain = st;
        plain.m = .identity;
        try r.content(id, tag, plain, .{ .measure = &extent });
        if (filtered) {
            var own = (try r.throughFilter(id, tag, st, &extent, canvas)) orelse return;
            defer r.drop(&own);
            return r.finish(st, extent.box, clip, mask, opacity, mode, &own, canvas);
        }
        const area = Clip.around(st.m.box(extent.ink).grow(1)).intersect(canvas.clip);
        if (area.isEmpty()) return;
        var own = try r.layer(area);
        defer r.drop(&own);
        try r.content(id, tag, st, .{ .draw = &own });
        try r.finish(st, extent.box, clip, mask, opacity, mode, &own, canvas);
    }

    fn finish(r: *Renderer, st: State, box: Box, clip: ?Id, mask: ?Id, opacity: f64, mode: shader.Blend, own: *const Canvas, canvas: *const Canvas) Error!void {
        if (clip) |c| if (!try r.applyClip(c, st, box, own)) return;
        if (mask) |k| if (!try r.applyMask(k, st, box, own)) return;
        try r.composite(own, canvas, opacity, mode);
    }

    /// An element's content after its filter, on a layer of its own; null if none of it is seen.
    noinline fn throughFilter(r: *Renderer, id: Id, tag: Tag, st: State, extent: *const Extent, canvas: *const Canvas) Error!?Canvas {
        var plans: std.heap.ArenaAllocator = .init(r.gpa);
        defer plans.deinit();
        var asked = try filters.read(r, plans.allocator(), id, st, extent.box);
        defer if (asked == .plan) asked.plan.release(r);
        const seen = switch (asked) {
            .nothing => extent.ink,
            .hidden => return null,
            .plan => |*p| p.region(),
        };
        const area = Clip.around(st.m.box(seen).grow(1)).intersect(canvas.clip);
        if (area.isEmpty()) return null;
        var own = try r.layer(area);
        errdefer r.drop(&own);
        if (asked != .plan) {
            try r.content(id, tag, st, .{ .draw = &own });
            return own;
        }
        const p = &asked.plan;
        const need = p.source(r, area).intersect(.around(p.to.box(extent.ink).grow(1)));
        var from: ?Canvas = null;
        if (!need.isEmpty()) {
            from = try r.layer(need);
            errdefer r.drop(&from.?);
            var inner = st;
            inner.m = p.to;
            try r.content(id, tag, inner, .{ .draw = &from.? });
        }
        try filters.run(r, p, from, st, &own);
        return own;
    }

    /// What a filter shows lies in its region, wherever the element is.
    noinline fn measureFiltered(r: *Renderer, id: Id, tag: Tag, st: State, e: *Extent) Error!void {
        var own: Extent = .{};
        try r.content(id, tag, st, .{ .measure = &own });
        e.box = e.box.join(own.box);
        // Turned back, a box is larger than the true one. Together with it, its region holds the
        // region of every box inside.
        const box = if (own.box.isEmpty()) own.box else (st.m.invert() orelse return).box(own.box);
        var plans: std.heap.ArenaAllocator = .init(r.gpa);
        defer plans.deinit();
        switch (try filters.read(r, plans.allocator(), id, st, box)) {
            .nothing => e.ink = e.ink.join(own.ink),
            .hidden => {},
            .plan => |*p| {
                defer p.release(r);
                e.ink = e.ink.join(st.m.box(p.region().join(box)));
            },
        }
    }

    /// A picture whose pixels do not lie on those of the canvas. `m` turns them.
    pub fn bitmap(r: *Renderer, from: *const Canvas, back: Matrix, m: Matrix, to: *const Canvas) Error!void {
        var edge: Path = .{};
        defer edge.deinit(r.gpa);
        try edge.rect(r.gpa, from.clip.box());
        const s = from.surface;
        try r.fill(&edge, m, .nonzero, .{ .bitmap = .{ .back = back, .pixels = s.pixels, .w = s.width, .h = s.height, .repeat = false, .filter = .bilinear } }, true, to);
    }

    /// The whole document, its size laid over the unit of `m`.
    pub fn root(r: *Renderer, m: Matrix, size: [2]f64, depth: u16, t: Target) Error!void {
        const d = r.d;
        if (is(d.get(0, .display), "none") or !r.conditions(0)) return;
        var style: Style = .{ .font_size = r.font_size };
        style.apply(d, 0, size);
        var st: State = .{ .style = &style, .m = m, .viewport = size, .depth = depth };
        // The outermost element turns around its middle unless told otherwise.
        const text = d.get(0, .transform) orelse "none";
        const own = values.transform(text) orelse Matrix.identity;
        if (own.invert() == null) return;
        const o = origin(d.get(0, .@"transform-origin") orelse "center", size, style.font_size) orelse Point{ .x = size[0] / 2, .y = size[1] / 2 };
        st.m = m.mul(.translate(o.x, o.y)).mul(own).mul(.translate(-o.x, -o.y));
        const view = values.viewBox(d.get(0, .viewBox) orelse "");
        if (view) |v| {
            const fit = values.aspect(d.get(0, .preserveAspectRatio) orelse "") orelse values.Aspect{};
            st.m = st.m.mul(fit.fit(v, size[0], size[1]));
            st.viewport = .{ v.width(), v.height() };
        }
        if (!st.m.finite()) return;
        if (t == .draw) if (d.get(0, .@"background-color")) |b| if (values.color(b)) |c| {
            var p: Path = .{};
            defer p.deinit(r.gpa);
            try p.rect(r.gpa, view orelse .xywh(0, 0, size[0], size[1]));
            try r.fill(&p, st.m, .nonzero, .{ .solid = shader.solid(c, 1) }, true, t.draw);
        };
        try r.group(0, .g, st, t);
    }

    fn content(r: *Renderer, id: Id, tag: Tag, st: State, t: Target) Error!void {
        switch (tag) {
            .g, .a, .symbol => try r.children(id, st, t),
            .@"switch" => {
                var it = r.d.children(id);
                while (it.next()) |c| {
                    try r.visit(c);
                    if (r.conditions(c)) return r.element(c, st, t);
                }
            },
            .svg => try r.viewportOf(id, st, t),
            .use => try r.use(id, st, t),
            .image => try r.image(id, st, t),
            .text => try letters.draw(r, id, st, t),
            else => try r.shape(id, tag, st, t),
        }
    }

    // `noinline`: whatever is merged into the functions that call each other for every level of
    // the document takes its stack once a level.

    noinline fn shape(r: *Renderer, id: Id, tag: Tag, st: State, t: Target) Error!void {
        var p: Path = .{};
        defer p.deinit(r.gpa);
        if (!try r.outline(id, tag, st, &p)) return;
        try r.paintPath(id, &p, st, t);
    }

    /// Whether the clip could be made; without one nothing of the element shows.
    noinline fn applyClip(r: *Renderer, id: Id, up: State, box: Box, to: *const Canvas) Error!bool {
        const st = try r.below(up);
        try r.visit(id);
        // A clip that needs itself counts as none.
        if (!try r.enter(id)) return true;
        defer r.leave();
        if (r.d.get(id, .transform)) |v| if (values.transform(v) == null) return false;
        const style = try r.styleAt(id, st.viewport);
        var inner: State = .{ .style = style, .m = st.m, .viewport = st.viewport, .depth = st.depth, .clip = true };
        inner.m = inner.m.mul(r.transform(id, .transform, st.viewport, style.font_size) orelse return false);
        if (is(r.d.get(id, .clipPathUnits), "objectBoundingBox")) {
            if (!box.solid()) return false;
            inner.m = inner.m.mul(.onto(box));
        }
        if (r.d.link(id, .@"clip-path")) |more| if (r.d.tags[more] == .clipPath) {
            if (!try r.applyClip(more, st, box, to)) return false;
        };
        var shapes = try r.layer(to.clip);
        defer r.drop(&shapes);
        try r.children(id, inner, .{ .draw = &shapes });
        try r.work.spend(shapes.surface.pixels.len);
        var y = to.clip.y0;
        while (y < to.clip.y1) : (y += 1) {
            for (to.row(y, to.clip.x0, to.clip.x1), shapes.row(y, to.clip.x0, to.clip.x1)) |*p, k| p.* = zr.color.scale(p.*, zr.color.alpha(k));
        }
        return true;
    }

    noinline fn applyMask(r: *Renderer, id: Id, up: State, box: Box, to: *const Canvas) Error!bool {
        const st = try r.below(up);
        try r.visit(id);
        if (!try r.enter(id)) return true;
        defer r.leave();
        const style = try r.styleAt(id, st.viewport);
        var inner: State = .{ .style = style, .m = st.m, .viewport = st.viewport, .depth = st.depth };
        const by_box = !is(r.d.get(id, .maskUnits), "userSpaceOnUse");
        const area = r.region(id, by_box, inner, .{ -10, -10, 120, 120 }) orelse return false;
        if (by_box and !box.solid()) return false;
        if (is(r.d.get(id, .maskContentUnits), "objectBoundingBox")) {
            if (!box.solid()) return false;
            inner.m = inner.m.mul(.onto(box));
        }
        if (r.d.link(id, .mask)) |more| {
            if (r.d.tags[more] != .mask or !try r.applyMask(more, st, box, to)) return false;
        }
        var shapes = try r.layer(to.clip);
        defer r.drop(&shapes);
        try r.children(id, inner, .{ .draw = &shapes });
        var edge: Path = .{};
        defer edge.deinit(r.gpa);
        try edge.rect(r.gpa, area);
        const inside = try r.coverage(&edge, if (by_box) st.m.mul(.onto(box)) else st.m, to.clip);
        defer r.gpa.free(inside);
        const alpha = is(r.d.get(id, .@"mask-type"), "alpha");
        for (shapes.surface.pixels, inside) |p, *k| {
            const v = if (alpha) @as(f32, @floatFromInt(zr.color.alpha(p))) else luminance(p, style.linear);
            k.* = @intFromFloat(@min(255, v * @as(f32, @floatFromInt(k.*)) / 255 + 0.5));
        }
        try r.multiply(to, inside);
        return true;
    }

    /// x, y, width and height of a mask, pattern or filter; by box they are fractions of one.
    /// `without` are percentages. Null without an area.
    pub fn region(r: *const Renderer, id: Id, by_box: bool, st: State, without: [4]f64) ?Box {
        var v: [4]f64 = undefined;
        for (&v, [_]doc.Attr{ .x, .y, .width, .height }, without, 0..) |*o, name, w, i| {
            const l = r.d.length(id, name) orelse values.Length{ .v = w, .unit = .percent };
            o.* = l.resolve(if (by_box) 1 else st.viewport[i % 2], st.style.font_size);
        }
        const b: Box = .xywh(v[0], v[1], v[2], v[3]);
        return if (v[2] > 0 and v[3] > 0 and b.solid()) b else null;
    }

    // ---- viewports ------------------------------------------------------------------------------

    noinline fn use(r: *Renderer, id: Id, up: State, t: Target) Error!void {
        const to = r.d.target(id) orelse return;
        var at = id;
        while (at != doc.none) : (at = r.d.parent(at)) if (at == to) return;
        if (!try r.enter(to)) return;
        defer r.leave();
        const tag = r.d.tags[to];
        var st = up;
        st.size = .{ null, null };
        st.m = up.m.mul(.translate(r.length(id, .x, up) orelse 0, r.length(id, .y, up) orelse 0));
        var context: Context = .{ .fill = r.ink(up.style.fill, up), .stroke = r.ink(up.style.stroke, up) };
        if (!up.clip and t == .draw) {
            // Servers of the context are laid out over the whole of what `use` shows.
            for ([_]*Ink{ &context.fill, &context.stroke }) |k| if (k.* == .server and k.server.space == null) {
                var extent: Extent = .{};
                var plain = st;
                plain.m = .identity;
                plain.context = null;
                try r.used(id, to, tag, plain, .{ .measure = &extent });
                k.server.space = .{ .m = st.m, .box = extent.box, .viewport = up.viewport };
            };
        }
        st.context = &context;
        try r.used(id, to, tag, st, t);
    }

    fn used(r: *Renderer, id: Id, to: Id, tag: Tag, st_in: State, t: Target) Error!void {
        var st = st_in;
        switch (tag) {
            .symbol => {
                if (st.clip) return;
                st = try r.below(st);
                try r.visit(to);
                if (r.d.get(to, .display)) |v| if (std.mem.eql(u8, v, "none")) return;
                var style = st.style.*;
                style.apply(r.d, to, st.viewport);
                const full = [2]values.Length{ .{ .v = 100, .unit = .percent }, .{ .v = 100, .unit = .percent } };
                var size: [2]f64 = undefined;
                for (&size, [_]doc.Attr{ .width, .height }, full, st.viewport) |*o, name, f, v| {
                    const l = r.d.length(id, name) orelse r.d.length(to, name) orelse f;
                    o.* = l.resolve(v, style.font_size);
                }
                st.style = &style;
                st.m = st.m.mul(r.transform(to, .transform, st.viewport, style.font_size) orelse return);
                st.m = st.m.mul(.translate(r.length(to, .x, st) orelse 0, r.length(to, .y, st) orelse 0));
                try r.framed(to, .symbol, st, size, true, t);
            },
            .svg => {
                for (&st.size, [_]doc.Attr{ .width, .height }) |*o, name| o.* = r.length(id, name, st);
                try r.element(to, st, t);
            },
            else => try r.element(to, st, t),
        }
    }

    /// An `svg` inside another.
    noinline fn viewportOf(r: *Renderer, id: Id, up: State, t: Target) Error!void {
        var st = up;
        st.size = .{ null, null };
        st.m = up.m.mul(.translate(r.length(id, .x, up) orelse 0, r.length(id, .y, up) orelse 0));
        const size = [2]f64{
            up.size[0] orelse r.length(id, .width, up) orelse up.viewport[0],
            up.size[1] orelse r.length(id, .height, up) orelse up.viewport[1],
        };
        const cut = up.size[0] != null or up.size[1] != null or (r.d.has(id, .width) and r.d.has(id, .height));
        try r.framed(id, .svg, st, size, cut, t);
    }

    /// The children of `id` in a viewport of the given size at the origin of `up`.
    fn framed(r: *Renderer, id: Id, tag: Tag, up: State, size: [2]f64, cut: bool, t: Target) Error!void {
        var st = up;
        if (!(size[0] > 0 and size[1] > 0)) return;
        st.viewport = size;
        if (values.viewBox(r.d.get(id, .viewBox) orelse "")) |view| {
            const fit = values.aspect(r.d.get(id, .preserveAspectRatio) orelse "") orelse values.Aspect{};
            st.m = up.m.mul(fit.fit(view, size[0], size[1]));
            if (tag == .svg) st.viewport = .{ view.width(), view.height() };
        }
        if (!st.m.finite()) return;
        const overflow = r.d.get(id, .overflow) orelse "hidden";
        const cuts = cut and !std.mem.eql(u8, overflow, "visible") and !std.mem.eql(u8, overflow, "auto");
        try r.within(id, tag, st, if (cuts) .{ .m = up.m, .box = .xywh(0, 0, size[0], size[1]) } else null, t);
    }

    const Frame = struct { m: Matrix, box: Box };

    /// The children of `id`, cut off at a frame. A `symbol` brings its own opacity and the like.
    pub fn within(r: *Renderer, id: Id, tag: Tag, st: State, frame: ?Frame, t: Target) Error!void {
        const cut = frame orelse return r.framedContent(id, tag, st, t);
        if (t == .measure) return r.framedContent(id, tag, st, t);
        const canvas = t.draw;
        const seen = cut.m.box(cut.box);
        const area = Clip.around(seen).intersect(canvas.clip);
        if (area.isEmpty()) return;
        var part = canvas.*;
        part.clip = area;
        const whole = struct {
            fn f(v: f64) bool {
                return @abs(v - @round(v)) < 1.0 / 256.0;
            }
        }.f;
        const c = canvas.clip.box();
        const straight = cut.m.axisAligned() and (seen.x0 <= c.x0 or whole(seen.x0)) and (seen.y0 <= c.y0 or whole(seen.y0)) and (seen.x1 >= c.x1 or whole(seen.x1)) and (seen.y1 >= c.y1 or whole(seen.y1));
        if (straight) {
            part.clip = part.clip.intersect(.around(.{ .x0 = @round(@max(seen.x0, c.x0)), .y0 = @round(@max(seen.y0, c.y0)), .x1 = @round(@min(seen.x1, c.x1)), .y1 = @round(@min(seen.y1, c.y1)) }));
            if (part.clip.isEmpty()) return;
            return r.framedContent(id, tag, st, .{ .draw = &part });
        }
        var own = try r.layer(area);
        defer r.drop(&own);
        try r.framedContent(id, tag, st, .{ .draw = &own });
        var edge: Path = .{};
        defer edge.deinit(r.gpa);
        try edge.rect(r.gpa, cut.box);
        const mask = try r.coverage(&edge, cut.m, area);
        defer r.gpa.free(mask);
        try r.multiply(&own, mask);
        try r.composite(&own, canvas, 1, .normal);
    }

    fn framedContent(r: *Renderer, id: Id, tag: Tag, st: State, t: Target) Error!void {
        if (tag == .symbol) return r.group(id, tag, st, t);
        return r.children(id, st, t);
    }

    // ---- shapes ---------------------------------------------------------------------------------

    /// The outline of a basic shape. False if it has none.
    pub fn outline(r: *Renderer, id: Id, tag: Tag, st: State, p: *Path) Error!bool {
        const gpa = r.gpa;
        switch (tag) {
            .path => {
                const text = r.d.get(id, .d) orelse return false;
                try r.work.spend(text.len * 4);
                try values.pathData(gpa, text, p);
            },
            .polyline, .polygon => {
                const text = r.d.get(id, .points) orelse return false;
                try r.work.spend(text.len * 4);
                try values.points(gpa, text, p);
                if (p.verbs.items.len < 2) return false;
                if (tag == .polygon) try p.close(gpa);
            },
            .line => {
                try p.move(gpa, .{ .x = r.length(id, .x1, st) orelse 0, .y = r.length(id, .y1, st) orelse 0 });
                try p.line(gpa, .{ .x = r.length(id, .x2, st) orelse 0, .y = r.length(id, .y2, st) orelse 0 });
            },
            .rect => {
                const w = r.length(id, .width, st) orelse 0;
                const h = r.length(id, .height, st) orelse 0;
                if (!(w > 0 and h > 0)) return false;
                const b: Box = .xywh(r.length(id, .x, st) orelse 0, r.length(id, .y, st) orelse 0, w, h);
                if (!b.solid()) return false;
                const c = r.radii(id, st);
                const rx = @min(c[0], w / 2);
                const ry = @min(c[1], h / 2);
                if (rx > 0 and ry > 0) try p.roundedRect(gpa, b, rx, ry) else try p.rect(gpa, b);
            },
            .circle => {
                const v = r.length(id, .r, st) orelse 0;
                if (!(v > 0)) return false;
                try p.ellipse(gpa, .{ .x = r.length(id, .cx, st) orelse 0, .y = r.length(id, .cy, st) orelse 0 }, v, v);
            },
            .ellipse => {
                const c = r.radii(id, st);
                if (!(c[0] > 0 and c[1] > 0)) return false;
                try p.ellipse(gpa, .{ .x = r.length(id, .cx, st) orelse 0, .y = r.length(id, .cy, st) orelse 0 }, c[0], c[1]);
            },
            else => return false,
        }
        return p.verbs.items.len > 1;
    }

    /// rx and ry; one that is missing or negative is taken from the other.
    fn radii(r: *const Renderer, id: Id, st: State) [2]f64 {
        const x = r.length(id, .rx, st) orelse -1;
        const y = r.length(id, .ry, st) orelse -1;
        return .{ if (x >= 0) x else @max(0, y), if (y >= 0) y else @max(0, x) };
    }

    /// Fill, stroke and markers of an outline.
    pub fn paintPath(r: *Renderer, id: Id, p: *const Path, st: State, t: Target) Error!void {
        return r.paintIn(id, p, p.bounds(.identity), st, t);
    }

    /// The same for an outline that is part of an object with the bounding box `box`.
    pub fn paintIn(r: *Renderer, id: Id, p: *const Path, box: Box, st: State, t: Target) Error!void {
        const s = st.style;
        try r.work.spend(p.points.items.len * 8);
        const has_markers = !st.clip and s.visible and (s.markers[0] != null or s.markers[1] != null or s.markers[2] != null);
        if (t == .measure) {
            const b = p.bounds(st.m);
            t.measure.box = t.measure.box.join(b);
            reach(b, st, t.measure);
            if (has_markers) try marker.draw(r, p, st, .{ .m = st.m, .box = box, .viewport = st.viewport }, t);
            return;
        }
        if (!s.visible) return;
        const c = t.draw;
        if (st.clip) return r.fill(p, st.m, s.clip_rule, .{ .solid = zr.color.rgb(0) }, s.smooth, c);
        const space: Space = .{ .m = st.m, .box = box, .viewport = st.viewport };
        for (s.order) |l| switch (l) {
            .fill => {
                if (!(space.box.x0 < space.box.x1 and space.box.y0 < space.box.y1)) continue;
                var paint = (try server.shaderFor(r, r.ink(s.fill, st), s.fill_opacity, space, st)) orelse continue;
                defer paint.deinit(r);
                try r.fill(p, st.m, s.fill_rule, paint.shader, s.smooth, c);
            },
            .stroke => {
                if (!(s.stroke_width > 0)) continue;
                var paint = (try server.shaderFor(r, r.ink(s.stroke, st), s.stroke_opacity, space, st)) orelse continue;
                defer paint.deinit(r);
                try r.stroke(id, p, st, paint.shader, c);
            },
            .markers => if (has_markers) try marker.draw(r, p, st, space, t),
        };
    }

    pub fn ink(r: *const Renderer, p: styles.Paint, st: State) Ink {
        return switch (p) {
            .none => .none,
            .current => .{ .color = st.style.color },
            .color => |c| .{ .color = c },
            .context_fill => if (st.context) |c| c.fill else .none,
            .context_stroke => if (st.context) |c| c.stroke else .none,
            .server => |s| if (s.id) |id| switch (r.d.tags[id]) {
                .linearGradient, .radialGradient, .pattern => .{ .server = .{ .id = id, .fallback = s.fallback, .current = st.style.color, .space = null } },
                else => .none,
            } else server.instead(s.fallback, st.style.color),
        };
    }

    pub noinline fn fill(r: *Renderer, p: *const Path, m: Matrix, rule: raster.Rule, paint: shader.Shader, smooth: bool, c: *const Canvas) Error!void {
        var lines: path.Lines = .{ .work = r.work };
        defer lines.deinit(r.gpa);
        try path.flatten(r.gpa, p, m, 0.1, &lines);
        try r.paintLines(&lines, rule, paint, smooth, c);
    }

    fn paintLines(r: *Renderer, lines: *const path.Lines, rule: raster.Rule, paint: shader.Shader, smooth: bool, c: *const Canvas) Error!void {
        const colors = try r.gpa.alloc(zr.Pixel, if (paint == .solid) 0 else c.clip.width());
        defer r.gpa.free(colors);
        const Sink = struct {
            r: *Renderer,
            c: *const Canvas,
            paint: shader.Shader,
            colors: []zr.Pixel,
            pub fn row(s: @This(), y: i32, x: i32, cov: []const u8) Error!void {
                const dst = s.c.row(y, x, x + @as(i32, @intCast(cov.len)));
                if (s.paint == .solid) return zr.ops.maskRow(.simd, dst, cov, s.paint.solid);
                try s.r.work.spend(cov.len * @as(u64, switch (s.paint) {
                    .solid => 0,
                    .linear, .radial => 10,
                    .bitmap => |b| if (b.filter == .bicubic) 60 else 20,
                }));
                const line = s.colors[0..cov.len];
                s.paint.row(x, y, line);
                for (dst, line, cov) |*d, p, k| d.* = zr.color.over(zr.color.scale(p, k), d.*);
            }
        };
        try raster.fill(r.gpa, r.work, lines, rule, c.clip, smooth, Sink{ .r = r, .c = c, .paint = paint, .colors = colors });
    }

    noinline fn stroke(r: *Renderer, id: Id, p: *const Path, st: State, paint: shader.Shader, c: *const Canvas) Error!void {
        const s = st.style;
        const gpa = r.gpa;
        const growth = st.m.growth();
        if (!(growth > 0) or !std.math.isFinite(growth)) return;
        var lines: path.Lines = .{ .work = r.work };
        defer lines.deinit(gpa);
        // Stroked in its own coordinates, since a transform need not keep circles round.
        const tolerance = 0.1 / growth;
        try path.flatten(gpa, p, .identity, tolerance, &lines);
        var pattern: std.ArrayList(f64) = .empty;
        defer pattern.deinit(gpa);
        var offset = s.dash_offset;
        try r.dashes(id, st, &lines, &pattern, &offset);
        if (pattern.items.len > 0) {
            var cut: path.Lines = .{ .work = r.work };
            errdefer cut.deinit(gpa);
            try path.dash(gpa, &lines, pattern.items, offset, &cut);
            lines.deinit(gpa);
            lines = cut;
        }
        try r.work.spend(lines.points.items.len * 60);
        var pieces: path.Lines = .{ .work = r.work };
        defer pieces.deinit(gpa);
        try path.stroke(gpa, &lines, .{ .width = s.stroke_width, .cap = s.cap, .join = s.join, .miter_limit = s.miter_limit, .tolerance = tolerance }, &pieces);
        for (pieces.points.items) |*q| q.* = st.m.apply(q.*);
        for (pieces.points.items) |q| if (!q.finite()) return;
        try r.paintLines(&pieces, .nonzero, paint, s.smooth, c);
    }

    /// The dash pattern, an even number of lengths; none for a line without gaps.
    fn dashes(r: *Renderer, id: Id, st: State, lines: *const path.Lines, out: *std.ArrayList(f64), offset: *f64) Error!void {
        const spec = st.style.dashes;
        if (spec.text.len == 0 or std.mem.eql(u8, spec.text, "none")) return;
        try r.work.spend(spec.text.len * 4);
        var n: values.Scanner = .{ .s = spec.text };
        var sum: f64 = 0;
        while (!n.done()) {
            const l = n.length() orelse break;
            const v = l.resolve(spec.percent, spec.font_size);
            if (v < 0) return out.clearRetainingCapacity();
            sum += v;
            try out.append(r.gpa, v);
            _ = n.separator();
        }
        if (!(sum > 0)) return out.clearRetainingCapacity();
        if (out.items.len % 2 == 1) {
            const half = out.items.len;
            for (0..half) |i| try out.append(r.gpa, out.items[i]);
        }
        // `pathLength` is what the author takes the length to be.
        const claimed = r.d.number(id, .pathLength) orelse return;
        if (claimed < 0) return;
        const real = path.measure(lines);
        if (claimed == 0) {
            offset.* = 0;
            const first = for (out.items, 0..) |v, i| {
                if (v > 0) break i;
            } else 0;
            out.clearRetainingCapacity();
            // A first length without end: all dash, or all gap.
            if (first % 2 == 1) try out.appendSlice(r.gpa, &.{ 0, real + 1 });
            return;
        }
        for (out.items) |*v| v.* = @min(values.huge, v.* * (real / claimed));
        offset.* *= real / claimed;
    }

    // ---- pictures -------------------------------------------------------------------------------

    noinline fn image(r: *Renderer, id: Id, st: State, t: Target) Error!void {
        const pic = (try picture.get(r, id, st)) orelse return;
        const natural = pic.size();
        var w = r.length(id, .width, st);
        var h = r.length(id, .height, st);
        if (w == null and h == null) {
            w = natural[0];
            h = natural[1];
        } else if (h == null) {
            h = natural[1] * (w.? / natural[0]);
        } else if (w == null) {
            w = natural[0] * (h.? / natural[1]);
        }
        const frame: Box = .xywh(r.length(id, .x, st) orelse 0, r.length(id, .y, st) orelse 0, w.?, h.?);
        if (!(w.? > 0 and h.? > 0) or !frame.solid()) return;
        const fit = values.aspect(r.d.get(id, .preserveAspectRatio) orelse "") orelse values.Aspect{};
        const placed = Matrix.translate(frame.x0, frame.y0).mul(fit.fit(.xywh(0, 0, natural[0], natural[1]), w.?, h.?));
        const shown = if (fit.slice) frame else placed.box(.xywh(0, 0, natural[0], natural[1]));
        if (t == .measure) {
            const b = st.m.box(shown);
            t.measure.box = t.measure.box.join(b);
            t.measure.ink = t.measure.ink.join(b);
            return;
        }
        if (!st.style.visible) return;
        try pic.draw(r, st, placed, shown, t.draw);
    }
};

/// Count an outline in `b` as drawn, with its stroke.
pub fn reach(b: Box, st: State, e: *Extent) void {
    const s = st.style;
    const by = if (st.clip or s.stroke == .none) 0 else s.stroke_width / 2 * @max(std.math.sqrt2, if (s.join == .miter or s.join == .miter_clip) s.miter_limit else 1) * st.m.growth();
    e.ink = e.ink.join(if (b.isEmpty() or !(by >= 0)) b else b.grow(by));
}

fn is(v: ?[]const u8, want: []const u8) bool {
    return std.mem.eql(u8, v orelse return false, want);
}

/// `transform-origin`: one or two of the lengths and the words for the sides.
fn origin(text: []const u8, viewport: [2]f64, font_size: f64) ?Point {
    var n: values.Scanner = .{ .s = text };
    var v: [2]?f64 = .{ null, null };
    var i: usize = 0;
    while (!n.done() and i < 3) : (i += 1) {
        if (n.length()) |l| {
            if (i == 2) break; // depth
            const axis: usize = if (i == 0) 0 else if (v[1] == null) 1 else 0;
            if (v[axis] != null) return null;
            v[axis] = l.resolve(viewport[axis], font_size);
            continue;
        }
        const Side = struct { usize, f64 };
        const side = std.StaticStringMap(Side).initComptime(.{ .{ "left", Side{ 0, 0 } }, .{ "right", Side{ 0, 1 } }, .{ "top", Side{ 1, 0 } }, .{ "bottom", Side{ 1, 1 } } });
        const w = n.word();
        if (std.mem.eql(u8, w, "center")) {
            const axis: usize = if (i == 0) 0 else if (v[1] == null) 1 else 0;
            if (v[axis] == null) v[axis] = viewport[axis] / 2 else return null;
            continue;
        }
        const s = side.get(w) orelse return null;
        // "center left": the word that fits either axis moves over.
        if (v[s[0]] != null) {
            if (v[1 - s[0]] != null) return null;
            v[1 - s[0]] = viewport[1 - s[0]] / 2;
        }
        v[s[0]] = viewport[s[0]] * s[1];
    }
    if (i == 0) return null;
    return .{ .x = v[0] orelse viewport[0] / 2, .y = v[1] orelse viewport[1] / 2 };
}

fn feature(name: []const u8) bool {
    const base = "http://www.w3.org/TR/SVG11/feature#";
    if (!std.mem.startsWith(u8, name, base)) return false;
    for ([_][]const u8{
        "SVGDOM-static",         "SVG-static",          "CoreAttribute",    "Structure",         "BasicStructure",         "ContainerAttribute",
        "ConditionalProcessing", "Image",               "Style",            "Shape",             "Text",                   "BasicText",
        "PaintAttribute",        "BasicPaintAttribute", "OpacityAttribute", "GraphicsAttribute", "BasicGraphicsAttribute", "Marker",
        "Gradient",              "Pattern",             "Clip",             "BasicClip",         "Mask",                   "Filter",
        "BasicFilter",           "XlinkAttribute",
    }) |f| if (std.mem.eql(u8, name[base.len..], f)) return true;
    return false;
}

/// 0 to 255, alpha included.
fn luminance(p: zr.Pixel, linear: bool) f32 {
    const a: f32 = @floatFromInt(zr.color.alpha(p));
    if (a == 0) return 0;
    var sum: f32 = 0;
    for ([3]u8{ zr.color.red(p), zr.color.green(p), zr.color.blue(p) }, [3]f32{ 0.2125, 0.7154, 0.0721 }) |c, k| {
        const v: f32 = @floatFromInt(c);
        sum += k * if (linear) server.toLinear(@min(1, v / a)) * a else v;
    }
    return sum;
}
