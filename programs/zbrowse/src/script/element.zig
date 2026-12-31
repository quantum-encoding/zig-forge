//! `Element`: attributes and what stands on them, and reading and writing markup.

const std = @import("std");
const dom = @import("../html/dom.zig");
const bind = @import("bind.zig");
const forms = @import("forms.zig");
const exception = @import("exception.zig");
const handlers = @import("handlers.zig");
const markup = @import("markup.zig");
const node = @import("node.zig");
const shadow = @import("shadow.zig");
const observer = @import("observer.zig");
const custom = @import("custom.zig");
const attr_nodes = @import("attr.zig");
const world = @import("world.zig");
const js = bind.js;
const World = world.World;
const Wrap = world.Wrap;
const Value = js.Value;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;
const NodeId = dom.NodeId;
const none = dom.none;
const space = " \t\n\x0c\r";

pub fn this(rt: *Runtime, c: *const Call) Error!NodeId {
    const id = try node.this(rt, c);
    if (bind.ofRuntime(rt).doc.get(id).kind != .element) return rt.throwType("Illegal invocation", .{});
    return id;
}

// ---- attributes -------------------------------------------------------------------------------------------

/// A copy of `name` where it is the text of an attribute itself, which goes with the attribute.
fn keptName(w: *World, id: NodeId, name: []const u8) Error!?[]u8 {
    for (w.doc.get(id).attrs) |a| if (a.owned.name and a.name.ptr == name.ptr) return try w.a.dupe(u8, name);
    return null;
}

pub fn setAttr(w: *World, id: NodeId, ns: dom.AttrNs, name_in: []const u8, value: []const u8) Error!void {
    try w.rt.tick(1 + value.len / 8 + w.doc.get(id).attrs.len);
    const copy = try keptName(w, id, name_in);
    defer if (copy) |x| w.a.free(x);
    const name = copy orelse name_in;
    try observer.attribute(w, id, ns, name);
    // Writing what is there already gives nothing to draw.
    const same = for (w.doc.get(id).attrs) |a| {
        if (a.ns == ns and std.mem.eql(u8, a.name, name)) break std.mem.eql(u8, a.value, value);
    } else false;
    const told = ns == .none and custom.observes(w, id, name);
    if (same) {
        // A handler that a script has taken away since comes back.
        if (ns == .none and std.mem.startsWith(u8, name, "on")) try handlers.changed(w, id, name, value);
        return if (told) custom.tellAttribute(w, id, name, value, value);
    }
    if (ns == .none and std.mem.eql(u8, name, "style")) try w.motion.styled(w, value);
    const old: ?[]u8 = if (told) if (w.doc.attr(id, name)) |v| try w.a.dupe(u8, v) else null else null;
    defer if (old) |v| w.a.free(v);
    const kind = inputType(w, id, ns, name);
    const had = ns == .none and w.doc.attr(id, name) != null;
    const about = if (ns == .none) shadow.isAboutSlots(w, id, name) else .no;
    var slots = if (about == .slot) try shadow.before(w, id, none) else shadow.Before{};
    errdefer slots.deinit(w);
    if (about == .child) try shadow.childChanged(w, w.doc.get(id).parent, id);
    try node.grow(w, w.doc.setAttr(id, ns, name, value));
    w.version += 1;
    try shadow.after(w, &slots);
    if (about == .child) try shadow.childChanged(w, w.doc.get(id).parent, id);
    if (ns != .none) return;
    if (kind) |k| try forms.retyped(w, id, k);
    try forms.attributeChanged(w, id, name);
    try handlers.changed(w, id, name, value);
    if (std.mem.eql(u8, name, "open") and !had and w.doc.isHtml(id, .details)) try @import("html.zig").openChanged(w, id, true);
    if (std.mem.eql(u8, name, "async") and w.doc.isHtml(id, .script)) w.doc.get(id).script.in_order = true;
    if (std.mem.eql(u8, name, "src") or std.mem.eql(u8, name, "href")) try named(w, id);
    if (told) try custom.tellAttribute(w, id, name, old, value);
    if (movesControls(name)) try custom.noteForms(w);
}

/// Whether a control may have another form, or be on or off, once this attribute is another.
fn movesControls(name: []const u8) bool {
    for ([_][]const u8{ "disabled", "form", "id" }) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// What an input is, when the attribute says so.
fn inputType(w: *World, id: NodeId, ns: dom.AttrNs, name: []const u8) ?forms.InputType {
    if (ns != .none or !std.mem.eql(u8, name, "type") or !w.doc.isHtml(id, .input)) return null;
    return .of(w.doc, id);
}

/// A file was named: it has not come yet, whatever was there before.
fn named(w: *World, id: NodeId) Error!void {
    const d = w.doc;
    const n = d.get(id);
    if (n.kind != .element or n.ns != .html) return;
    switch (n.tag) {
        .img => {
            n.script.started = false;
            // Pictures load outside the page too, for scripts that want them ready.
            if (w.view) |v| if (!d.isConnected(id)) try v.keepLoose(id);
        },
        .link => n.script.started = false,
        .script => if (!n.script.started) try @import("loader.zig").prepare(w, id, null),
        else => {},
    }
}

pub fn setFlag(w: *World, id: NodeId, name: []const u8, on: bool) Error!void {
    try if (on) setAttr(w, id, .none, name, "") else removeAttr(w, id, .none, name);
}

pub fn removeAttr(w: *World, id: NodeId, ns: dom.AttrNs, name_in: []const u8) Error!void {
    try w.rt.tick(1 + w.doc.get(id).attrs.len);
    const copy = try keptName(w, id, name_in);
    defer if (copy) |x| w.a.free(x);
    const name = copy orelse name_in;
    for (w.doc.get(id).attrs) |a| if (a.ns == ns and std.mem.eql(u8, a.name, name)) {
        try observer.attribute(w, id, ns, name);
        try attr_nodes.leaving(w, id, ns, name);
        break;
    };
    const old: ?[]u8 = if (ns == .none and custom.observes(w, id, name)) if (w.doc.attr(id, name)) |v| try w.a.dupe(u8, v) else null else null;
    defer if (old) |v| w.a.free(v);
    const kind = inputType(w, id, ns, name);
    const about = if (ns == .none) shadow.isAboutSlots(w, id, name) else .no;
    var slots = if (about == .slot) try shadow.before(w, id, none) else shadow.Before{};
    errdefer slots.deinit(w);
    if (about == .child) try shadow.childChanged(w, w.doc.get(id).parent, id);
    if (!try node.grow(w, w.doc.removeAttr(id, ns, name))) return slots.deinit(w);
    w.version += 1;
    try shadow.after(w, &slots);
    if (about == .child) try shadow.childChanged(w, w.doc.get(id).parent, id);
    if (kind) |k| try forms.retyped(w, id, k);
    if (ns == .none) try forms.attributeChanged(w, id, name);
    if (ns == .none) try handlers.changed(w, id, name, null);
    if (ns == .none and std.mem.eql(u8, name, "open") and w.doc.isHtml(id, .details)) try @import("html.zig").openChanged(w, id, false);
    if (old) |v| try custom.tellAttribute(w, id, name, v, null);
    if (ns == .none and movesControls(name)) try custom.noteForms(w);
}

pub fn checkName(w: *World, name: []const u8) Error!void {
    if (name.len > 0 and std.mem.indexOfAny(u8, name, space ++ "\x00/=>") == null) return;
    return exception.throw(w, .InvalidCharacterError, "'{s}' is not a valid attribute name", .{name[0..@min(name.len, 100)]});
}

/// A name as `getAttribute` takes it: with its prefix, and in lower case on HTML elements.
const Name = struct {
    text: bind.Text,
    lower: ?[]u8 = null,

    fn of(w: *World, id: NodeId, v: Value) Error!Name {
        const t = try bind.text(w.rt, v);
        errdefer t.deinit();
        if (w.doc.get(id).ns == .html) for (t.s) |c| if (std.ascii.isUpper(c)) return .{ .text = t, .lower = try std.ascii.allocLowerString(w.a, t.s) };
        return .{ .text = t };
    }
    fn deinit(n: Name) void {
        if (n.lower) |l| n.text.a.free(l);
        n.text.deinit();
    }
    fn s(n: *const Name) []const u8 {
        return n.lower orelse n.text.s;
    }
};

fn find(w: *World, id: NodeId, qualified: []const u8) ?*dom.Attr {
    for (w.doc.get(id).attrs) |*a| if (w.doc.isCalled(a, qualified)) return a;
    return null;
}

pub fn findNs(w: *World, id: NodeId, uri: []const u8, name: []const u8) ?*dom.Attr {
    for (w.doc.get(id).attrs) |*a| if (std.mem.eql(u8, a.name, name) and std.mem.eql(u8, w.doc.attrUri(a.ns), uri)) return a;
    return null;
}

const ByName = enum { getAttribute, hasAttribute, removeAttribute, setAttribute, toggleAttribute };

fn byName(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try this(rt, c);
    const what: ByName = @enumFromInt(c.native().magic);
    try bind.need(rt, c, if (what == .setAttribute) 2 else 1);
    const n = try Name.of(w, id, c.args[0]);
    defer n.deinit();
    switch (what) {
        .getAttribute => return if (find(w, id, n.s())) |a| bind.string(rt, a.value) else .null,
        .hasAttribute => return bind.boolean(find(w, id, n.s()) != null),
        .removeAttribute => {
            if (find(w, id, n.s())) |a| try removeAttr(w, id, a.ns, a.name);
            return .undefined;
        },
        .setAttribute => {
            try checkName(w, n.s());
            const v = try bind.text(rt, c.args[1]);
            defer v.deinit();
            // Text becoming a string may have run a script, so the attribute is looked up now.
            if (find(w, id, n.s())) |a| try setAttr(w, id, a.ns, a.name, v.s) else try setAttr(w, id, .none, n.s(), v.s);
            return .undefined;
        },
        .toggleAttribute => {
            try checkName(w, n.s());
            const there = find(w, id, n.s());
            const want = if (c.arg(1) == .undefined) there == null else rt.toBoolean(c.args[1]);
            if (want and there == null) try setAttr(w, id, .none, n.s(), "");
            if (!want) if (there) |a| try removeAttr(w, id, a.ns, a.name);
            return bind.boolean(want);
        },
    }
}

const ByNs = enum { getAttributeNS, hasAttributeNS, removeAttributeNS, setAttributeNS };

/// Attributes in the namespaces that HTML's parser knows keep the prefix it gives them.
fn byNs(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try this(rt, c);
    const what: ByNs = @enumFromInt(c.native().magic);
    try bind.need(rt, c, if (what == .setAttributeNS) 3 else 2);
    const uri: bind.Text = try bind.optionalText(rt, c.args[0]) orelse .{ .s = "", .a = w.a };
    defer uri.deinit();
    const name = try bind.text(rt, c.args[1]);
    defer name.deinit();
    if (what == .setAttributeNS) {
        const n = try spaced(w, uri.s, name.s);
        const v = try bind.text(rt, c.args[2]);
        defer v.deinit();
        try setAttr(w, id, if (findNs(w, id, uri.s, n.local)) |a| a.ns else n.ns, n.local, v.s);
        return .undefined;
    }
    const a = findNs(w, id, uri.s, name.s);
    switch (what) {
        .getAttributeNS => return if (a) |x| bind.string(rt, x.value) else .null,
        .hasAttributeNS => return bind.boolean(a != null),
        .removeAttributeNS => if (a) |x| try removeAttr(w, id, x.ns, x.name),
        .setAttributeNS => unreachable,
    }
    return .undefined;
}

/// The namespace and the local name that an attribute called so has. `local` is a part of `name`.
pub fn spaced(w: *World, uri: []const u8, name: []const u8) Error!struct { ns: dom.AttrNs, local: []const u8 } {
    try checkName(w, name);
    const colon = std.mem.indexOfScalar(u8, name, ':');
    const prefix = if (colon) |i| name[0..i] else "";
    const local = if (colon) |i| name[i + 1 ..] else name;
    if (colon != null and (prefix.len == 0 or local.len == 0)) return exception.throw(w, .InvalidCharacterError, "'{s}' is not a valid attribute name", .{name[0..@min(name.len, 100)]});
    try checkSpace(w, uri, prefix, name);
    const ns: dom.AttrNs = for ([_]dom.AttrNs{ .none, .xlink, .xml, .xmlns }) |x| {
        if (std.mem.eql(u8, uri, w.doc.attrUri(x)) and std.mem.eql(u8, prefix, w.doc.attrPrefix(x, local))) break x;
    } else try node.grow(w, w.doc.space(uri, prefix)) orelse return exception.throw(w, .NotSupportedError, "The page uses too many namespaces", .{});
    return .{ .ns = ns, .local = local };
}

/// "Validate and extract": a prefix that does not go with the namespace.
fn checkSpace(w: *World, uri: []const u8, prefix: []const u8, name: []const u8) Error!void {
    const eql = std.mem.eql;
    if (prefix.len > 0 and uri.len == 0 or eql(u8, prefix, "xml") and !eql(u8, uri, w.doc.attrUri(.xml)) or
        (eql(u8, prefix, "xmlns") or eql(u8, name, "xmlns")) != eql(u8, uri, w.doc.attrUri(.xmlns)))
        return exception.throw(w, .NamespaceError, "The prefix and the namespace do not go together", .{});
}

fn attrName(rt: *Runtime, a: *const dom.Attr) Error!Value {
    const p = bind.ofRuntime(rt).doc.attrPrefix(a.ns, a.name);
    if (p.len == 0) return bind.name_(rt, a.name);
    const s = try std.mem.concat(rt.gpa, u8, &.{ p, ":", a.name });
    defer rt.gpa.free(s);
    return bind.name_(rt, s);
}

fn getAttributeNames(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try this(rt, c);
    const out = try rt.newArray(&.{});
    for (0..w.doc.get(id).attrs.len) |i| try out.put(rt, .{ .index = @intCast(i) }, try attrName(rt, &w.doc.get(id).attrs[i]), .all);
    return .{ .object = out };
}

fn hasAttributes(rt: *Runtime, c: *const Call) Error!Value {
    return bind.boolean(bind.ofRuntime(rt).doc.get(try this(rt, c)).attrs.len > 0);
}

// ---- names and reflection ------------------------------------------------------------------------------------

const Names = enum { tagName, localName, namespaceURI, prefix };

fn names(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try this(rt, c);
    const n = w.doc.get(id);
    return switch (@as(Names, @enumFromInt(c.native().magic))) {
        .tagName => node.nameOf(w, id),
        .localName => bind.name_(rt, n.data),
        .namespaceURI => if (n.ns != .other) bind.name_(rt, uriOf(n.ns)) else if (n.extra.len > 0) bind.name_(rt, n.extra) else .null,
        .prefix => if (n.extra2.len > 0) bind.name_(rt, n.extra2) else .null,
    };
}

pub fn spaceOf(n: *const dom.Node) []const u8 {
    return if (n.ns == .other) n.extra else uriOf(n.ns);
}

pub fn uriOf(ns: dom.Ns) []const u8 {
    return switch (ns) {
        .html => "http://www.w3.org/1999/xhtml",
        .svg => "http://www.w3.org/2000/svg",
        .math => "http://www.w3.org/1998/Math/MathML",
        .other => "",
    };
}

/// Properties that are nothing but an attribute's text.
const reflected = [_]struct { []const u8, []const u8 }{ .{ "id", "id" }, .{ "className", "class" }, .{ "slot", "slot" } };

fn reflect(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try this(rt, c);
    return bind.string(rt, w.doc.attr(id, reflected[c.native().magic][1]) orelse "");
}

fn setReflect(rt: *Runtime, c: *const Call) Error!Value {
    const id = try this(rt, c);
    const t = try bind.text(rt, c.arg(0));
    defer t.deinit();
    try setAttr(bind.ofRuntime(rt), id, .none, reflected[c.native().magic][1], t.s);
    return .undefined;
}

// ---- classList -------------------------------------------------------------------------------------------------

/// The words of an attribute, as a set.
const Tokens = struct {
    world: *World,
    object: *js.Object = undefined,
    id: NodeId,
    attr: []const u8,

    pub const exotic: js.Exotic = .{ .get_own = getOwn, .set = refuse, .keys = keys };

    pub fn trace(t: *Tokens, h: *js.Heap) void {
        t.world.keepTree(h, t.id);
    }

    const Set = struct {
        list: std.ArrayList([]const u8) = .empty,

        fn has(s: *const Set, x: []const u8) bool {
            for (s.list.items) |y| if (std.mem.eql(u8, x, y)) return true;
            return false;
        }
    };

    /// Views into the attribute, good until it changes.
    fn read(t: *Tokens) Error!Set {
        const w = t.world;
        var s: Set = .{};
        errdefer s.list.deinit(w.a);
        var it = std.mem.tokenizeAny(u8, w.doc.attr(t.id, t.attr) orelse "", space);
        while (it.next()) |x| {
            try w.rt.tick(1 + s.list.items.len / 4);
            if (!s.has(x)) try s.list.append(w.a, x);
        }
        return s;
    }

    fn write(t: *Tokens, s: *const Set) Error!void {
        const w = t.world;
        if (s.list.items.len == 0 and w.doc.attr(t.id, t.attr) == null) return;
        const out = try std.mem.join(w.a, " ", s.list.items);
        defer w.a.free(out);
        try setAttr(w, t.id, .none, t.attr, out);
    }

    fn getOwn(rt: *Runtime, o: *js.Object, k: js.Key) Error!?js.Prop {
        if (k != .index) return null;
        const t: *Tokens = @ptrCast(@alignCast(o.data.host.ptr.?));
        var s = try t.read();
        defer s.list.deinit(rt.gpa);
        if (k.index >= s.list.items.len) return null;
        return .{ .value = try bind.string(rt, s.list.items[k.index]), .attr = .{ .enumerable = true, .configurable = true } };
    }
    fn refuse(_: *Runtime, _: *js.Object, k: js.Key, _: Value) Error!?bool {
        return if (k == .index) false else null;
    }
    fn keys(rt: *Runtime, o: *js.Object, out: *std.ArrayList(js.Key)) Error!void {
        const t: *Tokens = @ptrCast(@alignCast(o.data.host.ptr.?));
        var s = try t.read();
        defer s.list.deinit(rt.gpa);
        for (0..s.list.items.len) |i| try out.append(rt.gpa, .{ .index = @intCast(i) });
    }
};

fn classList(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try this(rt, c);
    const x = try w.wrap(id);
    if (x.extra.get(.class_list)) |o| return .{ .object = o };
    const t = try bind.makeAs(Tokens, w, .DOMTokenList, .{ .world = w, .id = id, .attr = "class" });
    x.extra.set(.class_list, t.object);
    return .{ .object = t.object };
}

/// Attributes that are lists of words besides `class`.
const word_lists = [_]struct { []const u8, []const u8 }{ .{ "relList", "rel" }, .{ "htmlFor", "for" }, .{ "sandbox", "sandbox" }, .{ "sizes", "sizes" }, .{ "part", "part" } };

pub fn wordList(comptime name: []const u8) bind.Attribute {
    const i = for (word_lists, 0..) |x, i| {
        if (std.mem.eql(u8, x[0], name)) break i;
    } else unreachable;
    return .{ .name = name, .get = getWords, .set = setWords, .magic = i };
}

fn getWords(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try this(rt, c);
    const x = try w.wrap(id);
    const attr = word_lists[c.native().magic][1];
    const slot: @import("world.zig").Wrap.Extra = if (std.mem.eql(u8, attr, "sizes")) .bodies else if (std.mem.eql(u8, attr, "part")) .part else .rel_list;
    if (x.extra.get(slot)) |o| return .{ .object = o };
    const t = try bind.makeAs(Tokens, w, .DOMTokenList, .{ .world = w, .id = id, .attr = attr });
    x.extra.set(slot, t.object);
    return .{ .object = t.object };
}

fn setWords(rt: *Runtime, c: *const Call) Error!Value {
    const id = try this(rt, c);
    const t = try bind.text(rt, c.arg(0));
    defer t.deinit();
    try setAttr(bind.ofRuntime(rt), id, .none, word_lists[c.native().magic][1], t.s);
    return .undefined;
}

/// Which words mean something here.
fn supports(rt: *Runtime, c: *const Call) Error!Value {
    const t = try bind.self(Tokens, rt, c);
    try bind.need(rt, c, 1);
    const x = try bind.text(rt, c.args[0]);
    defer x.deinit();
    if (!std.mem.eql(u8, t.attr, "rel")) return rt.throwType("The attribute has no list of supported tokens", .{});
    for (if (t.world.doc.isHtml(t.id, .link)) &[_][]const u8{ "stylesheet", "modulepreload" } else &[_][]const u8{ "noopener", "noreferrer" }) |k|
        if (std.ascii.eqlIgnoreCase(k, x.s)) return bind.boolean(true);
    return bind.boolean(false);
}

/// `el.classList = 'a b'` writes the attribute.
fn setClassList(rt: *Runtime, c: *const Call) Error!Value {
    const id = try this(rt, c);
    const t = try bind.text(rt, c.arg(0));
    defer t.deinit();
    try setAttr(bind.ofRuntime(rt), id, .none, "class", t.s);
    return .undefined;
}

const TokenOp = enum { length, value, item, contains, add, remove, toggle, replace, toString };

fn tokenOp(rt: *Runtime, c: *const Call) Error!Value {
    const t = try bind.self(Tokens, rt, c);
    const w = t.world;
    const what: TokenOp = @enumFromInt(c.native().magic);
    switch (what) {
        .value, .toString => return bind.string(rt, w.doc.attr(t.id, t.attr) orelse ""),
        .item, .contains, .toggle => try bind.need(rt, c, 1),
        .replace => try bind.need(rt, c, 2),
        .length, .add, .remove => {},
    }
    if (what == .length or what == .item) {
        const at = if (what == .item) try rt.toUint32(c.args[0]) else 0;
        var s = try t.read();
        defer s.list.deinit(w.a);
        if (what == .length) return bind.number(s.list.items.len);
        return if (at < s.list.items.len) bind.string(rt, s.list.items[at]) else .null;
    }
    var words: std.ArrayList(bind.Text) = .empty;
    defer {
        for (words.items) |x| x.deinit();
        words.deinit(w.a);
    }
    const count: usize = switch (what) {
        .contains, .toggle => 1,
        .replace => 2,
        else => c.args.len,
    };
    try words.ensureTotalCapacity(w.a, count);
    // zig-lens-ignore: ASSUME-CAPACITY reserved above in this function
    for (c.args[0..count]) |v| words.appendAssumeCapacity(try bind.text(rt, v));
    if (what == .replace) for (words.items) |x| if (x.s.len == 0) return exception.throw(w, .SyntaxError, "The token must not be empty", .{});
    if (what != .contains) for (words.items) |x| {
        if (x.s.len == 0) return exception.throw(w, .SyntaxError, "The token must not be empty", .{});
        if (std.mem.indexOfAny(u8, x.s, space) != null) return exception.throw(w, .InvalidCharacterError, "The token must not contain whitespace", .{});
    };
    var s = try t.read();
    defer s.list.deinit(w.a);
    try rt.tick(words.items.len * (s.list.items.len / 8 + 1));
    const first = if (words.items.len > 0) words.items[0].s else "";
    switch (what) {
        .contains => return bind.boolean(s.has(first)),
        .add => for (words.items) |x| if (!s.has(x.s)) try s.list.append(w.a, x.s),
        .remove => for (words.items) |x| drop(&s, x.s),
        .toggle => {
            const there = s.has(first);
            const force = if (c.args.len > 1 and c.args[1] != .undefined) rt.toBoolean(c.args[1]) else !there;
            if (force == there) return bind.boolean(there);
            if (force) try s.list.append(w.a, first) else drop(&s, first);
            try t.write(&s);
            return bind.boolean(force);
        },
        .replace => {
            if (!s.has(first)) return bind.boolean(false);
            const new = words.items[1].s;
            var n: usize = 0;
            var put = false;
            for (s.list.items) |x| {
                const hit = std.mem.eql(u8, x, first) or std.mem.eql(u8, x, new);
                if (hit and put) continue;
                s.list.items[n] = if (hit) new else x;
                put = put or hit;
                n += 1;
            }
            s.list.shrinkRetainingCapacity(n);
            try t.write(&s);
            return bind.boolean(true);
        },
        else => unreachable,
    }
    try t.write(&s);
    return .undefined;
}

fn drop(s: *Tokens.Set, x: []const u8) void {
    for (s.list.items, 0..) |y, i| if (std.mem.eql(u8, x, y)) {
        _ = s.list.orderedRemove(i);
        return;
    };
}

fn setTokens(rt: *Runtime, c: *const Call) Error!Value {
    const t = try bind.self(Tokens, rt, c);
    const x = try bind.text(rt, c.arg(0));
    defer x.deinit();
    try setAttr(t.world, t.id, .none, t.attr, x.s);
    return .undefined;
}

// ---- dataset ----------------------------------------------------------------------------------------------------

const Dataset = struct {
    world: *World,
    object: *js.Object = undefined,
    id: NodeId,

    pub const exotic: js.Exotic = custom.reactingExotic(.{ .get_own = getOwn, .set = set, .delete = delete, .keys = keys });

    pub fn trace(t: *Dataset, h: *js.Heap) void {
        t.world.keepTree(h, t.id);
    }
    fn of(o: *js.Object) *Dataset {
        return @ptrCast(@alignCast(o.data.host.ptr.?));
    }

    /// `fooBar` → `data-foo-bar`. Null for a name no attribute can have.
    fn attrOf(rt: *Runtime, k: js.Key) Error!?[]u8 {
        if (k == .symbol) return null;
        const t = try bind.text(rt, .{ .string = try rt.keyToString(k) });
        defer t.deinit();
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(rt.gpa);
        try out.appendSlice(rt.gpa, "data-");
        for (t.s, 0..) |c, i| {
            if (c == '-' and i + 1 < t.s.len and std.ascii.isLower(t.s[i + 1])) {
                out.deinit(rt.gpa);
                return null;
            }
            if (std.ascii.isUpper(c)) try out.append(rt.gpa, '-');
            try out.append(rt.gpa, std.ascii.toLower(c));
        }
        return try out.toOwnedSlice(rt.gpa);
    }

    fn getOwn(rt: *Runtime, o: *js.Object, k: js.Key) Error!?js.Prop {
        const name = try attrOf(rt, k) orelse return null;
        defer rt.gpa.free(name);
        const d = of(o);
        const v = d.world.doc.attr(d.id, name) orelse return null;
        return .{ .value = try bind.string(rt, v), .attr = .all };
    }
    fn set(rt: *Runtime, o: *js.Object, k: js.Key, v: Value) Error!?bool {
        if (k == .symbol) return null;
        const d = of(o);
        const name = try attrOf(rt, k) orelse return exception.throw(d.world, .SyntaxError, "The name has a hyphen before a lower-case letter", .{});
        defer rt.gpa.free(name);
        const t = try bind.text(rt, v);
        defer t.deinit();
        try checkName(d.world, name);
        try setAttr(d.world, d.id, .none, name, t.s);
        return true;
    }
    fn delete(rt: *Runtime, o: *js.Object, k: js.Key) Error!?bool {
        const name = try attrOf(rt, k) orelse return null;
        defer rt.gpa.free(name);
        const d = of(o);
        if (d.world.doc.attr(d.id, name) == null) return null;
        try removeAttr(d.world, d.id, .none, name);
        return true;
    }
    fn keys(rt: *Runtime, o: *js.Object, out: *std.ArrayList(js.Key)) Error!void {
        const d = of(o);
        for (0..d.world.doc.get(d.id).attrs.len) |i| {
            const a = d.world.doc.get(d.id).attrs[i];
            if (a.ns != .none or !std.mem.startsWith(u8, a.name, "data-")) continue;
            var name: std.ArrayList(u8) = .empty;
            defer name.deinit(rt.gpa);
            var up = false;
            for (a.name[5..], 5..) |c, at| {
                if (c == '-' and at + 1 < a.name.len and std.ascii.isLower(a.name[at + 1])) {
                    up = true;
                    continue;
                }
                try name.append(rt.gpa, if (up) std.ascii.toUpper(c) else c);
                up = false;
            }
            try out.append(rt.gpa, try rt.toKeyString(try js.string.fromUtf8(rt, name.items)));
        }
    }
};

pub fn dataset(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try this(rt, c);
    const x = try w.wrap(id);
    if (x.extra.get(.dataset)) |o| return .{ .object = o };
    const t = try bind.makeAs(Dataset, w, .DOMStringMap, .{ .world = w, .id = id });
    x.extra.set(.dataset, t.object);
    return .{ .object = t.object };
}

// ---- markup --------------------------------------------------------------------------------------------------------

fn html(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const s = try markup.write(w, try this(rt, c), c.native().magic == 1);
    defer w.a.free(s);
    return bind.string(rt, s);
}

fn setHtml(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try this(rt, c);
    const t = try bind.textOrEmpty(rt, c.arg(0));
    defer t.deinit();
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    if (c.native().magic == 0) {
        const n = w.doc.get(id);
        const into = if (n.content != none) n.content else id;
        const f = if (t.s.len > 0) try markup.read(w, t.s, id, .{ .to = into }) else none;
        try node.replaceAll(w, into, f);
        return .undefined;
    }
    const parent = w.doc.get(id).parent;
    if (parent == none) return .undefined;
    if (w.doc.get(parent).kind == .document) return exception.throw(w, .NoModificationAllowedError, "The document's element cannot be replaced this way", .{});
    const f = try markup.read(w, t.s, if (w.doc.get(parent).kind == .fragment) none else parent, .{ .to = parent });
    try node.replace(w, parent, id, f);
    return .undefined;
}

const Place = enum { beforebegin, afterbegin, beforeend, afterend };

/// `insertAdjacentHTML`, `…Element` and `…Text`.
fn insertAdjacent(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try this(rt, c);
    try bind.need(rt, c, 2);
    const where = try bind.text(rt, c.args[0]);
    defer where.deinit();
    var buf: [12]u8 = undefined;
    const at = (if (where.s.len > buf.len) null else std.meta.stringToEnum(Place, std.ascii.lowerString(&buf, where.s))) orelse
        return exception.throw(w, .SyntaxError, "The value provided is not one of 'beforebegin', 'afterbegin', 'beforeend', or 'afterend'", .{});
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    const outside = at == .beforebegin or at == .afterend;
    const what = c.native().magic;
    const words_: ?bind.Text = if (what == 1) null else try bind.text(rt, c.args[1]);
    defer if (words_) |t| t.deinit();
    // The conversions above may have run a script, so the tree is looked at only now.
    const parent = if (outside) w.doc.get(id).parent else id;
    if (parent == none or (what == 0 and w.doc.get(parent).kind == .document)) {
        if (what == 0) return exception.throw(w, .NoModificationAllowedError, "The element has no parent element", .{});
        return .null;
    }
    const new = switch (what) {
        0 => try markup.read(w, words_.?.s, if (w.doc.get(parent).kind == .element) parent else none, .{ .to = parent }),
        1 => blk: {
            const x = try node.argument(rt, c.args[1]);
            if (w.doc.get(x).kind != .element) return rt.throwType("parameter 2 is not of type 'Element'", .{});
            break :blk x;
        },
        else => try w.pin(try node.grow(w, w.doc.createData(.text, words_.?.s))),
    };
    const n = w.doc.get(id);
    try node.insert(w, parent, new, switch (at) {
        .beforebegin => id,
        .afterbegin => n.first,
        .beforeend => none,
        .afterend => n.next,
    });
    return if (what == 1) c.args[1] else .undefined;
}

// ---- the document's part ------------------------------------------------------------------------------------------------

const Create = enum { createCDATASection, createProcessingInstruction, createElement, createElementNS, createTextNode, createComment, createDocumentFragment, importNode, adoptNode, getElementById, getElementsByName };

fn create(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const doc = try node.this(rt, c);
    if (w.doc.get(doc).kind != .document) return rt.throwType("Illegal invocation", .{});
    const v = try createIn(rt, c, w, doc);
    switch (@as(Create, @enumFromInt(c.native().magic))) {
        .getElementById, .getElementsByName => {},
        else => if (w.more_documents) if (bind.cast(@import("world.zig").Wrap, v)) |x| if (w.doc.get(x.id).parent == none) {
            w.doc.get(x.id).owner = doc;
        },
    }
    return v;
}

fn createIn(rt: *Runtime, c: *const Call, w: *World, doc: NodeId) Error!Value {
    const what: Create = @enumFromInt(c.native().magic);
    try bind.need(rt, c, switch (what) {
        .createDocumentFragment => 0,
        .createElementNS, .createProcessingInstruction => 2,
        else => 1,
    });
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    switch (what) {
        .createDocumentFragment => return w.value(try w.pin(try node.grow(w, w.doc.create(.{ .kind = .fragment })))),
        .createProcessingInstruction => {
            const t = try bind.text(rt, c.args[0]);
            defer t.deinit();
            const data = try bind.text(rt, c.args[1]);
            defer data.deinit();
            if (!isXmlName(t.s) or std.mem.indexOf(u8, data.s, "?>") != null) return exception.throw(w, .InvalidCharacterError, "Not a valid processing instruction", .{});
            const id = try w.pin(try node.grow(w, w.doc.createData(.pi, t.s)));
            try node.grow(w, w.doc.setExtra(id, data.s));
            return w.value(id);
        },
        .createCDATASection => {
            if (!isXml(w.doc, doc)) return exception.throw(w, .NotSupportedError, "HTML documents have no CDATA sections", .{});
            const t = try bind.text(rt, c.args[0]);
            defer t.deinit();
            if (std.mem.indexOf(u8, t.s, "]]>") != null) return exception.throw(w, .InvalidCharacterError, "The text holds the end of a CDATA section", .{});
            const id = try w.pin(try node.grow(w, w.doc.createData(.text, t.s)));
            try node.grow(w, w.doc.setExtra(id, "cdata"));
            return w.value(id);
        },
        .createTextNode, .createComment => {
            const t = try bind.text(rt, c.args[0]);
            defer t.deinit();
            return w.value(try w.pin(try node.grow(w, w.doc.createData(if (what == .createComment) .comment else .text, t.s))));
        },
        .createElement => {
            const t = try bind.text(rt, c.args[0]);
            defer t.deinit();
            if (isXml(w.doc, doc)) return w.value(try element(w, if (std.mem.eql(u8, w.doc.get(doc).extra, "application/xhtml+xml")) .html else .other, t.s));
            const lower = try std.ascii.allocLowerString(w.a, t.s);
            defer w.a.free(lower);
            return w.value(try element(w, .html, lower));
        },
        .createElementNS => {
            const uri: bind.Text = try bind.optionalText(rt, c.args[0]) orelse .{ .s = "", .a = w.a };
            defer uri.deinit();
            const t = try bind.text(rt, c.args[1]);
            defer t.deinit();
            return w.value(try elementNs(w, uri.s, t.s));
        },
        .importNode, .adoptNode => {
            if (what == .importNode) if (try @import("attr.zig").imported(c.args[0], doc)) |v| return v;
            const x = try node.argument(rt, c.args[0]);
            if (w.doc.hostOf(x) != none) return if (what == .adoptNode) exception.throw(w, .HierarchyRequestError, "A shadow root cannot be adopted", .{}) else exception.throw(w, .NotSupportedError, "A shadow root cannot be imported", .{});
            if (w.doc.get(x).kind == .document) return exception.throw(w, .NotSupportedError, "A document cannot be imported or adopted", .{});
            if (what == .importNode) {
                const new = try node.clone(w, w.doc, x, rt.toBoolean(c.arg(1)));
                w.doc.get(new).owner = doc;
                if (doc == dom.Document.root) try @import("custom.zig").copied(w, new);
                return w.value(new);
            }
            const from = try w.pin(try node.documentOf(w, x));
            defer w.pins.items.len -= 1;
            try node.remove(w, x);
            w.doc.get(x).owner = doc;
            try @import("custom.zig").adopted(w, x, from, doc);
            return c.args[0];
        },
        .getElementById => {
            const t = try bind.text(rt, c.args[0]);
            defer t.deinit();
            if (t.s.len == 0) return .null;
            var x = w.doc.nextInTree(doc, doc);
            while (x != none) : (x = w.doc.nextInTree(x, doc)) {
                try rt.tick(1);
                if (w.doc.get(x).attrs.len > 0) if (w.doc.attr(x, "id")) |v| if (std.mem.eql(u8, v, t.s)) return w.value(x);
            }
            return .null;
        },
        .getElementsByName => {
            const t = try bind.text(rt, c.args[0]);
            defer t.deinit();
            var found: std.ArrayList(NodeId) = .empty;
            defer found.deinit(w.a);
            var x = w.doc.nextInTree(doc, doc);
            while (x != none) : (x = w.doc.nextInTree(x, doc)) {
                try rt.tick(1);
                if (w.doc.get(x).ns == .html) if (w.doc.attr(x, "name")) |v| if (std.mem.eql(u8, v, t.s)) try found.append(w.a, x);
            }
            return @import("collection.zig").fixed(w, found.items);
        },
    }
}

/// Whether a document made by a script is an XML one: such keep their type in `extra`.
pub fn isXml(d: *const dom.Document, doc: NodeId) bool {
    return d.get(doc).extra.len > 0;
}

/// Extensible Markup Language 1.0, production 5.
fn isXmlName(s: []const u8) bool {
    const Span = struct { u21, u21 };
    const start = [_]Span{
        .{ ':', ':' },       .{ 'A', 'Z' },       .{ '_', '_' },       .{ 'a', 'z' },       .{ 0xc0, 0xd6 },     .{ 0xd8, 0xf6 },
        .{ 0xf8, 0x2ff },    .{ 0x370, 0x37d },   .{ 0x37f, 0x1fff },  .{ 0x200c, 0x200d }, .{ 0x2070, 0x218f }, .{ 0x2c00, 0x2fef },
        .{ 0x3001, 0xd7ff }, .{ 0xf900, 0xfdcf }, .{ 0xfdf0, 0xfffd }, .{ 0x10000, 0xeffff },
    };
    const more = [_]Span{ .{ '-', '.' }, .{ '0', '9' }, .{ 0xb7, 0xb7 }, .{ 0x300, 0x36f }, .{ 0x203f, 0x2040 } };
    var it = (std.unicode.Utf8View.init(s) catch return false).iterator();
    var first = true;
    while (it.nextCodepoint()) |ch| : (first = false) {
        for (start) |r| {
            if (ch >= r[0] and ch <= r[1]) break;
        } else for (more) |r| {
            if (!first and ch >= r[0] and ch <= r[1]) break;
        } else return false;
    }
    return !first;
}

/// An element from a namespace and a name with or without a prefix. Pinned.
pub fn elementNs(w: *World, uri: []const u8, name: []const u8) Error!NodeId {
    const ns: dom.Ns = for ([_]dom.Ns{ .html, .svg, .math }) |x| {
        if (std.mem.eql(u8, uri, uriOf(x))) break x;
    } else .other;
    const colon = std.mem.indexOfScalar(u8, name, ':');
    const prefix = if (colon) |i| name[0..i] else "";
    if (colon != null and (prefix.len == 0 or std.mem.indexOfAny(u8, prefix, space ++ "\x00/>") != null))
        return exception.throw(w, .InvalidCharacterError, "'{s}' is not a valid name", .{name[0..@min(name.len, 100)]});
    try checkSpace(w, uri, prefix, name);
    const id = try element(w, ns, if (colon) |i| name[i + 1 ..] else name);
    if (ns == .other and uri.len > 0) try node.grow(w, w.doc.setExtra(id, uri));
    if (prefix.len > 0) try node.grow(w, w.doc.setExtra2(id, prefix));
    return id;
}

/// Pinned.
fn element(w: *World, ns: dom.Ns, name: []const u8) Error!NodeId {
    const ok = name.len > 0 and std.mem.indexOfAny(u8, name, space ++ "\x00/>") == null and
        (std.ascii.isAlphabetic(name[0]) or name[0] == ':' or name[0] == '_' or name[0] >= 0x80);
    if (!ok) return exception.throw(w, .InvalidCharacterError, "The tag name provided ('{s}') is not a valid name", .{name[0..@min(name.len, 100)]});
    if (ns == .html and std.mem.eql(u8, name, "script")) w.loose_scripts = true;
    if (ns == .html) if (custom.definitionOf(w, name)) |d| return custom.create(w, d);
    return w.pin(try node.grow(w, w.doc.createElement(ns, name)));
}

const Parts = enum { readyState, documentElement, head, body, title, compatMode, characterSet, charset, inputEncoding, contentType, doctype };

fn part(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const d = w.doc;
    const doc = try node.this(rt, c);
    if (d.get(doc).kind != .document) return rt.throwType("Illegal invocation", .{});
    const what: Parts = @enumFromInt(c.native().magic);
    switch (what) {
        .compatMode => return bind.name_(rt, if (d.quirks == .quirks) "BackCompat" else "CSS1Compat"),
        // Pages are turned into UTF-8 as they arrive; what they were written in is not kept.
        .characterSet, .charset, .inputEncoding => return bind.name_(rt, "UTF-8"),
        .contentType => return bind.name_(rt, if (isXml(d, doc)) d.get(doc).extra else "text/html"),
        .readyState => return bind.name_(rt, @tagName(w.ready)),
        .title => {
            const t = titleOf(d, doc);
            if (t == none) return bind.string(rt, "");
            const s = try d.textContent(t, w.a);
            defer w.a.free(s);
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(w.a);
            var it = std.mem.tokenizeAny(u8, s, space);
            while (it.next()) |x| {
                if (out.items.len > 0) try out.append(w.a, ' ');
                try out.appendSlice(w.a, x);
            }
            return bind.string(rt, out.items);
        },
        else => {},
    }
    return w.value(childOf(d, doc, what));
}

fn childOf(d: *const dom.Document, doc: NodeId, what: Parts) NodeId {
    var x = d.get(doc).first;
    while (x != none and d.get(x).kind != @as(dom.Kind, if (what == .doctype) .doctype else .element)) : (d.walked()) x = d.get(x).next;
    if (x == none or what == .doctype or what == .documentElement) return x;
    x = if (d.isHtml(x, .html)) d.get(x).first else none;
    while (x != none) : ({ d.walked(); x = d.get(x).next; }) {
        if (d.isHtml(x, if (what == .head) .head else .body) or (what == .body and d.isHtml(x, .frameset))) break;
    }
    return x;
}

fn titleOf(d: *const dom.Document, doc: NodeId) NodeId {
    var x = d.nextInTree(doc, doc);
    while (x != none and !d.isHtml(x, .title)) x = d.nextInTree(x, doc);
    return x;
}

fn setTitle(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const doc = try node.this(rt, c);
    if (w.doc.get(doc).kind != .document) return rt.throwType("Illegal invocation", .{});
    const t = try bind.text(rt, c.arg(0));
    defer t.deinit();
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    var x = titleOf(w.doc, doc);
    if (x == none) {
        const head = childOf(w.doc, doc, .head);
        if (head == none) return .undefined;
        x = try element(w, .html, "title");
        try node.insert(w, head, x, none);
    }
    const s = try w.pin(try node.grow(w, w.doc.createData(.text, t.s)));
    try node.replaceAll(w, x, s);
    return .undefined;
}

/// The `body` or `frameset` of a document, or `none`.
/// The element a document has, or `none`.
pub fn rootOf(d: *const dom.Document, doc: NodeId) NodeId {
    var x = d.get(doc).first;
    while (x != dom.none and d.get(x).kind != .element) : (d.walked()) x = d.get(x).next;
    return x;
}

pub fn bodyOf(d: *const dom.Document, doc: NodeId) NodeId {
    return childOf(d, doc, .body);
}

// ---- tables ---------------------------------------------------------------------------------------------------------------

fn method(comptime E: type, comptime f: js.NativeFn, comptime name: []const u8, comptime len: u32) bind.Method {
    return .{ .name = name, .f = f, .len = len, .magic = @intFromEnum(@field(E, name)) };
}

fn getter(comptime E: type, comptime f: js.NativeFn, comptime name: []const u8) bind.Attribute {
    return .{ .name = name, .get = f, .magic = @intFromEnum(@field(E, name)) };
}

pub const attributes = blk: {
    var list: [reflected.len]bind.Attribute = undefined;
    for (reflected, 0..) |r, i| list[i] = .{ .name = r[0], .get = reflect, .set = setReflect, .magic = i };
    const all = list;
    break :blk all ++ [_]bind.Attribute{
        getter(Names, names, "tagName"),                                getter(Names, names, "localName"),
        getter(Names, names, "namespaceURI"),                           getter(Names, names, "prefix"),
        .{ .name = "classList", .get = classList, .set = setClassList }, .{ .name = "innerHTML", .get = html, .set = setHtml, .magic = 0 },
        wordList("part"),
        .{ .name = "outerHTML", .get = html, .set = setHtml, .magic = 1 },
    };
};

pub const methods = [_]bind.Method{
    method(ByName, byName, "getAttribute", 1),    method(ByName, byName, "hasAttribute", 1),    method(ByName, byName, "removeAttribute", 1),
    method(ByName, byName, "setAttribute", 2),    method(ByName, byName, "toggleAttribute", 1), method(ByNs, byNs, "getAttributeNS", 2),
    method(ByNs, byNs, "hasAttributeNS", 2),      method(ByNs, byNs, "removeAttributeNS", 2),   method(ByNs, byNs, "setAttributeNS", 3),
    .{ .name = "getAttributeNames", .f = getAttributeNames },
    .{ .name = "hasAttributes", .f = hasAttributes },
    .{ .name = "insertAdjacentHTML", .f = insertAdjacent, .len = 2, .magic = 0 },
    .{ .name = "insertAdjacentElement", .f = insertAdjacent, .len = 2, .magic = 1 },
    .{ .name = "insertAdjacentText", .f = insertAdjacent, .len = 2, .magic = 2 },
};

pub const document_attributes = [_]bind.Attribute{
    getter(Parts, part, "documentElement"), getter(Parts, part, "head"),          getter(Parts, part, "body"),
    getter(Parts, part, "compatMode"),      getter(Parts, part, "characterSet"),  getter(Parts, part, "charset"),
    getter(Parts, part, "readyState"),
    getter(Parts, part, "inputEncoding"),   getter(Parts, part, "contentType"),   getter(Parts, part, "doctype"),
    .{ .name = "title", .get = part, .set = setTitle, .magic = @intFromEnum(Parts.title) },
};

pub const document_methods = [_]bind.Method{
    method(Create, create, "createElement", 1), method(Create, create, "createElementNS", 2),        method(Create, create, "createTextNode", 1),
    method(Create, create, "createComment", 1), method(Create, create, "createDocumentFragment", 0), method(Create, create, "importNode", 1),
    method(Create, create, "createProcessingInstruction", 2), method(Create, create, "createCDATASection", 1),
    method(Create, create, "adoptNode", 1),     method(Create, create, "getElementById", 1),         method(Create, create, "getElementsByName", 1),
};

pub const interfaces = [_]bind.Interface{
    .{
        .id = .DOMTokenList,
        .attributes = &.{ getter(TokenOp, tokenOp, "length"), .{ .name = "value", .get = tokenOp, .set = setTokens, .magic = @intFromEnum(TokenOp.value) } },
        .methods = &.{
            method(TokenOp, tokenOp, "item", 1),   method(TokenOp, tokenOp, "contains", 1), method(TokenOp, tokenOp, "add", 0),     method(TokenOp, tokenOp, "remove", 0),
            method(TokenOp, tokenOp, "toggle", 1), method(TokenOp, tokenOp, "replace", 2),  method(TokenOp, tokenOp, "toString", 0),
            .{ .name = "supports", .f = supports, .len = 1 },
        },
        .list = .full,
    },
    .{ .id = .DOMStringMap },
};
