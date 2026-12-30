//! The flat tree (CSS Scoping 1, §3): what is styled and shown. A shadow tree stands in the place
//! of the children of its element, and each slot shows the children assigned to it.
//!
//! Worked out once for a document that has shadow trees. Without any, the tree is the document's.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("dom.zig");
const Document = dom.Document;
const NodeId = dom.NodeId;
const none = dom.none;

pub const Flat = struct {
    doc: *const Document,
    /// There are shadow trees.
    active: bool = false,
    slot_of: std.AutoHashMapUnmanaged(NodeId, NodeId) = .empty,
    /// The first node in each slot that has any, and the one after each.
    first_in: std.AutoHashMapUnmanaged(NodeId, NodeId) = .empty,
    next_in: std.AutoHashMapUnmanaged(NodeId, NodeId) = .empty,

    pub fn build(a: Allocator, doc: *const Document) Allocator.Error!Flat {
        var f: Flat = .{ .doc = doc, .active = doc.shadows.count() > 0 };
        if (!f.active) return f;
        errdefer f.deinit(a);
        var names: std.StringHashMapUnmanaged(NodeId) = .empty;
        defer names.deinit(a);
        var last: std.AutoHashMapUnmanaged(NodeId, NodeId) = .empty;
        defer last.deinit(a);
        var it = doc.shadows.iterator();
        while (it.next()) |e| {
            const host = e.key_ptr.*;
            const root = e.value_ptr.root;
            if (e.value_ptr.manual) {
                var x = doc.nextInTree(root, root);
                while (x != none) : (x = doc.nextInTree(x, root)) {
                    if (!doc.isHtml(x, .slot)) continue;
                    for (doc.handed.get(x) orelse continue) |r| {
                        const c = doc.deref(r);
                        if (c != none and doc.get(c).parent == host and !f.slot_of.contains(c)) try f.assign(a, &last, x, c);
                    }
                }
                continue;
            }
            if (doc.get(host).first == none) continue;
            // The first slot of a name has all that ask for the name.
            names.clearRetainingCapacity();
            var x = doc.nextInTree(root, root);
            while (x != none) : (x = doc.nextInTree(x, root)) if (doc.isHtml(x, .slot)) {
                const g = try names.getOrPut(a, doc.attr(x, "name") orelse "");
                if (!g.found_existing) g.value_ptr.* = x;
            };
            if (names.count() == 0) continue;
            var c = doc.get(host).first;
            while (c != none) : (c = doc.get(c).next) {
                const want = switch (doc.get(c).kind) {
                    .element => doc.attr(c, "slot") orelse "",
                    .text => "",
                    else => continue,
                };
                try f.assign(a, &last, names.get(want) orelse continue, c);
            }
        }
        return f;
    }

    fn assign(f: *Flat, a: Allocator, last: *std.AutoHashMapUnmanaged(NodeId, NodeId), slot: NodeId, c: NodeId) Allocator.Error!void {
        try f.slot_of.put(a, c, slot);
        const g = try last.getOrPut(a, slot);
        if (g.found_existing) try f.next_in.put(a, g.value_ptr.*, c) else try f.first_in.put(a, slot, c);
        g.value_ptr.* = c;
    }

    pub fn deinit(f: *Flat, a: Allocator) void {
        f.slot_of.deinit(a);
        f.first_in.deinit(a);
        f.next_in.deinit(a);
        f.* = .{ .doc = f.doc };
    }

    pub fn first(f: *const Flat, id: NodeId) NodeId {
        const n = f.doc.get(id);
        if (!f.active) return n.first;
        const s = f.doc.shadowOf(id);
        if (s != none) return f.doc.get(s).first;
        if (n.tag == .slot) if (f.first_in.get(id)) |x| return x;
        return n.first;
    }

    pub fn next(f: *const Flat, id: NodeId) NodeId {
        const n = f.doc.get(id);
        if (!f.active or n.parent == none or f.doc.shadowOf(n.parent) == none) return n.next;
        return f.next_in.get(id) orelse none;
    }

    /// `none` too for a child of an element with a shadow tree that no slot shows, and for what a
    /// slot would show if nothing were assigned to it.
    pub fn parent(f: *const Flat, id: NodeId) NodeId {
        const p = f.doc.get(id).parent;
        if (!f.active or p == none) return p;
        if (f.doc.shadowOf(p) != none) return f.slot_of.get(id) orelse none;
        const h = f.doc.hostOf(p);
        if (h != none) return h;
        return if (f.first_in.contains(p)) none else p;
    }

    /// The next node in the order of the flat tree inside `top`, or `none`.
    pub fn after(f: *const Flat, id: NodeId, top: NodeId) NodeId {
        const inner = f.first(id);
        if (inner != none) return inner;
        var x = id;
        while (x != top and x != none) : (x = f.parent(x)) {
            const n = f.next(x);
            if (n != none) return n;
        }
        return none;
    }

    /// Whether `id` is `top` or shown within it.
    pub fn within(f: *const Flat, id: NodeId, top: NodeId) bool {
        var x = id;
        while (x != none) : (x = f.parent(x)) if (x == top) return true;
        return false;
    }
};

const testing = std.testing;

test "slots show the children of the element, and what they hold when nobody comes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var d = try Document.init(arena.allocator());
    d.heap = testing.allocator;
    defer d.releaseHeap();
    const make = struct {
        fn f(x: *Document, name: []const u8, into: NodeId) !NodeId {
            const id = try x.createElement(.html, name);
            x.append(into, id);
            return id;
        }
    }.f;
    const host = try make(&d, "div", Document.root);
    const s = try d.create(.{ .kind = .fragment, .host = host });
    try d.shadows.put(testing.allocator, host, .{ .root = s });
    const named = try make(&d, "slot", s);
    try d.setAttr(named, .none, "name", "x");
    const twin = try make(&d, "slot", s);
    try d.setAttr(twin, .none, "name", "x");
    const kept = try make(&d, "p", twin);
    const rest = try make(&d, "slot", s);
    const a = try make(&d, "a", host);
    const b = try make(&d, "b", host);
    try d.setAttr(b, .none, "slot", "x");
    const c = try make(&d, "i", host);
    const lost = try make(&d, "u", host);
    try d.setAttr(lost, .none, "slot", "nowhere");

    const f = try Flat.build(arena.allocator(), &d);
    try testing.expectEqual(named, f.first(host));
    try testing.expectEqual(b, f.first(named));
    try testing.expectEqual(none, f.next(b));
    try testing.expectEqual(kept, f.first(twin));
    try testing.expectEqual(a, f.first(rest));
    try testing.expectEqual(c, f.next(a));
    try testing.expectEqual(none, f.next(c));
    try testing.expectEqual(none, f.parent(lost));
    try testing.expectEqual(rest, f.parent(c));
    try testing.expectEqual(host, f.parent(rest));
    try testing.expect(f.within(b, host) and !f.within(b, rest));
}
