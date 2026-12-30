//! The interfaces of SVG elements. A drawing is laid out as one picture, so its parts have no
//! geometry to ask for.

const std = @import("std");
const dom = @import("../html/dom.zig");
const bind = @import("bind.zig");
const element = @import("element.zig");
const js = bind.js;
const World = @import("world.zig").World;
const Value = js.Value;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;

const Names = struct { []const u8, bind.Id };
/// Elements that draw something or group what does.
const drawn = [_]Names{
    .{ "a", .SVGAElement },             .{ "circle", .SVGCircleElement }, .{ "defs", .SVGDefsElement },         .{ "ellipse", .SVGEllipseElement },
    .{ "foreignObject", .SVGForeignObjectElement }, .{ "g", .SVGGElement }, .{ "image", .SVGImageElement },     .{ "line", .SVGLineElement },
    .{ "path", .SVGPathElement },       .{ "polygon", .SVGPolygonElement }, .{ "polyline", .SVGPolylineElement }, .{ "rect", .SVGRectElement },
    .{ "text", .SVGTextElement },       .{ "tspan", .SVGTSpanElement },   .{ "use", .SVGUseElement },
};
const others = [_]Names{
    .{ "clipPath", .SVGClipPathElement }, .{ "desc", .SVGDescElement },   .{ "filter", .SVGFilterElement },     .{ "linearGradient", .SVGLinearGradientElement },
    .{ "marker", .SVGMarkerElement },   .{ "mask", .SVGMaskElement },     .{ "pattern", .SVGPatternElement },   .{ "radialGradient", .SVGRadialGradientElement },
    .{ "stop", .SVGStopElement },       .{ "style", .SVGStyleElement },   .{ "symbol", .SVGSymbolElement },     .{ "title", .SVGTitleElement },
};
const map = std.StaticStringMap(bind.Id).initComptime([_]Names{.{ "svg", .SVGSVGElement }} ++ drawn ++ others);

pub fn interfaceOf(name: []const u8) bind.Id {
    return map.get(name) orelse .SVGElement;
}

/// `SVGAnimatedString`: an attribute under two names, as nothing is animated.
const Animated = struct {
    world: *World,
    object: *js.Object = undefined,
    id: dom.NodeId,
    href: bool,

    pub fn trace(x: *Animated, h: *js.Heap) void {
        x.world.keepTree(h, x.id);
    }

    fn read(x: *const Animated) []const u8 {
        const d = x.world.doc;
        if (!x.href) return d.attr(x.id, "class") orelse "";
        return d.attr(x.id, "href") orelse for (d.get(x.id).attrs) |a| {
            if (std.mem.eql(u8, d.attrUri(a.ns), dom.xlink_uri) and std.mem.eql(u8, a.name, "href")) break a.value;
        } else "";
    }
};

fn animated(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    return .{ .object = (try bind.makeAs(Animated, w, .SVGAnimatedString, .{ .world = w, .id = id, .href = c.native().magic == 1 })).object };
}

fn get(rt: *Runtime, c: *const Call) Error!Value {
    return bind.string(rt, (try bind.self(Animated, rt, c)).read());
}

fn set(rt: *Runtime, c: *const Call) Error!Value {
    const x = try bind.self(Animated, rt, c);
    const t = try bind.text(rt, c.arg(0));
    defer t.deinit();
    try element.setAttr(x.world, x.id, .none, if (x.href) "href" else "class", t.s);
    return .undefined;
}

fn owner(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    var x = w.doc.get(try element.this(rt, c)).parent;
    while (x != dom.none and w.doc.get(x).ns == .svg) : (x = w.doc.get(x).parent) {
        try rt.tick(1);
        if (std.mem.eql(u8, w.doc.get(x).data, "svg")) return w.value(x);
    }
    return .null;
}

/// Of every SVG element.
pub const attributes = [_]bind.Attribute{ .{ .name = "className", .get = animated, .magic = 0 }, .{ .name = "ownerSVGElement", .get = owner } };

pub const interfaces = blk: {
    var list: [1 + drawn.len + others.len]bind.Interface = undefined;
    list[0] = .{ .id = .SVGAnimatedString, .attributes = &.{ .{ .name = "baseVal", .get = get, .set = set }, .{ .name = "animVal", .get = get } } };
    for (drawn ++ others, 1..) |x, i| list[i] = .{
        .id = x[1],
        .parent = if (i <= drawn.len) .SVGGraphicsElement else .SVGElement,
        .attributes = switch (x[1]) {
            .SVGAElement => &.{ .{ .name = "href", .get = animated, .magic = 1 }, @import("element.zig").wordList("relList") },
            .SVGUseElement, .SVGImageElement => &.{.{ .name = "href", .get = animated, .magic = 1 }},
            else => &.{},
        },
    };
    const all = list;
    break :blk all;
};
