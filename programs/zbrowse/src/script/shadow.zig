//! Shadow trees for scripts (DOM §4.8 and §4.2.2): `attachShadow`, `ShadowRoot`, slots and what is
//! assigned to them.

const std = @import("std");
const dom = @import("../html/dom.zig");
const Flat = @import("../html/flat.zig").Flat;
const bind = @import("bind.zig");
const collection = @import("collection.zig");
const cssom = @import("cssom.zig");
const custom = @import("custom.zig");
const element = @import("element.zig");
const events = @import("events.zig");
const exception = @import("exception.zig");
const handlers = @import("handlers.zig");
const markup = @import("markup.zig");
const node = @import("node.zig");
const observer = @import("observer.zig");
const world = @import("world.zig");
const js = bind.js;
const World = world.World;
const Value = js.Value;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;
const NodeId = dom.NodeId;
const Document = dom.Document;
const none = dom.none;

// ---- trees -------------------------------------------------------------------------------------------

/// Whether the tree topped by `root` is that of `id` or one around it: `root` is a
/// "shadow-including inclusive ancestor", or the top of one.
fn sees(d: *const Document, id: NodeId, root: NodeId) bool {
    var top = d.topOf(id);
    while (top != root) {
        const h = d.hostOf(top);
        if (h == none) return false;
        top = d.topOf(h);
    }
    return true;
}

/// DOM §4.8, "retarget": what `of` looks like from `to`, which may not see into its shadow tree.
pub fn retarget(d: *const Document, of: NodeId, to: NodeId) NodeId {
    if (d.shadows.count() == 0) return of;
    var x = of;
    while (true) {
        const top = d.topOf(x);
        const h = d.hostOf(top);
        if (h == none or sees(d, to, top)) return x;
        x = h;
    }
}

/// Whether `id` lies in a closed tree that `from` is outside of.
pub fn isHidden(d: *const Document, id: NodeId, from: NodeId) bool {
    var x = id;
    while (true) {
        const top = d.topOf(x);
        const h = d.hostOf(top);
        if (h == none or sees(d, from, top)) return false;
        if (d.shadows.get(h).?.closed) return true;
        x = h;
    }
}

pub fn isInShadow(d: *const Document, id: NodeId) bool {
    return d.shadows.count() > 0 and d.hostOf(d.topOf(id)) != none;
}

/// The slot that shows `id`; `none` for what is no child of an element with a shadow tree.
pub fn slotOf(d: *const Document, id: NodeId) NodeId {
    if (d.shadows.count() == 0) return none;
    const n = d.get(id);
    if (n.parent == none or n.kind != .element and n.kind != .text) return none;
    const s = d.shadows.get(n.parent) orelse return none;
    const want = if (n.kind == .element) d.attr(id, "slot") orelse "" else "";
    var x = d.nextInTree(s.root, s.root);
    while (x != none) : (x = d.nextInTree(x, s.root)) if (d.isHtml(x, .slot)) {
        if (!s.manual) {
            if (std.mem.eql(u8, d.attr(x, "name") orelse "", want)) return x;
        } else for (d.handed.get(x) orelse continue) |r| if (d.deref(r) == id) return x;
    };
    return none;
}

/// What an event passes on its way out, and what the user takes to be around `id`: the slot that
/// shows it, the parent, or the element its tree belongs to.
pub fn above(d: *const Document, id: NodeId) NodeId {
    const s = slotOf(d, id);
    if (s != none) return s;
    const p = d.get(id).parent;
    if (p == none) return none;
    const h = d.hostOf(p);
    return if (h != none) h else p;
}

pub fn within(d: *const Document, id: NodeId, top: NodeId) bool {
    var x = id;
    while (x != none) : ({ d.walked(); x = above(d, x); }) if (x == top) return true;
    return false;
}

// ---- slots -------------------------------------------------------------------------------------------

/// The nodes assigned to `slot`, in order.
fn assigned(w: *World, slot: NodeId, out: *std.ArrayList(NodeId)) Error!void {
    const d = w.doc;
    const host = d.hostOf(d.topOf(slot));
    if (host == none) return;
    const s = d.shadows.get(host).?;
    if (s.manual) {
        for (d.handed.get(slot) orelse return) |r| {
            const x = d.deref(r);
            if (x != none and d.get(x).parent == host) try out.append(w.a, x);
        }
        return;
    }
    const name = d.attr(slot, "name") orelse "";
    var x = d.nextInTree(s.root, s.root);
    while (x != none) : (x = d.nextInTree(x, s.root)) {
        try w.rt.tick(1);
        if (d.isHtml(x, .slot) and std.mem.eql(u8, d.attr(x, "name") orelse "", name)) break;
    }
    if (x != slot) return;
    var c = d.get(host).first;
    while (c != none) : (c = d.get(c).next) {
        try w.rt.tick(1);
        const want = switch (d.get(c).kind) {
            .element => d.attr(c, "slot") orelse "",
            .text => "",
            else => continue,
        };
        if (std.mem.eql(u8, want, name)) try out.append(w.a, c);
    }
}

/// The same with slots among them replaced by what they show, and what the slot itself holds when
/// nothing is assigned.
fn flattened(w: *World, slot: NodeId, out: *std.ArrayList(NodeId), depth: usize) Error!void {
    if (!isInShadow(w.doc, slot) or depth > 64) return;
    var own: std.ArrayList(NodeId) = .empty;
    defer own.deinit(w.a);
    try assigned(w, slot, &own);
    if (own.items.len == 0) {
        var c = w.doc.get(slot).first;
        while (c != none) : (c = w.doc.get(c).next) {
            const k = w.doc.get(c).kind;
            if (k == .element or k == .text) try own.append(w.a, c);
        }
    }
    for (own.items) |x| {
        if (w.doc.isHtml(x, .slot) and isInShadow(w.doc, x)) try flattened(w, x, out, depth + 1) else try out.append(w.a, x);
    }
}

/// "Signal a slot change": it is told with the mutations.
fn signal(w: *World, slot: NodeId) Error!void {
    const r = w.doc.ref(slot);
    try w.rt.tick(w.slots_changed.items.len / 4);
    for (w.slots_changed.items) |x| if (std.meta.eql(x, r)) return;
    try w.slots_changed.append(w.a, r);
    try observer.queue(w);
}

/// Send the events that are due. After the mutation observers have been called.
pub fn tellSlots(w: *World) Error!void {
    if (w.slots_changed.items.len == 0) return;
    const list = try w.a.dupe(dom.Ref, w.slots_changed.items);
    defer w.a.free(list);
    w.slots_changed.clearRetainingCapacity();
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    for (list) |r| _ = try w.pin(w.doc.deref(r));
    for (m..w.pins.items.len) |i| {
        const id = w.pins.items[i];
        if (id == none) continue;
        const roots = w.rt.heap.mark();
        defer w.rt.heap.release(roots);
        const e = try events.create(w, .Event, "slotchange", .{ .bubbles = true });
        _ = try events.dispatch(w, e, (try w.wrap(id)).base.object);
    }
}

/// A child has come to `parent`, or is about to go.
pub fn childChanged(w: *World, parent: NodeId, child: NodeId) Error!void {
    const d = w.doc;
    if (d.shadows.count() == 0) return;
    const s = slotOf(d, child);
    try w.worked();
    if (s != none) return signal(w, s);
    // A slot that shows its own children tells of them.
    if (!d.isHtml(parent, .slot) or !isInShadow(d, parent)) return;
    var list: std.ArrayList(NodeId) = .empty;
    defer list.deinit(w.a);
    try assigned(w, parent, &list);
    if (list.items.len == 0) try signal(w, parent);
}

/// What the slots of a shadow tree show, before a slot in it comes, goes or changes its name.
pub const Before = struct {
    root: NodeId = none,
    slots: std.ArrayList(One) = .empty,

    const One = struct { slot: NodeId, hash: u64 };

    pub fn deinit(b: *Before, w: *World) void {
        b.slots.deinit(w.a);
        b.* = .{};
    }
};

fn hashOf(w: *World, slot: NodeId) Error!u64 {
    var list: std.ArrayList(NodeId) = .empty;
    defer list.deinit(w.a);
    try assigned(w, slot, &list);
    return if (list.items.len == 0) 0 else std.hash.Wyhash.hash(1, std.mem.sliceAsBytes(list.items));
}

fn note(w: *World, top: NodeId, out: *Before) Error!void {
    var x = top;
    while (x != none) : (x = w.doc.nextInTree(x, top)) {
        try w.rt.tick(1);
        if (w.doc.isHtml(x, .slot)) try out.slots.append(w.a, .{ .slot = x, .hash = try hashOf(w, x) });
    }
}

/// `at` is in the tree that changes, `moving` what comes or goes, or `none`.
pub fn before(w: *World, at: NodeId, moving: NodeId) Error!Before {
    const d = w.doc;
    var b: Before = .{};
    if (d.shadows.count() == 0) return b;
    const root = d.topOf(at);
    const host = d.hostOf(root);
    if (host == none or d.get(host).first == none) return b;
    if (moving != none) {
        var x = moving;
        while (x != none and !d.isHtml(x, .slot)) : (x = d.nextInTree(x, moving)) try w.rt.tick(1);
        if (x == none) return b;
    }
    errdefer b.deinit(w);
    b.root = root;
    try note(w, root, &b);
    return b;
}

pub fn after(w: *World, b: *Before) Error!void {
    defer b.deinit(w);
    if (b.root == none) return;
    var now: Before = .{};
    defer now.deinit(w);
    try note(w, b.root, &now);
    try w.rt.tick(b.slots.items.len *| now.slots.items.len);
    for (now.slots.items) |x| {
        const was = for (b.slots.items) |y| {
            if (y.slot == x.slot) break y.hash;
        } else 0;
        if (was != x.hash) try signal(w, x.slot);
    }
    // Those that have gone show nothing any more.
    for (b.slots.items) |y| if (y.hash != 0) {
        for (now.slots.items) |x| {
            if (y.slot == x.slot) break;
        } else try signal(w, y.slot);
    };
}

/// The attribute `slot` of a child, or the name of a slot, is about to change or has changed.
pub fn isAboutSlots(w: *const World, id: NodeId, name: []const u8) enum { no, child, slot } {
    const d = w.doc;
    if (d.shadows.count() == 0) return .no;
    if (std.mem.eql(u8, name, "slot")) return if (d.shadowOf(d.get(id).parent) != none) .child else .no;
    return if (std.mem.eql(u8, name, "name") and d.isHtml(id, .slot) and isInShadow(d, id)) .slot else .no;
}

const Slot = enum { assignedNodes, assignedElements };

fn thisSlot(rt: *Runtime, c: *const Call) Error!NodeId {
    const id = try element.this(rt, c);
    return if (bind.ofRuntime(rt).doc.isHtml(id, .slot)) id else rt.throwType("Illegal invocation", .{});
}

fn slotNodes(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try thisSlot(rt, c);
    const deep = try bind.flag(rt, c.arg(0), "flatten");
    var list: std.ArrayList(NodeId) = .empty;
    defer list.deinit(w.a);
    if (deep) try flattened(w, id, &list, 0) else try assigned(w, id, &list);
    const out = try rt.newArray(&.{});
    try rt.heap.root(&out.cell);
    var n: u32 = 0;
    for (list.items) |x| {
        if (c.native().magic == @intFromEnum(Slot.assignedElements) and w.doc.get(x).kind != .element) continue;
        try out.put(rt, .{ .index = n }, try w.value(x), .all);
        n += 1;
    }
    return .{ .object = out };
}

fn assign(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const d = w.doc;
    const id = try thisSlot(rt, c);
    for (c.args) |v| {
        const x = bind.cast(world.Wrap, v) orelse return rt.throwType("The argument is not of type 'Element' or 'Text'", .{});
        const k = d.get(x.id).kind;
        if (k != .element and k != .text) return rt.throwType("The argument is not of type 'Element' or 'Text'", .{});
    }
    var b = try before(w, id, none);
    errdefer b.deinit(w);
    const h = d.heap.?;
    // A node is in one slot at most, and once in it.
    var all = d.handed.valueIterator();
    var list: std.ArrayList(dom.Ref) = .empty;
    defer list.deinit(w.a);
    for (c.args) |v| {
        const r = d.ref(bind.cast(world.Wrap, v).?.id);
        for (list.items) |x| {
            if (std.meta.eql(x, r)) break;
        } else try list.append(w.a, r);
    }
    while (all.next()) |have| {
        try rt.tick(1 + have.len * list.items.len);
        for (have.*) |*x| for (list.items) |r| if (std.meta.eql(x.*, r)) {
            x.* = .{};
        };
    }
    try d.handed.ensureUnusedCapacity(h, 1);
    const own = try h.dupe(dom.Ref, list.items);
    const g = d.handed.getOrPutAssumeCapacity(id);
    if (g.found_existing) h.free(g.value_ptr.*);
    g.value_ptr.* = own;
    w.version += 1;
    try after(w, &b);
    return .undefined;
}

fn assignedSlot(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const s = slotOf(w.doc, try node.this(rt, c));
    // Found only through an open tree.
    if (s == none or w.doc.shadows.get(w.doc.hostOf(w.doc.topOf(s))).?.closed) return .null;
    return w.value(s);
}

// ---- making them ---------------------------------------------------------------------------------------

/// DOM §4.8, "attach a shadow root".
pub fn attach(w: *World, id: NodeId, s: dom.Shadow) Error!NodeId {
    const d = w.doc;
    const n = d.get(id);
    if (!d.mayHaveShadow(id)) return exception.throw(w, .NotSupportedError, "This element does not support attachShadow", .{});
    if (custom.definitionOf(w, n.data)) |x| if (x.no_shadow) return exception.throw(w, .NotSupportedError, "attachShadow is disabled by disabledFeatures", .{});
    if (d.shadows.getPtr(id)) |had| {
        if (!had.declared or had.closed != s.closed) return exception.throw(w, .NotSupportedError, "The element has a shadow root already", .{});
        had.declared = false;
        had.internal = true;
        // Emptying it may make other trees, and that moves this table.
        const root = try w.pin(had.root);
        try node.replaceAll(w, root, none);
        return root;
    }
    var own = s;
    own.internal = (try w.wrap(id)).begun;
    const root = try w.pin(try node.grow(w, d.addShadow(id, own)));
    w.version += 1;
    return root;
}

fn attachShadow(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    try bind.need(rt, c, 1);
    const o = c.args[0];
    if (!o.isNullish() and o != .object) return rt.throwType("parameter 1 is not of type 'ShadowRootInit'", .{});
    var s: dom.Shadow = .{ .root = none };
    s.clonable = try bind.flag(rt, o, "clonable");
    s.delegates_focus = try bind.flag(rt, o, "delegatesFocus");
    const mode = try bind.member(rt, o, "mode");
    if (mode == .undefined) return rt.throwType("Failed to read the 'mode' property: Required member is undefined", .{});
    const t = try bind.text(rt, mode);
    defer t.deinit();
    s.closed = std.mem.eql(u8, t.s, "closed");
    if (!s.closed and !std.mem.eql(u8, t.s, "open")) return rt.throwType("The provided value '{s}' is not a valid enum value of type ShadowRootMode", .{t.s[0..@min(t.s.len, 100)]});
    s.serializable = try bind.flag(rt, o, "serializable");
    const how = try bind.member(rt, o, "slotAssignment");
    if (how != .undefined) {
        const x = try bind.text(rt, how);
        defer x.deinit();
        s.manual = std.mem.eql(u8, x.s, "manual");
        if (!s.manual and !std.mem.eql(u8, x.s, "named")) return rt.throwType("The provided value '{s}' is not a valid enum value of type SlotAssignmentMode", .{x.s[0..@min(x.s.len, 100)]});
    }
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    return w.value(try attach(w, id, s));
}

fn shadowRoot(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const s = w.doc.shadows.get(try element.this(rt, c)) orelse return .null;
    return if (s.closed) .null else w.value(s.root);
}

// ---- ShadowRoot -------------------------------------------------------------------------------------------

const Get = enum { mode, host, delegatesFocus, slotAssignment, clonable, serializable, activeElement, innerHTML };

fn this(rt: *Runtime, c: *const Call) Error!NodeId {
    const id = try node.this(rt, c);
    return if (bind.ofRuntime(rt).doc.hostOf(id) != none) id else rt.throwType("Illegal invocation", .{});
}

fn get(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const d = w.doc;
    const id = try this(rt, c);
    const host = d.hostOf(id);
    const s = d.shadows.get(host).?;
    return switch (@as(Get, @enumFromInt(c.native().magic))) {
        .mode => bind.name_(rt, if (s.closed) "closed" else "open"),
        .host => w.value(host),
        .delegatesFocus => bind.boolean(s.delegates_focus),
        .slotAssignment => bind.name_(rt, if (s.manual) "manual" else "named"),
        .clonable => bind.boolean(s.clonable),
        .serializable => bind.boolean(s.serializable),
        .activeElement => w.value(activeIn(d, id)),
        .innerHTML => blk: {
            const x = try markup.write(w, id, false);
            defer w.a.free(x);
            break :blk bind.string(rt, x);
        },
    };
}

/// The focused element as the tree topped by `root` sees it; `none` when the focus is not in it.
pub fn activeIn(d: *const Document, root: NodeId) NodeId {
    const f = d.deref(d.focus);
    if (f == none or !d.isConnected(f)) return none;
    const x = retarget(d, f, root);
    return if (d.topOf(x) == root) x else none;
}

fn setHtml(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try this(rt, c);
    const t = try bind.textOrEmpty(rt, c.arg(0));
    defer t.deinit();
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    try node.replaceAll(w, id, if (t.s.len > 0) try markup.read(w, t.s, w.doc.hostOf(id), .{}) else none);
    return .undefined;
}

/// Of every fragment.
fn getElementById(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const top = try node.this(rt, c);
    try bind.need(rt, c, 1);
    const t = try bind.text(rt, c.args[0]);
    defer t.deinit();
    if (t.s.len == 0) return .null;
    var x = w.doc.nextInTree(top, top);
    while (x != none) : (x = w.doc.nextInTree(x, top)) {
        try rt.tick(1);
        if (w.doc.get(x).attrs.len > 0) if (w.doc.attr(x, "id")) |v| if (std.mem.eql(u8, v, t.s)) return w.value(x);
    }
    return .null;
}

fn getter(comptime g: Get) bind.Attribute {
    return .{ .name = @tagName(g), .get = get, .magic = @intFromEnum(g) };
}

pub const fragment_methods = [_]bind.Method{.{ .name = "getElementById", .f = getElementById, .len = 1 }};
pub const element_methods = [_]bind.Method{.{ .name = "attachShadow", .f = attachShadow, .len = 1 }};
pub const element_attributes = [_]bind.Attribute{.{ .name = "shadowRoot", .get = shadowRoot }};
/// Of elements and texts.
pub const slottable = [_]bind.Attribute{.{ .name = "assignedSlot", .get = assignedSlot }};
pub const slot_methods = [_]bind.Method{
    .{ .name = "assignedNodes", .f = slotNodes, .magic = @intFromEnum(Slot.assignedNodes) },
    .{ .name = "assignedElements", .f = slotNodes, .magic = @intFromEnum(Slot.assignedElements) },
    .{ .name = "assign", .f = assign },
};

pub const interfaces = [_]bind.Interface{.{
    .id = .ShadowRoot,
    .parent = .DocumentFragment,
    .attributes = &([_]bind.Attribute{
        getter(.mode),
        getter(.host),
        getter(.delegatesFocus),
        getter(.slotAssignment),
        getter(.clonable),
        getter(.serializable),
        getter(.activeElement),
        .{ .name = "innerHTML", .get = get, .set = setHtml, .magic = @intFromEnum(Get.innerHTML) },
    } ++ cssom.tree_attributes ++ handlers.for_slots),
    .methods = &(@import("window.zig").tree_methods ++ markup.tree_methods),
}};
