//! Custom elements (HTML §4.13), without customized built-in elements.
//!
//! A change queues its reactions with the elements concerned. They run when the whole call that made
//! the change is through (`reacting`), or in a microtask when the browser made it: no script ever
//! runs in the middle of a change to the tree.

const std = @import("std");
const dom = @import("../html/dom.zig");
const bind = @import("bind.zig");
const element = @import("element.zig");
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

const Callback = enum {
    connectedCallback,
    disconnectedCallback,
    adoptedCallback,
    attributeChangedCallback,
    // Looked at only when the class says `formAssociated`.
    formAssociatedCallback,
    formResetCallback,
    formDisabledCallback,
    formStateRestoreCallback,

    fn isOfForms(c: Callback) bool {
        return @intFromEnum(c) >= @intFromEnum(Callback.formAssociatedCallback);
    }
};

pub const Definition = struct {
    name: []const u8,
    constructor: *js.Object,
    callbacks: std.EnumArray(Callback, Value) = .initFill(.undefined),
    /// Names of the attributes to be told of.
    observed: []const []const u8 = &.{},
    /// `disabledFeatures` has "shadow".
    no_shadow: bool = false,
    /// The same of "internals".
    no_internals: bool = false,
    /// Its elements are form controls.
    form_associated: bool = false,
    /// Elements being upgraded, one inside the other; `none` once the constructor has had it.
    stack: std.ArrayList(NodeId) = .empty,

    /// Take the callbacks from the prototype of the class. Rooted.
    fn look(d: *Definition, rt: *Runtime, proto: Value, of_forms: bool) Error!void {
        for (std.enums.values(Callback)) |k| {
            if (k.isOfForms() != of_forms) continue;
            const v = try bind.member(rt, proto, @tagName(k));
            if (v == .undefined) continue;
            if (!v.isCallable()) return rt.throwType("'{t}' is not a function", .{k});
            try rt.rootValue(v);
            d.callbacks.set(k, v);
        }
    }
};

pub const Registry = struct {
    /// For names and definitions, which last as long as the page.
    arena: ?std.heap.ArenaAllocator = null,
    list: std.ArrayList(*Definition) = .empty,
    /// Of `whenDefined`.
    waiting: std.ArrayList(Waiting) = .empty,
    defining: bool = false,
    queues: std.AutoHashMapUnmanaged(*js.Object, Queue) = .empty,
    reactions: std.ArrayList(Reaction) = .empty,
    /// Places in `reactions` that can be used again.
    spare: ?u32 = null,
    /// The parser waits for the element of a script; its attributes are not all there.
    parsing: bool = false,
    /// Elements with something queued by the calls that are under way, those of the innermost last.
    touched: std.ArrayList(NodeId) = .empty,
    /// The same outside any call, for the microtask.
    late: std.ArrayList(NodeId) = .empty,
    in_call: bool = false,
    /// That element, until it is in the tree.
    parsed: NodeId = none,
    /// The document's version when all in it that could be upgraded was.
    seen: ?u64 = null,

    const Queue = struct { first: u32, last: u32 };
    const Reaction = struct {
        definition: *Definition,
        /// Null: to be upgraded.
        what: ?Callback,
        args: [4]Value = @splat(.undefined),
        len: usize = 0,
        next: ?u32 = null,
    };

    const Waiting = struct { name: []const u8, promise: *js.Object };

    pub fn deinit(r: *Registry, w: *World) void {
        for (r.list.items) |d| d.stack.deinit(w.a);
        r.list.deinit(w.a);
        r.waiting.deinit(w.a);
        r.queues.deinit(w.a);
        r.touched.deinit(w.a);
        r.late.deinit(w.a);
        r.reactions.deinit(w.a);
        if (r.arena) |*a| a.deinit();
    }

    pub fn trace(r: *Registry, w: *World, h: *js.Heap) void {
        for ([_][]const NodeId{ r.touched.items, r.late.items }) |l| for (l) |id| w.keepTree(h, id);
        for (r.list.items) |d| {
            h.visit(&d.constructor.cell);
            for (d.callbacks.values) |v| h.visitValue(v);
        }
        for (r.waiting.items) |x| h.visit(&x.promise.cell);
        var it = r.queues.iterator();
        while (it.next()) |q| {
            h.visit(&q.key_ptr.*.cell);
            var at: ?u32 = q.value_ptr.first;
            while (at) |i| : (at = r.reactions.items[i].next) for (r.reactions.items[i].args) |v| h.visitValue(v);
        }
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

/// What the reactions queued from here on belong to. To be given to `end`.
pub const Call_ = struct { from: usize, outer: bool };

pub fn begin(w: *World) Call_ {
    const r = &w.custom;
    defer r.in_call = true;
    return .{ .from = r.touched.items.len, .outer = r.in_call };
}

/// Run what has been queued since `begin`, and what that brings.
pub fn end(w: *World, x: Call_) Error!void {
    const r = &w.custom;
    defer abandon(w, x);
    var i = x.from;
    while (i < r.touched.items.len) : (i += 1) try drain(w, r.touched.items[i]);
}

pub fn abandon(w: *World, x: Call_) void {
    w.custom.touched.shrinkRetainingCapacity(x.from);
    w.custom.in_call = x.outer;
}

fn runLate(rt: *Runtime, _: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const r = &w.custom;
    defer r.late.clearRetainingCapacity();
    var i: usize = 0;
    while (i < r.late.items.len) : (i += 1) try drain(w, r.late.items[i]);
    return .undefined;
}

/// The call since `begin` ended with `e`: what it queued runs all the same, unless a limit was broken.
fn failed(w: *World, x: Call_, e: Error) Error {
    if (e != error.Throw or w.custom.touched.items.len == x.from) {
        abandon(w, x);
        return e;
    }
    const thrown = w.rt.catchValue() catch |y| {
        abandon(w, x);
        return y;
    };
    w.rt.rootValue(thrown) catch |y| {
        abandon(w, x);
        return y;
    };
    end(w, x) catch |y| return y;
    return w.rt.throwValue(thrown);
}

/// `f` as a page calls it: the reactions to what it does run when it is through, even if it throws.
pub fn reacting(comptime f: js.NativeFn) js.NativeFn {
    return struct {
        fn call(rt: *Runtime, c: *const Call) Error!Value {
            const w = bind.ofRuntime(rt);
            defer w.noteWork();
            if (w.custom.list.items.len == 0) return f(rt, c);
            const x = begin(w);
            const v = f(rt, c) catch |e| return failed(w, x, e);
            if (w.custom.touched.items.len > x.from) try rt.rootValue(v);
            try end(w, x);
            return v;
        }
    }.call;
}

/// `f` with the nodes it goes past charged to the script.
fn charged(comptime f: js.NativeFn) js.NativeFn {
    return struct {
        fn call(rt: *Runtime, c: *const Call) Error!Value {
            defer bind.ofRuntime(rt).noteWork();
            return f(rt, c);
        }
    }.call;
}

/// The same for assigning to and deleting what an object has by name.
pub fn reactingExotic(comptime e: js.Exotic) js.Exotic {
    const X = struct {
        fn set(rt: *Runtime, o: *js.Object, k: js.Key, v: Value) Error!?bool {
            const w = bind.ofRuntime(rt);
            const x = begin(w);
            const done = e.set.?(rt, o, k, v) catch |y| return failed(w, x, y);
            try end(w, x);
            return done;
        }
        fn delete(rt: *Runtime, o: *js.Object, k: js.Key) Error!?bool {
            const w = bind.ofRuntime(rt);
            const x = begin(w);
            const done = e.delete.?(rt, o, k) catch |y| return failed(w, x, y);
            try end(w, x);
            return done;
        }
    };
    var out = e;
    if (e.set != null) out.set = X.set;
    if (e.delete != null) out.delete = X.delete;
    return out;
}

/// The interfaces with every method and setter as `reacting` makes it, and every getter `charged`.
pub fn reactingAll(comptime all: []const bind.Interface) [all.len]bind.Interface {
    @setEvalBranchQuota(1_000_000);
    var out: [all.len]bind.Interface = undefined;
    for (all, &out) |i, *o| {
        o.* = i;
        o.attributes = setters(i.attributes);
        o.methods = methods(i.methods);
        o.statics = methods(i.statics);
    }
    return out;
}

fn setters(comptime list: []const bind.Attribute) []const bind.Attribute {
    var out: [list.len]bind.Attribute = undefined;
    for (list, &out) |a, *o| {
        o.* = a;
        o.get = charged(a.get);
        if (a.set) |f| o.set = reacting(f);
    }
    const done = out;
    return &done;
}

fn methods(comptime list: []const bind.Method) []const bind.Method {
    var out: [list.len]bind.Method = undefined;
    for (list, &out) |m, *o| {
        o.* = m;
        // Web IDL gives these no CEReactions.
        o.f = if (std.mem.eql(u8, m.name, "click") or std.mem.eql(u8, m.name, "dispatchEvent")) charged(m.f) else reacting(m.f);
    }
    const done = out;
    return &done;
}

/// A reaction of `id`, to be run by `drain`.
fn enqueue(w: *World, id: NodeId, d: *Definition, what: ?Callback, args: []const Value) Error!void {
    if (what) |k| if (d.callbacks.get(k) == .undefined) return;
    const r = &w.custom;
    const o = (try w.wrap(id)).base.object;
    var x: Registry.Reaction = .{ .definition = d, .what = what, .len = args.len };
    @memcpy(x.args[0..args.len], args);
    try r.queues.ensureUnusedCapacity(w.a, 1);
    const i = r.spare orelse new: {
        try r.reactions.append(w.a, x);
        break :new @as(u32, @intCast(r.reactions.items.len - 1));
    };
    if (r.spare != null) r.spare = r.reactions.items[i].next;
    r.reactions.items[i] = x;
    const q = r.queues.getOrPutAssumeCapacity(o);
    if (q.found_existing) r.reactions.items[q.value_ptr.last].next = i else q.value_ptr.first = i;
    q.value_ptr.last = i;
    // Room for it first, and it is in the queue already: at worst it runs with the next one.
    if (r.in_call) return r.touched.append(w.a, id);
    try r.late.append(w.a, id);
    if (r.late.items.len > 1) return;
    const job = try js.function.newNative(w.rt, runLate, "", 0, 0, &.{});
    try w.rt.enqueue(.{ .kind = .host, .realm = w.rt.realm, .a = .{ .object = job } });
}

/// Take the oldest reaction off the queue of `o`.
fn next(r: *Registry, o: *js.Object) ?Registry.Reaction {
    const q = r.queues.getPtr(o) orelse return null;
    const i = q.first;
    const x = r.reactions.items[i];
    if (x.next) |n| q.first = n else _ = r.queues.remove(o);
    r.reactions.items[i].next = r.spare;
    r.spare = i;
    return x;
}

/// Run what is queued with `id`, and what comes to it meanwhile.
fn drain(w: *World, id: NodeId) Error!void {
    const r = &w.custom;
    if (r.queues.count() == 0 or id >= w.wraps.items.len) return;
    const o = (w.wraps.items[id] orelse return).base.object;
    const heap = &w.rt.heap;
    const m = heap.mark();
    defer heap.release(m);
    try heap.root(&o.cell);
    while (next(r, o)) |x| {
        const inner = heap.mark();
        defer heap.release(inner);
        for (x.args) |v| try w.rt.rootValue(v);
        if (x.what) |k| {
            _ = try w.callback(x.definition.callbacks.get(k), .{ .object = o }, x.args[0..x.len]);
        } else try upgrade(w, id, x.definition);
    }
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

/// A new element, made by its constructor; when that fails, one of unknown kind. Pinned.
pub fn create(w: *World, d: *Definition) Error!NodeId {
    const m = w.rt.heap.mark();
    defer w.rt.heap.release(m);
    // Nothing being upgraded is meant by a constructor called from here.
    const old = d.stack;
    d.stack = .empty;
    defer {
        d.stack.deinit(w.a);
        d.stack = old;
    }
    if (try build(w, d)) |o| {
        const wrap = bind.cast(world.Wrap, .{ .object = o });
        if (wrap == null or w.doc.get(wrap.?.id).kind != .element or w.doc.get(wrap.?.id).ns != .html) {
            try typeError(w, "The constructor of '{s}' did not return an HTML element", d.name);
        } else {
            const n = w.doc.get(wrap.?.id);
            if (n.attrs.len == 0 and n.first == none and n.parent == none and std.mem.eql(u8, n.data, d.name)) return w.pin(wrap.?.id);
            try w.report(try exception.create(w, .NotSupportedError, "The constructor gave the element attributes, children, a parent or another name"));
        }
    }
    const id = try w.pin(try node.grow(w, w.doc.createElement(.html, d.name)));
    const x = try w.wrap(id);
    x.custom_failed = true;
    _ = try x.base.object.setProto(w.rt, w.protos.get(.HTMLUnknownElement).?);
    return id;
}

fn typeError(w: *World, comptime fmt: []const u8, name: []const u8) Error!void {
    const e = w.rt.throwType(fmt, .{name});
    return if (e == error.Throw) w.report(try w.rt.catchValue()) else e;
}

/// The parser has come to an element of this name. HTML §13.2.6.1, "create an element for a token".
/// It is in `Registry.parsed` afterwards.
pub fn parsed(w: *World, name: []const u8, attrs: []const dom.Attr) Error!void {
    const r = &w.custom;
    const d = definitionOf(w, name) orelse return;
    try w.checkpoint();
    r.parsing = true;
    defer r.parsing = false;
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    const id = try create(w, d);
    r.parsed = id;
    const x = begin(w);
    errdefer abandon(w, x);
    for (attrs) |a| try element.setAttr(w, id, a.ns, a.name, a.value);
    try end(w, x);
}

fn upgrade(w: *World, id: NodeId, d: *Definition) Error!void {
    const rt = w.rt;
    const m = rt.heap.mark();
    defer rt.heap.release(m);
    const x = try w.wrap(id);
    if (x.custom != null or x.custom_failed) return;
    x.custom_failed = true;
    // Queued as things are before the constructor runs.
    var i: usize = 0;
    while (i < w.doc.get(id).attrs.len) : (i += 1) {
        const a = w.doc.get(id).attrs[i];
        if (a.ns == .none and isObserved(d, a.name)) try enqueueAttribute(w, id, d, a.name, null, a.value);
    }
    if (w.doc.isConnected(id)) try enqueue(w, id, d, .connectedCallback, &.{});
    try d.stack.append(w.a, id);
    const made = try build(w, d);
    _ = d.stack.pop();
    if (made != null and made.? == x.base.object) {
        x.custom_failed = false;
        x.custom = d;
        if (d.form_associated) {
            try associate(w, id);
            w.doc.associated.getPtr(id).?.ready = true;
            w.version += 1;
            try noteForm(w, id);
        }
        return;
    }
    while (next(&w.custom, x.base.object)) |_| {}
    if (made != null) try typeError(w, "The constructor of '{s}' returned another object", d.name);
}

// ---- form controls ----------------------------------------------------------------------------------------

fn associate(w: *World, id: NodeId) Error!void {
    const g = try w.doc.associated.getOrPut(w.doc.heap.?, id);
    if (g.found_existing) return;
    g.value_ptr.* = .{};
    w.version += 1;
}

/// Queue what a control is to be told of its form and of being switched off.
fn noteForm(w: *World, id: NodeId) Error!void {
    const d = w.doc;
    const c = customAt(w, id) orelse return;
    const form = d.ref(@import("forms.zig").formOf(d, id));
    const off = d.isDisabled(id);
    try w.worked();
    const x = d.associated.getPtr(id) orelse return;
    const was = x.*;
    x.* = .{ .form = form, .disabled = off, .ready = was.ready };
    const m = w.rt.heap.mark();
    defer w.rt.heap.release(m);
    if (d.deref(was.form) != d.deref(form)) {
        const v = try w.value(d.deref(form));
        try w.rt.rootValue(v);
        try enqueue(w, id, c, .formAssociatedCallback, &.{v});
    }
    if (was.disabled != off) try enqueue(w, id, c, .formDisabledCallback, &.{.{ .bool = off }});
}

/// The tree or an attribute has changed: controls may have another form, or be switched on or off.
pub fn noteForms(w: *World) Error!void {
    const d = w.doc;
    if (d.associated.count() == 0) return;
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    var it = d.associated.keyIterator();
    while (it.next()) |k| {
        try w.rt.tick(4);
        try w.pins.append(w.a, k.*);
    }
    const n = w.pins.items.len;
    for (m..n) |i| try noteForm(w, w.pins.items[i]);
}

pub fn formReset(w: *World, id: NodeId) Error!void {
    try enqueue(w, id, customAt(w, id) orelse return, .formResetCallback, &.{});
}

/// All custom elements from `first` to `last` and below, pinned.
fn gather(w: *World, first: NodeId, last: NodeId) Error!void {
    const d = w.doc;
    var top = first;
    while (top != none) : (top = if (top == last) none else d.get(top).next) {
        var x = top;
        while (x != none) : (x = d.nextInAll(x, top)) {
            try w.rt.tick(1);
            if (definitionFor(w, x) != null) _ = try w.pin(x);
        }
    }
}

/// The nodes from `first` to `last` were put in a document.
pub fn inserted(w: *World, first: NodeId, last: NodeId) Error!void {
    if (w.custom.list.items.len == 0) return;
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    try gather(w, first, last);
    const n = w.pins.items.len;
    // Other documents have no window, and so nothing to upgrade by.
    const ours = w.doc.isConnected(first);
    for (w.pins.items[m..n]) |id| {
        const d = definitionFor(w, id) orelse continue;
        const is = customAt(w, id) != null;
        if (is or ours) try enqueue(w, id, d, if (is) .connectedCallback else null, &.{});
    }
}

fn customAt(w: *const World, id: NodeId) ?*Definition {
    return if (id < w.wraps.items.len) if (w.wraps.items[id]) |x| x.custom else null else null;
}

/// The tree under `top` was taken out of a document.
pub fn removed(w: *World, top: NodeId) Error!void {
    if (w.custom.list.items.len == 0) return;
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    _ = try w.pin(top);
    try gather(w, top, top);
    const n = w.pins.items.len;
    for (w.pins.items[m + 1 .. n]) |id| if (customAt(w, id)) |d| try enqueue(w, id, d, .disconnectedCallback, &.{});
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
    for (w.pins.items[m + 3 .. n]) |id| if (customAt(w, id)) |d| try enqueue(w, id, d, .adoptedCallback, &args);
}

/// A copy of nodes, for the page itself, is complete.
pub fn copied(w: *World, top: NodeId) Error!void {
    if (w.custom.list.items.len > 0) try upgradeUnder(w, top);
}

/// Whether changes of this attribute are told to the element.
pub fn observes(w: *World, id: NodeId, name: []const u8) bool {
    if (w.custom.list.items.len == 0 or id >= w.wraps.items.len) return false;
    return isObserved((w.wraps.items[id] orelse return false).custom orelse return false, name);
}

fn isObserved(d: *const Definition, name: []const u8) bool {
    for (d.observed) |o| if (std.mem.eql(u8, o, name)) return true;
    return false;
}

pub fn tellAttribute(w: *World, id: NodeId, name: []const u8, old: ?[]const u8, new: ?[]const u8) Error!void {
    if (!observes(w, id, name)) return;
    try enqueueAttribute(w, id, customAt(w, id).?, name, old, new);
}

fn enqueueAttribute(w: *World, id: NodeId, d: *Definition, name: []const u8, old: ?[]const u8, new: ?[]const u8) Error!void {
    const rt = w.rt;
    const m = rt.heap.mark();
    defer rt.heap.release(m);
    var args: [4]Value = .{ try bind.name_(rt, name), .null, .null, .null };
    try rt.rootValue(args[0]);
    for ([_]?[]const u8{ old, new }, args[1..3]) |s, *v| if (s) |t| {
        v.* = try bind.string(rt, t);
        try rt.rootValue(v.*);
    };
    try enqueue(w, id, d, .attributeChangedCallback, &args);
}

/// Upgrade what the parser has put in the document since the last time.
pub fn upgradeAll(w: *World) Error!void {
    if (w.custom.list.items.len == 0 or w.custom.seen == w.version) return;
    w.custom.seen = w.version;
    const x = begin(w);
    errdefer abandon(w, x);
    try upgradeUnder(w, dom.Document.root);
    try end(w, x);
}

fn upgradeUnder(w: *World, top: NodeId) Error!void {
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    try gather(w, top, top);
    const n = w.pins.items.len;
    for (w.pins.items[m..n]) |id| if (definitionFor(w, id)) |d| if (customAt(w, id) == null) try enqueue(w, id, d, null, &.{});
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
        if (at.* == none) return rt.throwType("The element has been constructed already", .{});
        const x = try w.wrap(at.*);
        at.* = none;
        _ = try x.base.object.setProto(rt, proto);
        x.begun = true;
        // It can be asked about as a control while its constructor still runs.
        if (d.form_associated) try associate(w, x.id);
        return .{ .object = x.base.object };
    }
    const id = try w.pin(try node.grow(w, w.doc.createElement(.html, d.name)));
    const x = try w.wrap(id);
    _ = try x.base.object.setProto(rt, proto);
    x.custom = d;
    x.begun = true;
    if (d.form_associated) {
        try associate(w, id);
        w.doc.associated.getPtr(id).?.ready = true;
    }
    return .{ .object = x.base.object };
}

pub const isName = dom.isCustomName;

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
        try d.look(rt, proto, false);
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
        const without = try bind.member(rt, f, "disabledFeatures");
        if (without != .undefined) {
            var list: std.ArrayList(Value) = .empty;
            defer list.deinit(w.a);
            try bind.sequence(rt, without, &list);
            for (list.items) |v| {
                const s = try bind.text(rt, v);
                defer s.deinit();
                if (std.mem.eql(u8, s.s, "shadow")) d.no_shadow = true;
                if (std.mem.eql(u8, s.s, "internals")) d.no_internals = true;
            }
        }
        d.form_associated = rt.toBoolean(try bind.member(rt, f, "formAssociated"));
        if (d.form_associated) try d.look(rt, proto, true);
    }
    try r.list.append(w.a, d);
    // `reacting` leaves out the page's first definition.
    const x = begin(w);
    errdefer abandon(w, x);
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
    try end(w, x);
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
