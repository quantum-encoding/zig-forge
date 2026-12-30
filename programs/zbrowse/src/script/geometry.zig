//! Where things are and what they look like: CSSOM View and `getComputedStyle`. Asking lays the
//! page out if it has changed since the last time, and only then.

const std = @import("std");
const dom = @import("../html/dom.zig");
const box = @import("../layout/box.zig");
const props = @import("../css/props.zig");
const style = @import("../css/style.zig");
const values = @import("../css/values.zig");
const bind = @import("bind.zig");
const css_decl = @import("css_decl.zig");
const element = @import("element.zig");
const view = @import("view.zig");
const js = bind.js;
const World = @import("world.zig").World;
const Value = js.Value;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;
const NodeId = dom.NodeId;

// ---- DOMRect -------------------------------------------------------------------------------------------

pub const Rect = struct {
    world: *World,
    object: *js.Object = undefined,
    v: [4]f64,
};

pub fn rect(w: *World, x: f64, y: f64, wide: f64, high: f64) Error!Value {
    return .{ .object = (try bind.makeAs(Rect, w, .DOMRect, .{ .world = w, .v = .{ x, y, wide, high } })).object };
}

const Edge = enum { x, y, width, height, top, right, bottom, left };

fn edge(rt: *Runtime, c: *const Call) Error!Value {
    const r = (try bind.self(Rect, rt, c)).v;
    return bind.number(switch (@as(Edge, @enumFromInt(c.native().magic))) {
        .x => r[0],
        .y => r[1],
        .width => r[2],
        .height => r[3],
        .left => @min(r[0], r[0] + r[2]),
        .right => @max(r[0], r[0] + r[2]),
        .top => @min(r[1], r[1] + r[3]),
        .bottom => @max(r[1], r[1] + r[3]),
    });
}

fn setEdge(rt: *Runtime, c: *const Call) Error!Value {
    const r = try bind.self(Rect, rt, c);
    r.v[c.native().magic] = try rt.toNumber(c.arg(0));
    return .undefined;
}

fn newRect(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const proto = try bind.protoFor(w, c, @enumFromInt(c.native().magic));
    var v: [4]f64 = @splat(0);
    for (&v, 0..) |*x, i| if (c.arg(i) != .undefined) {
        x.* = try rt.toNumber(c.arg(i));
    };
    return .{ .object = (try bind.make(Rect, w, proto, .{ .world = w, .v = v })).object };
}

fn rectJson(rt: *Runtime, c: *const Call) Error!Value {
    _ = try bind.self(Rect, rt, c);
    const o = try js.Object.create(rt, rt.realm.get(.object_prototype), .ordinary);
    try rt.heap.root(&o.cell);
    inline for (comptime std.enums.values(Edge)) |e| {
        const k = try bind.keyOf(rt, @tagName(e));
        try o.put(rt, k, try c.this.object.get(rt, k), .all);
    }
    return .{ .object = o };
}

// ---- elements --------------------------------------------------------------------------------------------

/// The scrolled part of the page.
fn isRoot(w: *World, id: NodeId) bool {
    return w.doc.isHtml(id, .html) and w.doc.get(id).parent == dom.Document.root;
}

fn getRect(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    const r = if (w.view) |v| try v.rect(id) else view.Rect{};
    const shown = if (w.view) |v| v.isShown(id) else false;
    const at = if (shown) [2]f32{ r.x - w.scroll[0], r.y - w.scroll[1] } else [2]f32{ 0, 0 };
    if (c.native().magic == 0) return rect(w, at[0], at[1], r.w, r.h);
    const list = try rt.newArray(&.{});
    try rt.heap.root(&list.cell);
    if (shown) try list.put(rt, .{ .index = 0 }, try rect(w, at[0], at[1], r.w, r.h), .all);
    return .{ .object = list };
}

const Metric = enum { offsetWidth, offsetHeight, offsetTop, offsetLeft, clientWidth, clientHeight, clientTop, clientLeft, scrollWidth, scrollHeight, scrollTop, scrollLeft };

fn metric(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    const v = w.view orelse return bind.number(0);
    const m: Metric = @enumFromInt(c.native().magic);
    const root = isRoot(w, id);
    const b = try v.boxOf(id);
    const area = try v.areaOf(id);
    const flat = v.flatOf(id);
    const o = v.options;
    const x: f32 = switch (m) {
        .offsetWidth => flat.w,
        .offsetHeight => flat.h,
        .offsetTop, .offsetLeft => blk: {
            if (!v.isShown(id)) break :blk 0;
            const up = offsetParentOf(w, v, id);
            var from: [2]f32 = .{ 0, 0 };
            if (up != dom.none and !w.doc.isHtml(up, .body)) {
                const f = v.flatOf(up);
                const pb = (try v.boxOf(up)) orelse break :blk 0;
                from = .{ f.x + pb.border[3], f.y + pb.border[0] };
            }
            break :blk if (m == .offsetTop) flat.y - from[1] else flat.x - from[0];
        },
        .clientWidth => if (root) o.width else if (b) |k| k.w - k.border[1] - k.border[3] else 0,
        .clientHeight => if (root) o.height else if (b) |k| k.h - k.border[0] - k.border[2] else 0,
        .clientTop => if (b) |k| k.border[0] else 0,
        .clientLeft => if (b) |k| k.border[3] else 0,
        .scrollWidth => if (root) @max(o.width, v.page.display.width) else if (area) |a| a.box.w + a.most()[0] else if (b) |k| @max(k.w, k.scroll_w) - k.border[1] - k.border[3] else 0,
        .scrollHeight => if (root) @max(o.height, v.page.display.height) else if (area) |a| a.box.h + a.most()[1] else if (b) |k| @max(k.h, k.scroll_h) - k.border[0] - k.border[2] else 0,
        .scrollTop => return bind.number(if (root) w.scroll[1] else if (area) |a| a.at[1] else 0),
        .scrollLeft => return bind.number(if (root) w.scroll[0] else if (area) |a| a.at[0] else 0),
    };
    return bind.number(@as(f64, @round(x)));
}

fn setScroll(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    const x = try rt.toNumber(c.arg(0));
    if (c.native().magic == @intFromEnum(Metric.scrollTop)) try scrollOne(w, id, null, x) else try scrollOne(w, id, x, null);
    return .undefined;
}

/// CSSOM View §7.
fn offsetParentOf(w: *World, v: *view.View, id: NodeId) NodeId {
    const d = w.doc;
    if (d.isHtml(id, .body) or isRoot(w, id)) return dom.none;
    const own = v.page.styles.of[id] orelse return dom.none;
    if (own.position == .fixed) return dom.none;
    var up = d.get(id).parent;
    while (up != dom.none and d.get(up).kind == .element) : ({ d.walked(); up = d.get(up).parent; }) {
        const s = v.page.styles.of[up] orelse continue;
        if (s.isPositioned() or d.isHtml(up, .body)) return up;
        if (own.position == .static and (d.isHtml(up, .td) or d.isHtml(up, .th) or d.isHtml(up, .table))) return up;
    }
    return dom.none;
}

fn offsetParent(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    const v = w.view orelse return .null;
    _ = try v.fresh();
    if (!v.isShown(id)) return .null;
    return w.value(offsetParentOf(w, v, id));
}

// ---- scrolling ---------------------------------------------------------------------------------------------

/// Null keeps a side where it is.
pub fn scrollTo(w: *World, x: ?f64, y: ?f64) Error!void {
    const v = w.view orelse return;
    const p = try v.fresh();
    const most = [2]f64{ @max(0, p.display.width - v.options.width), @max(0, p.display.height - v.options.height) };
    const old = w.scroll;
    for ([2]?f64{ x, y }, most, &w.scroll) |to, max, *at| if (to) |t| {
        at.* = @floatCast(std.math.clamp(if (std.math.isFinite(t)) t else 0, 0, max));
    };
    if (std.meta.eql(old, w.scroll)) return;
    w.scrolled = true;
    try w.host.post(w.host.ctx, .{ .scroll = .{ .x = w.scroll[0], .y = w.scroll[1] } });
}

/// The window for the root element and for `none`, else the element's own box.
fn scrollOne(w: *World, id: NodeId, x: ?f64, y: ?f64) Error!void {
    if (id == dom.none or isRoot(w, id)) return scrollTo(w, x, y);
    if (w.view) |v| try v.scrollBox(id, x, y);
}

/// `scroll(x, y)`, `scrollTo({ top })`, `scrollBy(…)`, of the window and of elements. Smooth ones
/// arrive at once.
fn scroll(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const by = c.native().magic & 1 == 1;
    const id = if (c.native().magic & 2 == 2) try element.this(rt, c) else dom.none;
    var to: [2]?f64 = .{ null, null };
    if (c.args.len >= 2) {
        to = .{ try rt.toNumber(c.args[0]), try rt.toNumber(c.args[1]) };
    } else for ([_][]const u8{ "left", "top" }, &to) |n, *t| {
        const m = try bind.member(rt, c.arg(0), n);
        if (m != .undefined) t.* = try rt.toNumber(m);
    }
    if (by) {
        const area = if (id == dom.none or isRoot(w, id)) null else if (w.view) |v| try v.areaOf(id) else null;
        for (&to, if (area) |a| a.at else w.scroll) |*t, at| if (t.*) |*x| {
            x.* += at;
        };
    }
    try scrollOne(w, id, to[0], to[1]);
    return .undefined;
}

const Edge2 = enum { start, center, end, nearest };

fn scrollIntoView(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    var to = [2]Edge2{ .nearest, if (c.arg(0) == .bool and !c.arg(0).bool) .end else .start };
    for ([_][]const u8{ "inline", "block" }, &to) |name, *t| {
        const m = try bind.member(rt, c.arg(0), name);
        if (m == .undefined) continue;
        const s = try bind.text(rt, m);
        defer s.deinit();
        t.* = std.meta.stringToEnum(Edge2, s.s) orelse return rt.throwType("'{s}' is not a place to scroll to", .{s.s[0..@min(s.s.len, 100)]});
    }
    try bring(w, id, to);
    return .undefined;
}

/// How far to move so that `lo` to `lo + size` stands as asked in a part `whole` long.
fn off(how: Edge2, lo: f32, size: f32, whole: f32) f32 {
    const end = lo + size - whole;
    return switch (how) {
        .start => lo,
        .end => end,
        .center => lo + size / 2 - whole / 2,
        // Neither edge in sight, or both: it stays.
        .nearest => if (lo >= 0 and end <= 0 or lo <= 0 and end >= 0) 0 else if (@abs(lo) < @abs(end)) lo else end,
    };
}

/// Scroll the boxes around the element, from the inside out, and then the window.
fn bring(w: *World, id: NodeId, how: [2]Edge2) Error!void {
    const v = w.view orelse return;
    _ = try v.fresh();
    if (!v.isShown(id)) return;
    var in_window = false;
    var up = id;
    while (up != dom.none and w.doc.get(up).kind == .element) : (up = w.doc.get(up).parent) {
        try w.rt.tick(1);
        if (try v.styleOf(up)) |s| if (s.position == .fixed) {
            in_window = true;
        };
        if (up == id) continue;
        const a = (try v.areaOf(up) orelse continue).*;
        const r = try v.rect(id);
        const o = try v.rect(up);
        const b = (try v.boxOf(up)) orelse continue;
        const by = [2]f32{ off(how[0], r.x - o.x - b.border[3], r.w, a.box.w), off(how[1], r.y - o.y - b.border[0], r.h, a.box.h) };
        try v.scrollBox(up, a.at[0] + by[0], a.at[1] + by[1]);
    }
    if (in_window) return;
    const r = try v.rect(id);
    const o = v.options;
    try scrollTo(w, w.scroll[0] + off(how[0], r.x - w.scroll[0], r.w, o.width), w.scroll[1] + off(how[1], r.y - w.scroll[1], r.h, o.height));
}

/// Scroll no further than it takes to see the element.
pub fn reveal(w: *World, id: NodeId) Error!void {
    return bring(w, id, .{ .nearest, .nearest });
}

const Pane = enum { innerWidth, innerHeight, outerWidth, outerHeight, devicePixelRatio, scrollX, scrollY, pageXOffset, pageYOffset, screenX, screenY };

fn pane(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const o = (w.view orelse return bind.number(0)).options;
    return bind.number(@as(f64, switch (@as(Pane, @enumFromInt(c.native().magic))) {
        .innerWidth, .outerWidth => o.width,
        .innerHeight, .outerHeight => o.height,
        .devicePixelRatio => o.density,
        .scrollX, .pageXOffset => w.scroll[0],
        .scrollY, .pageYOffset => w.scroll[1],
        .screenX, .screenY => 0,
    }));
}

// ---- computed styles ---------------------------------------------------------------------------------------------

const Out = struct {
    w: *World,
    b: std.ArrayList(u8) = .empty,

    /// CSSOM §2.1, "serialize a string".
    fn quoted(o: *Out, s: []const u8) Error!void {
        try o.put("\"");
        for (s) |ch| switch (ch) {
            '"', '\\' => try o.put(&.{ '\\', ch }),
            1...31, 127 => {
                const hex = std.fmt.hex(ch);
                try o.put("\\");
                try o.put(if (hex[0] == '0') hex[1..] else &hex);
                try o.put(" ");
            },
            else => try o.put(&.{ch}),
        };
        try o.put("\"");
    }

    fn put(o: *Out, s: []const u8) Error!void {
        try o.b.appendSlice(o.w.a, s);
    }

    fn print(o: *Out, comptime f: []const u8, args: anytype) Error!void {
        try o.b.print(o.w.a, f, args);
    }

    fn kw(o: *Out, k: props.Kw) Error!void {
        const at = o.b.items.len;
        try o.put(@tagName(k));
        for (o.b.items[at..]) |*c| if (c.* == '_') {
            c.* = '-';
        };
    }

    /// Four places after the point, and no more than needed.
    fn num(o: *Out, x: f32) Error!void {
        const r = @round(@as(f64, x) * 1e4) / 1e4;
        try o.print("{d}", .{if (r == 0) 0 else r});
    }

    fn px(o: *Out, x: f32) Error!void {
        try o.num(x);
        try o.put("px");
    }

    fn color(o: *Out, c: values.Color) Error!void {
        if (c.a == 255) return o.print("rgb({d}, {d}, {d})", .{ c.r, c.g, c.b });
        // Two places when they lead back to the same byte (CSSOM, "serialize an alpha").
        const x = @as(f64, @floatFromInt(c.a)) / 255;
        const two = @round(x * 100) / 100;
        const a = if (@round(two * 255) == @as(f64, @floatFromInt(c.a))) two else @round(x * 1000) / 1000;
        try o.print("rgba({d}, {d}, {d}, {d})", .{ c.r, c.g, c.b, a });
    }

    fn length(o: *Out, l: values.Length, percent_of: ?f32) Error!void {
        switch (l.kind) {
            .len => if (percent_of) |p| try o.px(l.resolve(p)) else if (l.pct != 0 and l.px == 0) {
                try o.num(l.pct * 100);
                try o.put("%");
            } else if (l.pct != 0) {
                try o.put("calc(");
                try o.num(l.pct * 100);
                try o.print("% {s} ", .{if (l.px < 0) "-" else "+"});
                try o.px(@abs(l.px));
                try o.put(")");
            } else try o.px(l.px),
            .auto => try o.put("auto"),
            .none => try o.put("none"),
            .min_content => try o.put("min-content"),
            .max_content => try o.put("max-content"),
            .fit_content => try o.put("fit-content"),
        }
    }

    /// Four sides in as few values as say the same.
    fn sides(o: *Out, v: [4]f32) Error!void {
        const n: usize = if (v[1] != v[3]) 4 else if (v[0] != v[2]) 3 else if (v[0] != v[1]) 2 else 1;
        for (v[0..n], 0..) |x, i| {
            if (i > 0) try o.put(" ");
            try o.px(x);
        }
    }
};

/// What these are where nothing else is worked out.
const fixed = std.StaticStringMap([]const u8).initComptime(.{
    .{ "transition-duration", "0s" },   .{ "transition-delay", "0s" }, .{ "transition-property", "all" }, .{ "transition-timing-function", "ease" },
    .{ "transition", "all" },           .{ "animation-name", "none" }, .{ "animation-duration", "0s" },   .{ "animation-delay", "0s" },
    .{ "animation-iteration-count", "1" }, .{ "animation", "none" },   .{ "animation-play-state", "running" }, .{ "direction", "ltr" },
    .{ "writing-mode", "horizontal-tb" }, .{ "user-select", "auto" },      .{ "cursor", "auto" },
    .{ "zoom", "1" },                   .{ "will-change", "auto" },    .{ "contain", "none" },            .{ "perspective", "none" },
    .{ "scroll-behavior", "auto" },     .{ "content-visibility", "visible" },
});

/// The resolved value (CSSOM §9) of what this browser works out; empty for the rest. Owned by the
/// caller, from `w.a`.
pub const Which = enum { itself, before, after };

pub fn computed(w: *World, id: NodeId, name: []const u8, which: Which) Error![]u8 {
    var o: Out = .{ .w = w };
    errdefer o.b.deinit(w.a);
    const v = w.view orelse return o.b.toOwnedSlice(w.a);
    const own = try v.styleOf(id) orelse return o.b.toOwnedSlice(w.a);
    // Styles are worked out for the page's own nodes; one that has left it has none.
    if (!w.doc.isConnected(id)) return o.b.toOwnedSlice(w.a);
    const is_content = std.mem.eql(u8, name, "content");
    const s = if (which == .itself) own else try v.pseudoStyleOf(id, which == .after) orelse {
        // It is not there, which is all that is known of it.
        if (is_content) try o.put("none");
        return o.b.toOwnedSlice(w.a);
    };
    if (is_content) try content(&o, s) else try resolved(&o, s, if (which == .itself) try v.boxOf(id) else null, name);
    return o.b.toOwnedSlice(w.a);
}

fn content(o: *Out, s: *const style.Style) Error!void {
    const list = s.content orelse return o.put("normal");
    if (list.len == 0) return o.put("none");
    for (list, 0..) |x, i| {
        if (i > 0) try o.put(" ");
        switch (x) {
            .text => |t| try o.quoted(t),
            .attr => |t| for ([_][]const u8{ "attr(", t, ")" }) |p| try o.put(p),
            .url => |t| {
                try o.put("url(");
                try o.quoted(t);
                try o.put(")");
            },
            .open_quote => try o.put("open-quote"),
            .close_quote => try o.put("close-quote"),
            .counter => |c| {
                try o.put(if (c.all) "counters(" else "counter(");
                try o.put(c.name);
                if (c.all) {
                    try o.put(", ");
                    try o.quoted(c.sep);
                }
                if (c.style != .decimal) {
                    try o.put(", ");
                    try o.kw(c.style);
                }
                try o.put(")");
            },
        }
    }
}

const side_names = [_][]const u8{ "top", "right", "bottom", "left" };

/// The lists of a transition or an animation. False for what is not worked out.
fn moving(o: *Out, m: *const style.Moves, name: []const u8) Error!bool {
    const P = enum { @"transition-property", @"transition-duration", @"transition-delay", @"animation-name", @"animation-duration", @"animation-delay", @"animation-iteration-count", @"animation-play-state" };
    const p = std.meta.stringToEnum(P, name) orelse return false;
    var it = switch (p) {
        .@"transition-property", .@"transition-duration", .@"transition-delay" => m.transitions(),
        else => if (m.animates()) m.animations() else return false,
    };
    // A longhand has as many values as were given for it.
    const n = switch (p) {
        .@"transition-duration" => it.count("duration"),
        .@"transition-delay", .@"animation-delay" => it.count("delay"),
        .@"animation-duration" => it.count("duration"),
        .@"animation-iteration-count" => it.count("count"),
        .@"animation-play-state" => it.count("state"),
        else => std.math.maxInt(usize),
    };
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const x = it.next() orelse break;
        if (i > 0) try o.put(", ");
        switch (p) {
            .@"transition-property" => try o.put(if (x.name.len > 0) x.name else "all"),
            .@"animation-name" => try o.put(if (x.name.len > 0) x.name else "none"),
            .@"transition-duration", .@"animation-duration" => try o.print("{d}s", .{x.length / 1000}),
            .@"transition-delay", .@"animation-delay" => try o.print("{d}s", .{x.delay / 1000}),
            .@"animation-iteration-count" => if (std.math.isInf(x.rounds)) try o.put("infinite") else try o.print("{d}", .{x.rounds}),
            .@"animation-play-state" => try o.put(if (x.paused) "paused" else "running"),
        }
    }
    return true;
}

fn resolved(o: *Out, s: *const style.Style, b: ?*const box.Box, name: []const u8) Error!void {
    if (std.mem.startsWith(u8, name, "--")) return o.put(std.mem.trim(u8, style.Vars.get(s.vars, name) orelse "", " \t\n\r"));
    if (s.moves) |m| if (try moving(o, m, name)) return;
    if (fixed.get(name)) |x| return o.put(x);
    inline for (.{ "margin", "padding", "border", "" }) |group| for (side_names, 0..) |side, i| {
        const start = if (group.len == 0) 0 else group.len + 1;
        if (name.len < start + side.len or !std.mem.startsWith(u8, name, group) or !std.mem.eql(u8, name[start..][0..side.len], side)) continue;
        if (start > 0 and name[start - 1] != '-') continue;
        const rest = name[start + side.len ..];
        if (comptime std.mem.eql(u8, group, "border")) {
            if (std.mem.eql(u8, rest, "-width")) return o.px(if (b) |k| k.border[i] else s.border[i].width);
            if (std.mem.eql(u8, rest, "-style")) return o.kw(s.border[i].style);
            if (std.mem.eql(u8, rest, "-color")) return o.color(s.borderColor(i));
            continue;
        }
        if (rest.len != 0) continue;
        if (comptime std.mem.eql(u8, group, "margin")) return if (b) |k| o.px(k.margin[i]) else o.length(s.margin[i], null);
        if (comptime std.mem.eql(u8, group, "padding")) return if (b) |k| o.px(k.padding[i]) else o.length(s.padding[i], null);
        return o.length(s.inset[i], null);
    };
    const P = enum {
        display, position, float, clear, visibility, @"pointer-events", opacity, color, @"background-color", @"font-size", @"font-weight", @"font-style", @"font-family",
        @"line-height", @"text-align", @"text-transform", @"white-space", @"letter-spacing", @"word-spacing", @"text-indent", width, height,
        @"min-width", @"min-height", @"max-width", @"max-height", margin, padding, @"border-width", @"border-style", @"border-color", overflow, @"overflow-x", @"overflow-y",
        @"z-index", @"box-sizing", @"flex-direction", @"flex-wrap", @"flex-grow", @"flex-shrink", @"flex-basis", @"justify-content",
        @"align-items", @"align-self", @"align-content", order, @"row-gap", @"column-gap", transform, @"border-radius", @"border-top-left-radius",
        @"border-top-right-radius", @"border-bottom-right-radius", @"border-bottom-left-radius", @"object-fit", @"vertical-align", @"list-style-type",
        @"border-collapse", @"text-decoration-line", @"outline-width", @"outline-style", @"outline-color", @"outline-offset", appearance, @"accent-color",
    };
    switch (std.meta.stringToEnum(P, name) orelse return) {
        .display => try o.kw(s.display),
        .position => try o.kw(s.position),
        .float => try o.kw(s.float),
        .clear => try o.kw(s.clear),
        .visibility => try o.kw(s.visibility),
        .@"pointer-events" => try o.kw(s.pointer_events),
        .opacity => try o.num(s.opacity),
        .color => try o.color(s.color),
        .@"background-color" => try o.color(s.background_color),
        .@"font-size" => try o.px(s.font_size),
        .@"font-weight" => try o.print("{d}", .{s.weight}),
        .@"font-style" => try o.put(if (s.italic) "italic" else "normal"),
        .@"font-family" => for (s.families, 0..) |f, i| {
            if (i > 0) try o.put(", ");
            const quote = std.mem.indexOfScalar(u8, f, ' ') != null;
            if (quote) try o.put("\"");
            try o.put(f);
            if (quote) try o.put("\"");
        },
        .@"line-height" => switch (s.line_height) {
            .normal => try o.put("normal"),
            .factor => |f| try o.px(f * s.font_size),
            .px => |x| try o.px(x),
        },
        .@"text-align" => try o.kw(s.text_align),
        .@"text-transform" => try o.kw(s.text_transform),
        .@"white-space" => try o.kw(s.white_space),
        .@"letter-spacing" => if (s.letter_spacing == 0) try o.put("normal") else try o.px(s.letter_spacing),
        .@"word-spacing" => try o.px(s.word_spacing),
        .@"text-indent" => try o.length(s.text_indent, null),
        // The used size of the box the property speaks of.
        .width => if (b) |k| try o.px(@max(0, k.w - if (s.border_box) 0 else k.border[1] + k.border[3] + k.padding[1] + k.padding[3])) else try o.length(s.width, null),
        .height => if (b) |k| try o.px(@max(0, k.h - if (s.border_box) 0 else k.border[0] + k.border[2] + k.padding[0] + k.padding[2])) else try o.length(s.height, null),
        .@"min-width" => try o.length(s.min_width, null),
        .@"min-height" => try o.length(s.min_height, null),
        .@"max-width" => try o.length(s.max_width, null),
        .@"max-height" => try o.length(s.max_height, null),
        .margin => if (b) |k| try o.sides(k.margin),
        .padding => if (b) |k| try o.sides(k.padding),
        .@"border-style", .@"border-color" => |p| {
            var t: [4]Out = @splat(.{ .w = o.w });
            defer for (&t) |*x| x.b.deinit(o.w.a);
            for (&t, 0..) |*x, i| if (p == .@"border-style") try x.kw(s.border[i].style) else try x.color(s.borderColor(i));
            const same = struct {
                fn f(a: *const Out, c: *const Out) bool {
                    return std.mem.eql(u8, a.b.items, c.b.items);
                }
            }.f;
            const n: usize = if (!same(&t[1], &t[3])) 4 else if (!same(&t[0], &t[2])) 3 else if (!same(&t[0], &t[1])) 2 else 1;
            for (t[0..n], 0..) |*x, i| {
                if (i > 0) try o.put(" ");
                try o.put(x.b.items);
            }
        },
        .@"border-width" => try o.sides(.{ s.border[0].width, s.border[1].width, s.border[2].width, s.border[3].width }),
        .overflow => {
            try o.kw(s.overflow_x);
            if (s.overflow_x != s.overflow_y) {
                try o.put(" ");
                try o.kw(s.overflow_y);
            }
        },
        .@"overflow-x" => try o.kw(s.overflow_x),
        .@"overflow-y" => try o.kw(s.overflow_y),
        .@"z-index" => if (s.z_index) |z| try o.print("{d}", .{z}) else try o.put("auto"),
        .@"box-sizing" => try o.put(if (s.border_box) "border-box" else "content-box"),
        .@"flex-direction" => try o.kw(s.flex_direction),
        .@"flex-wrap" => try o.kw(s.flex_wrap),
        .@"flex-grow" => try o.num(s.flex_grow),
        .@"flex-shrink" => try o.num(s.flex_shrink),
        .@"flex-basis" => try o.length(s.flex_basis, null),
        .@"justify-content" => try o.kw(s.justify_content),
        .@"align-items" => try o.kw(s.align_items),
        .@"align-self" => try o.kw(s.align_self),
        .@"align-content" => try o.kw(s.align_content),
        .order => try o.print("{d}", .{s.order}),
        .@"row-gap" => try o.length(s.row_gap, null),
        .@"column-gap" => try o.length(s.column_gap, null),
        .transform => {
            const wide = if (b) |k| k.w else 0;
            const high = if (b) |k| k.h else 0;
            const m = if (s.transform) |t|
                (style.Transform{ .ops = t.ops, .origin = .{ .zero, .zero } }).matrix(0, 0, wide, high)
            else if (s.move) |t|
                [6]f32{ 1, 0, 0, 1, t[0].resolve(wide), t[1].resolve(high) }
            else
                return o.put("none");
            try o.put("matrix(");
            for (m, 0..) |x, i| {
                if (i > 0) try o.put(", ");
                try o.num(x);
            }
            try o.put(")");
        },
        .@"border-radius" => {
            const r = s.radius;
            const n: usize = if (!std.meta.eql(r[1], r[3])) 4 else if (!std.meta.eql(r[0], r[2])) 3 else if (!std.meta.eql(r[0], r[1])) 2 else 1;
            for (r[0..n], 0..) |x, i| {
                if (i > 0) try o.put(" ");
                try o.length(x, null);
            }
        },
        .@"border-top-left-radius" => try o.length(s.radius[0], null),
        .@"border-top-right-radius" => try o.length(s.radius[1], null),
        .@"border-bottom-right-radius" => try o.length(s.radius[2], null),
        .@"border-bottom-left-radius" => try o.length(s.radius[3], null),
        .@"object-fit" => try o.kw(s.object_fit),
        .@"outline-width" => try o.px(if (s.outline.style == .none) 0 else s.outline.width),
        .@"outline-style" => try o.kw(s.outline.style),
        .@"outline-color" => try o.color(s.outline.color orelse s.color),
        .@"outline-offset" => try o.px(s.outline.offset),
        .appearance => try o.kw(if (s.native) .auto else .none),
        .@"accent-color" => if (s.accent) |c| try o.color(c) else try o.kw(.auto),
        .@"vertical-align" => try o.kw(s.vertical_align),
        .@"list-style-type" => try o.kw(s.list_type),
        .@"border-collapse" => try o.put(if (s.collapse) "collapse" else "separate"),
        .@"text-decoration-line" => {
            const bits = [_]struct { u8, []const u8 }{ .{ props.decoration.underline, "underline" }, .{ props.decoration.overline, "overline" }, .{ props.decoration.line_through, "line-through" } };
            for (bits) |x| if (s.decoration & x[0] != 0) {
                if (o.b.items.len > 0) try o.put(" ");
                try o.put(x[1]);
            };
            if (o.b.items.len == 0) try o.put("none");
        },
    }
}

/// `getComputedStyle(el)`, of pseudo-elements only `::before` and `::after`: others come out empty.
fn getComputedStyle(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    try bind.need(rt, c, 1);
    const n = bind.cast(@import("world.zig").Wrap, c.args[0]);
    if (n == null or w.doc.get(n.?.id).kind != .element) return rt.throwType("parameter 1 is not of type 'Element'", .{});
    const p = try bind.optionalText(rt, c.arg(1));
    defer if (p) |x| x.deinit();
    const s = if (p) |x| x.s else "";
    if (!std.mem.startsWith(u8, s, ":")) return css_decl.readOnly(w, n.?.id, .computed);
    const name = std.mem.trimStart(u8, s, ":");
    if (s.len - name.len > 2) return css_decl.readOnly(w, n.?.id, .empty);
    return css_decl.readOnly(w, n.?.id, if (std.ascii.eqlIgnoreCase(name, "before")) .before else if (std.ascii.eqlIgnoreCase(name, "after")) .after else .empty);
}

/// "Replaceable": what a script assigns is a property of the window from then on.
fn replacePane(rt: *Runtime, c: *const Call) Error!Value {
    try rt.realm.global.put(rt, try bind.keyOf(rt, @tagName(@as(Pane, @enumFromInt(c.native().magic)))), c.arg(0), .all);
    return .undefined;
}

// ---- tables -------------------------------------------------------------------------------------------------------

fn metrics(comptime names: []const Metric) [names.len]bind.Attribute {
    var out: [names.len]bind.Attribute = undefined;
    for (names, 0..) |m, i| out[i] = .{ .name = @tagName(m), .get = metric, .set = if (m == .scrollTop or m == .scrollLeft) setScroll else null, .magic = @intFromEnum(m) };
    return out;
}

pub const attributes = metrics(&.{ .clientWidth, .clientHeight, .clientTop, .clientLeft, .scrollWidth, .scrollHeight, .scrollTop, .scrollLeft });
pub const html_attributes = metrics(&.{ .offsetWidth, .offsetHeight, .offsetTop, .offsetLeft }) ++ [_]bind.Attribute{.{ .name = "offsetParent", .get = offsetParent }};
pub const methods = [_]bind.Method{
    .{ .name = "getBoundingClientRect", .f = getRect, .magic = 0 },
    .{ .name = "getClientRects", .f = getRect, .magic = 1 },
    .{ .name = "scrollIntoView", .f = scrollIntoView },
    .{ .name = "scroll", .f = scroll, .magic = 2 },
    .{ .name = "scrollTo", .f = scroll, .magic = 2 },
    .{ .name = "scrollBy", .f = scroll, .magic = 3 },
};
pub const window_attributes = blk: {
    const all = std.enums.values(Pane);
    var out: [all.len]bind.Attribute = undefined;
    for (all, 0..) |p, i| out[i] = .{ .name = @tagName(p), .get = pane, .set = replacePane, .magic = i };
    const done = out;
    break :blk done;
};
pub const window_methods = [_]bind.Method{
    .{ .name = "scroll", .f = scroll, .magic = 0 },
    .{ .name = "scrollTo", .f = scroll, .magic = 0 },
    .{ .name = "scrollBy", .f = scroll, .magic = 1 },
    .{ .name = "getComputedStyle", .f = getComputedStyle, .len = 1 },
};

const edges = blk: {
    const all = std.enums.values(Edge);
    var out: [all.len]bind.Attribute = undefined;
    for (all, 0..) |e, i| out[i] = .{ .name = @tagName(e), .get = edge, .magic = i };
    const done = out;
    break :blk done;
};
const settable = blk: {
    var out = edges[0..4].*;
    for (&out) |*a| a.set = setEdge;
    const done = out;
    break :blk done;
};

pub const interfaces = [_]bind.Interface{
    .{ .id = .DOMRectReadOnly, .construct = newRect, .construct_magic = @intFromEnum(bind.Id.DOMRectReadOnly), .attributes = &edges, .methods = &.{.{ .name = "toJSON", .f = rectJson }} },
    .{ .id = .DOMRect, .parent = .DOMRectReadOnly, .construct = newRect, .construct_magic = @intFromEnum(bind.Id.DOMRect), .attributes = &settable },
};
