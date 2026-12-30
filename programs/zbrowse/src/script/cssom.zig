//! `CSSStyleSheet` of a `style` element (CSSOM §6): its rules one by one, as libraries that write
//! their CSS from scripts put them in. A rule is kept as it was written.

const std = @import("std");
const dom = @import("../html/dom.zig");
const bind = @import("bind.zig");
const element = @import("element.zig");
const exception = @import("exception.zig");
const js = bind.js;
const World = @import("world.zig").World;
const Value = js.Value;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;
const NodeId = dom.NodeId;

const space = " \t\n\x0c\r";

const Rule = struct { text: []const u8, object: ?*js.Object = null };

const Sheet = struct {
    world: *World,
    object: *js.Object = undefined,
    owner: dom.Ref,
    /// The element's own text that the rules were read from.
    from: []const u8,
    rules: std.ArrayList(Rule) = .empty,
    /// What the rules say together, once a script has changed them.
    joined: ?std.ArrayList(u8) = null,
    list: ?*js.Object = null,
    disabled: bool = false,
    /// Of a `link`: scripts read it and cannot change it.
    loaded: bool = false,
    /// From another origin: scripts may not read it either.
    foreign: bool = false,

    pub fn trace(s: *Sheet, h: *js.Heap) void {
        for (s.rules.items) |r| if (r.object) |o| h.visit(&o.cell);
        if (s.list) |o| h.visit(&o.cell);
        const id = s.world.doc.deref(s.owner);
        if (id != dom.none) s.world.keepTree(h, id);
    }

    pub fn deinit(s: *Sheet) void {
        const a = s.world.a;
        for (s.rules.items) |r| a.free(r.text);
        s.rules.deinit(a);
        if (s.joined) |*j| j.deinit(a);
        a.free(s.from);
    }

    fn join(s: *Sheet) Error!void {
        const a = s.world.a;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        for (s.rules.items) |r| {
            try s.world.rt.tick(1 + r.text.len / 8);
            try out.appendSlice(a, r.text);
            try out.append(a, '\n');
        }
        if (s.joined) |*j| j.deinit(a);
        s.joined = out;
    }

    fn changed(s: *Sheet) void {
        s.world.version += 1;
    }
};

/// The end of the rule that starts at `s[from]`: after its block, or its semicolon.
fn endOf(s: []const u8, from: usize) usize {
    var i = from;
    var depth: usize = 0;
    while (i < s.len) : (i += 1) switch (s[i]) {
        '\\' => i += 1,
        '"', '\'' => |q| {
            i += 1;
            while (i < s.len and s[i] != q and s[i] != '\n') : (i += 1) if (s[i] == '\\') {
                i += 1;
            };
        },
        '/' => if (i + 1 < s.len and s[i + 1] == '*') {
            i = (std.mem.indexOfPos(u8, s, i + 2, "*/") orelse return s.len) + 1;
        },
        '{', '(', '[' => depth += 1,
        '}', ')', ']' => {
            depth -|= 1;
            if (depth == 0 and s[i] == '}') return i + 1;
        },
        ';' => if (depth == 0) return i + 1,
        else => {},
    };
    return s.len;
}

/// Past white space, comments and the marks that HTML comments leave in a sheet.
fn begin(s: []const u8, from: usize) usize {
    var i = from;
    while (i < s.len) {
        if (std.mem.indexOfScalar(u8, space, s[i]) != null) i += 1 else if (std.mem.startsWith(u8, s[i..], "/*")) {
            i = (std.mem.indexOfPos(u8, s, i + 2, "*/") orelse return s.len) + 2;
        } else if (std.mem.startsWith(u8, s[i..], "<!--")) i += 4 else if (std.mem.startsWith(u8, s[i..], "-->")) i += 3 else break;
    }
    return i;
}

fn split(w: *World, s: []const u8, out: *std.ArrayList(Rule)) Error!void {
    try w.rt.tick(s.len / 4);
    var i = begin(s, 0);
    while (i < s.len) : (i = begin(s, i)) {
        const end = endOf(s, i);
        const own = try w.a.dupe(u8, std.mem.trim(u8, s[i..end], space));
        errdefer w.a.free(own);
        try out.append(w.a, .{ .text = own });
        i = end;
    }
}

/// The sheet of a `style` or `link` element in the page, the same object until its text changes.
fn sheetOf(w: *World, id: NodeId) Error!?*Sheet {
    const d = w.doc;
    const loaded = d.isHtml(id, .link);
    if (!loaded and !d.isHtml(id, .style) or !d.isConnected(id)) return null;
    var foreign = false;
    const from: ?[]const u8 = if (loaded) blk: {
        const v = w.view orelse return null;
        const p = try v.linked(id) orelse return null;
        foreign = w.reads_nothing or !p.base.sameOrigin(w.page_url);
        break :blk p.text;
    } else null;
    const x = try w.wrap(id);
    const own = if (from) |t| try w.a.dupe(u8, t) else try d.textContent(id, w.a);
    errdefer w.a.free(own);
    if (x.extra.get(.sheet)) |o| {
        const s = bind.cast(Sheet, .{ .object = o }).?;
        if (std.mem.eql(u8, s.from, own)) {
            w.a.free(own);
            return s;
        }
    }
    var rules: std.ArrayList(Rule) = .empty;
    errdefer {
        for (rules.items) |r| w.a.free(r.text);
        rules.deinit(w.a);
    }
    try split(w, own, &rules);
    const s = try bind.makeAs(Sheet, w, .CSSStyleSheet, .{ .world = w, .owner = d.ref(id), .from = own, .rules = rules, .loaded = loaded, .foreign = foreign });
    x.extra.set(.sheet, s.object);
    return s;
}

/// The CSS of a `style` element whose rules a script has changed; null when its text holds.
pub fn textOf(w: *World, id: NodeId, own: []const u8) ?[]const u8 {
    if (id >= w.wraps.items.len) return null;
    const x = w.wraps.items[id] orelse return null;
    const s = bind.cast(Sheet, .{ .object = x.extra.get(.sheet) orelse return null }).?;
    if (!std.mem.eql(u8, s.from, own)) return null;
    if (s.disabled) return "";
    return if (s.joined) |j| j.items else null;
}

fn sheet(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const s = try sheetOf(w, try element.this(rt, c)) orelse return .null;
    return .{ .object = s.object };
}

/// `document.styleSheets`: as of this moment.
fn styleSheets(rt: *Runtime, _: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const l = try bind.makeAs(List, w, .StyleSheetList, .{ .world = w, .of = null });
    try rt.heap.root(&l.object.cell);
    var id = w.doc.nextInTree(dom.Document.root, dom.Document.root);
    while (id != dom.none) : (id = w.doc.nextInTree(id, dom.Document.root)) {
        try rt.tick(1);
        try w.worked();
        if (try sheetOf(w, id)) |s| try l.sheets.append(w.a, s.object);
    }
    return .{ .object = l.object };
}

const List = struct {
    world: *World,
    object: *js.Object = undefined,
    /// The sheet whose rules these are.
    of: ?*Sheet,
    sheets: std.ArrayList(*js.Object) = .empty,

    pub const exotic: js.Exotic = .{ .get_own = getOwn, .set = set, .keys = keys };

    pub fn trace(l: *List, h: *js.Heap) void {
        if (l.of) |s| h.visit(&s.object.cell);
        for (l.sheets.items) |o| h.visit(&o.cell);
    }

    pub fn deinit(l: *List) void {
        l.sheets.deinit(l.world.a);
    }

    fn len(l: *const List) usize {
        return if (l.of) |s| s.rules.items.len else l.sheets.items.len;
    }

    fn at(l: *List, i: usize) Error!?Value {
        if (i >= l.len()) return null;
        const s = l.of orelse return .{ .object = l.sheets.items[i] };
        if (s.rules.items[i].object) |o| return .{ .object = o };
        const w = l.world;
        const own = try w.a.dupe(u8, s.rules.items[i].text);
        errdefer w.a.free(own);
        const r = try bind.makeAs(Shown, w, idOf(own), .{ .world = w, .text = own, .sheet = s.object });
        s.rules.items[i].object = r.object;
        return .{ .object = r.object };
    }

    fn cast(o: *js.Object) *List {
        return @ptrCast(@alignCast(o.data.host.ptr.?));
    }

    fn getOwn(_: *Runtime, o: *js.Object, k: js.Key) Error!?js.Prop {
        if (k != .index) return null;
        return .{ .value = try cast(o).at(k.index) orelse return null, .attr = .{ .enumerable = true, .configurable = true } };
    }

    fn set(_: *Runtime, _: *js.Object, k: js.Key, _: Value) Error!?bool {
        return if (k == .index) false else null;
    }

    fn keys(rt: *Runtime, o: *js.Object, out: *std.ArrayList(js.Key)) Error!void {
        const n = cast(o).len();
        try rt.tick(n);
        for (0..n) |i| try out.append(rt.gpa, .{ .index = @intCast(i) });
    }
};

fn length(rt: *Runtime, c: *const Call) Error!Value {
    return bind.number((try bind.self(List, rt, c)).len());
}

fn item(rt: *Runtime, c: *const Call) Error!Value {
    const l = try bind.self(List, rt, c);
    try bind.need(rt, c, 1);
    return try l.at(try rt.toUint32(c.args[0])) orelse .null;
}

/// A rule as scripts see it. It stays what it was when it is taken out of its sheet.
const Shown = struct {
    world: *World,
    object: *js.Object = undefined,
    text: []const u8,
    sheet: *js.Object,

    pub fn trace(r: *Shown, h: *js.Heap) void {
        h.visit(&r.sheet.cell);
    }

    pub fn deinit(r: *Shown) void {
        r.world.a.free(r.text);
    }
};

fn idOf(text: []const u8) bind.Id {
    return if (text[0] == '@') .CSSRule else .CSSStyleRule;
}

const Get = enum { cssText, type, parentStyleSheet, parentRule, selectorText };

fn ruleGet(rt: *Runtime, c: *const Call) Error!Value {
    const r = try bind.self(Shown, rt, c);
    const s = r.text;
    switch (@as(Get, @enumFromInt(c.native().magic))) {
        .cssText => return bind.string(rt, s),
        .parentStyleSheet => {
            const of = bind.cast(Sheet, .{ .object = r.sheet }).?;
            for (of.rules.items) |x| if (x.object == r.object) return .{ .object = r.sheet };
            return .null;
        },
        .parentRule => return .null,
        .selectorText => return bind.string(rt, std.mem.trim(u8, s[0 .. std.mem.indexOfScalar(u8, s, '{') orelse s.len], space)),
        .type => {
            if (s[0] != '@') return bind.number(1);
            const name = s[1 .. std.mem.indexOfNonePos(u8, s, 1, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ-") orelse s.len];
            for ([_]struct { []const u8, u8 }{ .{ "import", 3 }, .{ "media", 4 }, .{ "font-face", 5 }, .{ "page", 6 }, .{ "keyframes", 7 }, .{ "-webkit-keyframes", 7 }, .{ "namespace", 10 }, .{ "supports", 12 } }) |x|
                if (std.ascii.eqlIgnoreCase(x[0], name)) return bind.number(x[1]);
            return bind.number(0);
        },
    }
}

const Of = enum { cssRules, rules, ownerNode, href, type, media, title, disabled, parentStyleSheet, ownerRule };

fn sheetGet(rt: *Runtime, c: *const Call) Error!Value {
    const s = try bind.self(Sheet, rt, c);
    const w = s.world;
    const id = w.doc.deref(s.owner);
    // Another text in the element has made another sheet; this one belongs to nothing.
    const lives = id != dom.none and w.doc.isConnected(id) and (try w.wrap(id)).extra.get(.sheet) == s.object;
    switch (@as(Of, @enumFromInt(c.native().magic))) {
        .cssRules, .rules => {
            if (s.foreign) return exception.throw(w, .SecurityError, "The rules of a style sheet from another origin cannot be read", .{});
            if (s.list == null) s.list = (try bind.makeAs(List, w, .CSSRuleList, .{ .world = w, .of = s })).object;
            return .{ .object = s.list.? };
        },
        .ownerNode => return if (lives) w.value(id) else .null,
        .href => {
            if (!s.loaded or !lives) return .null;
            const p = try w.view.?.linked(id) orelse return .null;
            const t = try p.base.toString(w.a);
            defer w.a.free(t);
            return bind.string(rt, t);
        },
        .parentStyleSheet, .ownerRule => return .null,
        .type => return bind.name_(rt, "text/css"),
        .media => return bind.string(rt, if (lives) w.doc.attr(id, "media") orelse "" else ""),
        .title => return if (if (lives) w.doc.attr(id, "title") else null) |t| bind.string(rt, t) else .null,
        .disabled => return bind.boolean(s.disabled),
    }
}

fn mayChange(s: *Sheet) Error!void {
    if (s.loaded) return exception.throw(s.world, .NotSupportedError, "Only the sheets of style elements can be changed", .{});
}

fn setDisabled(rt: *Runtime, c: *const Call) Error!Value {
    const s = try bind.self(Sheet, rt, c);
    try mayChange(s);
    const on = rt.toBoolean(c.arg(0));
    if (on != s.disabled) s.changed();
    s.disabled = on;
    return .undefined;
}

fn insertRule(rt: *Runtime, c: *const Call) Error!Value {
    const s = try bind.self(Sheet, rt, c);
    try mayChange(s);
    const w = s.world;
    try bind.need(rt, c, 1);
    const t = try bind.text(rt, c.args[0]);
    defer t.deinit();
    const at = if (c.arg(1) == .undefined) 0 else try rt.toUint32(c.arg(1));
    const n = s.rules.items.len;
    if (at > n) return exception.throw(w, .IndexSizeError, "The index {d} is larger than the number of rules ({d})", .{ at, n });
    const from = begin(t.s, 0);
    const end = endOf(t.s, from);
    const own = std.mem.trim(u8, t.s[from..end], space);
    const whole = own.len > 0 and begin(t.s, end) == t.s.len and (own[own.len - 1] == '}' and own[0] != '{' or own[0] == '@' and own[own.len - 1] == ';');
    if (!whole) return exception.throw(w, .SyntaxError, "Failed to parse the rule '{s}'", .{t.s[0..@min(t.s.len, 100)]});
    const copy = try w.a.dupe(u8, own);
    {
        errdefer w.a.free(copy);
        try s.rules.insert(w.a, at, .{ .text = copy });
    }
    // Rules come one by one, thousands of them, and nearly always at the end.
    if (s.joined != null and at == n) {
        try s.joined.?.appendSlice(w.a, copy);
        try s.joined.?.append(w.a, '\n');
    } else try s.join();
    s.changed();
    return bind.number(at);
}

fn deleteRule(rt: *Runtime, c: *const Call) Error!Value {
    const s = try bind.self(Sheet, rt, c);
    try mayChange(s);
    try bind.need(rt, c, 1);
    const at = try rt.toUint32(c.args[0]);
    if (at >= s.rules.items.len) return exception.throw(s.world, .IndexSizeError, "There is no rule {d}", .{at});
    s.world.a.free(s.rules.orderedRemove(at).text);
    try s.join();
    s.changed();
    return .undefined;
}

fn gets(comptime E: type, comptime f: js.NativeFn, comptime all: []const E) []const bind.Attribute {
    comptime {
        var l: [all.len]bind.Attribute = undefined;
        for (all, 0..) |x, i| l[i] = .{ .name = @tagName(x), .get = f, .magic = @intFromEnum(x) };
        const done = l;
        return &done;
    }
}

pub const style_attributes = [_]bind.Attribute{.{ .name = "sheet", .get = sheet }};
pub const document_attributes = [_]bind.Attribute{.{ .name = "styleSheets", .get = styleSheets }};

const list_attributes = [_]bind.Attribute{.{ .name = "length", .get = length }};
const list_methods = [_]bind.Method{.{ .name = "item", .f = item, .len = 1 }};

pub const interfaces = [_]bind.Interface{
    .{
        .id = .CSSStyleSheet,
        .attributes = gets(Of, sheetGet, &.{ .cssRules, .rules, .ownerNode, .href, .type, .media, .title, .parentStyleSheet, .ownerRule }) ++ [_]bind.Attribute{.{ .name = "disabled", .get = sheetGet, .set = setDisabled, .magic = @intFromEnum(Of.disabled) }},
        .methods = &.{ .{ .name = "insertRule", .f = insertRule, .len = 1 }, .{ .name = "deleteRule", .f = deleteRule, .len = 1 } },
    },
    .{ .id = .CSSRuleList, .attributes = &list_attributes, .methods = &list_methods, .list = .iterable },
    .{ .id = .StyleSheetList, .attributes = &list_attributes, .methods = &list_methods, .list = .iterable },
    .{ .id = .CSSRule, .attributes = gets(Get, ruleGet, &.{ .cssText, .type, .parentStyleSheet, .parentRule }) },
    .{ .id = .CSSStyleRule, .parent = .CSSRule, .attributes = gets(Get, ruleGet, &.{.selectorText}) },
};
