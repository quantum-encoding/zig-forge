//! The properties that children take over from their parents.

const std = @import("std");
const doc = @import("doc.zig");
const values = @import("values.zig");
const path = @import("path.zig");
const Rule = @import("raster.zig").Rule;
const Filter = @import("shader.zig").Filter;
const Color = values.Color;

pub const Layer = enum { fill, stroke, markers };

/// What `fill` and `stroke` ask for, with the element already looked up.
pub const Paint = union(enum) {
    none,
    current,
    context_fill,
    context_stroke,
    color: Color,
    server: struct { id: ?doc.Id, fallback: values.Paint.Fallback },

    fn of(d: *const doc.Document, text: []const u8) ?Paint {
        return switch (values.paint(text) orelse return null) {
            .server => |s| .{ .server = .{ .id = d.byId(s.id), .fallback = s.fallback } },
            inline else => |v, tag| @unionInit(Paint, @tagName(tag), v),
        };
    }
};

pub const Style = struct {
    color: Color = .black,
    fill: Paint = .{ .color = .black },
    stroke: Paint = .none,
    fill_opacity: f64 = 1,
    stroke_opacity: f64 = 1,
    fill_rule: Rule = .nonzero,
    clip_rule: Rule = .nonzero,
    stroke_width: f64 = 1,
    cap: path.Cap = .butt,
    join: path.Join = .miter,
    miter_limit: f64 = 4,
    dashes: Dashes = .{},
    dash_offset: f64 = 0,
    order: [3]Layer = .{ .fill, .stroke, .markers },
    markers: [3]?doc.Id = .{ null, null, null },
    visible: bool = true,
    smooth: bool = true,
    image_filter: Filter = .bicubic,
    /// `color-interpolation: linearRGB`.
    linear: bool = false,
    font_size: f64,

    /// A dash array as written, with what its units stand for.
    pub const Dashes = struct { text: []const u8 = "", percent: f64 = 0, font_size: f64 = 0 };

    /// What the element's own attributes change.
    pub fn apply(s: *Style, d: *const doc.Document, id: doc.Id, viewport: [2]f64) void {
        const diagonal = @sqrt((viewport[0] * viewport[0] + viewport[1] * viewport[1]) / 2);
        if (d.get(id, .@"font-size")) |v| s.font_size = fontSize(d, v, s.font_size);
        if (d.get(id, .color)) |v| if (values.color(v)) |c| {
            s.color = c;
        };
        if (d.get(id, .fill)) |v| s.fill = Paint.of(d, v) orelse .{ .color = .black };
        if (d.get(id, .stroke)) |v| s.stroke = Paint.of(d, v) orelse .none;
        if (d.get(id, .@"fill-opacity")) |v| s.fill_opacity = values.opacity(v) orelse 1;
        if (d.get(id, .@"stroke-opacity")) |v| s.stroke_opacity = values.opacity(v) orelse 1;
        if (d.get(id, .@"fill-rule")) |v| s.fill_rule = std.meta.stringToEnum(Rule, v) orelse .nonzero;
        if (d.get(id, .@"clip-rule")) |v| s.clip_rule = std.meta.stringToEnum(Rule, v) orelse .nonzero;
        if (d.get(id, .@"stroke-width")) |v| s.stroke_width = if (d.lengthOf(v)) |l| l.resolve(diagonal, s.font_size) else 1;
        if (d.get(id, .@"stroke-linecap")) |v| s.cap = std.meta.stringToEnum(path.Cap, v) orelse .butt;
        if (d.get(id, .@"stroke-linejoin")) |v| s.join = if (std.mem.eql(u8, v, "miter-clip")) .miter_clip else std.meta.stringToEnum(path.Join, v) orelse .miter;
        if (d.get(id, .@"stroke-miterlimit")) |v| s.miter_limit = @max(1, values.number(v) orelse 4);
        if (d.get(id, .@"stroke-dasharray")) |v| s.dashes = .{ .text = v, .percent = diagonal, .font_size = s.font_size };
        if (d.get(id, .@"stroke-dashoffset")) |v| s.dash_offset = if (d.lengthOf(v)) |l| l.resolve(diagonal, s.font_size) else 0;
        if (d.get(id, .@"paint-order")) |v| s.order = paintOrder(v);
        for (&s.markers, [_]doc.Attr{ .@"marker-start", .@"marker-mid", .@"marker-end" }) |*m, a| {
            if (d.has(id, a)) m.* = d.link(id, a);
        }
        if (d.get(id, .visibility)) |v| s.visible = !std.mem.eql(u8, v, "hidden") and !std.mem.eql(u8, v, "collapse");
        if (d.get(id, .@"shape-rendering")) |v| s.smooth = !std.mem.eql(u8, v, "optimizeSpeed") and !std.mem.eql(u8, v, "crispEdges");
        if (d.get(id, .@"image-rendering")) |v| s.image_filter = filterOf(v);
        if (d.get(id, .@"color-interpolation")) |v| s.linear = std.mem.eql(u8, v, "linearRGB");
    }
};

fn filterOf(v: []const u8) Filter {
    const map = std.StaticStringMap(Filter).initComptime(.{
        .{ "optimizeSpeed", .nearest }, .{ "pixelated", .nearest }, .{ "crisp-edges", .nearest }, .{ "smooth", .bilinear },
    });
    return map.get(v) orelse .bicubic;
}

fn fontSize(d: *const doc.Document, v: []const u8, parent: f64) f64 {
    if (d.lengthOf(v)) |l| return l.resolve(parent, parent);
    const names = std.StaticStringMap(f64).initComptime(.{
        .{ "xx-small", -3 }, .{ "x-small", -2 }, .{ "small", -1 },   .{ "medium", 0 }, .{ "large", 1 },
        .{ "x-large", 2 },   .{ "xx-large", 3 }, .{ "smaller", -1 }, .{ "larger", 1 },
    });
    return @min(values.huge, parent * std.math.pow(f64, 1.2, names.get(v) orelse 0));
}

/// What is not named comes after what is, in the usual order.
fn paintOrder(v: []const u8) [3]Layer {
    const usual = [3]Layer{ .fill, .stroke, .markers };
    var out: [3]Layer = undefined;
    var n: usize = 0;
    var words = std.mem.tokenizeAny(u8, v, " \t\r\n\x0c");
    while (words.next()) |w| {
        const l = std.meta.stringToEnum(Layer, w) orelse return usual;
        if (n == 3 or std.mem.indexOfScalar(Layer, out[0..n], l) != null) return usual;
        out[n] = l;
        n += 1;
    }
    for (usual) |l| if (std.mem.indexOfScalar(Layer, out[0..n], l) == null) {
        out[n] = l;
        n += 1;
    };
    return out;
}
