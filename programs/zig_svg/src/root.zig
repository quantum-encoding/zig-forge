//! SVG pictures from untrusted bytes: read, measured, and drawn on a zraster surface.
//!
//! No scripts, no animation, no network, no files: a document sees only itself and the `data:`
//! URLs it carries. Memory comes from the caller's allocator; `Options` bounds what a document
//! may cost, and past a bound there is an error, never a partial result without one.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zr = @import("zraster");
const zi = @import("zig_image");
const geom = @import("geom.zig");
const values = @import("values.zig");
const render = @import("render.zig");
const picture = @import("picture.zig");
const Work = @import("work.zig").Work;

pub const xml = @import("xml.zig");
pub const compare = @import("compare.zig");
pub const document = @import("doc.zig");
pub const Matrix = geom.Matrix;
pub const Box = geom.Box;
pub const Surface = zr.Surface;
pub const Diagnostic = xml.Diagnostic;
pub const Fonts = @import("fonts.zig").Fonts;
pub const Color = values.Color;
/// A CSS colour.
pub const color = values.color;

pub const ParseOptions = struct {
    limits: xml.Limits = .{},
    /// Bounds matching style sheets to elements.
    max_work: u64 = 500_000_000,
    /// As in `DrawOptions`, for a document without a size, whose content is measured.
    max_depth: u16 = render.max_depth,
    /// Width and height where the document gives none.
    default_size: [2]f64 = .{ 100, 100 },
    /// Pixels where no `font-size` is given; `em` lengths refer to it.
    font_size: f64 = 16,
    diagnostic: ?*Diagnostic = null,
    /// Must outlive the result. Without fonts no text is drawn.
    fonts: ?*const Fonts = null,
};

pub const ParseError = document.Error || error{
    /// No width or height above zero.
    NoSize,
};

pub const DrawOptions = struct {
    /// From the picture, `width` by `height`, to the surface. The default fills the surface.
    matrix: ?Matrix = null,
    /// What `systemLanguage` is compared with.
    languages: []const []const u8 = &.{"en"},
    /// A unit is about a nanosecond. `error.TooComplex` when they are used up.
    max_work: u64 = 4_000_000_000,
    /// Bytes for layers and pictures at any one time.
    max_memory: u64 = 512 << 20,
    images: picture.Limits = .{},
    /// Elements inside elements, references and pictures followed. The README says how much stack
    /// a level takes.
    max_depth: u16 = render.max_depth,
};

pub const DrawError = render.Error;

pub const Svg = struct {
    doc: document.Document,
    /// In CSS pixels.
    width: f64,
    height: f64,
    /// Neither size nor view box is given: the content decides.
    loose: bool,
    font_size: f64,
    fonts: ?*const Fonts,

    /// `source` must outlive the result.
    pub fn parse(gpa: Allocator, source: []const u8, o: ParseOptions) ParseError!Svg {
        var work: Work = .{ .left = o.max_work };
        var memory: u64 = 64 << 20;
        return parseShared(source, o, .{ .gpa = gpa, .work = &work, .memory = &memory, .languages = &.{"en"}, .image_limits = .{}, .max_depth = o.max_depth });
    }

    /// `parse` at the expense of a drawing that is under way. `o` counts for what `shared` leaves open.
    pub fn parseShared(source: []const u8, o: ParseOptions, shared: Shared) ParseError!Svg {
        const gpa = shared.gpa;
        var d: document.Document = try .parse(gpa, source, .{ .xml = o.limits, .work = shared.work }, o.diagnostic);
        errdefer d.deinit(gpa);
        const view = values.viewBox(d.get(0, .viewBox) orelse "");
        const full: values.Length = .{ .v = 100, .unit = .percent };
        const font = blk: {
            const style = @import("style.zig").Style;
            var s: style = .{ .font_size = o.font_size };
            s.apply(&d, 0, o.default_size);
            break :blk s.font_size;
        };
        d.rem = font;
        const w = d.length(0, .width);
        const h = d.length(0, .height);
        const base = if (view) |v| [2]f64{ v.width(), v.height() } else o.default_size;
        var size = [2]f64{ (w orelse full).resolve(base[0], font), (h orelse full).resolve(base[1], font) };
        if (view != null) {
            // One side alone keeps the view box's shape.
            if (w != null and h == null) size[1] = base[1] * size[0] / base[0];
            if (w == null and h != null) size[0] = base[0] * size[1] / base[1];
        }
        if (!(size[0] > 0 and size[1] > 0)) return error.NoSize;
        const relative = (w orelse full).unit == .percent or (h orelse full).unit == .percent;
        var s: Svg = .{ .doc = d, .width = size[0], .height = size[1], .loose = false, .font_size = o.font_size, .fonts = o.fonts };
        if (view == null and relative) {
            const b = try s.extent(shared);
            if (b.x1 > 0 and b.y1 > 0 and std.math.isFinite(b.x1) and std.math.isFinite(b.y1)) {
                s.width = b.x1;
                s.height = b.y1;
                s.loose = true;
            }
        }
        return s;
    }

    pub fn deinit(s: *Svg, gpa: Allocator) void {
        s.doc.deinit(gpa);
        s.* = undefined;
    }

    /// Whole pixels for the picture at its own size, or at a given width or height or both.
    pub fn pixelSize(s: *const Svg, width: ?u32, height: ?u32) [2]u32 {
        const w: f64 = if (width) |v| @floatFromInt(v) else if (height) |v| s.width * @as(f64, @floatFromInt(v)) / s.height else s.width;
        const h: f64 = if (height) |v| @floatFromInt(v) else s.height * w / s.width;
        const most: f64 = @floatFromInt(Surface.max_dim);
        return .{ @intFromFloat(std.math.clamp(@round(w), 1, most)), @intFromFloat(std.math.clamp(@round(h), 1, most)) };
    }

    /// Draw over what the surface holds. After an error it holds part of the picture.
    pub fn draw(s: *const Svg, gpa: Allocator, surface: Surface, o: DrawOptions) DrawError!void {
        var work: Work = .{ .left = o.max_work };
        var memory = o.max_memory;
        const w: f64 = @floatFromInt(surface.width);
        const h: f64 = @floatFromInt(surface.height);
        const canvas: render.Canvas = .{ .surface = surface, .x = 0, .y = 0, .clip = .{ .x0 = 0, .y0 = 0, .x1 = @intCast(surface.width), .y1 = @intCast(surface.height) } };
        return s.drawInto(.{ .gpa = gpa, .work = &work, .memory = &memory, .languages = o.languages, .image_limits = o.images, .max_depth = o.max_depth }, o.matrix orelse .scale(w / s.width, h / s.height), &canvas);
    }

    pub const Shared = struct {
        gpa: Allocator,
        work: *Work,
        memory: *u64,
        languages: []const []const u8,
        image_limits: picture.Limits,
        nesting: u8 = 0,
        depth: u16 = 0,
        max_depth: u16 = render.max_depth,
    };

    fn extent(s: *const Svg, o: Shared) DrawError!Box {
        var e: render.Extent = .{};
        try s.walk(o, .identity, .{ .measure = &e });
        return e.box;
    }

    pub fn drawInto(s: *const Svg, o: Shared, m: Matrix, canvas: *const render.Canvas) DrawError!void {
        return s.walk(o, m, .{ .draw = canvas });
    }

    fn walk(s: *const Svg, o: Shared, m: Matrix, t: render.Target) DrawError!void {
        if (!m.finite()) return;
        var arena: std.heap.ArenaAllocator = .init(o.gpa);
        defer arena.deinit();
        var r: render.Renderer = .{
            .gpa = o.gpa,
            .arena = arena.allocator(),
            .d = &s.doc,
            .work = o.work,
            .languages = o.languages,
            .font_size = s.font_size,
            .memory = o.memory,
            .image_limits = o.image_limits,
            .nesting = o.nesting,
            .max_depth = o.max_depth,
            .fonts = s.fonts,
        };
        defer r.deinit();
        if (t == .draw) r.reach = 2 * @as(i64, @max(t.draw.clip.width(), t.draw.clip.height()));
        try r.root(m, .{ s.width, s.height }, o.depth, t);
    }
};

/// The surface as `zig_image` takes it: RGBA, alpha not multiplied in. The caller frees it.
pub fn toImage(gpa: Allocator, s: Surface) error{OutOfMemory}!zi.Image {
    const pixels = try gpa.alloc(u8, @as(usize, s.width) * s.height * 4);
    for (0..s.height) |y| for (s.row(@intCast(y)), 0..) |p, x| {
        const o = pixels[(y * s.width + x) * 4 ..][0..4];
        o[0..3].* = zr.color.unpremultiply(p);
        o[3] = zr.color.alpha(p);
    };
    return .{ .width = s.width, .height = s.height, .pixels = pixels };
}

test {
    _ = @import("tests.zig");
    _ = @import("fonts.zig");
    _ = @import("vertical.zig");
    _ = @import("text.zig");
    _ = @import("effect.zig");
}
