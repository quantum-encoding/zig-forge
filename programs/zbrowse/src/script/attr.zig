//! `Attr` and `NamedNodeMap` (DOM §4.9). Attributes are kept as text on their element; an object is
//! made for one when a script asks, and is the same each time.

const std = @import("std");
const dom = @import("../html/dom.zig");
const bind = @import("bind.zig");
const element = @import("element.zig");
const exception = @import("exception.zig");
const node = @import("node.zig");
const js = bind.js;
const World = @import("world.zig").World;
const Value = js.Value;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;
const NodeId = dom.NodeId;

const Attr = struct {
    world: *World,
    object: *js.Object = undefined,
    ns: dom.AttrNs,
    name: []const u8,
    /// The element's object, while it has this attribute.
    owner: ?*js.Object = null,
    /// While it has no element.
    value: []const u8,
    doc: NodeId = 0,

    pub fn trace(a: *Attr, h: *js.Heap) void {
        a.world.keepTree(h, a.doc);
        if (a.owner) |o| h.visit(&o.cell);
    }

    pub fn deinit(a: *Attr) void {
        a.world.a.free(a.name);
        a.world.a.free(a.value);
    }

    fn id(a: *const Attr) ?NodeId {
        return bind.cast(@import("world.zig").Wrap, .{ .object = a.owner orelse return null }).?.id;
    }

    fn now(a: *const Attr) []const u8 {
        const e = a.id() orelse return a.value;
        for (a.world.doc.get(e).attrs) |x| if (a.is(&x)) return x.value;
        return a.value;
    }

    fn is(a: *const Attr, x: *const dom.Attr) bool {
        return x.ns == a.ns and std.mem.eql(u8, x.name, a.name);
    }

    fn setValue(a: *Attr, s: []const u8) Error!void {
        if (a.id()) |e| return element.setAttr(a.world, e, a.ns, a.name, s);
        const own = try a.world.a.dupe(u8, s);
        a.world.a.free(a.value);
        a.value = own;
    }
};

fn make(w: *World, ns: dom.AttrNs, name: []const u8, value: []const u8) Error!*Attr {
    const n = try w.a.dupe(u8, name);
    errdefer w.a.free(n);
    const v = try w.a.dupe(u8, value);
    errdefer w.a.free(v);
    return bind.makeAs(Attr, w, .Attr, .{ .world = w, .ns = ns, .name = n, .value = v });
}

pub const Map = struct {
    world: *World,
    object: *js.Object = undefined,
    owner: *js.Object,
    /// Those a script has asked for and that are still on the element.
    made: std.ArrayList(*Attr) = .empty,

    pub const exotic: js.Exotic = .{ .get_own = getOwn, .set = set, .delete = delete, .names_give_way = true, .keys = keys };

    pub fn trace(m: *Map, h: *js.Heap) void {
        h.visit(&m.owner.cell);
        for (m.made.items) |a| h.visit(&a.object.cell);
    }

    pub fn deinit(m: *Map) void {
        m.made.deinit(m.world.a);
    }

    fn id(m: *const Map) NodeId {
        return bind.cast(@import("world.zig").Wrap, .{ .object = m.owner }).?.id;
    }

    fn attrs(m: *const Map) []dom.Attr {
        return m.world.doc.get(m.id()).attrs;
    }

    fn objectOf(m: *Map, at: usize) Error!Value {
        const x = m.attrs()[at];
        for (m.made.items) |a| if (a.is(&x)) return .{ .object = a.object };
        const a = try make(m.world, x.ns, x.name, "");
        try m.made.append(m.world.a, a);
        a.owner = m.owner;
        return .{ .object = a.object };
    }

    /// The object takes the text along when its attribute goes.
    fn part(m: *Map, i: usize) Error!void {
        const a = m.made.items[i];
        const own = try m.world.a.dupe(u8, a.now());
        m.world.a.free(a.value);
        a.value = own;
        a.doc = try node.documentOf(m.world, m.id());
        a.owner = null;
        _ = m.made.swapRemove(i);
    }

    fn cast(o: *js.Object) *Map {
        return @ptrCast(@alignCast(o.data.host.ptr.?));
    }

    fn byName(m: *Map, name: []const u8) ?usize {
        for (m.attrs(), 0..) |a, i| {
            if (m.world.doc.isCalled(&a, name)) return i;
        }
        return null;
    }

    fn getOwn(rt: *Runtime, o: *js.Object, k: js.Key) Error!?js.Prop {
        const m = cast(o);
        if (k == .index) {
            if (k.index >= m.attrs().len) return null;
            return .{ .value = try m.objectOf(k.index), .attr = .{ .enumerable = true, .configurable = true } };
        }
        return .{ .value = try m.objectOf(try m.named(rt, o, k) orelse return null), .attr = .{ .configurable = true } };
    }

    /// The attribute that property `k` stands for.
    fn named(m: *Map, rt: *Runtime, o: *js.Object, k: js.Key) Error!?usize {
        if (k != .string or m.attrs().len == 0 or try bind.isHidden(rt, o, k)) return null;
        const t = try bind.text(rt, .{ .string = k.string });
        defer t.deinit();
        const html = m.world.doc.get(m.id()).ns == .html;
        if (html) for (t.s) |ch| if (std.ascii.isUpper(ch)) return null;
        return m.byName(t.s);
    }

    fn set(rt: *Runtime, o: *js.Object, k: js.Key, _: Value) Error!?bool {
        return if (k == .index or try cast(o).named(rt, o, k) != null) false else null;
    }

    fn delete(rt: *Runtime, o: *js.Object, k: js.Key) Error!?bool {
        const m = cast(o);
        if (k == .index) return k.index >= m.attrs().len;
        return if (try m.named(rt, o, k) != null) false else null;
    }

    fn keys(rt: *Runtime, o: *js.Object, out: *std.ArrayList(js.Key)) Error!void {
        const m = cast(o);
        const n = m.attrs().len;
        try rt.tick(n);
        for (0..n) |i| try out.append(rt.gpa, .{ .index = @intCast(i) });
        for (0..n) |i| {
            // Asking about a name may run a script that takes attributes away.
            if (i >= m.attrs().len) break;
            const x = m.attrs()[i];
            const p = m.world.doc.attrPrefix(x.ns, x.name);
            const s = try std.mem.concat(rt.gpa, u8, &.{ p, if (p.len > 0) ":" else "", x.name });
            defer rt.gpa.free(s);
            const k = try bind.nameKey(rt, s);
            if (try m.named(rt, o, k)) |at| if (at == i) try out.append(rt.gpa, k);
        }
    }
};

/// An attribute is about to go from an element.
pub fn leaving(w: *World, id: NodeId, ns: dom.AttrNs, name: []const u8) Error!void {
    if (id >= w.wraps.items.len) return;
    const m = bind.cast(Map, .{ .object = (w.wraps.items[id] orelse return).extra.get(.attributes) orelse return }).?;
    for (m.made.items, 0..) |a, i| if (a.ns == ns and std.mem.eql(u8, a.name, name)) return m.part(i);
}

fn mapOf(rt: *Runtime, c: *const Call) Error!*Map {
    const w = bind.ofRuntime(rt);
    const x = try w.wrap(try element.this(rt, c));
    if (x.extra.get(.attributes)) |o| return bind.cast(Map, .{ .object = o }).?;
    const m = try bind.makeAs(Map, w, .NamedNodeMap, .{ .world = w, .owner = x.base.object });
    x.extra.set(.attributes, m.object);
    return m;
}

fn attributes(rt: *Runtime, c: *const Call) Error!Value {
    return .{ .object = (try mapOf(rt, c)).object };
}

const On = enum { item, getNamedItem, getNamedItemNS, setNamedItem, removeNamedItem, removeNamedItemNS };

fn on(rt: *Runtime, c: *const Call) Error!Value {
    return act(rt, c, try bind.self(Map, rt, c));
}

/// The same from the element.
fn onElement(rt: *Runtime, c: *const Call) Error!Value {
    return act(rt, c, try mapOf(rt, c));
}

fn act(rt: *Runtime, c: *const Call, m: *Map) Error!Value {
    const w = m.world;
    const what: On = @enumFromInt(c.native().magic);
    try bind.need(rt, c, if (what == .getNamedItemNS or what == .removeNamedItemNS) 2 else 1);
    switch (what) {
        .item => {
            const i = try rt.toUint32(c.args[0]);
            return if (i < m.attrs().len) m.objectOf(i) else .null;
        },
        .setNamedItem => {
            const a = bind.cast(Attr, c.args[0]) orelse return rt.throwType("parameter 1 is not of type 'Attr'", .{});
            if (a.owner == m.owner) return c.args[0];
            if (a.owner != null) return exception.throw(w, .InUseAttributeError, "The attribute is in use by another element", .{});
            var old: Value = .null;
            for (m.attrs(), 0..) |x, i| if (std.mem.eql(u8, x.name, a.name) and std.mem.eql(u8, w.doc.attrUri(x.ns), w.doc.attrUri(a.ns))) {
                old = try m.objectOf(i);
                try rt.rootValue(old);
                for (m.made.items, 0..) |y, k| if (y.object == old.object) {
                    try m.part(k);
                    break;
                };
                if (x.ns != a.ns) try node.grow(w, w.doc.renameAttr(m.id(), a.name, x.ns, a.ns));
                break;
            };
            const text = try w.a.dupe(u8, a.value);
            defer w.a.free(text);
            try m.made.append(w.a, a);
            a.owner = m.owner;
            try element.setAttr(w, m.id(), a.ns, a.name, text);
            return old;
        },
        else => {},
    }
    const by_ns = what == .getNamedItemNS or what == .removeNamedItemNS;
    const t = try bind.text(rt, c.args[@intFromBool(by_ns)]);
    defer t.deinit();
    var at: ?usize = null;
    if (by_ns) {
        const uri: bind.Text = try bind.optionalText(rt, c.args[0]) orelse .{ .s = "", .a = w.a };
        defer uri.deinit();
        if (element.findNs(w, m.id(), uri.s, t.s)) |x| at = (@intFromPtr(x) - @intFromPtr(m.attrs().ptr)) / @sizeOf(dom.Attr);
    } else {
        const lower = if (w.doc.get(m.id()).ns == .html) try std.ascii.allocLowerString(w.a, t.s) else try w.a.dupe(u8, t.s);
        defer w.a.free(lower);
        at = m.byName(lower);
    }
    const removes = what == .removeNamedItem or what == .removeNamedItemNS;
    const i = at orelse return if (removes) exception.throw(w, .NotFoundError, "There is no attribute '{s}'", .{t.s[0..@min(t.s.len, 100)]}) else .null;
    const v = try m.objectOf(i);
    if (removes) {
        try rt.rootValue(v);
        const a = bind.cast(Attr, v).?;
        try element.removeAttr(w, m.id(), a.ns, a.name);
    }
    return v;
}

fn removeNode(rt: *Runtime, c: *const Call) Error!Value {
    const m = try mapOf(rt, c);
    const a = bind.cast(Attr, c.arg(0)) orelse return rt.throwType("parameter 1 is not of type 'Attr'", .{});
    if (a.owner != m.owner) return exception.throw(m.world, .NotFoundError, "The attribute is not on this element", .{});
    try element.removeAttr(m.world, m.id(), a.ns, a.name);
    return c.arg(0);
}

fn createAttribute(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    try bind.need(rt, c, 1);
    const t = try bind.text(rt, c.args[0]);
    defer t.deinit();
    try element.checkName(w, t.s);
    const doc = try node.this(rt, c);
    const lower = if (element.isXml(w.doc, doc)) try w.a.dupe(u8, t.s) else try std.ascii.allocLowerString(w.a, t.s);
    defer w.a.free(lower);
    const a = try make(w, .none, lower, "");
    a.doc = doc;
    return .{ .object = a.object };
}

fn createAttributeNs(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    try bind.need(rt, c, 2);
    const doc = try node.this(rt, c);
    const uri: bind.Text = try bind.optionalText(rt, c.args[0]) orelse .{ .s = "", .a = w.a };
    defer uri.deinit();
    const t = try bind.text(rt, c.args[1]);
    defer t.deinit();
    const n = try element.spaced(w, uri.s, t.s);
    const a = try make(w, n.ns, n.local, "");
    a.doc = doc;
    return .{ .object = a.object };
}

fn copyOf(a: *Attr, doc: NodeId) Error!Value {
    const n = try make(a.world, a.ns, a.name, a.now());
    n.doc = doc;
    return .{ .object = n.object };
}

/// `importNode` of an attribute. Null when `v` is none.
pub fn imported(v: Value, doc: NodeId) Error!?Value {
    return try copyOf(bind.cast(Attr, v) orelse return null, doc);
}

fn docOf(a: *const Attr) Error!NodeId {
    return if (a.id()) |e| node.documentOf(a.world, e) else a.doc;
}

const NodeAct = enum { cloneNode, isSameNode, isEqualNode, contains, hasChildNodes, getRootNode, normalize, lookupNamespaceURI, lookupPrefix, isDefaultNamespace };

/// What `Node` does, for an attribute: it has no parent and no children.
fn nodeAct(rt: *Runtime, c: *const Call) Error!Value {
    const a = try bind.self(Attr, rt, c);
    const w = a.world;
    const what: NodeAct = @enumFromInt(c.native().magic);
    switch (what) {
        .cloneNode => return copyOf(a, try docOf(a)),
        .hasChildNodes => return bind.boolean(false),
        .getRootNode => return c.this,
        .normalize => return .undefined,
        else => try bind.need(rt, c, 1),
    }
    switch (what) {
        .isSameNode, .contains => return bind.boolean(c.args[0] == .object and c.args[0].object == a.object),
        .isEqualNode => {
            const b = bind.cast(Attr, c.args[0]) orelse return bind.boolean(false);
            const same = std.mem.eql(u8, a.name, b.name) and std.mem.eql(u8, w.doc.attrUri(a.ns), w.doc.attrUri(b.ns));
            return bind.boolean(same and std.mem.eql(u8, a.now(), b.now()));
        },
        else => {},
    }
    const t: bind.Text = try bind.optionalText(rt, c.args[0]) orelse .{ .s = "", .a = w.a };
    defer t.deinit();
    const e = a.id() orelse dom.none;
    const found = if (what == .lookupPrefix) if (t.s.len == 0) null else try node.locatePrefix(w, e, t.s) else try node.locate(w, e, if (what == .isDefaultNamespace) "" else t.s);
    if (what == .isDefaultNamespace) return bind.boolean(std.mem.eql(u8, found orelse "", t.s));
    return if (found) |s| bind.string(rt, s) else .null;
}

fn length(rt: *Runtime, c: *const Call) Error!Value {
    return bind.number((try bind.self(Map, rt, c)).attrs().len);
}

const Get = enum { name, nodeName, localName, prefix, namespaceURI, value, nodeValue, textContent, ownerElement, specified, nodeType, ownerDocument, baseURI, isConnected, parentNode, parentElement, firstChild, lastChild, previousSibling, nextSibling };

fn get(rt: *Runtime, c: *const Call) Error!Value {
    const a = try bind.self(Attr, rt, c);
    const p = a.world.doc.attrPrefix(a.ns, a.name);
    return switch (@as(Get, @enumFromInt(c.native().magic))) {
        .name, .nodeName => blk: {
            const s = try std.mem.concat(a.world.a, u8, &.{ p, if (p.len > 0) ":" else "", a.name });
            defer a.world.a.free(s);
            break :blk bind.name_(rt, s);
        },
        .localName => bind.name_(rt, a.name),
        .prefix => if (p.len == 0) .null else bind.name_(rt, p),
        .namespaceURI => if (a.ns == .none) .null else bind.name_(rt, a.world.doc.attrUri(a.ns)),
        .value, .nodeValue, .textContent => bind.string(rt, a.now()),
        .ownerElement => if (a.owner) |o| .{ .object = o } else .null,
        .specified => bind.boolean(true),
        .nodeType => bind.number(2),
        .ownerDocument => a.world.value(try docOf(a)),
        .baseURI => @import("window.zig").baseOf(a.world, try docOf(a)),
        .isConnected => bind.boolean(false),
        .parentNode, .parentElement, .firstChild, .lastChild, .previousSibling, .nextSibling => .null,
    };
}

fn setValue(rt: *Runtime, c: *const Call) Error!Value {
    const a = try bind.self(Attr, rt, c);
    const t = try bind.textOrEmpty(rt, c.arg(0));
    defer t.deinit();
    try a.setValue(t.s);
    return .undefined;
}

fn method(comptime what: On, comptime name: [:0]const u8, comptime f: js.NativeFn, comptime n: u8) bind.Method {
    return .{ .name = name, .f = f, .len = n, .magic = @intFromEnum(what) };
}

pub const element_attributes = [_]bind.Attribute{.{ .name = "attributes", .get = attributes }};
pub const element_methods = [_]bind.Method{
    method(.getNamedItem, "getAttributeNode", onElement, 1),
    method(.getNamedItemNS, "getAttributeNodeNS", onElement, 2),
    method(.setNamedItem, "setAttributeNode", onElement, 1),
    method(.setNamedItem, "setAttributeNodeNS", onElement, 1),
    .{ .name = "removeAttributeNode", .f = removeNode, .len = 1 },
};
pub const document_methods = [_]bind.Method{
    .{ .name = "createAttribute", .f = createAttribute, .len = 1 },
    .{ .name = "createAttributeNS", .f = createAttributeNs, .len = 2 },
};

pub const interfaces = [_]bind.Interface{
    .{ .id = .Attr, .parent = .Node, .attributes = blk: {
        const all = std.enums.values(Get);
        var l: [all.len]bind.Attribute = undefined;
        for (all, 0..) |x, i| l[i] = .{ .name = @tagName(x), .get = get, .set = switch (x) {
            .value, .nodeValue, .textContent => setValue,
            else => null,
        }, .magic = @intFromEnum(x) };
        const done = l;
        break :blk &done;
    }, .methods = blk: {
        const all = std.enums.values(NodeAct);
        var l: [all.len]bind.Method = undefined;
        for (all, 0..) |x, i| l[i] = .{ .name = @tagName(x), .f = nodeAct, .len = switch (x) {
            .cloneNode, .hasChildNodes, .getRootNode, .normalize => 0,
            else => 1,
        }, .magic = @intFromEnum(x) };
        const done = l;
        break :blk &done;
    } },
    .{ .id = .NamedNodeMap, .attributes = &.{.{ .name = "length", .get = length }}, .methods = &.{
        method(.item, "item", on, 1),                                    method(.getNamedItem, "getNamedItem", on, 1),
        method(.getNamedItemNS, "getNamedItemNS", on, 2),                method(.setNamedItem, "setNamedItem", on, 1),
        method(.setNamedItem, "setNamedItemNS", on, 1),                  method(.removeNamedItem, "removeNamedItem", on, 1),
        method(.removeNamedItemNS, "removeNamedItemNS", on, 2),
    }, .list = .iterable },
};
