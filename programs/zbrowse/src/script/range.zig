//! `Range` and `Selection` (DOM §5, Selection API), `TreeWalker` and `NodeIterator` (DOM §6).
//!
//! The selection is one that scripts set and read; it is not drawn, and the user cannot make one.

const std = @import("std");
const dom = @import("../html/dom.zig");
const bind = @import("bind.zig");
const exception = @import("exception.zig");
const geometry = @import("geometry.zig");
const markup = @import("markup.zig");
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

/// A place in the tree: before child number `at`, or before UTF-16 unit `at` of a text.
const Point = struct { id: NodeId, at: u32 };

pub const Range = struct {
    world: *World,
    object: *js.Object = undefined,
    start: Point,
    end: Point,

    pub fn trace(r: *Range, h: *js.Heap) void {
        r.world.keepTree(h, r.start.id);
        r.world.keepTree(h, r.end.id);
    }

    pub fn deinit(r: *Range) void {
        const l = &r.world.ranges;
        if (std.mem.indexOfScalar(*Range, l.items, r)) |i| _ = l.swapRemove(i);
    }

    fn collapsed(r: *const Range) bool {
        return std.meta.eql(r.start, r.end);
    }
};

fn make(w: *World, proto: *js.Object, start: Point, end: Point) Error!*Range {
    try w.ranges.ensureUnusedCapacity(w.a, 1);
    const r = try bind.make(Range, w, proto, .{ .world = w, .start = start, .end = end });
    try w.ranges.append(w.a, r);
    return r;
}

fn create(w: *World, start: Point, end: Point) Error!*Range {
    return make(w, w.protos.get(.Range).?, start, end);
}

// ---- following the tree -----------------------------------------------------------------------------------------

fn indexOf(w: *World, id: NodeId) Error!u32 {
    var n: u32 = 0;
    var x = w.doc.get(id).prev;
    while (x != none) : (x = w.doc.get(x).prev) {
        try w.rt.tick(1);
        n += 1;
    }
    return n;
}

/// `id` is about to be taken out.
pub fn leaving(w: *World, id: NodeId) Error!void {
    try w.rt.tick(w.iterators.items.len + w.ranges.items.len);
    for (w.iterators.items) |x| try x.stepAside(id);
    if (w.ranges.items.len == 0) return;
    const parent = w.doc.get(id).parent;
    if (parent == none) return;
    const i = try indexOf(w, id);
    for (w.ranges.items) |r| for ([_]*Point{ &r.start, &r.end }) |p| {
        if (try isIn(w, p.id, id)) p.* = .{ .id = parent, .at = i } else if (p.id == parent and p.at > i) p.at -= 1;
    };
}

/// `count` nodes have been put in, from `first` on.
pub fn arrived(w: *World, parent: NodeId, first: NodeId, count: u32) Error!void {
    if (w.ranges.items.len == 0 or first == none) return;
    try w.rt.tick(w.ranges.items.len);
    const i = try indexOf(w, first);
    for (w.ranges.items) |r| for ([_]*Point{ &r.start, &r.end }) |p| if (p.id == parent and p.at > i) {
        p.at += count;
    };
}

/// `count` units of a text from `at` on have been replaced by `new`.
pub fn edited(w: *World, id: NodeId, at: u32, count: u32, new: u32) void {
    for (w.ranges.items) |r| for ([_]*Point{ &r.start, &r.end }) |p| if (p.id == id and p.at > at) {
        p.at = if (p.at <= at + count) at else p.at - count + new;
    };
}

/// What was in `id` from `at` on is in `new`, which stands behind it in the tree.
pub fn cut(w: *World, id: NodeId, at: u32, new: NodeId) Error!void {
    if (w.ranges.items.len == 0) return;
    try w.rt.tick(w.ranges.items.len);
    const parent = w.doc.get(id).parent;
    const behind = try indexOf(w, new);
    for (w.ranges.items) |r| for ([_]*Point{ &r.start, &r.end }) |p| if (p.id == parent and p.at == behind) {
        p.at += 1;
    };
    for (w.ranges.items) |r| for ([_]*Point{ &r.start, &r.end }) |p| if (p.id == id and p.at > at) {
        p.* = .{ .id = new, .at = p.at - at };
    };
}

/// The text of `from` stands in `to` now, from `at` on.
pub fn joined(w: *World, from: NodeId, to: NodeId, at: u32) Error!void {
    if (w.ranges.items.len == 0) return;
    try w.rt.tick(w.ranges.items.len);
    const parent = w.doc.get(from).parent;
    const i = try indexOf(w, from);
    for (w.ranges.items) |r| for ([_]*Point{ &r.start, &r.end }) |p| if (p.id == parent and p.at == i) {
        p.* = .{ .id = to, .at = at };
    };
    for (w.ranges.items) |r| for ([_]*Point{ &r.start, &r.end }) |p| if (p.id == from) {
        p.* = .{ .id = to, .at = at + p.at };
    };
}

fn isIn(w: *World, id: NodeId, top: NodeId) Error!bool {
    var x = id;
    while (x != none) : (x = w.doc.get(x).parent) {
        if (x == top) return true;
        try w.rt.tick(1);
    }
    return false;
}

fn isText(w: *World, id: NodeId) bool {
    return switch (w.doc.get(id).kind) {
        .text, .comment, .pi => true,
        else => false,
    };
}

fn textOf(w: *World, id: NodeId) []const u8 {
    const n = w.doc.get(id);
    return if (n.kind == .pi) n.extra else n.data;
}

fn lengthOf(w: *World, id: NodeId) Error!u32 {
    if (w.doc.get(id).kind == .doctype) return 0;
    if (isText(w, id)) return @intCast(node.units16(textOf(w, id)));
    const l = w.doc.get(id).last;
    return if (l == none) 0 else try indexOf(w, l) + 1;
}

fn childAt(w: *World, id: NodeId, at: u32) Error!NodeId {
    var x = w.doc.get(id).first;
    var n = at;
    while (n > 0 and x != none) : (n -= 1) {
        try w.rt.tick(1);
        x = w.doc.get(x).next;
    }
    return x;
}

fn rootOf(w: *World, id: NodeId) Error!NodeId {
    var x = id;
    while (w.doc.get(x).parent != none) : (x = w.doc.get(x).parent) try w.rt.tick(1);
    return x;
}

/// The order of two places in one tree.
fn order(w: *World, a: Point, b: Point) Error!std.math.Order {
    if (a.id == b.id) return std.math.order(a.at, b.at);
    const c = try node.compare(w, a.id, b.id);
    if (c & 4 != 0) {
        // `b` comes after `a`, or is in it.
        if (c & 16 == 0) return .lt;
        var x = b.id;
        while (w.doc.get(x).parent != a.id) : (x = w.doc.get(x).parent) try w.rt.tick(1);
        return if (try indexOf(w, x) < a.at) .gt else .lt;
    }
    return (try order(w, b, a)).invert();
}

fn check(w: *World, p: Point) Error!Point {
    if (w.doc.get(p.id).kind == .doctype) return exception.throw(w, .InvalidNodeTypeError, "A doctype cannot be a boundary", .{});
    if (p.at > try lengthOf(w, p.id)) return exception.throw(w, .IndexSizeError, "The offset {d} is larger than the node's length", .{p.at});
    return p;
}

fn set(r: *Range, p: Point, is_start: bool) Error!void {
    const w = r.world;
    const other = if (is_start) r.end else r.start;
    const apart = try rootOf(w, p.id) != try rootOf(w, other.id);
    const crossed = apart or (try order(w, p, other)) == @as(std.math.Order, if (is_start) .gt else .lt);
    if (is_start) r.start = p else r.end = p;
    if (crossed) if (is_start) {
        r.end = p;
    } else {
        r.start = p;
    };
}

// ---- Range ------------------------------------------------------------------------------------------------------

fn self(rt: *Runtime, c: *const Call) Error!*Range {
    return bind.self(Range, rt, c);
}

fn construct(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const p: Point = .{ .id = dom.Document.root, .at = 0 };
    return .{ .object = (try make(w, try bind.protoFor(w, c, .Range), p, p)).object };
}

fn createRange(rt: *Runtime, c: *const Call) Error!Value {
    const p: Point = .{ .id = try node.this(rt, c), .at = 0 };
    return .{ .object = (try create(bind.ofRuntime(rt), p, p)).object };
}

fn common(r: *const Range) Error!NodeId {
    const w = r.world;
    var x = r.start.id;
    while (!try isIn(w, r.end.id, x)) {
        x = w.doc.get(x).parent;
        if (x == none) return torn(w);
    }
    return x;
}

const Get = enum { startContainer, startOffset, endContainer, endOffset, collapsed, commonAncestorContainer };

fn get(rt: *Runtime, c: *const Call) Error!Value {
    const r = try self(rt, c);
    const w = r.world;
    return switch (@as(Get, @enumFromInt(c.native().magic))) {
        .startContainer => w.value(r.start.id),
        .startOffset => bind.number(r.start.at),
        .endContainer => w.value(r.end.id),
        .endOffset => bind.number(r.end.at),
        .collapsed => bind.boolean(r.collapsed()),
        .commonAncestorContainer => w.value(try common(r)),
    };
}

const Set = enum { setStart, setEnd, setStartBefore, setStartAfter, setEndBefore, setEndAfter, selectNode, selectNodeContents, collapse, detach };

fn change(rt: *Runtime, c: *const Call) Error!Value {
    const r = try self(rt, c);
    const w = r.world;
    const what: Set = @enumFromInt(c.native().magic);
    switch (what) {
        .detach => return .undefined,
        .collapse => {
            if (rt.toBoolean(c.arg(0))) r.end = r.start else r.start = r.end;
            return .undefined;
        },
        else => {},
    }
    const id = try node.argument(rt, c.arg(0));
    switch (what) {
        .setStart, .setEnd => try set(r, try check(w, .{ .id = id, .at = try rt.toUint32(c.arg(1)) }), what == .setStart),
        .selectNodeContents => {
            r.start = try check(w, .{ .id = id, .at = 0 });
            r.end = .{ .id = id, .at = try lengthOf(w, id) };
        },
        else => {
            const parent = w.doc.get(id).parent;
            if (parent == none) return exception.throw(w, .InvalidNodeTypeError, "The node has no parent", .{});
            const i = try indexOf(w, id);
            switch (what) {
                .setStartBefore => try set(r, .{ .id = parent, .at = i }, true),
                .setStartAfter => try set(r, .{ .id = parent, .at = i + 1 }, true),
                .setEndBefore => try set(r, .{ .id = parent, .at = i }, false),
                .setEndAfter => try set(r, .{ .id = parent, .at = i + 1 }, false),
                .selectNode => {
                    r.start = .{ .id = parent, .at = i };
                    r.end = .{ .id = parent, .at = i + 1 };
                },
                else => unreachable,
            }
        },
    }
    return .undefined;
}

const Ask = enum { compareBoundaryPoints, comparePoint, isPointInRange, intersectsNode, cloneRange, toString, getBoundingClientRect, getClientRects, createContextualFragment };

fn ask(rt: *Runtime, c: *const Call) Error!Value {
    const r = try self(rt, c);
    const w = r.world;
    const what: Ask = @enumFromInt(c.native().magic);
    switch (what) {
        .cloneRange => return .{ .object = (try create(w, r.start, r.end)).object },
        .toString => {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(w.a);
            try written(r, &out);
            return bind.string(rt, out.items);
        },
        .createContextualFragment => {
            const t = try bind.text(rt, c.arg(0));
            defer t.deinit();
            var x = r.start.id;
            if (w.doc.get(x).kind != .element) x = w.doc.get(x).parent;
            if (x != none and (w.doc.get(x).kind != .element or w.doc.isHtml(x, .html))) x = none;
            const m = w.pins.items.len;
            defer w.pins.shrinkRetainingCapacity(m);
            // Unlike those from `innerHTML`, scripts in it run once they are in the document.
            const f = try markup.read(w, t.s, x, .{ .scripts = true, .to = r.start.id });
            w.loose_scripts = true;
            return w.value(f);
        },
        .compareBoundaryPoints => {
            const other = bind.cast(Range, c.arg(1)) orelse return rt.throwType("parameter 2 is not of type 'Range'", .{});
            const how = try rt.toUint32(c.arg(0)) & 0xffff;
            if (how > 3) return exception.throw(w, .NotSupportedError, "The comparison is not one of the four", .{});
            if (try rootOf(w, r.start.id) != try rootOf(w, other.start.id)) return exception.throw(w, .WrongDocumentError, "The ranges are in different trees", .{});
            const mine = if (how == 0 or how == 3) r.start else r.end;
            const theirs = if (how == 0 or how == 1) other.start else other.end;
            return bind.number(@as(i32, switch (try order(w, mine, theirs)) {
                .lt => -1,
                .eq => 0,
                .gt => 1,
            }));
        },
        .comparePoint, .isPointInRange, .intersectsNode => {
            const id = try node.argument(rt, c.arg(0));
            const at = if (what == .intersectsNode) 0 else try rt.toUint32(c.arg(1));
            const apart = try rootOf(w, id) != try rootOf(w, r.start.id);
            if (what == .intersectsNode) {
                if (apart) return bind.boolean(false);
                const parent = w.doc.get(id).parent;
                if (parent == none) return bind.boolean(true);
                const i = try indexOf(w, id);
                return bind.boolean(try order(w, .{ .id = parent, .at = i }, r.end) == .lt and try order(w, .{ .id = parent, .at = i + 1 }, r.start) == .gt);
            }
            if (apart) return if (what == .isPointInRange) bind.boolean(false) else exception.throw(w, .WrongDocumentError, "The node is in another tree", .{});
            const p = try check(w, .{ .id = id, .at = at });
            const where: i32 = if (try order(w, p, r.start) == .lt) -1 else if (try order(w, p, r.end) == .gt) 1 else 0;
            return if (what == .isPointInRange) bind.boolean(where == 0) else bind.number(where);
        },
        .getBoundingClientRect, .getClientRects => {
            // By whole elements: where single letters stand is not kept.
            var all: ?[4]f32 = null;
            const list = try rt.newArray(&.{});
            try rt.heap.root(&list.cell);
            var n: u32 = 0;
            if (w.view) |v| if (!r.collapsed()) {
                var it = try Walk.init(r);
                while (try it.next()) |x| {
                    const e = if (w.doc.get(x).kind == .element) x else w.doc.get(x).parent;
                    if (e == none or w.doc.get(e).kind != .element) continue;
                    const b = v.rect(e) catch return error.OutOfMemory;
                    if (b.w == 0 and b.h == 0) continue;
                    const o = [4]f32{ b.x - w.scroll[0], b.y - w.scroll[1], b.x - w.scroll[0] + b.w, b.y - w.scroll[1] + b.h };
                    all = if (all) |a| .{ @min(a[0], o[0]), @min(a[1], o[1]), @max(a[2], o[2]), @max(a[3], o[3]) } else o;
                    if (what == .getClientRects) try list.put(rt, .{ .index = n }, try geometry.rect(w, o[0], o[1], b.w, b.h), .all);
                    n += 1;
                }
            };
            if (what == .getClientRects) return .{ .object = list };
            const a = all orelse [4]f32{ 0, 0, 0, 0 };
            return geometry.rect(w, a[0], a[1], a[2] - a[0], a[3] - a[1]);
        },
    }
}

/// The nodes wholly or partly in a range, but not the ancestors of its start.
const Walk = struct {
    r: *const Range,
    at: NodeId,
    /// The first node past the range.
    stop: NodeId,

    fn init(r: *const Range) Error!Walk {
        const w = r.world;
        const d = w.doc;
        const s = r.start;
        const at = if (isText(w, s.id)) s.id else blk: {
            const x = try childAt(w, s.id, s.at);
            break :blk if (x != none) x else d.nextSkippingChildren(s.id, dom.none);
        };
        const e = r.end;
        const stop = if (isText(w, e.id)) d.nextSkippingChildren(e.id, dom.none) else blk: {
            const x = try childAt(w, e.id, e.at);
            break :blk if (x != none) x else d.nextSkippingChildren(e.id, dom.none);
        };
        return .{ .r = r, .at = at, .stop = stop };
    }

    fn next(x: *Walk) Error!?NodeId {
        if (x.at == none or x.at == x.stop) return null;
        try x.r.world.rt.tick(1);
        const now = x.at;
        x.at = x.r.world.doc.nextInTree(now, dom.none);
        return now;
    }
};

fn written(r: *const Range, out: *std.ArrayList(u8)) Error!void {
    const w = r.world;
    var it = try Walk.init(r);
    while (try it.next()) |x| {
        if (w.doc.get(x).kind != .text) continue;
        const s = w.doc.get(x).data;
        try w.rt.tick(s.len / 8);
        const from = if (x == r.start.id) node.byteAt(s, r.start.at) else 0;
        const to = if (x == r.end.id) node.byteAt(s, r.end.at) else s.len;
        try out.appendSlice(w.a, s[from..@max(from, to)]);
    }
}

const Act = enum { deleteContents, extractContents, cloneContents, insertNode, surroundContents };

fn act(rt: *Runtime, c: *const Call) Error!Value {
    const r = try self(rt, c);
    const w = r.world;
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    switch (@as(Act, @enumFromInt(c.native().magic))) {
        .deleteContents => {
            _ = try take(r, .drop);
            return .undefined;
        },
        .extractContents => {
            const f = try take(r, .move);
            if (try node.documentOf(w, r.start.id) == dom.Document.root) try @import("custom.zig").copied(w, f);
            return w.value(f);
        },
        .cloneContents => {
            const f = try take(r, .copy);
            if (try node.documentOf(w, r.start.id) == dom.Document.root) try @import("custom.zig").copied(w, f);
            return w.value(f);
        },
        .insertNode => try insert(r, try node.argument(rt, c.arg(0))),
        .surroundContents => {
            const id = try node.argument(rt, c.arg(0));
            const top = try common(r);
            for ([_]NodeId{ r.start.id, r.end.id }) |x| {
                const near = if (isText(w, x)) w.doc.get(x).parent else x;
                if (near != top and x != top) return exception.throw(w, .InvalidStateError, "The range holds only a part of a node", .{});
            }
            switch (w.doc.get(id).kind) {
                .document, .doctype, .fragment => return exception.throw(w, .InvalidNodeTypeError, "This node cannot surround others", .{}),
                else => {},
            }
            const f = try take(r, .move);
            if (w.doc.get(id).first != none) try node.replaceAll(w, id, none);
            _ = try w.pin(id);
            try insert(r, id);
            try node.insert(w, id, f, none);
            // Either may have been a script, which can have taken it out again.
            const parent = w.doc.get(id).parent;
            if (parent == none) return exception.throw(w, .InvalidNodeTypeError, "The node has no parent", .{});
            const i = try indexOf(w, id);
            r.start = .{ .id = parent, .at = i };
            r.end = .{ .id = parent, .at = i + 1 };
        },
    }
    return .undefined;
}

/// DOM §5.5, "insert".
fn insert(r: *Range, new: NodeId) Error!void {
    const w = r.world;
    const d = w.doc;
    const s = r.start;
    if (s.id == new or d.get(s.id).kind == .comment or d.get(s.id).kind == .pi or d.get(s.id).kind == .text and d.get(s.id).parent == none)
        return exception.throw(w, .HierarchyRequestError, "A node cannot be inserted here", .{});
    var before = if (d.get(s.id).kind == .text) s.id else try childAt(w, s.id, s.at);
    const parent = if (d.get(s.id).kind == .text) d.get(s.id).parent else s.id;
    try node.validate(w, parent, new, before, none);
    const single = r.collapsed();
    if (d.get(s.id).kind == .text) before = try node.split(w, s.id, s.at);
    if (before == new) before = d.get(new).next;
    try node.remove(w, new);
    const count: u32 = if (d.get(new).kind == .fragment) try lengthOf(w, new) else 1;
    const end = (if (before == none) try lengthOf(w, parent) else try indexOf(w, before)) + count;
    _ = try w.pin(parent);
    try node.insert(w, parent, new, before);
    // A script in it has run, and may have changed everything here.
    if (single and try rootOf(w, parent) == try rootOf(w, r.start.id)) try set(r, .{ .id = parent, .at = @min(end, try lengthOf(w, parent)) }, false);
}

const How = enum { drop, move, copy };

fn piece(w: *World, id: NodeId, from: u32, to: u32) Error!NodeId {
    const s = textOf(w, id);
    const own = try w.a.dupe(u8, s[node.byteAt(s, from)..node.byteAt(s, to)]);
    defer w.a.free(own);
    const n = try node.clone(w, w.doc, id, false);
    try node.grow(w, w.doc.setData(n, own));
    return n;
}

fn cutOut(w: *World, id: NodeId, from: u32, to: u32) Error!void {
    const s = textOf(w, id);
    const left = try std.mem.concat(w.a, u8, &.{ s[0..node.byteAt(s, from)], s[node.byteAt(s, to)..] });
    defer w.a.free(left);
    try node.replaceText(w, id, left, from, to - from, 0);
}

/// Delete, extract or clone what is in the range (DOM §5.5). Gives a pinned fragment, or `none`
/// for `drop`.
fn take(r: *Range, how: How) Error!NodeId {
    const w = r.world;
    const f = if (how == .drop) none else try w.pin(try node.grow(w, w.doc.create(.{ .kind = .fragment })));
    if (r.collapsed()) return f;
    const start = r.start;
    const end = r.end;
    for ([_]NodeId{ start.id, end.id }) |x| _ = try w.pin(x);
    // Where the range is to be when its contents are gone.
    var left = start;
    if (!try isIn(w, end.id, start.id)) {
        var x = start.id;
        while (!try isIn(w, end.id, w.doc.get(x).parent)) {
            x = w.doc.get(x).parent;
            if (x == none) return torn(w);
        }
        left = .{ .id = w.doc.get(x).parent, .at = try indexOf(w, x) + 1 };
    }
    try part(w, f, start, end, how);
    if (how != .copy) {
        r.start = left;
        r.end = left;
    }
    return f;
}

fn torn(w: *World) Error {
    return exception.throw(w, .InvalidStateError, "The ends of the range are in different trees", .{});
}

fn part(w: *World, into: NodeId, start: Point, end: Point, how: How) Error!void {
    const d = w.doc;
    try w.rt.checkStack();
    if (start.id == end.id and isText(w, start.id)) {
        if (into != none) try node.insert(w, into, try piece(w, start.id, start.at, end.at), none);
        if (how != .copy) try cutOut(w, start.id, start.at, end.at);
        return;
    }
    var top = start.id;
    while (!try isIn(w, end.id, top)) {
        top = d.get(top).parent;
        if (top == none) return torn(w);
    }
    // The child of `top` that each side is in, when it is only partly in the range.
    const Side = struct {
        fn of(x: *World, t: NodeId, id: NodeId) Error!NodeId {
            if (id == t) return none;
            var y = id;
            while (x.doc.get(y).parent != t) : (y = x.doc.get(y).parent) try x.rt.tick(1);
            return y;
        }
    };
    const first = try Side.of(w, top, start.id);
    const last = try Side.of(w, top, end.id);
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    var x = if (first != none) d.get(first).next else try childAt(w, top, start.at);
    const stop = if (last != none) last else try childAt(w, top, end.at);
    while (x != none and x != stop) : ({ d.walked(); x = d.get(x).next; }) {
        if (d.get(x).kind == .doctype and into != none) return exception.throw(w, .HierarchyRequestError, "A doctype cannot be taken out", .{});
        _ = try w.pin(x);
    }
    const n = w.pins.items.len;
    if (first != none) try side(w, into, first, start, .{ .id = first, .at = try lengthOf(w, first) }, how);
    for (m..n) |i| {
        const id = w.pins.items[i];
        switch (how) {
            .drop => try node.remove(w, id),
            .move => try node.insert(w, into, id, none),
            .copy => try node.insert(w, into, try node.clone(w, d, id, true), none),
        }
    }
    if (last != none) try side(w, into, last, .{ .id = last, .at = 0 }, end, how);
}

/// A child of which only a part is in the range: a copy of it with that part.
fn side(w: *World, into: NodeId, id: NodeId, start: Point, end: Point, how: How) Error!void {
    if (isText(w, id)) return part(w, into, .{ .id = id, .at = start.at }, .{ .id = id, .at = end.at }, how);
    const copy = if (into == none) none else try node.clone(w, w.doc, id, false);
    if (copy != none) try node.insert(w, into, copy, none);
    if (!std.meta.eql(start, end)) try part(w, copy, start, end, how);
}

// ---- Selection ---------------------------------------------------------------------------------------------------

const Selection = struct {
    world: *World,
    object: *js.Object = undefined,
    range: ?*js.Object = null,
    /// The user went from the end to the start.
    backwards: bool = false,

    pub fn trace(s: *Selection, h: *js.Heap) void {
        if (s.range) |o| h.visit(&o.cell);
    }

    fn of(s: *const Selection) ?*Range {
        const r = bind.cast(Range, .{ .object = s.range orelse return null }).?;
        return r;
    }
};

fn getSelection(rt: *Runtime, _: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    if (w.selection) |o| return .{ .object = o };
    w.selection = (try bind.makeAs(Selection, w, .Selection, .{ .world = w })).object;
    return .{ .object = w.selection.? };
}

const Sel = enum { anchorNode, anchorOffset, focusNode, focusOffset, isCollapsed, rangeCount, type, direction };

fn selGet(rt: *Runtime, c: *const Call) Error!Value {
    const s = try bind.self(Selection, rt, c);
    const w = s.world;
    const what: Sel = @enumFromInt(c.native().magic);
    const r = s.of() orelse return switch (what) {
        .anchorNode, .focusNode => .null,
        .anchorOffset, .focusOffset, .rangeCount => bind.number(0),
        .isCollapsed => bind.boolean(true),
        .type, .direction => bind.name_(rt, if (what == .type) "None" else "none"),
    };
    const anchor = if (s.backwards) r.end else r.start;
    const focus = if (s.backwards) r.start else r.end;
    return switch (what) {
        .anchorNode => w.value(anchor.id),
        .anchorOffset => bind.number(anchor.at),
        .focusNode => w.value(focus.id),
        .focusOffset => bind.number(focus.at),
        .isCollapsed => bind.boolean(r.collapsed()),
        .rangeCount => bind.number(1),
        .type => bind.name_(rt, if (r.collapsed()) "Caret" else "Range"),
        .direction => bind.name_(rt, if (r.collapsed()) "none" else if (s.backwards) "backward" else "forward"),
    };
}

const SelAct = enum { getRangeAt, addRange, removeRange, removeAllRanges, empty, collapse, setPosition, collapseToStart, collapseToEnd, extend, setBaseAndExtent, selectAllChildren, deleteFromDocument, containsNode, toString };

fn selAct(rt: *Runtime, c: *const Call) Error!Value {
    const s = try bind.self(Selection, rt, c);
    const w = s.world;
    const what: SelAct = @enumFromInt(c.native().magic);
    switch (what) {
        .getRangeAt => {
            if (try rt.toUint32(c.arg(0)) != 0 or s.range == null) return exception.throw(w, .IndexSizeError, "There is no such range", .{});
            return .{ .object = s.range.? };
        },
        .addRange => {
            const r = bind.cast(Range, c.arg(0)) orelse return rt.throwType("parameter 1 is not of type 'Range'", .{});
            if (s.range != null or !w.doc.isConnected(r.start.id)) return .undefined;
            s.range = r.object;
            s.backwards = false;
        },
        .removeRange => {
            const r = bind.cast(Range, c.arg(0)) orelse return rt.throwType("parameter 1 is not of type 'Range'", .{});
            if (s.range != r.object) return exception.throw(w, .NotFoundError, "This range is not selected", .{});
            s.range = null;
        },
        .removeAllRanges, .empty => s.range = null,
        .collapse, .setPosition => {
            if (c.arg(0).isNullish()) {
                s.range = null;
                return .undefined;
            }
            const p = try check(w, .{ .id = try node.argument(rt, c.arg(0)), .at = try rt.toUint32(c.arg(1)) });
            if (w.doc.isConnected(p.id)) try select(s, p, p);
        },
        .collapseToStart, .collapseToEnd => {
            const r = s.of() orelse return exception.throw(w, .InvalidStateError, "Nothing is selected", .{});
            const p = if (what == .collapseToStart) r.start else r.end;
            try select(s, p, p);
        },
        .extend => {
            const r = s.of() orelse return exception.throw(w, .InvalidStateError, "Nothing is selected", .{});
            const p = try check(w, .{ .id = try node.argument(rt, c.arg(0)), .at = try rt.toUint32(c.arg(1)) });
            if (w.doc.isConnected(p.id)) try select(s, if (s.backwards) r.end else r.start, p);
        },
        .setBaseAndExtent => {
            const from = try node.argument(rt, c.arg(0));
            const from_at = try rt.toUint32(c.arg(1));
            const to = try node.argument(rt, c.arg(2));
            const to_at = try rt.toUint32(c.arg(3));
            const a = try check(w, .{ .id = from, .at = from_at });
            const b = try check(w, .{ .id = to, .at = to_at });
            if (w.doc.isConnected(a.id) and w.doc.isConnected(b.id)) try select(s, a, b);
        },
        .selectAllChildren => {
            const id = try node.argument(rt, c.arg(0));
            const p = try check(w, .{ .id = id, .at = 0 });
            if (w.doc.isConnected(id)) try select(s, p, .{ .id = id, .at = try lengthOf(w, id) });
        },
        .deleteFromDocument => if (s.of()) |r| {
            const m = w.pins.items.len;
            defer w.pins.shrinkRetainingCapacity(m);
            _ = try take(r, .drop);
        },
        .containsNode => {
            const id = try node.argument(rt, c.arg(0));
            const r = s.of() orelse return bind.boolean(false);
            const parent = w.doc.get(id).parent;
            if (parent == none or !w.doc.isConnected(id)) return bind.boolean(false);
            const i = try indexOf(w, id);
            const a = try order(w, .{ .id = parent, .at = i }, r.start);
            const b = try order(w, .{ .id = parent, .at = i + 1 }, r.end);
            if (!rt.toBoolean(c.arg(1))) return bind.boolean(a != .lt and b != .gt);
            return bind.boolean(try order(w, .{ .id = parent, .at = i }, r.end) == .lt and try order(w, .{ .id = parent, .at = i + 1 }, r.start) == .gt);
        },
        .toString => {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(w.a);
            if (s.of()) |r| try written(r, &out);
            return bind.string(rt, out.items);
        },
    }
    return .undefined;
}

fn select(s: *Selection, anchor: Point, focus: Point) Error!void {
    const w = s.world;
    s.backwards = try order(w, focus, anchor) == .lt;
    s.range = (if (s.backwards) try create(w, focus, anchor) else try create(w, anchor, focus)).object;
}

// ---- TreeWalker and NodeIterator ------------------------------------------------------------------------------------

pub const Walker = struct {
    world: *World,
    object: *js.Object = undefined,
    top: NodeId,
    /// `currentNode`, or the iterator's `referenceNode`.
    at: NodeId,
    before: bool = true,
    /// Where an iterator is while it asks its filter: the tree may change under it.
    going: ?struct { at: NodeId, before: bool } = null,
    /// What the filter was asked about last. The walk goes on from there, so its tree stays.
    near: NodeId = none,
    is_iterator: bool,
    show: u32,
    filter: Value,
    active: bool = false,

    pub fn trace(x: *Walker, h: *js.Heap) void {
        x.world.keepTree(h, x.top);
        x.world.keepTree(h, x.at);
        x.world.keepTree(h, x.near);
        if (x.going) |p| x.world.keepTree(h, p.at);
        h.visitValue(x.filter);
    }

    pub fn deinit(x: *Walker) void {
        const l = &x.world.iterators;
        if (x.is_iterator) if (std.mem.indexOfScalar(*Walker, l.items, x)) |i| {
            _ = l.swapRemove(i);
        };
    }

    /// DOM §6.1, "pre-remove steps" for `gone`.
    fn stepAside(x: *Walker, gone: NodeId) Error!void {
        try x.move(gone, &x.at, &x.before);
        if (x.going) |*p| try x.move(gone, &p.at, &p.before);
    }

    fn move(x: *Walker, gone: NodeId, at: *NodeId, before: *bool) Error!void {
        const d = x.world.doc;
        if (at.* == x.top or !try isIn(x.world, at.*, gone) or try isIn(x.world, x.top, gone)) return;
        if (before.*) {
            const next = d.nextSkippingChildren(gone, x.top);
            if (next != none) {
                at.* = next;
                return;
            }
            before.* = false;
        }
        at.* = d.get(gone).parent;
        if (d.get(gone).prev != none) {
            at.* = d.get(gone).prev;
            while (d.get(at.*).last != none) at.* = d.get(at.*).last;
        }
    }

    /// `other` is for a filter that answers something else, which the steps of the standard treat now
    /// like one and now like the other.
    const Verdict = enum { accept, reject, skip, other };

    fn test_(x: *Walker, id: NodeId) Error!Verdict {
        const w = x.world;
        const rt = w.rt;
        try rt.tick(1);
        if (x.active) return exception.throw(w, .InvalidStateError, "The filter is being called already", .{});
        x.near = id;
        const bit: u5 = switch (w.doc.get(id).kind) {
            .element => 0,
            .text => if (w.doc.get(id).extra.len > 0) 3 else 2,
            .pi => 6,
            .comment => 7,
            .document => 8,
            .doctype => 9,
            .fragment => 10,
            .free => unreachable,
        };
        if (x.show >> bit & 1 == 0) return .skip;
        if (x.filter.isNullish()) return .accept;
        x.active = true;
        defer x.active = false;
        const m = rt.heap.mark();
        defer rt.heap.release(m);
        const f = if (x.filter.isCallable()) x.filter else try bind.member(rt, x.filter, "acceptNode");
        try rt.rootValue(f);
        const v = try rt.toUint32(try rt.call(f, if (x.filter.isCallable()) .undefined else x.filter, &.{try w.value(id)}));
        return switch (v & 0xffff) {
            1 => .accept,
            2 => .reject,
            3 => .skip,
            else => .other,
        };
    }
};

fn createWalker(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try node.argument(rt, c.arg(0));
    const iterator = c.native().magic == 1;
    const f = c.arg(2);
    if (!f.isNullish() and f != .object) return rt.throwType("parameter 3 is not of type 'NodeFilter'", .{});
    const show = if (c.arg(1) == .undefined) 0xffffffff else try rt.toUint32(c.arg(1));
    try w.iterators.ensureUnusedCapacity(w.a, 1);
    const x = try bind.makeAs(Walker, w, if (iterator) .NodeIterator else .TreeWalker, .{ .world = w, .top = id, .at = id, .is_iterator = iterator, .show = show, .filter = if (f.isNullish()) .null else f });
    if (iterator) try w.iterators.append(w.a, x);
    return .{ .object = x.object };
}

fn walker(rt: *Runtime, c: *const Call, iterator: bool) Error!*Walker {
    const x = try bind.self(Walker, rt, c);
    return if (x.is_iterator == iterator) x else rt.throwType("Illegal invocation", .{});
}

const Field = enum { root, whatToShow, filter, currentNode, referenceNode, pointerBeforeReferenceNode };

fn field(rt: *Runtime, c: *const Call) Error!Value {
    const x = try bind.self(Walker, rt, c);
    const w = x.world;
    return switch (@as(Field, @enumFromInt(c.native().magic))) {
        .root => w.value(x.top),
        .whatToShow => bind.number(x.show),
        .filter => x.filter,
        .currentNode, .referenceNode => w.value(x.at),
        .pointerBeforeReferenceNode => bind.boolean(x.before),
    };
}

fn setCurrent(rt: *Runtime, c: *const Call) Error!Value {
    const x = try walker(rt, c, false);
    x.at = try node.argument(rt, c.arg(0));
    return .undefined;
}

const Step = enum { parentNode, firstChild, lastChild, previousSibling, nextSibling, previousNode, nextNode };

fn step(rt: *Runtime, c: *const Call) Error!Value {
    const x = try walker(rt, c, false);
    const w = x.world;
    const d = w.doc;
    var n = x.at;
    const what: Step = @enumFromInt(c.native().magic);
    switch (what) {
        .parentNode => while (n != none and n != x.top) {
            n = d.get(n).parent;
            if (n != none and try x.test_(n) == .accept) return went(x, n);
        },
        .firstChild, .lastChild => {
            const first = what == .firstChild;
            n = if (first) d.get(n).first else d.get(n).last;
            while (n != none) {
                const v = try x.test_(n);
                if (v == .accept) return went(x, n);
                if (v == .skip) {
                    const in = if (first) d.get(n).first else d.get(n).last;
                    if (in != none) {
                        n = in;
                        continue;
                    }
                }
                while (n != none) {
                    try rt.tick(1);
                    const by = if (first) d.get(n).next else d.get(n).prev;
                    if (by != none) {
                        n = by;
                        break;
                    }
                    n = d.get(n).parent;
                    if (n == none or n == x.top or n == x.at) return .null;
                }
            }
        },
        .previousSibling, .nextSibling => {
            const next = what == .nextSibling;
            if (n == x.top) return .null;
            while (true) {
                var s = if (next) d.get(n).next else d.get(n).prev;
                while (s != none) {
                    n = s;
                    const v = try x.test_(n);
                    if (v == .accept) return went(x, n);
                    s = if (next) d.get(n).first else d.get(n).last;
                    if (v == .reject or s == none) s = if (next) d.get(n).next else d.get(n).prev;
                }
                n = d.get(n).parent;
                if (n == none or n == x.top) return .null;
                if (try x.test_(n) == .accept) return .null;
            }
        },
        .previousNode => while (n != x.top) {
            var s = d.get(n).prev;
            while (s != none) {
                n = s;
                var v = try x.test_(n);
                while (v != .reject and d.get(n).last != none) {
                    n = d.get(n).last;
                    v = try x.test_(n);
                }
                if (v == .accept) return went(x, n);
                s = d.get(n).prev;
            }
            if (n == x.top or d.get(n).parent == none) return .null;
            n = d.get(n).parent;
            if (try x.test_(n) == .accept) return went(x, n);
        },
        .nextNode => {
            var v: Walker.Verdict = .accept;
            while (true) {
                while (v != .reject and d.get(n).first != none) {
                    n = d.get(n).first;
                    v = try x.test_(n);
                    if (v == .accept) return went(x, n);
                }
                n = d.nextSkippingChildren(n, x.top);
                if (n == none) return .null;
                v = try x.test_(n);
                if (v == .accept) return went(x, n);
            }
        },
    }
    return .null;
}

fn went(x: *Walker, id: NodeId) Error!Value {
    x.at = id;
    return x.world.value(id);
}

/// `nextNode` and `previousNode` of an iterator.
fn iterate(rt: *Runtime, c: *const Call) Error!Value {
    const x = try walker(rt, c, true);
    const d = x.world.doc;
    const next = c.native().magic == 1;
    if (x.active) return exception.throw(x.world, .InvalidStateError, "The filter is being called already", .{});
    var n = x.at;
    var before = x.before;
    while (true) {
        if (next) {
            if (before) before = false else {
                n = d.nextInTree(n, x.top);
                if (n == none) return .null;
            }
        } else if (!before) before = true else {
            if (n == x.top) return .null;
            if (d.get(n).prev == none) n = d.get(n).parent else {
                n = d.get(n).prev;
                while (d.get(n).last != none) n = d.get(n).last;
            }
            if (n == none) return .null;
        }
        x.going = .{ .at = n, .before = before };
        defer x.going = null;
        const roots = rt.heap.mark();
        defer rt.heap.release(roots);
        const v = try x.world.value(n);
        try rt.rootValue(v);
        const verdict = try x.test_(n);
        const p = x.going.?;
        if (verdict == .accept) {
            x.at = p.at;
            x.before = p.before;
            return v;
        }
        n = p.at;
        before = p.before;
    }
}

fn nothing(_: *Runtime, _: *const Call) Error!Value {
    return .undefined;
}

// ---- the tables --------------------------------------------------------------------------------------------------------

fn attributes(comptime E: type, comptime f: js.NativeFn, comptime of: []const E) []const bind.Attribute {
    comptime {
        var l: [of.len]bind.Attribute = undefined;
        for (of, 0..) |x, i| l[i] = .{ .name = @tagName(x), .get = f, .magic = @intFromEnum(x) };
        const done = l;
        return &done;
    }
}

fn methods(comptime E: type, comptime f: js.NativeFn) []const bind.Method {
    comptime {
        const all = std.enums.values(E);
        var l: [all.len]bind.Method = undefined;
        for (all, 0..) |x, i| l[i] = .{ .name = @tagName(x), .f = f, .magic = @intFromEnum(x) };
        const done = l;
        return &done;
    }
}

pub const document_methods = [_]bind.Method{
    .{ .name = "createRange", .f = createRange },
    .{ .name = "getSelection", .f = getSelection },
    .{ .name = "createTreeWalker", .f = createWalker, .len = 1, .magic = 0 },
    .{ .name = "createNodeIterator", .f = createWalker, .len = 1, .magic = 1 },
};
pub const window_methods = [_]bind.Method{.{ .name = "getSelection", .f = getSelection }};

pub const interfaces = [_]bind.Interface{
    .{
        .id = .Range,
        .construct = construct,
        .attributes = attributes(Get, get, std.enums.values(Get)),
        .methods = methods(Set, change) ++ methods(Ask, ask) ++ methods(Act, act),
        .constants = &.{ .{ "START_TO_START", 0 }, .{ "START_TO_END", 1 }, .{ "END_TO_END", 2 }, .{ "END_TO_START", 3 } },
    },
    .{ .id = .Selection, .attributes = attributes(Sel, selGet, std.enums.values(Sel)), .methods = methods(SelAct, selAct) },
    .{
        .id = .TreeWalker,
        .attributes = attributes(Field, field, &.{ .root, .whatToShow, .filter }) ++ [_]bind.Attribute{.{ .name = "currentNode", .get = field, .set = setCurrent, .magic = @intFromEnum(Field.currentNode) }},
        .methods = methods(Step, step),
    },
    .{
        .id = .NodeIterator,
        .attributes = attributes(Field, field, &.{ .root, .whatToShow, .filter, .referenceNode, .pointerBeforeReferenceNode }),
        .methods = &.{ .{ .name = "nextNode", .f = iterate, .magic = 1 }, .{ .name = "previousNode", .f = iterate, .magic = 0 }, .{ .name = "detach", .f = nothing } },
    },
    .{ .id = .NodeFilter, .constants = &.{
        .{ "FILTER_ACCEPT", 1 }, .{ "FILTER_REJECT", 2 }, .{ "FILTER_SKIP", 3 },              .{ "SHOW_ALL", 0xffffffff },     .{ "SHOW_ELEMENT", 1 },
        .{ "SHOW_ATTRIBUTE", 2 }, .{ "SHOW_TEXT", 4 }, .{ "SHOW_CDATA_SECTION", 8 }, .{ "SHOW_ENTITY_REFERENCE", 16 }, .{ "SHOW_ENTITY", 32 }, .{ "SHOW_PROCESSING_INSTRUCTION", 64 }, .{ "SHOW_NOTATION", 2048 }, .{ "SHOW_COMMENT", 128 }, .{ "SHOW_DOCUMENT", 256 }, .{ "SHOW_DOCUMENT_TYPE", 512 }, .{ "SHOW_DOCUMENT_FRAGMENT", 1024 },
    } },
};
