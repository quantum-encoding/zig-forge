//! Custom elements (HTML §4.13), without shadow trees and without customized built-in elements.
//!
//! Reactions run as soon as the change that causes them is complete.

const std = @import("std");
const dom = @import("../html/dom.zig");
const bind = @import("bind.zig");
const exception = @import("exception.zig");
const node = @import("node.zig");
const world = @import("world.zig");
const js = bind.js;
const World = world.World;
const Value = js.Value;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;
const NodeId = dom.NodeId;
const none = dom.none;

const Callback = enum { connectedCallback, disconnectedCallback, adoptedCallback, attributeChangedCallback };

pub const Definition = struct {
    name: []const u8,
    constructor: *js.Object,
    callbacks: std.EnumArray(Callback, Value) = .initFill(.undefined),
    /// Names of the attributes to be told of.
    observed: []const []const u8 = &.{},
    /// Elements being upgraded, one inside the other; `none` once the constructor has had it.
    stack: std.ArrayList(NodeId) = .empty,
};

pub const Registry = struct {
    /// For names and definitions, which last as long as the page.
    arena: ?std.heap.ArenaAllocator = null,
    list: std.ArrayList(*Definition) = .empty,
    /// Of `whenDefined`.
    waiting: std.ArrayList(Waiting) = .empty,
    defining: bool = false,
    /// The document's version when all in it that could be upgraded was.
    seen: ?u64 = null,

    const Waiting = struct { name: []const u8, promise: *js.Object };

    pub fn deinit(r: *Registry, w: *World) void {
        for (r.list.items) |d| d.stack.deinit(w.a);
        r.list.deinit(w.a);
        r.waiting.deinit(w.a);
        if (r.arena) |*a| a.deinit();
    }

    pub fn trace(r: *Registry, h: *js.Heap) void {
        for (r.list.items) |d| {
            h.visit(&d.constructor.cell);
            for (d.callbacks.values) |v| h.visitValue(v);
        }
        for (r.waiting.items) |x| h.visit(&x.promise.cell);
    }

    fn keep(r: *Registry, w: *World) std.mem.Allocator {
        if (r.arena == null) r.arena = .init(w.a);
        return r.arena.?.allocator();
    }

    fn find(r: *const Registry, name: []const u8) ?*Definition {
        for (r.list.items) |d| if (std.mem.eql(u8, d.name, name)) return d;
        return null;
    }
};

/// The definition for an element made with this name.
pub fn definitionOf(w: *const World, name: []const u8) ?*Definition {
    if (w.custom.list.items.len == 0 or std.mem.indexOfScalar(u8, name, '-') == null) return null;
    return w.custom.find(name);
}

fn definitionFor(w: *const World, id: NodeId) ?*Definition {
    const n = w.doc.get(id);
    return if (n.kind == .element and n.ns == .html) definitionOf(w, n.data) else null;
}

fn call(w: *World, id: NodeId, what: Callback, args: []const Value) Error!void {
    const x = try w.wrap(id);
    const f = (x.custom orelse return).callbacks.get(what);
    if (f != .undefined) _ = try w.callback(f, .{ .object = x.base.object }, args);
}

/// Run the constructor of `d`. Null when it threw, which has been reported.
fn build(w: *World, d: *Definition) Error!?*js.Object {
    const rt = w.rt;
    w.depth += 1;
    const v = js.vm.construct(rt, d.constructor, &.{}, d.constructor) catch |e| {
        w.depth -= 1;
        if (e != error.Throw) return e;
        try w.report(try rt.catchValue());
        return null;
    };
    w.depth -= 1;
    try rt.rootValue(v);
    try w.checkpoint();
    return v.object;
}

/// For `createElement`. Null when the constructor failed.
pub fn create(w: *World, d: *Definition) Error!?NodeId {
    const m = w.rt.heap.mark();
    defer w.rt.heap.release(m);
    // Nothing being upgraded is meant by a constructor called from here.
    const old = d.stack;
    d.stack = .empty;
    defer {
        d.stack.deinit(w.a);
        d.stack = old;
    }
    const o = try build(w, d) orelse return null;
    const x = bind.cast(world.Wrap, .{ .object = o }) orelse return null;
    return try w.pin(x.id);
}

fn upgrade(w: *World, id: NodeId, d: *Definition) Error!void {
    const rt = w.rt;
    const m = rt.heap.mark();
    defer rt.heap.release(m);
    const x = try w.wrap(id);
    if (x.custom != null or x.custom_failed) return;
    x.custom_failed = true;
    try d.stack.append(w.a, id);
    const made = try build(w, d);
    _ = d.stack.pop();
    if (made == null) return;
    if (made.? != x.base.object) {
        return w.report(try exception.create(w, .InvalidStateError, "The constructor returned another object"));
    }
    x.custom_failed = false;
    x.custom = d;
    var i: usize = 0;
    while (i < w.doc.get(id).attrs.len) : (i += 1) {
        const a = w.doc.get(id).attrs[i];
        if (a.ns == .none) try tellAttribute(w, id, a.name, null, a.value);
    }
    if (w.doc.isConnected(id)) try call(w, id, .connectedCallback, &.{});
}

/// All custom elements from `first` to `last` and below, pinned.
fn gather(w: *World, first: NodeId, last: NodeId) Error!void {
    const d = w.doc;
    var top = first;
    while (top != none) : (top = if (top == last) none else d.get(top).next) {
        var x = top;
        while (x != none) : (x = d.nextInTree(x, top)) {
            try w.rt.tick(1);
            if (definitionFor(w, x) != null) _ = try w.pin(x);
        }
    }
}

/// The nodes from `first` to `last` were put in the document.
pub fn inserted(w: *World, first: NodeId, last: NodeId) Error!void {
    if (w.custom.list.items.len == 0) return;
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    try gather(w, first, last);
    const n = w.pins.items.len;
    for (m..n) |i| {
        const id = w.pins.items[i];
        const d = definitionFor(w, id) orelse continue;
        if (id < w.wraps.items.len) if (w.wraps.items[id]) |x| if (x.custom != null) {
            try call(w, id, .connectedCallback, &.{});
            continue;
        };
        try upgrade(w, id, d);
    }
}

/// The tree under `top` was taken out of the document.
pub fn removed(w: *World, top: NodeId) Error!void {
    if (w.custom.list.items.len == 0) return;
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    _ = try w.pin(top);
    try gather(w, top, top);
    const n = w.pins.items.len;
    for (m + 1..n) |i| {
        const id = w.pins.items[i];
        if (id < w.wraps.items.len) if (w.wraps.items[id]) |x| if (x.custom != null) try call(w, id, .disconnectedCallback, &.{});
    }
}

/// The tree under `top` went from one document to another. It has been put in its place already.
pub fn adopted(w: *World, top: NodeId, from: NodeId, to: NodeId) Error!void {
    if (w.custom.list.items.len == 0 or from == to) return;
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    _ = try w.pin(top);
    for ([_]NodeId{ from, to }) |x| _ = try w.pin(x);
    try gather(w, top, top);
    const n = w.pins.items.len;
    const roots = w.rt.heap.mark();
    defer w.rt.heap.release(roots);
    const args = [_]Value{ try w.value(from), try w.value(to) };
    for (args) |v| try w.rt.rootValue(v);
    for (m + 3..n) |i| {
        const id = w.pins.items[i];
        if (id < w.wraps.items.len) if (w.wraps.items[id]) |x| if (x.custom != null) try call(w, id, .adoptedCallback, &args);
    }
}

/// A copy of nodes, for the page itself, is complete.
pub fn copied(w: *World, top: NodeId) Error!void {
    if (w.custom.list.items.len > 0) try upgradeUnder(w, top);
}

/// Whether changes of this attribute are told to the element.
pub fn observes(w: *World, id: NodeId, name: []const u8) bool {
    if (w.custom.list.items.len == 0 or id >= w.wraps.items.len) return false;
    const d = (w.wraps.items[id] orelse return false).custom orelse return false;
    for (d.observed) |o| if (std.mem.eql(u8, o, name)) return true;
    return false;
}

pub fn tellAttribute(w: *World, id: NodeId, name: []const u8, old: ?[]const u8, new: ?[]const u8) Error!void {
    if (!observes(w, id, name)) return;
    const rt = w.rt;
    const m = rt.heap.mark();
    defer rt.heap.release(m);
    var args: [4]Value = .{ try bind.name_(rt, name), .null, .null, .null };
    try rt.rootValue(args[0]);
    for ([_]?[]const u8{ old, new }, args[1..3]) |s, *v| if (s) |t| {
        v.* = try bind.string(rt, t);
        try rt.rootValue(v.*);
    };
    try call(w, id, .attributeChangedCallback, &args);
}

/// Upgrade what the parser has put in the document since the last time.
pub fn upgradeAll(w: *World) Error!void {
    if (w.custom.list.items.len == 0 or w.custom.seen == w.version) return;
    w.custom.seen = w.version;
    try upgradeUnder(w, dom.Document.root);
}

fn upgradeUnder(w: *World, top: NodeId) Error!void {
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    try gather(w, top, top);
    const n = w.pins.items.len;
    for (m..n) |i| if (definitionFor(w, w.pins.items[i])) |d| try upgrade(w, w.pins.items[i], d);
}

// ---- interfaces -----------------------------------------------------------------------------------------------

/// `super()` in the class of a custom element.
pub fn construct(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const target = c.new_target orelse return rt.throwType("Failed to construct 'HTMLElement': Please use the 'new' operator", .{});
    if (target == c.func) return rt.throwType("Illegal constructor", .{});
    const d = for (w.custom.list.items) |x| {
        if (x.constructor == target) break x;
    } else return rt.throwType("Illegal constructor", .{});
    const proto = try bind.protoFor(w, c, .HTMLElement);
    try rt.heap.root(&proto.cell);
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    if (d.stack.items.len > 0) {
        const at = &d.stack.items[d.stack.items.len - 1];
        if (at.* == none) return exception.throw(w, .InvalidStateError, "The element has been constructed already", .{});
        const x = try w.wrap(at.*);
        at.* = none;
        _ = try x.base.object.setProto(rt, proto);
        return .{ .object = x.base.object };
    }
    const id = try w.pin(try node.grow(w, w.doc.createElement(.html, d.name)));
    const x = try w.wrap(id);
    _ = try x.base.object.setProto(rt, proto);
    x.custom = d;
    return .{ .object = x.base.object };
}

const reserved = std.StaticStringMap(void).initComptime(.{
    .{"annotation-xml"}, .{"color-profile"}, .{"font-face"}, .{"font-face-src"}, .{"font-face-uri"}, .{"font-face-format"}, .{"font-face-name"}, .{"missing-glyph"},
});

fn isName(s: []const u8) bool {
    if (s.len == 0 or !std.ascii.isLower(s[0]) or std.mem.indexOfScalar(u8, s, '-') == null or reserved.has(s)) return false;
    for (s) |c| if (c <= ' ' or std.ascii.isUpper(c) or c == '/' or c == '>') return false;
    return true;
}

const One = struct { world: *World, object: *js.Object = undefined };

fn define(rt: *Runtime, c: *const Call) Error!Value {
    const w = (try bind.self(One, rt, c)).world;
    const r = &w.custom;
    try bind.need(rt, c, 2);
    const t = try bind.text(rt, c.args[0]);
    defer t.deinit();
    const f = c.arg(1);
    if (f != .object or !f.object.flags.constructor) return rt.throwType("parameter 2 is not a constructor", .{});
    if (!isName(t.s)) return exception.throw(w, .SyntaxError, "'{s}' is not a valid custom element name", .{t.s[0..@min(t.s.len, 100)]});
    if (r.find(t.s) != null) return exception.throw(w, .NotSupportedError, "The name '{s}' has already been used with this registry", .{t.s});
    for (r.list.items) |d| if (d.constructor == f.object) return exception.throw(w, .NotSupportedError, "This constructor has already been used with this registry", .{});
    if (try bind.member(rt, c.arg(2), "extends") != .undefined) return exception.throw(w, .NotSupportedError, "Customized built-in elements are not supported", .{});
    if (r.defining) return exception.throw(w, .NotSupportedError, "Another element is being defined", .{});
    const a = r.keep(w);
    const d = try a.create(Definition);
    d.* = .{ .name = try a.dupe(u8, t.s), .constructor = f.object };
    {
        r.defining = true;
        defer r.defining = false;
        const proto = try f.object.get(rt, rt.key(.prototype));
        if (proto != .object) return rt.throwType("The constructor's prototype is not an object", .{});
        try rt.rootValue(proto);
        for (std.enums.values(Callback)) |k| {
            const v = try bind.member(rt, proto, @tagName(k));
            if (v == .undefined) continue;
            if (!v.isCallable()) return rt.throwType("'{t}' is not a function", .{k});
            try rt.rootValue(v);
            d.callbacks.set(k, v);
        }
        if (d.callbacks.get(.attributeChangedCallback) != .undefined) {
            const names = try bind.member(rt, f, "observedAttributes");
            if (names != .undefined) {
                var list: std.ArrayList(Value) = .empty;
                defer list.deinit(w.a);
                try bind.sequence(rt, names, &list);
                const out = try a.alloc([]const u8, list.items.len);
                for (list.items, out) |v, *o| {
                    const s = try bind.text(rt, v);
                    defer s.deinit();
                    o.* = try a.dupe(u8, s.s);
                }
                d.observed = out;
            }
        }
    }
    try r.list.append(w.a, d);
    try upgradeUnder(w, dom.Document.root);
    var i: usize = 0;
    while (i < r.waiting.items.len) {
        if (!std.mem.eql(u8, r.waiting.items[i].name, d.name)) {
            i += 1;
            continue;
        }
        const p = r.waiting.orderedRemove(i).promise;
        try rt.heap.root(&p.cell);
        try js.promise.resolvePromise(rt, p, f);
    }
    return .undefined;
}

const Ask = enum { get, getName, whenDefined, upgrade };

fn ask(rt: *Runtime, c: *const Call) Error!Value {
    const w = (try bind.self(One, rt, c)).world;
    const r = &w.custom;
    const what: Ask = @enumFromInt(c.native().magic);
    try bind.need(rt, c, 1);
    switch (what) {
        .getName => {
            if (!c.args[0].isCallable()) return rt.throwType("parameter 1 is not a constructor", .{});
            for (r.list.items) |d| if (c.args[0] == .object and d.constructor == c.args[0].object) return bind.string(rt, d.name);
            return .null;
        },
        .upgrade => {
            try upgradeUnder(w, try node.argument(rt, c.args[0]));
            return .undefined;
        },
        .get, .whenDefined => {},
    }
    const t = try bind.text(rt, c.args[0]);
    defer t.deinit();
    const d = r.find(t.s);
    if (what == .get) return if (d) |x| .{ .object = x.constructor } else .undefined;
    const p = try js.promise.newPromise(rt);
    try rt.heap.root(&p.cell);
    if (!isName(t.s)) {
        try js.promise.rejectPromise(rt, p, try exception.create(w, .SyntaxError, "Not a valid custom element name"));
    } else if (d) |x| {
        try js.promise.resolvePromise(rt, p, .{ .object = x.constructor });
    } else try r.waiting.append(w.a, .{ .name = try r.keep(w).dupe(u8, t.s), .promise = p });
    return .{ .object = p };
}

/// `window.customElements`.
pub fn install(w: *World) Error!void {
    const o = try bind.makeAs(One, w, .CustomElementRegistry, .{ .world = w });
    try w.rt.realm.global.put(w.rt, try bind.keyOf(w.rt, "customElements"), .{ .object = o.object }, .all);
}

pub const interfaces = [_]bind.Interface{.{
    .id = .CustomElementRegistry,
    .methods = &.{
        .{ .name = "define", .f = define, .len = 2 },
        .{ .name = "get", .f = ask, .len = 1, .magic = @intFromEnum(Ask.get) },
        .{ .name = "getName", .f = ask, .len = 1, .magic = @intFromEnum(Ask.getName) },
        .{ .name = "whenDefined", .f = ask, .len = 1, .magic = @intFromEnum(Ask.whenDefined) },
        .{ .name = "upgrade", .f = ask, .len = 1, .magic = @intFromEnum(Ask.upgrade) },
    },
}};
