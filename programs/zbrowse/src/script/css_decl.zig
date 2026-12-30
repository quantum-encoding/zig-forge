//! `element.style`: the declarations of a `style` attribute, by CSSOM §6. They are kept as they
//! were written; a shorthand is not taken apart, so `margin` does not answer for `margin-top`.

const std = @import("std");
const dom = @import("../html/dom.zig");
const props = @import("../css/props.zig");
const sheet = @import("../css/sheet.zig");
const bind = @import("bind.zig");
const element = @import("element.zig");
const exception = @import("exception.zig");
const geometry = @import("geometry.zig");
const js = bind.js;
const World = @import("world.zig").World;
const Value = js.Value;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;
const NodeId = dom.NodeId;

const space = " \t\n\x0c\r";

/// Real properties that are stored but that nothing here is drawn by.
const undrawn = std.StaticStringMap(void).initComptime(blk: {
    const names = .{
        "all",                       "animation",                 "animation-delay",        "animation-direction",
        "animation-duration",    "animation-fill-mode",       "animation-iteration-count", "animation-name",         "animation-play-state",
        "animation-timing-function", "backface-visibility",       "break-after",            "break-before",
        "break-inside",          "caret-color",               "column-count",              "column-width",           "columns",
        "contain",               "container",                 "container-name",            "container-type",         "content-visibility",
        "cursor",                "direction",                 "font-feature-settings",     "font-kerning",           "font-optical-sizing",
        "font-smooth",           "font-stretch",              "font-variation-settings",   "hyphens",                "image-rendering",
        "mix-blend-mode",        "object-position",           "offset-path",               "orphans",
        "overflow-anchor",       "overscroll-behavior",       "overscroll-behavior-x",     "overscroll-behavior-y",  "perspective",
        "perspective-origin",    "pointer-events",            "quotes",                    "resize",                 "rotate",
        "scale",                 "scroll-behavior",           "scroll-margin",             "scroll-margin-top",      "scroll-padding",
        "scroll-snap-align",     "scroll-snap-type",          "scrollbar-color",           "scrollbar-gutter",       "scrollbar-width",
        "tab-size",              "text-rendering",            "text-shadow",               "touch-action",           "transform-box",
        "transform-style",       "transition",                "transition-delay",          "transition-duration",    "transition-property",
        "transition-timing-function", "translate",            "unicode-bidi",              "user-select",            "view-transition-name",
        "widows",                "will-change",               "writing-mode",              "zoom",                   "-webkit-user-select",
        "-webkit-font-smoothing",    "-webkit-tap-highlight-color", "-webkit-overflow-scrolling", "-webkit-transition",
        "-webkit-animation",     "-webkit-text-size-adjust",
    };
    var kvs: [names.len]struct { []const u8 } = undefined;
    for (names, 0..) |n, i| kvs[i] = .{n};
    break :blk kvs;
});

fn exists(name: []const u8) bool {
    return props.isKnown(name) or undrawn.has(name);
}

const Item = struct { name: []const u8, value: []const u8, important: bool };

/// Views into `text`.
const Block = struct {
    items: std.ArrayList(Item) = .empty,

    /// Split at the semicolons outside quotes, brackets and comments.
    fn read(w: *World, text: []const u8) Error!Block {
        try w.rt.tick(text.len / 2);
        var b: Block = .{};
        errdefer b.items.deinit(w.a);
        var i: usize = 0;
        while (i < text.len) {
            const end = endOf(text, i, ';');
            defer i = end + 1;
            const part = text[i..end];
            const colon = endOf(part, 0, ':');
            if (colon == part.len) continue;
            const name = std.mem.trim(u8, part[0..colon], space);
            var value = std.mem.trim(u8, part[colon + 1 ..], space);
            var important = false;
            if (std.mem.lastIndexOfScalar(u8, value, '!')) |at| if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, value[at + 1 ..], space), "important")) {
                important = true;
                value = std.mem.trim(u8, value[0..at], space);
            };
            if (name.len == 0 or (value.len == 0 and !custom(name))) continue;
            if (!try valid(w, name, value)) continue;
            try w.rt.tick(1 + b.items.items.len / 4);
            // The last of a name wins, and stands where it was written.
            if (b.find(name)) |old| _ = b.items.orderedRemove(old);
            try b.items.append(w.a, .{ .name = name, .value = value, .important = important });
        }
        return b;
    }

    fn find(b: *const Block, name: []const u8) ?usize {
        for (b.items.items, 0..) |x, i| if (same(x.name, name)) return i;
        return null;
    }

    /// Owned by the caller.
    fn write(b: *const Block, w: *World) Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(w.a);
        for (b.items.items) |x| {
            if (out.items.len > 0) try out.append(w.a, ' ');
            const at = out.items.len;
            try out.appendSlice(w.a, x.name);
            if (!custom(x.name)) for (out.items[at..]) |*c| {
                c.* = std.ascii.toLower(c.*);
            };
            for ([_][]const u8{ ": ", x.value, if (x.important) " !important;" else ";" }) |s| try out.appendSlice(w.a, s);
        }
        return out.toOwnedSlice(w.a);
    }
};

fn custom(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "--");
}

fn same(a: []const u8, b: []const u8) bool {
    return if (custom(a)) std.mem.eql(u8, a, b) else std.ascii.eqlIgnoreCase(a, b);
}

/// Where `mark` next stands outside quotes, brackets and comments; the end when nowhere.
fn endOf(s: []const u8, from: usize, mark: u8) usize {
    var depth: usize = 0;
    var quote: u8 = 0;
    var i = from;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '\\') {
            i += 1;
        } else if (quote != 0) {
            if (c == quote or c == '\n') quote = 0;
        } else if (c == '/' and i + 1 < s.len and s[i + 1] == '*') {
            i = (std.mem.indexOfPos(u8, s, i + 2, "*/") orelse return s.len) + 1;
        } else switch (c) {
            '"', '\'' => quote = c,
            '(', '[', '{' => depth += 1,
            ')', ']', '}' => depth -|= 1,
            else => if (c == mark and depth == 0) return i,
        }
    }
    return s.len;
}

fn valid(w: *World, name: []const u8, value: []const u8) Error!bool {
    if (custom(name)) return true;
    var buf: [48]u8 = undefined;
    if (name.len > buf.len) return false;
    const lower = std.ascii.lowerString(&buf, name);
    if (!props.isKnown(lower)) return undrawn.has(lower);
    // A value with `var()` is known to fit only when it is used.
    if (std.ascii.findIgnoreCase(value, "var(") != null) return true;
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    const text = try std.mem.concat(arena.allocator(), u8, &.{ lower, ":", value });
    for (try sheet.parseInline(arena.allocator(), text, .{}, w.doc.quirks == .quirks)) |d| if (d.kind != .gap) return true;
    return false;
}

// ---- the `CSS` namespace ---------------------------------------------------------------------------------------

pub fn install(w: *World) Error!void {
    const rt = w.rt;
    const o = try js.Object.create(rt, rt.realm.get(.object_prototype), .ordinary);
    try rt.heap.root(&o.cell);
    try bind.putMethod(rt, o, .{ .name = "escape", .f = escape, .len = 1 });
    try bind.putMethod(rt, o, .{ .name = "supports", .f = supports, .len = 1 });
    try o.put(rt, rt.sym(.toStringTag), try bind.name_(rt, "CSS"), .config);
    try rt.realm.global.put(rt, try bind.keyOf(rt, "CSS"), .{ .object = o }, .hidden);
}

/// CSSOM, "serialize an identifier".
fn escape(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    try bind.need(rt, c, 1);
    const t = try bind.text(rt, c.args[0]);
    defer t.deinit();
    try rt.tick(t.s.len / 8);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(w.a);
    for (t.s, 0..) |b, i| switch (b) {
        0 => try out.appendSlice(w.a, "\u{fffd}"),
        1...0x1f, 0x7f => try out.print(w.a, "\\{x} ", .{b}),
        '0'...'9' => if (i == 0 or i == 1 and t.s[0] == '-') try out.print(w.a, "\\{x} ", .{b}) else try out.append(w.a, b),
        'a'...'z', 'A'...'Z', '_', 0x80...0xff => try out.append(w.a, b),
        else => {
            if (b != '-' or t.s.len == 1) try out.append(w.a, '\\');
            try out.append(w.a, b);
        },
    };
    return bind.string(rt, out.items);
}

fn supports(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    try bind.need(rt, c, 1);
    const first = try bind.text(rt, c.args[0]);
    defer first.deinit();
    try rt.tick(first.s.len / 8);
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    const a = arena.allocator();
    if (c.args.len == 1) {
        if (try sheet.supportsText(a, first.s)) return bind.boolean(true);
        return bind.boolean(try sheet.supportsText(a, try std.mem.concat(a, u8, &.{ "(", first.s, ")" })));
    }
    const second = try bind.text(rt, c.args[1]);
    defer second.deinit();
    try rt.tick(second.s.len / 8);
    // One value only: neither a second declaration nor a priority.
    const value = std.mem.trim(u8, second.s, space);
    if (value.len == 0 and !custom(first.s)) return bind.boolean(false);
    for (try @import("../css/tokenizer.zig").tokenize(a, value)) |k| if (k.kind == .semicolon or k.isDelim('!')) return bind.boolean(false);
    return bind.boolean(try valid(w, first.s, value));
}

// ---- the object ----------------------------------------------------------------------------------------------

const Decl = struct {
    world: *World,
    object: *js.Object = undefined,
    id: NodeId,
    kind: enum { attribute, computed, before, after, empty } = .attribute,

    pub const exotic: js.Exotic = @import("custom.zig").reactingExotic(.{ .get_own = getOwn, .set = set, .delete = delete, .keys = keys });

    pub fn trace(d: *Decl, h: *js.Heap) void {
        d.world.keepTree(h, d.id);
    }

    fn of(o: *js.Object) *Decl {
        return @ptrCast(@alignCast(o.data.host.ptr.?));
    }

    fn read(d: *const Decl) Error!Block {
        if (d.kind != .attribute) return .{};
        return Block.read(d.world, d.world.doc.attr(d.id, "style") orelse "");
    }

    /// Set, or with an empty value remove. A value that does not fit changes nothing.
    fn put(d: *Decl, name: []const u8, value_in: []const u8, important: bool) Error!void {
        const w = d.world;
        if (d.kind != .attribute) return exception.throw(w, .NoModificationAllowedError, "These styles are computed, and therefore read-only", .{});
        const value = std.mem.trim(u8, value_in, space);
        // A value cannot smuggle in a second declaration.
        if (endOf(value, 0, ';') != value.len or endOf(value, 0, '!') != value.len) return;
        var b = try d.read();
        defer b.items.deinit(w.a);
        const at = b.find(name);
        if (value.len == 0) {
            _ = b.items.orderedRemove(at orelse return);
        } else {
            if (!try valid(w, name, value)) return;
            const new: Item = .{ .name = name, .value = value, .important = important };
            if (at) |i| b.items.items[i] = new else try b.items.append(w.a, new);
        }
        const out = try b.write(w);
        defer w.a.free(out);
        try element.setAttr(w, d.id, .none, "style", out);
    }

    fn valueOf(d: *Decl, name: []const u8) Error!Value {
        if (d.kind == .computed or d.kind == .before or d.kind == .after) {
            const s = try geometry.computed(d.world, d.id, name, if (d.kind == .before) .before else if (d.kind == .after) .after else .itself);
            defer d.world.a.free(s);
            return bind.string(d.world.rt, s);
        }
        var b = try d.read();
        defer b.items.deinit(d.world.a);
        return bind.string(d.world.rt, if (b.find(name)) |i| b.items.items[i].value else "");
    }

    /// `backgroundColor`, `webkitTransform`, `cssFloat` and `background-color` to the property's
    /// name. Null for what is none.
    fn nameOf(rt: *Runtime, k: js.Key, buf: *[48]u8) Error!?[]const u8 {
        if (k != .string) return null;
        const t = try bind.text(rt, .{ .string = k.string });
        defer t.deinit();
        if (std.mem.eql(u8, t.s, "cssFloat")) return "float";
        var n: usize = 0;
        const vendor = std.mem.startsWith(u8, t.s, "webkit");
        const dashed = std.mem.indexOfScalar(u8, t.s, '-') != null;
        for (t.s, 0..) |c, i| {
            if (n + 2 > buf.len) return null;
            if ((i == 0 and vendor) or std.ascii.isUpper(c)) {
                if (dashed) return null;
                buf[n] = '-';
                n += 1;
            }
            buf[n] = std.ascii.toLower(c);
            n += 1;
        }
        const s = buf[0..n];
        return if (exists(s)) s else null;
    }

    fn getOwn(rt: *Runtime, o: *js.Object, k: js.Key) Error!?js.Prop {
        const d = of(o);
        if (k == .index) {
            var b = try d.read();
            defer b.items.deinit(rt.gpa);
            if (k.index >= b.items.items.len) return null;
            return .{ .value = try bind.string(rt, b.items.items[k.index].name), .attr = .{ .enumerable = true, .configurable = true } };
        }
        var buf: [48]u8 = undefined;
        const name = try nameOf(rt, k, &buf) orelse return null;
        return .{ .value = try d.valueOf(name), .attr = .all };
    }

    fn set(rt: *Runtime, o: *js.Object, k: js.Key, v: Value) Error!?bool {
        if (k == .index) return false;
        var buf: [48]u8 = undefined;
        const name = try nameOf(rt, k, &buf) orelse return null;
        const t = try bind.textOrEmpty(rt, v);
        defer t.deinit();
        try of(o).put(name, t.s, false);
        return true;
    }

    fn delete(rt: *Runtime, _: *js.Object, k: js.Key) Error!?bool {
        var buf: [48]u8 = undefined;
        return if (try nameOf(rt, k, &buf) != null) false else null;
    }

    fn keys(rt: *Runtime, o: *js.Object, out: *std.ArrayList(js.Key)) Error!void {
        var b = try of(o).read();
        defer b.items.deinit(rt.gpa);
        for (0..b.items.items.len) |i| try out.append(rt.gpa, .{ .index = @intCast(i) });
    }
};

pub fn style(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    const x = try w.wrap(id);
    if (x.extra.get(.style)) |o| return .{ .object = o };
    const d = try bind.makeAs(Decl, w, .CSSStyleDeclaration, .{ .world = w, .id = id });
    x.extra.set(.style, d.object);
    return .{ .object = d.object };
}

/// The live result of `getComputedStyle`.
pub fn readOnly(w: *World, id: NodeId, kind: enum { computed, before, after, empty }) Error!Value {
    return .{ .object = (try bind.makeAs(Decl, w, .CSSStyleDeclaration, .{ .world = w, .id = id, .kind = switch (kind) {
        inline else => |k| @field(@FieldType(Decl, "kind"), @tagName(k)),
    } })).object };
}

/// `el.style = '…'` is `el.style.cssText = '…'`.
pub fn setStyle(rt: *Runtime, c: *const Call) Error!Value {
    const id = try element.this(rt, c);
    const t = try bind.textOrEmpty(rt, c.arg(0));
    defer t.deinit();
    try setText(bind.ofRuntime(rt), id, t.s);
    return .undefined;
}

fn setText(w: *World, id: NodeId, text: []const u8) Error!void {
    var b = try Block.read(w, text);
    defer b.items.deinit(w.a);
    const out = try b.write(w);
    defer w.a.free(out);
    try element.setAttr(w, id, .none, "style", out);
}

const Op = enum { cssText, length, parentRule, item, getPropertyValue, getPropertyPriority, setProperty, removeProperty };

fn op(rt: *Runtime, c: *const Call) Error!Value {
    const d = try bind.self(Decl, rt, c);
    const w = d.world;
    const what: Op = @enumFromInt(c.native().magic);
    if (what == .parentRule) return .null;
    try bind.need(rt, c, switch (what) {
        .cssText, .length, .parentRule => 0,
        .setProperty => 2,
        else => 1,
    });
    if (what == .item or what == .length or what == .cssText) {
        const at = if (what == .item) try rt.toUint32(c.args[0]) else 0;
        var b = try d.read();
        defer b.items.deinit(w.a);
        if (what == .length) return bind.number(b.items.items.len);
        if (what == .item) return bind.string(rt, if (at < b.items.items.len) b.items.items[at].name else "");
        const s = try b.write(w);
        defer w.a.free(s);
        return bind.string(rt, s);
    }
    const name = try bind.text(rt, c.args[0]);
    defer name.deinit();
    switch (what) {
        .getPropertyValue => return d.valueOf(name.s),
        .getPropertyPriority => {
            var b = try d.read();
            defer b.items.deinit(w.a);
            const i = b.find(name.s) orelse return bind.string(rt, "");
            return bind.string(rt, if (b.items.items[i].important) "important" else "");
        },
        .removeProperty => {
            const old = try d.valueOf(name.s);
            try d.put(name.s, "", false);
            return old;
        },
        .setProperty => {
            const v = try bind.textOrEmpty(rt, c.args[1]);
            defer v.deinit();
            const p = try bind.textOrEmpty(rt, if (c.arg(2) == .undefined) .null else c.arg(2));
            defer p.deinit();
            const important = std.ascii.eqlIgnoreCase(p.s, "important");
            if (p.s.len > 0 and !important) return .undefined;
            // A custom property's name is the script's own, so it is checked before it is written.
            for (name.s) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_' and ch < 0x80) return .undefined;
            try d.put(name.s, v.s, important);
            return .undefined;
        },
        else => unreachable,
    }
}

fn setCssText(rt: *Runtime, c: *const Call) Error!Value {
    const d = try bind.self(Decl, rt, c);
    const t = try bind.textOrEmpty(rt, c.arg(0));
    defer t.deinit();
    if (d.kind != .attribute) return exception.throw(d.world, .NoModificationAllowedError, "These styles are computed, and therefore read-only", .{});
    try setText(d.world, d.id, t.s);
    return .undefined;
}

fn method(comptime o: Op, comptime len: u32) bind.Method {
    return .{ .name = @tagName(o), .f = op, .len = len, .magic = @intFromEnum(o) };
}

pub const interfaces = [_]bind.Interface{.{
    .id = .CSSStyleDeclaration,
    .attributes = &.{
        .{ .name = "cssText", .get = op, .set = setCssText, .magic = @intFromEnum(Op.cssText) },
        .{ .name = "length", .get = op, .magic = @intFromEnum(Op.length) },
        .{ .name = "parentRule", .get = op, .magic = @intFromEnum(Op.parentRule) },
    },
    .methods = &.{ method(.item, 1), method(.getPropertyValue, 1), method(.getPropertyPriority, 1), method(.setProperty, 2), method(.removeProperty, 1) },
    .list = .iterable,
}};
