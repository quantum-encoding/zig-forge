//! An SVG document: its elements by kind, with their attributes after the cascade.

const std = @import("std");
const Allocator = std.mem.Allocator;
const xml = @import("xml.zig");
const css = @import("css.zig");
const values = @import("values.zig");
const Work = @import("work.zig").Work;

pub const Id = xml.Id;
pub const none = xml.none;

pub const svg_ns = "http://www.w3.org/2000/svg";
const xlink_ns = "http://www.w3.org/1999/xlink";

pub const Tag = enum {
    /// Text, foreign elements, and names that are not acted on.
    other,
    a,
    circle,
    clipPath,
    defs,
    ellipse,
    feBlend,
    feColorMatrix,
    feComponentTransfer,
    feComposite,
    feConvolveMatrix,
    feDiffuseLighting,
    feDisplacementMap,
    feDistantLight,
    feDropShadow,
    feFlood,
    feFuncA,
    feFuncB,
    feFuncG,
    feFuncR,
    feGaussianBlur,
    feImage,
    feMerge,
    feMergeNode,
    feMorphology,
    feOffset,
    fePointLight,
    feSpecularLighting,
    feSpotLight,
    feTile,
    feTurbulence,
    filter,
    g,
    image,
    line,
    linearGradient,
    marker,
    mask,
    path,
    pattern,
    polygon,
    polyline,
    radialGradient,
    rect,
    stop,
    style,
    svg,
    @"switch",
    symbol,
    text,
    textPath,
    tref,
    tspan,
    use,

    pub fn shape(t: Tag) bool {
        return switch (t) {
            .rect, .circle, .ellipse, .line, .polyline, .polygon, .path => true,
            else => false,
        };
    }
};

/// The properties, which style sheets may set, and after `writing-mode` everything else, which
/// only attributes set.
pub const Attr = enum {
    // zig fmt: off
    @"alignment-baseline", @"background-color", @"baseline-shift", @"clip-path", @"clip-rule", color,
    @"color-interpolation", direction, display, @"dominant-baseline", @"color-interpolation-filters", fill,
    @"fill-opacity", @"fill-rule", filter, @"flood-color", @"flood-opacity", @"font-family", @"font-kerning",
    @"font-size", @"font-stretch", @"font-style", @"font-variant", @"font-weight", @"image-rendering",
    isolation, kerning, @"letter-spacing", @"lighting-color", @"marker-end", @"marker-mid", @"marker-start", mask,
    @"mask-type", @"mix-blend-mode", opacity, overflow, @"paint-order", @"shape-rendering", @"stop-color",
    @"stop-opacity", stroke, @"stroke-dasharray", @"stroke-dashoffset", @"stroke-linecap", @"stroke-linejoin",
    @"stroke-miterlimit", @"stroke-opacity", @"stroke-width", @"text-anchor", @"text-decoration",
    @"text-rendering", transform, @"transform-origin", visibility, @"white-space", @"word-spacing",
    @"writing-mode",
    amplitude, azimuth, baseFrequency, bias, clipPathUnits, cx, cy, d, diffuseConstant, divisor, dx, dy,
    edgeMode, elevation, exponent, filterUnits, fr, fx, fy, gradientTransform, gradientUnits, height, href,
    id, in, in2, intercept, k1, k2, k3, k4, kernelMatrix, kernelUnitLength, lengthAdjust, limitingConeAngle,
    markerHeight, markerUnits, markerWidth, maskContentUnits, maskUnits, method, mode, numOctaves, offset,
    operator, order, orient, path, pathLength, patternContentUnits, patternTransform, patternUnits, points,
    pointsAtX, pointsAtY, pointsAtZ, preserveAlpha, preserveAspectRatio, primitiveUnits, r, radius, refX,
    refY, requiredExtensions, requiredFeatures, result, rotate, rx, ry, scale, seed, side, slope, space,
    specularConstant, specularExponent, spreadMethod, startOffset, stdDeviation, stitchTiles, surfaceScale,
    systemLanguage, tableValues, targetX, targetY, textLength, type, values, viewBox, width, x, x1, x2,
    xChannelSelector, y, y1, y2, yChannelSelector, z, lang,
    // zig fmt: on
};

const attrs_by_name = std.StaticStringMap(Attr).initComptime(blk: {
    @setEvalBranchQuota(100_000);
    const all = std.enums.values(Attr);
    var kvs: [all.len]struct { []const u8, Attr } = undefined;
    for (all, 0..) |t, i| kvs[i] = .{ @tagName(t), t };
    break :blk kvs;
});

fn isProperty(a: Attr) bool {
    return @intFromEnum(a) <= @intFromEnum(Attr.@"writing-mode");
}

/// Set in a style sheet only, not as attributes.
fn cssOnly(a: Attr) bool {
    return switch (a) {
        .@"mix-blend-mode", .isolation, .@"font-kerning" => true,
        else => false,
    };
}

/// Properties whose value a child does not take over by itself.
fn inherited(a: Attr) bool {
    return switch (a) {
        .@"alignment-baseline", .@"background-color", .@"baseline-shift", .@"clip-path", .display, .filter, .@"flood-color", .@"flood-opacity", .isolation, .@"lighting-color", .mask, .@"mask-type", .@"mix-blend-mode", .opacity, .overflow, .@"stop-color", .@"stop-opacity", .@"text-decoration", .transform, .@"transform-origin" => false,
        else => true,
    };
}

const Value = struct { name: Attr, important: bool, text: []const u8 };
const Range = struct { first: u32 = 0, count: u32 = 0 };

pub const Options = struct {
    xml: xml.Limits = .{},
    /// Pays for reading the style sheets and matching them to the elements.
    work: *Work,
};

pub const Error = xml.Error || error{ NotSvg, TooComplex };

pub const Document = struct {
    tree: xml.Document,
    arena: std.heap.ArenaAllocator.State,
    tags: []const Tag,
    ranges: []const Range,
    list: []const Value,
    /// What looking at an element's attributes costs: each is searched for by name, and its text
    /// parsed again whenever the element is drawn.
    costs: []const u32,
    /// Child elements of a known kind, linked. The others would be stepped over again and again.
    first: []const Id,
    next: []const Id,
    /// The font size of the root element.
    rem: f64 = 16,
    ids: std.StringHashMapUnmanaged(Id),

    pub fn parse(gpa: Allocator, source: []const u8, options: Options, diagnostic: ?*xml.Diagnostic) Error!Document {
        var tree: xml.Document = try .parse(gpa, source, options.xml, diagnostic);
        errdefer tree.deinit(gpa);
        if (tagOf(&tree, 0) != .svg) return error.NotSvg;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const work = options.work;
        const tags = try a.alloc(Tag, tree.nodes.len);
        var ids: std.StringHashMapUnmanaged(Id) = .empty;
        var texts: std.ArrayList([]const u8) = .empty;
        for (tags, 0..) |*t, i| {
            const id: Id = @intCast(i);
            t.* = tagOf(&tree, id);
            // The first of several elements with the same id is the one meant.
            if (tree.nodes[i].kind == .element) if (tree.attribute(id, "", "id")) |name| {
                const e = try ids.getOrPut(a, name);
                if (!e.found_existing) e.value_ptr.* = id;
            };
            if (t.* == .style) {
                const kind = tree.attribute(id, "", "type") orelse "";
                if (kind.len > 0 and !std.ascii.eqlIgnoreCase(kind, "text/css")) continue;
                var all: std.ArrayList(u8) = .empty;
                var child = tree.nodes[i].first_child;
                while (child != none) : (child = tree.nodes[child].next) try all.appendSlice(a, tree.nodes[child].text);
                try texts.append(a, all.items);
            }
        }
        const sheet: css.Sheet = try .parse(a, work, texts.items);
        const ranges = try a.alloc(Range, tags.len);
        const costs = try a.alloc(u32, tags.len);
        @memset(costs, 0);
        var c: Cascade = .{ .a = a };
        for (ranges, tags, 0..) |*r, t, i| {
            r.* = .{};
            if (t == .other) continue;
            const id: Id = @intCast(i);
            c.first = c.list.items.len;
            for (tree.attributesOf(id)) |at| try c.attribute(at);
            for (sheet.rules) |rule| if (try css.matches(&tree, work, id, rule.selector)) {
                for (rule.declarations) |d| {
                    try work.spend(100 + if (std.mem.eql(u8, d.name, "font")) d.value.len * 4 else 0);
                    try c.declare(d);
                }
            };
            if (tree.attribute(id, "", "style")) |s| for (try css.inlineStyle(a, s)) |d| try c.declare(d);
            if (c.list.items.len > std.math.maxInt(u32)) return error.TooLarge;
            r.* = .{ .first = @intCast(c.first), .count = @intCast(c.list.items.len - c.first) };
            var cost: u64 = 100 + @as(u64, r.count) * 60;
            for (c.list.items[c.first..]) |*v| {
                // The parent comes earlier and is settled, so no chain of `inherit` is left to follow.
                if (id != 0 and isProperty(v.name) and !inherited(v.name) and std.mem.eql(u8, v.text, "inherit")) {
                    if (find(c.list.items, ranges[tree.nodes[i].parent], v.name)) |up| v.text = up;
                }
                // A picture is read once, and pays for itself.
                if (t != .image or v.name != .href) cost += v.text.len * 4;
            }
            costs[i] = std.math.lossyCast(u32, cost);
        }
        const first = try a.alloc(Id, tags.len);
        const next = try a.alloc(Id, tags.len);
        const last = try gpa.alloc(Id, tags.len);
        defer gpa.free(last);
        for ([_][]Id{ first, next, last }) |x| @memset(x, none);
        for (tags[1..], 1..) |t, i| if (t != .other) {
            const up = tree.nodes[i].parent;
            if (last[up] == none) first[up] = @intCast(i) else next[last[up]] = @intCast(i);
            last[up] = @intCast(i);
        };
        return .{ .tree = tree, .arena = arena.state, .tags = tags, .ranges = ranges, .list = c.list.items, .costs = costs, .first = first, .next = next, .ids = ids };
    }

    pub fn deinit(d: *Document, gpa: Allocator) void {
        d.arena.promote(gpa).deinit();
        d.tree.deinit(gpa);
        d.* = undefined;
    }

    /// A length, with `rem` already worked out.
    pub fn lengthOf(d: *const Document, text: []const u8) ?values.Length {
        const l = values.length(text) orelse return null;
        return if (l.unit == .rem) .{ .v = std.math.clamp(l.v * d.rem, -values.huge, values.huge) } else l;
    }

    /// The value as written, `inherit` included.
    pub fn raw(d: *const Document, id: Id, name: Attr) ?[]const u8 {
        return find(d.list, d.ranges[id], name);
    }

    /// The value given for this element. `inherit` is null for what inherits anyway, and the
    /// parent's value for the rest.
    pub fn get(d: *const Document, id: Id, name: Attr) ?[]const u8 {
        const v = d.raw(id, name) orelse return null;
        // Left in place where there is nothing to inherit.
        return if (isProperty(name) and std.mem.eql(u8, v, "inherit")) null else v;
    }

    pub fn has(d: *const Document, id: Id, name: Attr) bool {
        return d.get(id, name) != null;
    }

    pub fn length(d: *const Document, id: Id, name: Attr) ?values.Length {
        return d.lengthOf(d.get(id, name) orelse return null);
    }

    pub fn number(d: *const Document, id: Id, name: Attr) ?f64 {
        return values.number(d.get(id, name) orelse return null);
    }

    pub fn byId(d: *const Document, name: []const u8) ?Id {
        return d.ids.get(name);
    }

    /// The element that `url(#...)` in a property names.
    pub fn link(d: *const Document, id: Id, name: Attr) ?Id {
        return d.byId(values.url(d.get(id, name) orelse return null) orelse return null);
    }

    /// The element that `href="#..."` names.
    pub fn target(d: *const Document, id: Id) ?Id {
        return d.byId(values.fragment(d.get(id, .href) orelse return null) orelse return null);
    }

    pub fn parent(d: *const Document, id: Id) Id {
        return d.tree.nodes[id].parent;
    }

    /// Child elements of a known kind.
    pub fn children(d: *const Document, id: Id) Children {
        return .{ .d = d, .at = d.first[id] };
    }

    pub const Children = struct {
        d: *const Document,
        at: Id,

        pub fn next(c: *Children) ?Id {
            if (c.at == none) return null;
            defer c.at = c.d.next[c.at];
            return c.at;
        }
    };
};

fn find(list: []const Value, r: Range, name: Attr) ?[]const u8 {
    for (list[r.first..][0..r.count]) |v| if (v.name == name) return v.text;
    return null;
}

fn tagOf(tree: *const xml.Document, id: Id) Tag {
    const n = tree.nodes[id];
    if (n.kind != .element) return .other;
    if (n.ns.len > 0 and !std.mem.eql(u8, n.ns, svg_ns)) return .other;
    return std.meta.stringToEnum(Tag, n.name) orelse .other;
}

const Cascade = struct {
    a: Allocator,
    list: std.ArrayList(Value) = .empty,
    first: usize = 0,

    fn attribute(c: *Cascade, at: xml.Attribute) !void {
        const linked = std.mem.eql(u8, at.ns, xlink_ns);
        if (at.ns.len > 0 and !linked and !std.mem.eql(u8, at.ns, xml.xml_ns)) return;
        const name = attrs_by_name.get(at.name) orelse return;
        if (linked and name != .href) return;
        if (cssOnly(name)) return;
        for (c.list.items[c.first..]) |*v| if (v.name == name) {
            // A plain `href` counts before one of XLink.
            if (!linked) v.text = at.value;
            return;
        };
        try c.list.append(c.a, .{ .name = name, .important = false, .text = at.value });
    }

    fn set(c: *Cascade, name: Attr, text: []const u8, important: bool) !void {
        for (c.list.items[c.first..]) |*v| if (v.name == name) {
            if (important or !v.important) v.* = .{ .name = name, .important = important, .text = text };
            return;
        };
        try c.list.append(c.a, .{ .name = name, .important = important, .text = text });
    }

    fn declare(c: *Cascade, d: css.Declaration) !void {
        if (std.mem.eql(u8, d.name, "marker")) {
            for ([_]Attr{ .@"marker-start", .@"marker-mid", .@"marker-end" }) |n| try c.set(n, d.value, d.important);
            return;
        }
        if (std.mem.eql(u8, d.name, "font")) return c.font(d);
        const name = attrs_by_name.get(d.name) orelse return;
        if (isProperty(name)) try c.set(name, d.value, d.important);
    }

    /// `[style || variant || weight || stretch] size[/line-height] family`
    fn font(c: *Cascade, d: css.Declaration) !void {
        var n: values.Scanner = .{ .s = d.value };
        const Slot = struct { attr: Attr, value: []const u8 = "normal" };
        var slots = [_]Slot{ .{ .attr = .@"font-style" }, .{ .attr = .@"font-variant" }, .{ .attr = .@"font-weight" }, .{ .attr = .@"font-stretch" } };
        const size = while (true) {
            if (n.done()) return;
            const from = n.i;
            while (n.i < n.s.len and !std.ascii.isWhitespace(n.s[n.i])) n.i += 1;
            const w = n.s[from..n.i];
            const slot: usize = if (std.mem.eql(u8, w, "normal")) continue else if (isOne(w, &.{ "italic", "oblique" })) 0 else if (isOne(w, &.{"small-caps"})) 1 else if (isOne(w, &.{ "bold", "bolder", "lighter" })) 2 else if (values.number(w)) |v| (if (v >= 1 and v <= 1000) 2 else return) else if (std.mem.endsWith(u8, w, "condensed") or std.mem.endsWith(u8, w, "expanded")) 3 else break w;
            slots[slot].value = w;
        };
        const family = values.trim(n.s[n.i..]);
        if (family.len == 0) return;
        for (slots) |s| try c.set(s.attr, s.value, d.important);
        try c.set(.@"font-kerning", "auto", d.important);
        try c.set(.@"font-size", size[0 .. std.mem.indexOfScalar(u8, size, '/') orelse size.len], d.important);
        try c.set(.@"font-family", family, d.important);
    }
};

fn isOne(w: []const u8, list: []const []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, w)) return true;
    return false;
}
