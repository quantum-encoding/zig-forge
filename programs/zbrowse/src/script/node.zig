//! `Node`, `CharacterData` and `Text`, and what the standard calls the mixins of parents and
//! children. DOM standard §4.

const std = @import("std");
const dom = @import("../html/dom.zig");
const bind = @import("bind.zig");
const collection = @import("collection.zig");
const element = @import("element.zig");
const forms = @import("forms.zig");
const exception = @import("exception.zig");
const geometry = @import("geometry.zig");
const handlers = @import("handlers.zig");
const select = @import("select.zig");
const window = @import("window.zig");
const world = @import("world.zig");
const js = bind.js;
const World = world.World;
const Value = js.Value;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;
const NodeId = dom.NodeId;
const none = dom.none;
const observer = @import("observer.zig");
const animation = @import("animation.zig");
const custom = @import("custom.zig");
const range = @import("range.zig");
const attr = @import("attr.zig");
const cssom = @import("cssom.zig");
const shadow = @import("shadow.zig");

/// The node `this` stands for.
pub fn this(rt: *Runtime, c: *const Call) Error!NodeId {
    return (try bind.self(world.Wrap, rt, c)).id;
}

fn thisKind(rt: *Runtime, c: *const Call, comptime ok: fn (dom.Kind) bool) Error!NodeId {
    const id = try this(rt, c);
    if (!ok(bind.ofRuntime(rt).doc.get(id).kind)) return rt.throwType("Illegal invocation", .{});
    return id;
}

fn isText(k: dom.Kind) bool {
    return k == .text or k == .comment or k == .pi;
}
fn isOnlyText(k: dom.Kind) bool {
    return k == .text;
}
fn isParent(k: dom.Kind) bool {
    return k == .element or k == .document or k == .fragment;
}

pub fn argument(rt: *Runtime, v: Value) Error!NodeId {
    return (bind.cast(world.Wrap, v) orelse return rt.throwType("The argument is not of type 'Node'", .{})).id;
}

/// Errors of the document as a script sees them.
pub fn grow(w: *World, r: anytype) Error!@typeInfo(@TypeOf(r)).error_union.payload {
    return r catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooManyNodes => w.rt.throwRange("The page has too many nodes", .{}),
    };
}

// ---- changing the tree --------------------------------------------------------------------------------

/// For `validate`: every child makes room.
const everything: NodeId = none - 1;

/// "Ensure pre-insertion validity". `replaced` is the child that makes room, if any.
pub fn validate(w: *World, parent: NodeId, node: NodeId, before: NodeId, replaced: NodeId) Error!void {
    const d = w.doc;
    const p = d.get(parent);
    const n = d.get(node);
    if (!isParent(p.kind)) return exception.throw(w, .HierarchyRequestError, "This node type does not support children", .{});
    // Templates count: their contents may not hold the template.
    // With nothing in it, shadow tree included, it can only be the parent itself, and that spares most insertions the walk.
    const holds_nothing = n.first == none and n.content == none and d.shadowOf(node) == none;
    if (holds_nothing and parent == node) return exception.throw(w, .HierarchyRequestError, "The new child contains the parent", .{});
    var up = if (holds_nothing) none else parent;
    while (up != none) : (up = if (d.get(up).parent != none) d.get(up).parent else d.get(up).host) {
        try w.rt.tick(1);
        if (up == node) return exception.throw(w, .HierarchyRequestError, "The new child contains the parent", .{});
    }
    const ref = if (replaced != none and replaced != everything) replaced else before;
    if (ref != none and d.get(ref).parent != parent) return exception.throw(w, .NotFoundError, "The reference node is not a child of this node", .{});
    if (n.kind == .document or (n.kind == .text and p.kind == .document) or (n.kind == .doctype and p.kind != .document))
        return exception.throw(w, .HierarchyRequestError, "This node may not be inserted here", .{});
    if (p.kind != .document) return;

    // A document has one element and one doctype, in that order.
    var elements: usize = @intFromBool(n.kind == .element);
    var doctypes: usize = @intFromBool(n.kind == .doctype);
    if (n.kind == .fragment) {
        var c = n.first;
        while (c != none) : ({ d.walked(); c = d.get(c).next; }) switch (d.get(c).kind) {
            .element => elements += 1,
            .text => elements += 2,
            else => {},
        };
    }
    if (elements + doctypes == 0) return;
    const bringing_element = elements > 0;
    var passed = false;
    var c = p.first;
    while (c != none) : ({ d.walked(); c = d.get(c).next; }) {
        if (c == ref) passed = true;
        if (c == replaced or replaced == everything) continue;
        switch (d.get(c).kind) {
            .element => {
                elements += 1;
                if (!bringing_element and !passed) doctypes += 1;
            },
            .doctype => {
                doctypes += 1;
                if (bringing_element and passed) elements += 1;
            },
            else => {},
        }
    }
    if ((bringing_element and elements > 1) or (!bringing_element and doctypes > 1))
        return exception.throw(w, .HierarchyRequestError, "A document has one element and one doctype before it", .{});
}

/// `id` is about to be taken out of its parent.
fn leave(w: *World, id: NodeId) Error!void {
    try shadow.childChanged(w, w.doc.get(id).parent, id);
    try range.leaving(w, id);
    try forms.leaving(w, id);
}

pub fn remove(w: *World, id: NodeId) Error!void {
    const n = w.doc.get(id);
    if (n.parent == none) return;
    if (observer.isWatched(w)) try observer.children(w, n.parent, &.{}, &.{id}, n.prev, n.next);
    const was = w.doc.isInDocument(id);
    var slots = try shadow.before(w, id, id);
    errdefer slots.deinit(w);
    try leave(w, id);
    if (w.more_documents) {
        // This may make a node, and that moves the others.
        const o = try documentOf(w, id);
        w.doc.get(id).owner = o;
    }
    w.doc.detach(id);
    w.version += 1;
    try shadow.after(w, &slots);
    if (was and w.doc.controls.count() > 0) try forms.regroup(w, id);
    if (was) try custom.removed(w, id);
    try custom.noteForms(w);
}

/// The document `id` belongs to, whether it is in its tree or not.
pub fn documentOf(w: *World, id: NodeId) Error!NodeId {
    if (!w.more_documents) return dom.Document.root;
    var top = try root(w, id);
    var in_template = false;
    while (w.doc.get(top).host != none) {
        in_template = in_template or w.doc.hostOf(top) == none;
        top = try root(w, w.doc.get(top).host);
    }
    const d = if (w.doc.get(top).kind == .document) top else w.doc.get(top).owner;
    return if (in_template) inertOf(w, d) else d;
}

/// Whether `id` is in the contents of a template, at any depth.
fn inTemplate(w: *World, id: NodeId) Error!bool {
    var top = try root(w, id);
    while (true) {
        const h = w.doc.hostOf(top);
        if (h == none) return w.doc.get(top).host != none;
        top = try root(w, h);
    }
}

/// Whether `id` belongs to the page's own document, in its tree or not.
pub fn isOfPage(w: *World, id: NodeId) Error!bool {
    return try documentOf(w, id) == dom.Document.root and !try inTemplate(w, id);
}

/// HTML, "appropriate template contents owner document": nothing in it runs or loads.
pub fn inertOf(w: *World, d: NodeId) Error!NodeId {
    if (w.doc.get(d).content != none) return w.doc.get(d).content;
    const x = try grow(w, w.doc.create(.{ .kind = .document }));
    w.doc.get(x).content = x;
    w.doc.get(d).content = x;
    w.more_documents = true;
    return x;
}

fn childrenOf(w: *World, parent: NodeId, out: *std.ArrayList(NodeId)) Error!void {
    var c = w.doc.get(parent).first;
    while (c != none) : (c = w.doc.get(c).next) try out.append(w.a, c);
}

/// Insert a node, or the children of a fragment, that `validate` has passed.
fn place(w: *World, parent: NodeId, node: NodeId, before: NodeId) Error!void {
    return placeFor(w, parent, node, before, &.{});
}

/// The same, where `replaced` were taken out to make room.
fn placeFor(w: *World, parent: NodeId, node: NodeId, before: NodeId, replaced: []const NodeId) Error!void {
    const d = w.doc;
    var added: std.ArrayList(NodeId) = .empty;
    defer added.deinit(w.a);
    const watched = observer.isWatched(w);
    const moved = d.get(node).kind != .fragment and d.get(node).parent != none and d.isInDocument(node);
    if (watched) if (d.get(node).kind == .fragment) {
        try childrenOf(w, node, &added);
        try observer.children(w, node, &.{}, added.items, none, none);
    } else {
        try added.append(w.a, node);
        const n = d.get(node);
        if (n.parent != none) try observer.children(w, n.parent, &.{}, added.items, n.prev, n.next);
    };
    const parts = d.get(node).kind == .fragment;
    // Only custom elements hear of a change of document.
    const adopts = w.more_documents and w.custom.list.items.len > 0 and !parts;
    const from = if (adopts) try documentOf(w, node) else none;
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    // The node may be all that keeps the document it comes from.
    for ([_]NodeId{ parent, node, before, from }) |x| if (x != none) {
        _ = try w.pin(x);
    };
    const first = if (parts) d.get(node).first else node;
    const last = if (parts) d.get(node).last else node;
    var count: u32 = 0;
    var from_slots = if (parts) shadow.Before{} else try shadow.before(w, node, node);
    errdefer from_slots.deinit(w);
    var to_slots = try shadow.before(w, parent, node);
    errdefer to_slots.deinit(w);
    if (parts) {
        while (d.get(node).first != none) {
            try w.rt.tick(1);
            const c = d.get(node).first;
            try leave(w, c);
            d.detach(c);
            count += 1;
            d.insert(parent, c, before);
        }
    } else {
        try leave(w, node);
        d.detach(node);
        d.insert(parent, node, before);
        count = 1;
    }
    w.version += 1;
    try shadow.after(w, &from_slots);
    try shadow.after(w, &to_slots);
    if (d.shadows.count() > 0) {
        var c = first;
        while (c != none) : (c = if (c == last) none else d.get(c).next) try shadow.childChanged(w, parent, c);
    }
    try range.arrived(w, parent, first, count);
    if (first != none) try forms.arrived(w, first, last);
    if (first != none and d.has_autofocus) try @import("input.zig").arrived(w, first, last);
    if (watched) try observer.children(w, parent, added.items, replaced, if (first == none) (if (before == none) d.get(parent).last else d.get(before).prev) else d.get(first).prev, before);
    if (moved) try custom.removed(w, node);
    if (adopts) try custom.adopted(w, node, from, try documentOf(w, parent));
    if (w.custom.list.items.len > 0 and first != none and d.isInDocument(parent)) try custom.inserted(w, first, last);
    try custom.noteForms(w);
    // A script may take out again what was put in, and `last` with it.
    if ((w.loose_scripts or d.isHtml(parent, .script) and !d.get(parent).script.started) and d.isConnected(parent) and (first == none or d.get(first).parent == parent and d.get(last).parent == parent)) try runScripts(w, parent, first, last);
}

/// Prepare the scripts among what was just put in, once all of it is there. Each may move the rest.
fn runScripts(w: *World, parent: NodeId, first: NodeId, last: NodeId) Error!void {
    const d = w.doc;
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    if (d.isHtml(parent, .script)) _ = try w.pin(parent);
    var top = first;
    while (top != none) : (top = if (top == last) none else d.get(top).next) {
        var x = top;
        while (x != none) : (x = d.nextInAll(x, top)) {
            try w.rt.tick(1);
            if (d.isHtml(x, .script) and !d.get(x).script.started) _ = try w.pin(x);
        }
    }
    const n = w.pins.items.len;
    for (m..n) |i| {
        try w.worked();
        try @import("loader.zig").prepare(w, w.pins.items[i], null);
    }
}

pub fn insert(w: *World, parent: NodeId, node: NodeId, before_in: NodeId) Error!void {
    try validate(w, parent, node, before_in, none);
    const before = if (before_in == node) w.doc.get(node).next else before_in;
    try place(w, parent, node, before);
}

/// Put `node`, or nothing, in the place of all children. The caller has pinned it.
pub fn replaceAll(w: *World, parent: NodeId, node: NodeId) Error!void {
    if (node != none) try validate(w, parent, node, none, everything);
    var old: std.ArrayList(NodeId) = .empty;
    defer old.deinit(w.a);
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    const tell = w.custom.list.items.len > 0 and w.doc.isInDocument(parent);
    if (tell) {
        try childrenOf(w, parent, &old);
        try w.pins.appendSlice(w.a, old.items);
    }
    const empty = node == none or w.doc.get(node).kind == .fragment and w.doc.get(node).first == none;
    if (observer.isWatched(w)) {
        if (!tell) try childrenOf(w, parent, &old);
        if (!tell) try w.pins.appendSlice(w.a, old.items);
        // Told before they go, or with what takes their place.
        if (empty) try observer.children(w, parent, &.{}, old.items, none, none) else try observer.leaving(w, parent, old.items);
    }
    try removeChildren(w, parent);
    if (tell) for (old.items) |x| if (w.doc.get(x).parent == none and x != node) try custom.removed(w, x);
    if (!empty) return placeFor(w, parent, node, none, old.items);
    try custom.noteForms(w);
}

fn removeChildren(w: *World, parent: NodeId) Error!void {
    const owner = try documentOf(w, parent);
    var slots = try shadow.before(w, parent, none);
    errdefer slots.deinit(w);
    while (w.doc.get(parent).first != none) {
        try w.rt.tick(1);
        try w.worked();
        w.doc.get(w.doc.get(parent).first).owner = owner;
        try leave(w, w.doc.get(parent).first);
        w.doc.detach(w.doc.get(parent).first);
    }
    w.version += 1;
    try shadow.after(w, &slots);
}

/// Nodes and strings as one node. The result is pinned by the caller's bracket.
fn gather(w: *World, args: []const Value) Error!NodeId {
    const d = w.doc;
    if (args.len == 1) return one(w, args[0]);
    const f = try w.pin(try grow(w, d.create(.{ .kind = .fragment })));
    for (args) |v| {
        const x = try one(w, v);
        try validate(w, f, x, none, none);
        try place(w, f, x, none);
    }
    return f;
}

fn one(w: *World, v: Value) Error!NodeId {
    if (bind.cast(world.Wrap, v)) |x| return w.pin(x.id);
    const t = try bind.text(w.rt, v);
    defer t.deinit();
    return w.pin(try grow(w, w.doc.createData(.text, t.s)));
}

// ---- Node ----------------------------------------------------------------------------------------------

const Get = enum { nodeType, nodeName, isConnected, ownerDocument, parentNode, parentElement, firstChild, lastChild, previousSibling, nextSibling, nodeValue, textContent };

pub fn nameOf(w: *World, id: NodeId) Error!Value {
    const n = w.doc.get(id);
    return switch (n.kind) {
        .text => bind.name_(w.rt, if (n.extra.len > 0) "#cdata-section" else "#text"),
        .comment => bind.name_(w.rt, "#comment"),
        .document => bind.name_(w.rt, "#document"),
        .fragment => bind.name_(w.rt, "#document-fragment"),
        .doctype, .pi => bind.name_(w.rt, n.data),
        .element => {
            if (n.extra2.len > 0) {
                const s = try std.mem.concat(w.a, u8, &.{ n.extra2, ":", n.data });
                defer w.a.free(s);
                if (n.ns == .html) for (s) |*ch| {
                    ch.* = std.ascii.toUpper(ch.*);
                };
                return bind.name_(w.rt, s);
            }
            if (n.ns != .html) return bind.name_(w.rt, n.data);
            var buf: [64]u8 = undefined;
            if (n.data.len <= buf.len) return bind.name_(w.rt, std.ascii.upperString(&buf, n.data));
            const s = try std.ascii.allocUpperString(w.a, n.data);
            defer w.a.free(s);
            return bind.string(w.rt, s);
        },
        .free => unreachable,
    };
}

fn root(w: *World, id: NodeId) Error!NodeId {
    var x = id;
    while (w.doc.get(x).parent != none) : (x = w.doc.get(x).parent) try w.rt.tick(1);
    return x;
}

fn get(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try this(rt, c);
    const n = w.doc.get(id);
    switch (@as(Get, @enumFromInt(c.native().magic))) {
        .nodeType => return bind.number(@as(u32, switch (n.kind) {
            .element => 1,
            .text => if (n.extra.len > 0) 4 else 3,
            .pi => 7,
            .comment => 8,
            .document => 9,
            .doctype => 10,
            .fragment => 11,
            .free => unreachable,
        })),
        .nodeName => return nameOf(w, id),
        .isConnected => return bind.boolean(w.doc.isInDocument(id)),
        .ownerDocument => {
            if (n.kind == .document) return .null;
            return w.value(try documentOf(w, id));
        },
        .parentNode => return w.value(n.parent),
        .parentElement => return if (n.parent != none and w.doc.get(n.parent).kind == .element) w.value(n.parent) else .null,
        .firstChild => return w.value(n.first),
        .lastChild => return w.value(n.last),
        .previousSibling => return w.value(n.prev),
        .nextSibling => return w.value(n.next),
        .nodeValue => return dataOf(w, id),
        .textContent => {
            if (!isParent(n.kind)) return dataOf(w, id);
            if (n.kind == .document) return .null;
            const s = try w.doc.textContent(id, w.a);
            defer w.a.free(s);
            try rt.tick(s.len / 8);
            return bind.string(rt, s);
        },
    }
}

fn dataOf(w: *World, id: NodeId) Error!Value {
    const n = w.doc.get(id);
    return if (isText(n.kind)) bind.string(w.rt, content(n)) else .null;
}

/// DOM §4.4, "locate a namespace". `prefix` is empty for the default one.
pub fn locate(w: *World, id: NodeId, prefix: []const u8) Error!?[]const u8 {
    const d = w.doc;
    const eql = std.mem.eql;
    var x = id;
    while (x != none and d.get(x).kind == .element) : (x = d.get(x).parent) {
        const n = d.get(x);
        try w.rt.tick(1 + n.attrs.len);
        if (eql(u8, prefix, "xml")) return d.attrUri(.xml);
        if (eql(u8, prefix, "xmlns")) return d.attrUri(.xmlns);
        const uri = element.spaceOf(n);
        if (uri.len > 0 and eql(u8, n.extra2, prefix)) return uri;
        for (n.attrs) |a| if (a.ns == .xmlns and eql(u8, a.name, if (prefix.len == 0) "xmlns" else prefix)) return if (a.value.len > 0) a.value else null;
    }
    return null;
}

pub fn locatePrefix(w: *World, id: NodeId, uri: []const u8) Error!?[]const u8 {
    const d = w.doc;
    var x = id;
    while (x != none and d.get(x).kind == .element) : (x = d.get(x).parent) {
        const n = d.get(x);
        try w.rt.tick(1 + n.attrs.len);
        if (n.extra2.len > 0 and std.mem.eql(u8, element.spaceOf(n), uri)) return n.extra2;
        for (n.attrs) |a| if (a.ns == .xmlns and !std.mem.eql(u8, a.name, "xmlns") and std.mem.eql(u8, a.value, uri)) return a.name;
    }
    return null;
}

const Lookup = enum { lookupNamespaceURI, lookupPrefix, isDefaultNamespace };

fn lookup(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const d = w.doc;
    var id = try this(rt, c);
    try bind.need(rt, c, 1);
    switch (d.get(id).kind) {
        .element => {},
        .document => {
            id = d.get(id).first;
            while (id != none and d.get(id).kind != .element) : (d.walked()) id = d.get(id).next;
        },
        .doctype, .fragment => id = none,
        else => id = d.get(id).parent,
    }
    const t: bind.Text = try bind.optionalText(rt, c.args[0]) orelse .{ .s = "", .a = w.a };
    defer t.deinit();
    switch (@as(Lookup, @enumFromInt(c.native().magic))) {
        .lookupNamespaceURI => return if (try locate(w, id, t.s)) |s| bind.string(rt, s) else .null,
        .lookupPrefix => return if (t.s.len > 0) if (try locatePrefix(w, id, t.s)) |s| bind.string(rt, s) else .null else .null,
        .isDefaultNamespace => return bind.boolean(std.mem.eql(u8, try locate(w, id, "") orelse "", t.s)),
    }
}

fn baseUri(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    return window.baseOf(w, try documentOf(w, try this(rt, c)));
}

/// The text of a node: a processing instruction keeps its target in `data`.
fn content(n: *const dom.Node) []const u8 {
    return if (n.kind == .pi) n.extra else n.data;
}

pub fn setContent(w: *World, id: NodeId, s: []const u8) Error!void {
    if (w.ranges.items.len == 0) return replaceText(w, id, s, 0, 0, 0);
    return replaceText(w, id, s, 0, @intCast(units16(content(w.doc.get(id)))), @intCast(units16(s)));
}

/// The same where only `count` units from `at` on change, into `new` units.
pub fn replaceText(w: *World, id: NodeId, s: []const u8, at: u32, count: u32, new: u32) Error!void {
    try w.rt.tick(s.len / 8 + w.ranges.items.len);
    try observer.data(w, id, content(w.doc.get(id)));
    try grow(w, if (w.doc.get(id).kind == .pi) w.doc.setExtra(id, s) else w.doc.setData(id, s));
    w.version += 1;
    range.edited(w, id, at, count, new);
}

fn set(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try this(rt, c);
    const t = try bind.textOrEmpty(rt, if (c.arg(0) == .undefined) .null else c.arg(0));
    defer t.deinit();
    const kind = w.doc.get(id).kind;
    if (isText(kind)) {
        try setContent(w, id, t.s);
    } else if (c.native().magic == @intFromEnum(Get.textContent) and (kind == .element or kind == .fragment)) {
        const m = w.pins.items.len;
        defer w.pins.shrinkRetainingCapacity(m);
        const new = if (t.s.len > 0) try w.pin(try grow(w, w.doc.createData(.text, t.s))) else none;
        try replaceAll(w, id, new);
    }
    return .undefined;
}

const Change = enum { appendChild, insertBefore, replaceChild, removeChild };

fn change(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try this(rt, c);
    const what: Change = @enumFromInt(c.native().magic);
    try bind.need(rt, c, if (what == .insertBefore or what == .replaceChild) 2 else 1);
    const x = try argument(rt, c.args[0]);
    switch (what) {
        .appendChild => try insert(w, id, x, none),
        .insertBefore => try insert(w, id, x, if (c.args[1].isNullish()) none else try argument(rt, c.args[1])),
        .removeChild => {
            if (w.doc.get(x).parent != id) return exception.throw(w, .NotFoundError, "The node to be removed is not a child of this node", .{});
            try remove(w, x);
        },
        .replaceChild => {
            const old = try argument(rt, c.args[1]);
            try validate(w, id, x, none, old);
            try replace(w, id, old, x);
            return c.args[1];
        },
    }
    return c.args[0];
}

/// DOM §4.2.3, "replace", for a change that is known to be valid. `x` may be `old`.
pub fn replace(w: *World, parent: NodeId, old: NodeId, x: NodeId) Error!void {
    const d = w.doc;
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    for ([_]NodeId{ parent, old, x }) |id| _ = try w.pin(id);
    const next = d.get(old).next;
    const before = if (next == x and next != none) d.get(x).next else next;
    if (before != none) _ = try w.pin(before);
    if (d.get(x).kind != .fragment) try remove(w, x);
    var gone: []const NodeId = &.{};
    if (d.get(old).parent == parent) {
        gone = &.{old};
        if (observer.isWatched(w)) try observer.leaving(w, parent, gone);
        const was = d.isInDocument(old);
        var slots = try shadow.before(w, old, old);
        errdefer slots.deinit(w);
        try leave(w, old);
        const o = try documentOf(w, old);
        d.get(old).owner = o;
        d.detach(old);
        w.version += 1;
        try shadow.after(w, &slots);
        if (was) try custom.removed(w, old);
        try custom.noteForms(w);
    }
    // Reactions of custom elements may have moved things meanwhile.
    try validate(w, parent, x, before, none);
    try placeFor(w, parent, x, before, gone);
}

const Ask = enum { hasChildNodes, contains, isSameNode, isEqualNode, getRootNode, compareDocumentPosition };

fn ask(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const d = w.doc;
    const id = try this(rt, c);
    const what: Ask = @enumFromInt(c.native().magic);
    switch (what) {
        .hasChildNodes => return bind.boolean(d.get(id).first != none),
        .getRootNode => return w.value(if (try bind.flag(rt, c.arg(0), "composed")) d.outermost(id) else try root(w, id)),
        else => {},
    }
    if (c.arg(0).isNullish() and what != .compareDocumentPosition) return bind.boolean(false);
    const other = try argument(rt, c.arg(0));
    switch (what) {
        .isSameNode => return bind.boolean(other == id),
        .contains => {
            var x = other;
            while (x != none and x != id) : (x = d.get(x).parent) try rt.tick(1);
            return bind.boolean(x == id);
        },
        .isEqualNode => return bind.boolean(try equal(w, id, other)),
        .compareDocumentPosition => return bind.number(try compare(w, id, other)),
        .hasChildNodes, .getRootNode => unreachable,
    }
}

fn sameNode(a: *const dom.Node, b: *const dom.Node) bool {
    const eql = std.mem.eql;
    if (a.kind != b.kind or a.ns != b.ns or a.attrs.len != b.attrs.len) return false;
    if (!eql(u8, a.data, b.data) or !eql(u8, a.extra, b.extra) or !eql(u8, a.extra2, b.extra2)) return false;
    for (a.attrs) |x| {
        for (b.attrs) |y| {
            if (x.ns == y.ns and eql(u8, x.name, y.name) and eql(u8, x.value, y.value)) break;
        } else return false;
    }
    return true;
}

fn equal(w: *World, a: NodeId, b: NodeId) Error!bool {
    const d = w.doc;
    var x = a;
    var y = b;
    while (true) {
        const p = d.get(x);
        const q = d.get(y);
        try w.rt.tick(1 + p.attrs.len * q.attrs.len + p.data.len / 8);
        if (!sameNode(p, q) or (p.first == none) != (q.first == none)) return false;
        if (p.first != none) {
            x = p.first;
            y = q.first;
            continue;
        }
        while (x != a and d.get(x).next == none and d.get(y).next == none) {
            d.walked();
            x = d.get(x).parent;
            y = d.get(y).parent;
        }
        if (x == a) return true;
        x = d.get(x).next;
        y = d.get(y).next;
        if (x == none or y == none) return false;
    }
}

/// DOCUMENT_POSITION_… of `other` as seen from `id`.
pub fn compare(w: *World, id: NodeId, other: NodeId) Error!u32 {
    const d = w.doc;
    if (id == other) return 0;
    const depth = struct {
        fn f(x: *World, start: NodeId) Error!usize {
            var n: usize = 0;
            var i = start;
            while (x.doc.get(i).parent != none) : (i = x.doc.get(i).parent) {
                try x.rt.tick(1);
                n += 1;
            }
            return n;
        }
    }.f;
    var a = id;
    var b = other;
    const da = try depth(w, a);
    const db = try depth(w, b);
    for (0..da -| db) |_| a = d.get(a).parent;
    for (0..db -| da) |_| b = d.get(b).parent;
    // 8 contains, 16 contained by, 2 preceding, 4 following
    if (a == b) return if (da > db) 8 | 2 else 16 | 4;
    while (d.get(a).parent != d.get(b).parent) {
        d.walked();
        a = d.get(a).parent;
        b = d.get(b).parent;
    }
    // Apart; the order need only be the same each time.
    if (d.get(a).parent == none) return 1 | 32 | @as(u32, if (b < a) 2 else 4);
    var x = d.get(a).next;
    while (x != none) : (x = d.get(x).next) {
        try w.rt.tick(1);
        if (x == b) return 4;
    }
    return 2;
}

fn cloneNode(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try this(rt, c);
    if (w.doc.hostOf(id) != none) return exception.throw(w, .NotSupportedError, "A shadow root cannot be cloned", .{});
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    const owner = if (w.doc.get(id).kind == .document) dom.Document.root else try documentOf(w, id);
    const new = try clone(w, w.doc, id, rt.toBoolean(c.arg(0)));
    if (w.doc.get(id).kind == .document) w.more_documents = true;
    w.doc.get(new).owner = owner;
    // What is in a template belongs to a document of its own, where nothing is upgraded.
    if (owner == dom.Document.root and !try inTemplate(w, id)) try custom.copied(w, new);
    return w.value(new);
}

/// Copy a node, and with `deep` all in it, from `from`, which may be another document. The copy is
/// pinned. Template contents are copied with their template.
pub fn clone(w: *World, from: *const dom.Document, src: NodeId, deep: bool) Error!NodeId {
    const Pair = struct { src: NodeId, copy: NodeId };
    const top = try w.pin(try grow(w, w.doc.copyNode(from, src)));
    if (w.doc.isHtml(top, .script)) w.loose_scripts = true;
    const states = from == @as(*const dom.Document, w.doc) and w.doc.controls.count() > 0;
    if (states) try forms.cloned(w, src, top);
    var todo: std.ArrayList(Pair) = .empty;
    defer todo.deinit(w.a);
    if (deep) try todo.append(w.a, .{ .src = src, .copy = top });
    if (try cloneShadow(w, from, src, top)) |s| try todo.append(w.a, .{ .src = s[0], .copy = s[1] });
    while (todo.pop()) |p| {
        const inside = from.get(p.src).content;
        if (inside != none and w.doc.get(p.copy).content != none) try todo.append(w.a, .{ .src = inside, .copy = w.doc.get(p.copy).content });
        // Walk down and up again without a stack: markup may be nested as deep as a script likes.
        var s = p.src;
        var t = p.copy;
        while (true) {
            if (from.get(s).first != none) {
                s = from.get(s).first;
            } else {
                while (s != p.src and from.get(s).next == none) {
                    s = from.get(s).parent;
                    t = w.doc.get(t).parent;
                }
                if (s == p.src) break;
                s = from.get(s).next;
                t = w.doc.get(t).parent;
            }
            try w.rt.tick(4);
            const n = try grow(w, w.doc.copyNode(from, s));
            if (w.doc.isHtml(n, .script)) w.loose_scripts = true;
            if (states) try forms.cloned(w, s, n);
            w.doc.append(t, n);
            t = n;
            const c = from.get(s).content;
            if (c != none and w.doc.get(n).content != none) try todo.append(w.a, .{ .src = c, .copy = w.doc.get(n).content });
            if (try cloneShadow(w, from, s, n)) |x| try todo.append(w.a, .{ .src = x[0], .copy = x[1] });
        }
    }
    return top;
}

/// A shadow tree goes with its element when it was made to. Gives the old root and the new.
fn cloneShadow(w: *World, from: *const dom.Document, src: NodeId, copy: NodeId) Error!?[2]NodeId {
    if (from.shadows.count() == 0) return null;
    var s = from.shadows.get(src) orelse return null;
    // What comes from the parser's own document is moved here, not copied.
    if (!s.clonable and from == w.doc) return null;
    const old = s.root;
    s.root = try grow(w, w.doc.create(.{ .kind = .fragment, .host = copy }));
    const new = s.root;
    w.doc.shadows.put(w.doc.heap.?, copy, s) catch |e| {
        w.doc.destroy(new);
        return e;
    };
    return .{ old, new };
}

fn normalize(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const d = w.doc;
    const top = try this(rt, c);
    var x = d.nextInTree(top, top);
    while (x != none) {
        try rt.tick(1);
        if (d.get(x).kind != .text or d.get(x).extra.len > 0) {
            x = d.nextInTree(x, top);
            continue;
        }
        if (d.get(x).data.len == 0) {
            const next = d.nextSkippingChildren(x, top);
            try remove(w, x);
            x = next;
            continue;
        }
        while (d.get(x).next != none and d.get(d.get(x).next).kind == .text and d.get(d.get(x).next).extra.len == 0) {
            try rt.tick(1);
            // Without text it is only taken out, which leaves a place in it where it was.
            if (d.get(d.get(x).next).data.len == 0) try remove(w, d.get(x).next) else try absorb(w, x, d.get(x).next);
        }
        x = d.nextInTree(x, top);
    }
    return .undefined;
}

/// Give text `x` what the text after it says, and take that one out.
fn absorb(w: *World, x: NodeId, y: NodeId) Error!void {
    const d = w.doc;
    try w.rt.tick(d.get(y).data.len / 8);
    const at: u32 = @intCast(units16(d.get(x).data));
    if (d.get(y).data.len > 0) {
        const s = try std.mem.concat(w.a, u8, &.{ d.get(x).data, d.get(y).data });
        defer w.a.free(s);
        try replaceText(w, x, s, at, 0, 0);
    }
    try range.joined(w, y, x, at);
    try remove(w, y);
}

/// HTML, "merge with the next text node".
pub fn join(w: *World, x: NodeId) Error!void {
    const next = w.doc.get(x).next;
    if (w.doc.get(x).kind == .text and next != none and w.doc.get(next).kind == .text) try absorb(w, x, next);
}

// ---- mixins ---------------------------------------------------------------------------------------------

const Mix = enum { append, prepend, replaceChildren, before, after, replaceWith, remove };

pub fn mix(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const d = w.doc;
    const id = try this(rt, c);
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    const what: Mix = @enumFromInt(c.native().magic);
    switch (what) {
        .remove => {
            try remove(w, id);
            return .undefined;
        },
        else => {},
    }
    // What becomes text does so first: that may run a script, and nothing after it does.
    const args = try w.a.dupe(Value, c.args);
    defer w.a.free(args);
    for (args) |*v| {
        if (bind.cast(world.Wrap, v.*) == null) v.* = .str(try rt.toStr(v.*));
        try rt.rootValue(v.*);
    }
    switch (what) {
        .remove => unreachable,
        .append, .prepend, .replaceChildren => {
            if (!isParent(d.get(id).kind)) return rt.throwType("Illegal invocation", .{});
            const x = try gather(w, args);
            if (what == .replaceChildren) try replaceAll(w, id, x) else try insert(w, id, x, if (what == .prepend) d.get(id).first else none);
            return .undefined;
        },
        .before, .after, .replaceWith => {},
    }
    const parent = d.get(id).parent;
    if (parent == none) return .undefined;
    // The arguments may hold `id` itself, which then leaves it.
    _ = try w.pin(parent);
    // The nearest sibling that is not itself among the arguments.
    var near = if (what == .before) d.get(id).prev else d.get(id).next;
    while (near != none) : (near = if (what == .before) d.get(near).prev else d.get(near).next) {
        try rt.tick(args.len);
        for (args) |v| {
            if (bind.cast(world.Wrap, v)) |x| if (x.id == near) break;
        } else break;
    }
    const x = try gather(w, args);
    switch (what) {
        .before => try insert(w, parent, x, if (near == none) d.get(parent).first else d.get(near).next),
        .after => try insert(w, parent, x, near),
        .replaceWith => if (d.get(id).parent == parent) {
            try validate(w, parent, x, none, id);
            if (x != id) {
                try remove(w, id);
                try place(w, parent, x, near);
            }
        } else try insert(w, parent, x, near),
        else => unreachable,
    }
    return .undefined;
}

fn mixin(comptime what: Mix) bind.Method {
    return .{ .name = @tagName(what), .f = mix, .magic = @intFromEnum(what) };
}

pub const child_methods = [_]bind.Method{ mixin(.before), mixin(.after), mixin(.replaceWith), mixin(.remove) };
pub const parent_methods = [_]bind.Method{ mixin(.append), mixin(.prepend), mixin(.replaceChildren) };

// ---- CharacterData ----------------------------------------------------------------------------------------

/// Bytes of `s` before its UTF-16 unit `at`, which is at most its length. A place inside a
/// surrogate pair counts as the one before it: the page's text is UTF-8 and has no halves.
pub fn byteAt(s: []const u8, at: usize) usize {
    var units: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        units += if (n == 4) 2 else 1;
        if (units > at) return i;
        i = @min(i + n, s.len);
    }
    return s.len;
}

pub fn units16(s: []const u8) usize {
    var n: usize = 0;
    for (s) |b| {
        if (b & 0xc0 != 0x80) n += 1;
        if (b >= 0xf0) n += 1;
    }
    return n;
}

const Edit = enum { data, length, substringData, appendData, insertData, deleteData, replaceData };

fn edit(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try thisKind(rt, c, isText);
    const what: Edit = @enumFromInt(c.native().magic);
    try bind.need(rt, c, switch (what) {
        .data, .length => 0,
        .appendData => 1,
        .substringData, .insertData, .deleteData => 2,
        .replaceData => 3,
    });
    const has_range = what != .data and what != .length and what != .appendData;
    const at: usize = if (has_range) try rt.toUint32(c.args[0]) else 0;
    const count: usize = if (what == .substringData or what == .deleteData or what == .replaceData) try rt.toUint32(c.args[1]) else 0;
    const new: ?bind.Text = switch (what) {
        .appendData => try bind.text(rt, c.arg(0)),
        .insertData => try bind.text(rt, c.arg(1)),
        .replaceData => try bind.text(rt, c.arg(2)),
        else => null,
    };
    defer if (new) |t| t.deinit();
    // The conversions above may have run a script, so the text is looked at only now.
    const s = content(w.doc.get(id));
    try rt.tick(s.len / 8);
    const len = units16(s);
    if (what == .length) return bind.number(len);
    if (what == .data) return bind.string(rt, s);
    if (at > len) return exception.throw(w, .IndexSizeError, "The offset {d} is larger than the node's length ({d})", .{ at, len });
    const from = if (what == .appendData) s.len else byteAt(s, at);
    const to = if (what == .appendData) s.len else byteAt(s, @min(at + count, len));
    if (what == .substringData) return bind.string(rt, s[from..to]);
    const out = try std.mem.concat(w.a, u8, &.{ s[0..from], if (new) |t| t.s else "", s[to..] });
    defer w.a.free(out);
    try replaceText(w, id, out, @intCast(if (what == .appendData) len else at), @intCast(if (what == .appendData) 0 else @min(count, len - at)), if (new) |t| @intCast(units16(t.s)) else 0);
    return .undefined;
}

fn setData(rt: *Runtime, c: *const Call) Error!Value {
    const id = try thisKind(rt, c, isText);
    const t = try bind.textOrEmpty(rt, c.arg(0));
    defer t.deinit();
    try setContent(bind.ofRuntime(rt), id, t.s);
    return .undefined;
}

fn splitText(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try thisKind(rt, c, isOnlyText);
    try bind.need(rt, c, 1);
    return w.value(try split(w, id, try rt.toUint32(c.args[0])));
}

pub fn split(w: *World, id: NodeId, at: u32) Error!NodeId {
    const s = w.doc.get(id).data;
    const len: u32 = @intCast(units16(s));
    if (at > len) return exception.throw(w, .IndexSizeError, "The offset is larger than the node's length", .{});
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    const cut = byteAt(s, at);
    const new = try w.pin(try grow(w, w.doc.createData(.text, s[cut..])));
    const head = try w.a.dupe(u8, w.doc.get(id).data[0..cut]);
    defer w.a.free(head);
    const o = try documentOf(w, id);
    w.doc.get(new).owner = o;
    const n = w.doc.get(id);
    if (n.parent != none) {
        try place(w, n.parent, new, n.next);
        try range.cut(w, id, at, new);
    }
    try replaceText(w, id, head, at, len - at, 0);
    // The object keeps it when nothing else does.
    _ = try w.wrap(new);
    return new;
}

fn wholeText(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const d = w.doc;
    var x = try thisKind(rt, c, isOnlyText);
    while (d.get(x).prev != none and d.get(d.get(x).prev).kind == .text) : (x = d.get(x).prev) try rt.tick(1);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(w.a);
    while (x != none and d.get(x).kind == .text) : (x = d.get(x).next) {
        try rt.tick(1 + d.get(x).data.len / 8);
        try out.appendSlice(w.a, d.get(x).data);
    }
    return bind.string(rt, out.items);
}

fn constructData(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const kind: dom.Kind = @enumFromInt(c.native().magic);
    const proto = try bind.protoFor(w, c, switch (kind) {
        .text => .Text,
        .comment => .Comment,
        .document => .Document,
        else => .DocumentFragment,
    });
    if (kind == .document) w.more_documents = true;
    try rt.heap.root(&proto.cell);
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    const id = if (kind == .fragment or kind == .document) try w.pin(try grow(w, w.doc.create(.{ .kind = kind }))) else blk: {
        const t: bind.Text = if (c.arg(0) == .undefined) .{ .s = "", .a = w.a } else try bind.text(rt, c.arg(0));
        defer t.deinit();
        break :blk try w.pin(try grow(w, w.doc.createData(kind, t.s)));
    };
    if (kind == .document) try grow(w, w.doc.setExtra(id, "application/xml"));
    const x = try w.wrap(id);
    if (x.base.object.proto != proto) _ = try x.base.object.setProto(rt, proto);
    return .{ .object = x.base.object };
}

const TypeGet = enum { name, publicId, systemId };

fn typeGet(rt: *Runtime, c: *const Call) Error!Value {
    const n = bind.ofRuntime(rt).doc.get(try thisKind(rt, c, isDoctype));
    return bind.string(rt, switch (@as(TypeGet, @enumFromInt(c.native().magic))) {
        .name => n.data,
        .publicId => n.extra,
        .systemId => n.extra2,
    });
}

fn targetOf(rt: *Runtime, c: *const Call) Error!Value {
    return bind.string(rt, bind.ofRuntime(rt).doc.get(try thisKind(rt, c, isPi)).data);
}

fn isPi(k: dom.Kind) bool {
    return k == .pi;
}

fn isDoctype(k: dom.Kind) bool {
    return k == .doctype;
}

pub const doctype_attributes = attributes(TypeGet, typeGet, &.{ "name", "publicId", "systemId" });

// ---- tables -----------------------------------------------------------------------------------------------

fn attributes(comptime E: type, comptime getter: js.NativeFn, comptime names: []const []const u8) []const bind.Attribute {
    var out: [names.len]bind.Attribute = undefined;
    for (names, 0..) |n, i| out[i] = .{ .name = n, .get = getter, .magic = @intFromEnum(@field(E, n)) };
    const list = out;
    return &list;
}

fn methods(comptime E: type, comptime f: js.NativeFn, comptime names: []const struct { []const u8, u32 }) []const bind.Method {
    var out: [names.len]bind.Method = undefined;
    for (names, 0..) |n, i| out[i] = .{ .name = n[0], .f = f, .len = n[1], .magic = @intFromEnum(@field(E, n[0])) };
    const list = out;
    return &list;
}

pub const interfaces = [_]bind.Interface{
    .{
        .id = .Node,
        .parent = .EventTarget,
        .attributes = attributes(Get, get, &.{ "nodeType", "nodeName", "isConnected", "ownerDocument", "parentNode", "parentElement", "firstChild", "lastChild", "previousSibling", "nextSibling" }) ++ [_]bind.Attribute{
            .{ .name = "childNodes", .get = collection.childNodes },
            .{ .name = "baseURI", .get = baseUri },
            .{ .name = "nodeValue", .get = get, .set = set, .magic = @intFromEnum(Get.nodeValue) },
            .{ .name = "textContent", .get = get, .set = set, .magic = @intFromEnum(Get.textContent) },
        },
        .methods = methods(Change, change, &.{ .{ "appendChild", 1 }, .{ "insertBefore", 2 }, .{ "replaceChild", 2 }, .{ "removeChild", 1 } }) ++
            methods(Ask, ask, &.{ .{ "hasChildNodes", 0 }, .{ "contains", 1 }, .{ "isSameNode", 1 }, .{ "isEqualNode", 1 }, .{ "getRootNode", 0 }, .{ "compareDocumentPosition", 1 } }) ++
            methods(Lookup, lookup, &.{ .{ "lookupNamespaceURI", 1 }, .{ "lookupPrefix", 1 }, .{ "isDefaultNamespace", 1 } }) ++
            [_]bind.Method{ .{ .name = "cloneNode", .f = cloneNode }, .{ .name = "normalize", .f = normalize } },
        .constants = &.{
            .{ "ELEMENT_NODE", 1 },       .{ "ATTRIBUTE_NODE", 2 },          .{ "TEXT_NODE", 3 },
            .{ "CDATA_SECTION_NODE", 4 }, .{ "ENTITY_REFERENCE_NODE", 5 },   .{ "ENTITY_NODE", 6 },
            .{ "PROCESSING_INSTRUCTION_NODE", 7 }, .{ "COMMENT_NODE", 8 },   .{ "DOCUMENT_NODE", 9 },
            .{ "DOCUMENT_TYPE_NODE", 10 }, .{ "DOCUMENT_FRAGMENT_NODE", 11 }, .{ "NOTATION_NODE", 12 },
            .{ "DOCUMENT_POSITION_DISCONNECTED", 1 }, .{ "DOCUMENT_POSITION_PRECEDING", 2 }, .{ "DOCUMENT_POSITION_FOLLOWING", 4 },
            .{ "DOCUMENT_POSITION_CONTAINS", 8 }, .{ "DOCUMENT_POSITION_CONTAINED_BY", 16 }, .{ "DOCUMENT_POSITION_IMPLEMENTATION_SPECIFIC", 32 },
        },
    },
    .{
        .id = .CharacterData,
        .parent = .Node,
        .attributes = &[_]bind.Attribute{
            .{ .name = "data", .get = edit, .set = setData, .magic = @intFromEnum(Edit.data) },
            .{ .name = "length", .get = edit, .magic = @intFromEnum(Edit.length) },
        } ++ collection.sibling_attributes,
        .methods = methods(Edit, edit, &.{ .{ "substringData", 2 }, .{ "appendData", 1 }, .{ "insertData", 2 }, .{ "deleteData", 2 }, .{ "replaceData", 3 } }) ++ child_methods,
    },
    .{
        .id = .Text,
        .parent = .CharacterData,
        .construct = constructData,
        .construct_magic = @intFromEnum(dom.Kind.text),
        .attributes = &([_]bind.Attribute{.{ .name = "wholeText", .get = wholeText }} ++ shadow.slottable),
        .methods = &.{.{ .name = "splitText", .f = splitText, .len = 1 }},
    },
    .{ .id = .CDATASection, .parent = .Text },
    .{ .id = .Comment, .parent = .CharacterData, .construct = constructData, .construct_magic = @intFromEnum(dom.Kind.comment) },
    .{ .id = .ProcessingInstruction, .parent = .CharacterData, .attributes = &.{.{ .name = "target", .get = targetOf }} },
    .{ .id = .DocumentType, .parent = .Node, .attributes = doctype_attributes, .methods = &child_methods },
    .{ .id = .DocumentFragment, .parent = .Node, .construct = constructData, .construct_magic = @intFromEnum(dom.Kind.fragment), .attributes = &collection.parent_attributes, .methods = &(parent_methods ++ select.parent_methods ++ shadow.fragment_methods) },
    .{ .id = .Document, .parent = .Node, .construct = constructData, .construct_magic = @intFromEnum(dom.Kind.document), .attributes = &(collection.parent_attributes ++ cssom.document_attributes ++ element.document_attributes ++ handlers.for_document ++ window.document_attributes), .methods = &(parent_methods ++ select.parent_methods ++ collection.search_methods ++ element.document_methods ++ window.document_methods ++ window.tree_methods ++ animation.document_methods ++ range.document_methods ++ attr.document_methods), .statics = &@import("markup.zig").document_statics },
    .{ .id = .HTMLDocument, .parent = .Document },
    .{
        .id = .Element,
        .parent = .Node,
        .attributes = &(attr.element_attributes ++ collection.parent_attributes ++ collection.sibling_attributes ++ element.attributes ++ geometry.attributes ++ shadow.element_attributes ++ shadow.slottable ++ @import("reflect.zig").of(.Element)[0..].*),
        .methods = &(attr.element_methods ++ parent_methods ++ child_methods ++ select.parent_methods ++ select.element_methods ++ collection.search_methods ++ element.methods ++ geometry.methods ++ animation.element_methods ++ shadow.element_methods ++ @import("markup.zig").tree_methods),
    },
};
