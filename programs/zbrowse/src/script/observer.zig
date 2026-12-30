//! `MutationObserver` (DOM §4.3), `ResizeObserver` (Resize Observer §3) and `IntersectionObserver`
//! (Intersection Observer §3).
//!
//! An observer lives while a script holds it, while a node it looks at lives, or while it has
//! something to tell.

const std = @import("std");
const dom = @import("../html/dom.zig");
const node = @import("node.zig");
const bind = @import("bind.zig");
const collection = @import("collection.zig");
const events = @import("events.zig");
const exception = @import("exception.zig");
const geometry = @import("geometry.zig");
const View = @import("view.zig").View;
const page_mod = @import("../page.zig");
const js = bind.js;
const World = @import("world.zig").World;
const Wrap = @import("world.zig").Wrap;
const Value = js.Value;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;
const NodeId = dom.NodeId;
const none = dom.none;

const Kind = enum(u8) { mutation, resize, intersection };

/// One node an observer looks at.
const Reg = struct {
    node: dom.Ref,
    child_list: bool = false,
    attributes: bool = false,
    character_data: bool = false,
    subtree: bool = false,
    old_attribute: bool = false,
    old_data: bool = false,
    /// Names separated by zero bytes, with one at the end. Owned.
    filter: ?[]const u8 = null,
    /// For a node taken out of a tree that was looked at, until the observer is next called.
    transient: bool = false,
    /// Of a transient one: the node whose registration it stands for.
    source: dom.Ref = .{},
    box: enum { content, border, device } = .content,
    /// As last told.
    size: [2]f32 = .{ 0, 0 },
    threshold: i32 = -1,
    intersecting: bool = false,
};

const Margin = struct { v: f32 = 0, percent: bool = false };

pub const Observer = struct {
    world: *World,
    object: *js.Object = undefined,
    kind: Kind,
    callback: Value,
    regs: std.ArrayList(Reg) = .empty,
    /// What the callback is still to be told.
    records: std.ArrayList(Value) = .empty,
    /// Registrations whose node is gone are dropped when there are this many.
    prune_at: usize = 32,
    root: dom.Ref = .{},
    has_root: bool = false,
    margins: [4]Margin = @splat(.{}),
    thresholds: std.ArrayList(f64) = .empty,
    /// The same for scripts, once one has asked.
    frozen: ?*js.Object = null,

    pub fn trace(o: *Observer, h: *js.Heap) void {
        h.visitValue(o.callback);
        for (o.records.items) |r| h.visitValue(r);
        if (o.frozen) |x| h.visit(&x.cell);
    }

    pub fn deinit(o: *Observer) void {
        const l = &o.world.watch.list;
        if (std.mem.indexOfScalar(*Observer, l.items, o)) |i| _ = l.orderedRemove(i);
        for (o.regs.items) |r| o.free(r);
        o.regs.deinit(o.world.a);
        o.records.deinit(o.world.a);
        o.thresholds.deinit(o.world.a);
    }

    fn free(o: *Observer, r: Reg) void {
        if (r.filter) |f| o.world.a.free(f);
    }

    /// Drop the registrations `gone` is true for.
    fn drop(o: *Observer, ctx: anytype, comptime gone: fn (@TypeOf(ctx), *const Observer, *const Reg) bool) void {
        var n: usize = 0;
        for (o.regs.items) |r| {
            if (gone(ctx, o, &r)) o.free(r) else {
                o.regs.items[n] = r;
                n += 1;
            }
        }
        o.regs.shrinkRetainingCapacity(n);
    }

    fn isDead(_: void, o: *const Observer, r: *const Reg) bool {
        return o.world.doc.deref(r.node) == none;
    }

    fn isTransient(_: void, _: *const Observer, r: *const Reg) bool {
        return r.transient;
    }

    /// A transient one goes with the registration it stands for.
    fn isOf(id: NodeId, o: *const Observer, r: *const Reg) bool {
        return o.world.doc.deref(if (r.transient) r.source else r.node) == id;
    }

    fn find(o: *Observer, id: NodeId) ?*Reg {
        for (o.regs.items) |*r| if (!r.transient and o.world.doc.deref(r.node) == id) return r;
        return null;
    }

    /// Look at a node from now on. Takes over the filter.
    fn add(o: *Observer, id: NodeId, r_in: Reg) Error!void {
        const w = o.world;
        var r = r_in;
        r.node = w.doc.ref(id);
        {
            errdefer o.free(r);
            if (o.regs.items.len >= o.prune_at) {
                o.drop({}, isDead);
                o.prune_at = @max(32, 2 * o.regs.items.len);
            }
            const x = try w.wrap(id);
            if (std.mem.indexOfScalar(*js.Object, x.observers.items, o.object) == null) try x.observers.append(w.a, o.object);
            if (std.mem.indexOfScalar(*Observer, w.watch.list.items, o) == null) try w.watch.list.append(w.a, o);
            try o.regs.append(w.a, r);
        }
        w.watch.seen = null;
    }

    fn forget(o: *Observer, id: NodeId) void {
        const w = o.world;
        if (id < w.wraps.items.len) if (w.wraps.items[id]) |x| if (std.mem.indexOfScalar(*js.Object, x.observers.items, o.object)) |i| {
            _ = x.observers.swapRemove(i);
        };
    }

    fn clear(o: *Observer) void {
        for (o.regs.items) |r| {
            const id = o.world.doc.deref(r.node);
            if (id != none) o.forget(id);
            o.free(r);
        }
        o.regs.clearRetainingCapacity();
        o.records.clearRetainingCapacity();
    }

    fn take(o: *Observer) Error!Value {
        const list = try o.world.rt.newArray(o.records.items);
        try o.world.rt.heap.root(&list.cell);
        o.records.clearRetainingCapacity();
        return .{ .object = list };
    }

    /// Call the callback with what there is to tell.
    fn tell(o: *Observer) Error!void {
        const w = o.world;
        const m = w.rt.heap.mark();
        defer w.rt.heap.release(m);
        try w.rt.heap.root(&o.object.cell);
        if (o.kind == .mutation) o.drop({}, isTransient);
        if (o.records.items.len == 0) return;
        const list = try o.take();
        const own: Value = .{ .object = o.object };
        _ = try w.callback(o.callback, own, &.{ list, own });
    }
};

/// The observers of a page.
pub const Watch = struct {
    /// Those that looked at something, oldest first. Each takes itself off when it ends.
    list: std.ArrayList(*Observer) = .empty,
    /// The microtask that calls mutation observers is waiting; the task for intersections is.
    queued: bool = false,
    posted: bool = false,
    /// The page as resize and intersection observers last saw it.
    seen: ?Seen = null,

    const Seen = struct { version: u64, arrivals: u64, scroll: [2]f32, moves: u64, options: page_mod.Options };

    pub fn trace(t: *Watch, h: *js.Heap) void {
        for (t.list.items) |o| if (o.records.items.len > 0) h.visit(&o.object.cell);
    }

    pub fn deinit(t: *Watch, w: *World) void {
        var l = t.list;
        t.list = .empty;
        l.deinit(w.a);
    }

    fn now(w: *const World, v: *const View) Seen {
        return .{ .version = w.version, .arrivals = v.arrivals, .scroll = w.scroll, .moves = v.moves, .options = v.options };
    }

    /// Whether there may be sizes and places to tell of.
    pub fn wants(t: *const Watch, w: *const World) bool {
        const v = w.view orelse return false;
        for (t.list.items) |o| {
            if (o.kind == .mutation or o.regs.items.len == 0) continue;
            return if (t.seen) |s| !std.meta.eql(s, now(w, v)) else true;
        }
        return false;
    }
};

/// The observers of a kind, rooted. Calling one may end others or add some.
fn of(w: *World, kind: Kind, out: *std.ArrayList(*Observer)) Error!void {
    for (w.watch.list.items) |o| if (o.kind == kind) {
        try w.rt.heap.root(&o.object.cell);
        try out.append(w.a, o);
    };
}

// ---- mutations --------------------------------------------------------------------------------------------

/// Whether changes have to be told to anyone.
pub fn isWatched(w: *const World) bool {
    for (w.watch.list.items) |o| if (o.kind == .mutation) return true;
    return false;
}

const Change = union(enum) {
    attribute: struct { ns: dom.AttrNs, name: []const u8, old: ?[]const u8 },
    data: []const u8,
    children: struct { added: []const NodeId, removed: []const NodeId, prev: NodeId, next: NodeId },
};

fn hasName(filter: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, filter, 0);
    while (it.next()) |x| if (x.len > 0 and std.mem.eql(u8, x, name)) return true;
    return false;
}

fn record(w: *World, target: NodeId, change: Change) Error!void {
    const rt = w.rt;
    const m = rt.heap.mark();
    defer rt.heap.release(m);
    const pinned = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(pinned);
    _ = try w.pin(target);
    if (change == .children) for ([_][]const NodeId{ change.children.added, change.children.removed }) |l| try w.pins.appendSlice(w.a, l);

    var list: std.ArrayList(*Observer) = .empty;
    defer list.deinit(w.a);
    try of(w, .mutation, &list);
    for (list.items) |o| {
        var interested = false;
        var old = false;
        var x = target;
        while (x != none) : (x = w.doc.get(x).parent) {
            try rt.tick(1 + o.regs.items.len);
            for (o.regs.items) |r| {
                if (w.doc.deref(r.node) != x or x != target and !r.subtree) continue;
                switch (change) {
                    .attribute => |c| {
                        if (!r.attributes) continue;
                        if (r.filter) |f| if (c.ns != .none or !hasName(f, c.name)) continue;
                        old = old or r.old_attribute;
                    },
                    .data => {
                        if (!r.character_data) continue;
                        old = old or r.old_data;
                    },
                    .children => if (!r.child_list) continue,
                }
                interested = true;
            }
        }
        if (interested) {
            const e = try entry(w, .MutationRecord);
            e.set(.target, try w.value(target));
            switch (change) {
                .attribute => |c| {
                    e.set(.type, try bind.name_(rt, "attributes"));
                    e.set(.attributeName, try bind.name_(rt, c.name));
                    e.set(.attributeNamespace, if (c.ns == .none) .null else try bind.name_(rt, w.doc.attrUri(c.ns)));
                    if (old) if (c.old) |s| e.set(.oldValue, try bind.string(rt, s));
                },
                .data => |s| {
                    e.set(.type, try bind.name_(rt, "characterData"));
                    if (old) e.set(.oldValue, try bind.string(rt, s));
                },
                .children => |c| {
                    e.set(.type, try bind.name_(rt, "childList"));
                    e.set(.previousSibling, try w.value(c.prev));
                    e.set(.nextSibling, try w.value(c.next));
                },
            }
            const c = if (change == .children) change.children else @FieldType(Change, "children"){ .added = &.{}, .removed = &.{}, .prev = none, .next = none };
            e.set(.addedNodes, try collection.fixed(w, c.added));
            e.set(.removedNodes, try collection.fixed(w, c.removed));
            try o.records.append(w.a, .{ .object = e.object });
            try queue(w);
        }
        if (change == .children) for (change.children.removed) |gone| try follow(w, o, target, gone);
    }
}

/// What happens in a tree that was taken out still counts until the observer is called.
fn follow(w: *World, o: *Observer, parent: NodeId, gone: NodeId) Error!void {
    var found: std.ArrayList(Reg) = .empty;
    defer found.deinit(w.a);
    var x = parent;
    while (x != none) : (x = w.doc.get(x).parent) {
        try w.rt.tick(1 + o.regs.items.len);
        // Adding one may throw out those whose nodes are gone, and move the rest.
        found.clearRetainingCapacity();
        for (o.regs.items) |r| if (r.subtree and w.doc.deref(r.node) == x) try found.append(w.a, r);
        for (found.items) |r_| {
            var r = r_;
            r.filter = if (r.filter) |f| try w.a.dupe(u8, f) else null;
            if (!r.transient) r.source = r.node;
            r.transient = true;
            try o.add(gone, r);
            try queue(w);
        }
    }
}

/// For what is taken out before `children` tells of it together with what replaces it.
pub fn leaving(w: *World, parent: NodeId, removed: []const NodeId) Error!void {
    var i: usize = 0;
    while (i < w.watch.list.items.len) : (i += 1) {
        const o = w.watch.list.items[i];
        if (o.kind == .mutation) for (removed) |gone| try follow(w, o, parent, gone);
    }
}

/// To be called before the attribute changes; `old` is null when there is none.
pub fn attribute(w: *World, id: NodeId, ns: dom.AttrNs, name: []const u8) Error!void {
    if (!isWatched(w)) return;
    const old = for (w.doc.get(id).attrs) |a| {
        if (a.ns == ns and std.mem.eql(u8, a.name, name)) break a.value;
    } else null;
    try record(w, id, .{ .attribute = .{ .ns = ns, .name = name, .old = old } });
}

/// To be called before the text changes.
pub fn data(w: *World, id: NodeId, old: []const u8) Error!void {
    if (isWatched(w)) try record(w, id, .{ .data = old });
}

/// What was taken out must be told of while it is still in, what was put in once it is.
pub fn children(w: *World, parent: NodeId, added: []const NodeId, removed: []const NodeId, prev: NodeId, next: NodeId) Error!void {
    if (added.len + removed.len > 0) try record(w, parent, .{ .children = .{ .added = added, .removed = removed, .prev = prev, .next = next } });
}

pub fn queue(w: *World) Error!void {
    if (w.watch.queued) return;
    const rt = w.rt;
    const job = try js.function.newNative(rt, notifyMutations, "", 0, 0, &.{});
    try rt.enqueue(.{ .kind = .host, .realm = rt.realm, .a = .{ .object = job } });
    w.watch.queued = true;
}

fn notifyMutations(rt: *Runtime, _: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    w.watch.queued = false;
    var list: std.ArrayList(*Observer) = .empty;
    defer list.deinit(w.a);
    try of(w, .mutation, &list);
    // Slots that change while observers are told wait for the next time.
    var slots = w.slots_changed;
    w.slots_changed = .empty;
    defer slots.deinit(w.a);
    // The same goes for an observer that has nothing to hear of yet.
    const due = try w.a.alloc(bool, list.items.len);
    defer w.a.free(due);
    for (list.items, due) |o, *x| x.* = o.records.items.len > 0;
    for (list.items, due) |o, x| if (x) try o.tell() else o.drop({}, Observer.isTransient);
    try @import("shadow.zig").tellSlots(w, slots.items);
    return .undefined;
}

// ---- sizes and places ---------------------------------------------------------------------------------------

/// Tell of every size and place that is not as last told. For after the callbacks of a frame.
pub fn update(w: *World) Error!void {
    const v = w.view orelse return;
    if (!w.watch.wants(w)) return;
    const missed = try sizes(w, v);
    try places(w, v);
    w.watch.seen = if (missed) null else Watch.now(w, v);
}

const Sizes = struct { content: [2]f32, border: [2]f32, at: [2]f32 };

fn sizesOf(v: *View, id: NodeId) Error!Sizes {
    const b = v.boxOf(id) catch return error.OutOfMemory;
    const k = b orelse {
        // Inline boxes have no content box to speak of; SVG elements have their bounding box.
        const f = if (v.page.doc.get(id).ns == .svg and v.isShown(id)) v.flatOf(id) else return .{ .content = .{ 0, 0 }, .border = .{ 0, 0 }, .at = .{ 0, 0 } };
        return .{ .content = .{ f.w, f.h }, .border = .{ f.w, f.h }, .at = .{ 0, 0 } };
    };
    return .{
        .content = .{
            @max(0, k.w - k.border[1] - k.border[3] - k.padding[1] - k.padding[3]),
            @max(0, k.h - k.border[0] - k.border[2] - k.padding[0] - k.padding[2]),
        },
        .border = .{ k.w, k.h },
        .at = .{ k.padding[3], k.padding[0] },
    };
}

fn depthOf(w: *World, id: NodeId) Error!u32 {
    var n: u32 = 0;
    var x = id;
    while (x != none) : (x = w.doc.parentOrHost(x)) {
        try w.rt.tick(1);
        n += 1;
    }
    return n;
}

fn sizeFor(r: *const Reg, s: Sizes, density: f32) [2]f32 {
    return switch (r.box) {
        .content => s.content,
        .border => s.border,
        .device => .{ @round(s.content[0] * density), @round(s.content[1] * density) },
    };
}

/// True when some were left for the next frame, as they stand no deeper than one already told.
fn sizes(w: *World, v: *View) Error!bool {
    const rt = w.rt;
    var least: u32 = 0;
    while (true) {
        const m = rt.heap.mark();
        defer rt.heap.release(m);
        var list: std.ArrayList(*Observer) = .empty;
        defer list.deinit(w.a);
        try of(w, .resize, &list);
        var shallowest: u32 = std.math.maxInt(u32);
        var skipped = false;
        for (list.items) |o| for (o.regs.items) |*r| {
            const id = w.doc.deref(r.node);
            if (id == none) continue;
            const s = try sizesOf(v, id);
            const size = sizeFor(r, s, v.options.density);
            if (std.meta.eql(size, r.size)) continue;
            const depth = try depthOf(w, id);
            if (depth <= least) {
                skipped = true;
                continue;
            }
            shallowest = @min(shallowest, depth);
            r.size = size;
            const inner = rt.heap.mark();
            defer rt.heap.release(inner);
            const e = try entry(w, .ResizeObserverEntry);
            e.set(.target, try w.value(id));
            e.set(.contentRect, try geometry.rect(w, s.at[0], s.at[1], s.content[0], s.content[1]));
            const d = v.options.density;
            e.set(.borderBoxSize, try sizeList(w, s.border));
            e.set(.contentBoxSize, try sizeList(w, s.content));
            e.set(.devicePixelContentBoxSize, try sizeList(w, .{ @round(s.content[0] * d), @round(s.content[1] * d) }));
            try o.records.append(w.a, .{ .object = e.object });
        };
        if (shallowest == std.math.maxInt(u32)) {
            if (skipped) try tooDeep(w);
            return skipped;
        }
        for (list.items) |o| try o.tell();
        least = shallowest;
    }
}

fn sizeList(w: *World, s: [2]f32) Error!Value {
    const e = try entry(w, .ResizeObserverSize);
    e.set(.inlineSize, bind.number(s[0]));
    e.set(.blockSize, bind.number(s[1]));
    const v = try bind.frozen(w.rt, &.{.{ .object = e.object }});
    try w.rt.rootValue(v);
    return v;
}

fn tooDeep(w: *World) Error!void {
    const e = try events.create(w, .ErrorEvent, "error", .{ .cancelable = true });
    e.set(.ErrorEvent, "message", try bind.string(w.rt, "ResizeObserver loop completed with undelivered notifications."));
    _ = try events.dispatch(w, e, w.window.object);
}

const Area = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    /// Null when they do not even touch.
    fn cut(a: Area, b: Area) ?Area {
        const x = @max(a.x, b.x);
        const y = @max(a.y, b.y);
        const right = @min(a.x + a.w, b.x + b.w);
        const low = @min(a.y + a.h, b.y + b.h);
        return if (right < x or low < y) null else .{ .x = x, .y = y, .w = right - x, .h = low - y };
    }

    fn value(a: Area, w: *World) Error!Value {
        return geometry.rect(w, a.x, a.y, a.w, a.h);
    }
};

/// A border box in the window.
fn areaOf(w: *World, v: *View, id: NodeId) Error!Area {
    const r = v.rect(id) catch return error.OutOfMemory;
    return .{ .x = r.x - w.scroll[0], .y = r.y - w.scroll[1], .w = r.w, .h = r.h };
}

/// The padding box, which is what an element that clips shows.
fn innerOf(w: *World, v: *View, id: NodeId) Error!Area {
    const a = try areaOf(w, v, id);
    const b = (v.boxOf(id) catch return error.OutOfMemory) orelse return a;
    return .{ .x = a.x + b.border[3], .y = a.y + b.border[0], .w = @max(0, a.w - b.border[1] - b.border[3]), .h = @max(0, a.h - b.border[0] - b.border[2]) };
}

fn clips(v: *View, id: NodeId) Error!bool {
    const s = (v.styleOf(id) catch return error.OutOfMemory) orelse return false;
    return s.overflow_x != .visible or s.overflow_y != .visible;
}

fn places(w: *World, v: *View) Error!void {
    const rt = w.rt;
    const m = rt.heap.mark();
    defer rt.heap.release(m);
    var list: std.ArrayList(*Observer) = .empty;
    defer list.deinit(w.a);
    try of(w, .intersection, &list);
    var any = false;
    for (list.items) |o| for (o.regs.items) |*r| {
        const id = w.doc.deref(r.node);
        // One in another document is in no window; only a root of its own is there to compare with.
        if (id == none or !o.has_root and try node.documentOf(w, id) != dom.Document.root) continue;
        try rt.tick(10);
        _ = v.fresh() catch return error.OutOfMemory;
        const root = if (o.has_root) w.doc.deref(o.root) else dom.Document.root;
        const whole = root == none or w.doc.get(root).kind == .document;
        var frame: Area = if (whole) .{ .x = 0, .y = 0, .w = v.options.width, .h = v.options.height } else if (try clips(v, root)) try innerOf(w, v, root) else try areaOf(w, v, root);
        const size = [2]f32{ frame.w, frame.h };
        const by = struct {
            fn of_(g: Margin, whole_: f32) f32 {
                return if (g.percent) g.v / 100 * whole_ else g.v;
            }
        }.of_;
        frame.x -= by(o.margins[3], size[0]);
        frame.y -= by(o.margins[0], size[1]);
        frame.w = @max(0, frame.w + by(o.margins[1], size[0]) + by(o.margins[3], size[0]));
        frame.h = @max(0, frame.h + by(o.margins[0], size[1]) + by(o.margins[2], size[1]));

        const shown = v.isShown(id) and w.doc.isConnected(id);
        const target: Area = if (shown) try areaOf(w, v, id) else .{ .x = 0, .y = 0, .w = 0, .h = 0 };
        const seen: ?Area = if (shown) try visible(w, v, id, if (whole) none else root, target, frame) else null;
        const area = @as(f64, target.w) * target.h;
        const ratio: f64 = if (seen) |s| (if (area > 0) @min(1, @as(f64, s.w) * s.h / area) else 1) else 0;
        var index: i32 = 0;
        if (seen != null) for (o.thresholds.items) |t| {
            if (t <= ratio) index += 1;
        };
        if (index == r.threshold and (seen != null) == r.intersecting) continue;
        r.threshold = index;
        r.intersecting = seen != null;
        const inner = rt.heap.mark();
        defer rt.heap.release(inner);
        const e = try entry(w, .IntersectionObserverEntry);
        e.set(.target, try w.value(id));
        e.set(.time, bind.number(w.host.now(w.host.ctx)));
        e.set(.rootBounds, try (if (shown) frame else Area{ .x = 0, .y = 0, .w = 0, .h = 0 }).value(w));
        e.set(.boundingClientRect, try target.value(w));
        e.set(.intersectionRect, try (seen orelse Area{ .x = 0, .y = 0, .w = 0, .h = 0 }).value(w));
        e.set(.isIntersecting, bind.boolean(seen != null));
        e.set(.intersectionRatio, bind.number(ratio));
        try o.records.append(w.a, .{ .object = e.object });
        any = true;
    };
    if (any and !w.watch.posted) {
        try w.loop.post(w, .{ .run = notifyPlaces });
        w.watch.posted = true;
    }
}

/// What the boxes between the target and the root, and the root itself, leave to be seen.
fn visible(w: *World, v: *View, id: NodeId, root: NodeId, target: Area, frame: Area) Error!?Area {
    var left = target;
    var style = (v.styleOf(id) catch return error.OutOfMemory) orelse return null;
    var up = w.doc.get(id).parent;
    var found = root == none;
    while (up != none and w.doc.get(up).kind == .element) : (up = w.doc.get(up).parent) {
        try w.rt.tick(1);
        if (up == root) {
            // Only if it is one of the boxes the target is placed in.
            const s = (v.styleOf(up) catch return error.OutOfMemory) orelse return null;
            found = switch (style.position) {
                .fixed => s.transform != null or s.move != null,
                .absolute => s.isPositioned(),
                else => true,
            };
            break;
        }
        if (style.position == .fixed) continue;
        const s = (v.styleOf(up) catch return error.OutOfMemory) orelse continue;
        // An absolute box is not clipped by what lies between it and the box it is placed in.
        if (style.position == .absolute and !s.isPositioned()) continue;
        style = s;
        // The window shows what these two have to scroll.
        if (w.doc.isHtml(up, .html) or w.doc.isHtml(up, .body)) continue;
        if (s.overflow_x != .visible or s.overflow_y != .visible) left = left.cut(try innerOf(w, v, up)) orelse return null;
    }
    return if (found) left.cut(frame) else null;
}

fn notifyPlaces(w: *World, _: Value, _: Value) Error!void {
    w.watch.posted = false;
    var list: std.ArrayList(*Observer) = .empty;
    defer list.deinit(w.a);
    try of(w, .intersection, &list);
    for (list.items) |o| try o.tell();
}

// ---- what is told -------------------------------------------------------------------------------------------

/// A record or entry: values under names, all read-only.
const Entry = struct {
    world: *World,
    object: *js.Object = undefined,
    id: bind.Id,
    fields: [fields_most]Value = @splat(.null),

    pub fn trace(e: *Entry, h: *js.Heap) void {
        for (e.fields) |v| h.visitValue(v);
    }

    fn set(e: *Entry, comptime name: @EnumLiteral(), v: Value) void {
        inline for (entries) |x| if (e.id == x[0]) {
            inline for (x[1], 0..) |n, i| if (comptime std.mem.eql(u8, n, @tagName(name))) {
                e.fields[i] = v;
                return;
            };
        };
        unreachable;
    }
};

const fields_most = 9;
const Names = struct { bind.Id, []const []const u8 };
const entries = [_]Names{
    .{ .MutationRecord, &.{ "type", "target", "addedNodes", "removedNodes", "previousSibling", "nextSibling", "attributeName", "attributeNamespace", "oldValue" } },
    .{ .ResizeObserverEntry, &.{ "target", "contentRect", "borderBoxSize", "contentBoxSize", "devicePixelContentBoxSize" } },
    .{ .ResizeObserverSize, &.{ "inlineSize", "blockSize" } },
    .{ .IntersectionObserverEntry, &.{ "time", "rootBounds", "boundingClientRect", "intersectionRect", "isIntersecting", "intersectionRatio", "target" } },
};

fn entry(w: *World, id: bind.Id) Error!*Entry {
    return bind.makeAs(Entry, w, id, .{ .world = w, .id = id });
}

fn getEntry(rt: *Runtime, c: *const Call) Error!Value {
    const e = try bind.self(Entry, rt, c);
    const m = c.native().magic;
    if (e.id != entries[m >> 8][0]) return rt.throwType("Illegal invocation", .{});
    return e.fields[m & 255];
}

// ---- the interfaces ------------------------------------------------------------------------------------------

fn this(rt: *Runtime, c: *const Call) Error!*Observer {
    const o = try bind.self(Observer, rt, c);
    if (@intFromEnum(o.kind) != c.native().magic) return rt.throwType("Illegal invocation", .{});
    return o;
}

const ids = [_]bind.Id{ .MutationObserver, .ResizeObserver, .IntersectionObserver };

fn construct(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const kind: Kind = @enumFromInt(c.native().magic);
    const proto = try bind.protoFor(w, c, ids[c.native().magic]);
    try rt.heap.root(&proto.cell);
    if (!c.arg(0).isCallable()) return rt.throwType("parameter 1 is not of type 'Function'", .{});
    const o = try bind.make(Observer, w, proto, .{ .world = w, .kind = kind, .callback = c.args[0] });
    if (kind == .intersection) try readOptions(rt, o, c.arg(1));
    return .{ .object = o.object };
}

fn readOptions(rt: *Runtime, o: *Observer, v: Value) Error!void {
    const w = o.world;
    const root = try bind.member(rt, v, "root");
    if (!root.isNullish()) {
        const x = bind.cast(Wrap, root) orelse return rt.throwType("The root is not an Element or Document", .{});
        const k = w.doc.get(x.id).kind;
        if (k != .element and k != .document) return rt.throwType("The root is not an Element or Document", .{});
        o.root = w.doc.ref(x.id);
        o.has_root = true;
    }
    const margin = try bind.member(rt, v, "rootMargin");
    if (margin != .undefined) {
        const t = try bind.text(rt, margin);
        defer t.deinit();
        var n: usize = 0;
        var it = std.mem.tokenizeAny(u8, t.s, " \t\n");
        while (it.next()) |s| : (n += 1) {
            const percent = std.mem.endsWith(u8, s, "%");
            const cut: usize = if (percent) 1 else if (std.mem.endsWith(u8, s, "px")) 2 else 0;
            const x = std.fmt.parseFloat(f32, s[0 .. s.len - cut]) catch std.math.nan(f32);
            if (n == 4 or !std.math.isFinite(x) or cut == 0 and x != 0) return exception.throw(w, .SyntaxError, "rootMargin must be given in pixels or percent", .{});
            o.margins[n] = .{ .v = x, .percent = percent };
        }
        if (n == 1) o.margins[1] = o.margins[0];
        if (n == 1 or n == 2) o.margins[2] = o.margins[0];
        if (n >= 1 and n <= 3) o.margins[3] = o.margins[1];
    }
    const t = try bind.member(rt, v, "threshold");
    var list: std.ArrayList(Value) = .empty;
    defer list.deinit(w.a);
    if (t == .object) try bind.sequence(rt, t, &list) else try list.append(w.a, if (t == .undefined) bind.number(0) else t);
    for (list.items) |x| {
        const f = try bind.finite(rt, x);
        if (f < 0 or f > 1) return rt.throwRange("Threshold values must be numbers between 0 and 1", .{});
        try o.thresholds.append(w.a, f);
    }
    if (o.thresholds.items.len == 0) try o.thresholds.append(w.a, 0);
    std.mem.sort(f64, o.thresholds.items, {}, std.sort.asc(f64));
}

fn elementOf(rt: *Runtime, c: *const Call) Error!NodeId {
    if (bind.cast(Wrap, c.arg(0))) |x| if (x.world.doc.get(x.id).kind == .element) return x.id;
    return rt.throwType("parameter 1 is not of type 'Element'", .{});
}

fn observe(rt: *Runtime, c: *const Call) Error!Value {
    const o = try this(rt, c);
    if (o.kind == .mutation) return observeMutations(rt, c, o);
    const id = try elementOf(rt, c);
    var r: Reg = .{ .node = .{} };
    if (o.kind == .resize) {
        const b = try bind.member(rt, c.arg(1), "box");
        if (b != .undefined) {
            const t = try bind.text(rt, b);
            defer t.deinit();
            r.box = if (std.mem.eql(u8, t.s, "content-box")) .content else if (std.mem.eql(u8, t.s, "border-box")) .border else if (std.mem.eql(u8, t.s, "device-pixel-content-box")) .device else return rt.throwType("'{s}' is not a box", .{t.s[0..@min(t.s.len, 100)]});
        }
        if (o.find(id)) |x| if (x.box == r.box) return .undefined;
        o.drop(id, Observer.isOf);
    } else if (o.find(id) != null) return .undefined;
    try o.add(id, r);
    return .undefined;
}

fn observeMutations(rt: *Runtime, c: *const Call, o: *Observer) Error!Value {
    const w = o.world;
    const x = bind.cast(Wrap, c.arg(0)) orelse return rt.throwType("parameter 1 is not of type 'Node'", .{});
    const d = c.arg(1);
    var r: Reg = .{ .node = .{} };
    const attributes = try bind.member(rt, d, "attributes");
    const filter = try bind.member(rt, d, "attributeFilter");
    const old_attribute = try bind.member(rt, d, "attributeOldValue");
    const text = try bind.member(rt, d, "characterData");
    const old_data = try bind.member(rt, d, "characterDataOldValue");
    r.child_list = try bind.flag(rt, d, "childList");
    r.subtree = try bind.flag(rt, d, "subtree");
    r.attributes = if (attributes == .undefined) old_attribute != .undefined or filter != .undefined else rt.toBoolean(attributes);
    r.character_data = if (text == .undefined) old_data != .undefined else rt.toBoolean(text);
    r.old_attribute = rt.toBoolean(old_attribute);
    r.old_data = rt.toBoolean(old_data);
    if (!r.child_list and !r.attributes and !r.character_data) return rt.throwType("The options must set at least one of 'attributes', 'characterData', or 'childList' to true", .{});
    if (!r.attributes and (r.old_attribute or filter != .undefined)) return rt.throwType("The options ask for attributes and set 'attributes' to false", .{});
    if (!r.character_data and r.old_data) return rt.throwType("The options ask for old text and set 'characterData' to false", .{});
    if (filter != .undefined) {
        var list: std.ArrayList(Value) = .empty;
        defer list.deinit(w.a);
        try bind.sequence(rt, filter, &list);
        var names: std.ArrayList(u8) = .empty;
        errdefer names.deinit(w.a);
        for (list.items) |v| {
            const t = try bind.text(rt, v);
            defer t.deinit();
            try names.appendSlice(w.a, t.s);
            try names.append(w.a, 0);
        }
        r.filter = try names.toOwnedSlice(w.a);
    }
    // The same node again: these options take the place of the earlier ones.
    o.drop(x.id, Observer.isOf);
    try o.add(x.id, r);
    return .undefined;
}

fn unobserve(rt: *Runtime, c: *const Call) Error!Value {
    const o = try this(rt, c);
    const id = try elementOf(rt, c);
    if (o.find(id) == null) return .undefined;
    o.drop(id, Observer.isOf);
    o.forget(id);
    return .undefined;
}

fn disconnect(rt: *Runtime, c: *const Call) Error!Value {
    (try this(rt, c)).clear();
    return .undefined;
}

fn takeRecords(rt: *Runtime, c: *const Call) Error!Value {
    return (try this(rt, c)).take();
}

const Option = enum(u8) { root, rootMargin, thresholds };

fn option(rt: *Runtime, c: *const Call) Error!Value {
    const o = try bind.self(Observer, rt, c);
    const w = o.world;
    if (o.kind != .intersection) return rt.throwType("Illegal invocation", .{});
    switch (@as(Option, @enumFromInt(c.native().magic))) {
        .root => return if (o.has_root) w.value(w.doc.deref(o.root)) else .null,
        .rootMargin => {
            var b: std.ArrayList(u8) = .empty;
            defer b.deinit(w.a);
            for (o.margins, 0..) |g, i| try b.print(w.a, "{s}{d}{s}", .{ if (i > 0) " " else "", g.v, if (g.percent) "%" else "px" });
            return bind.string(rt, b.items);
        },
        .thresholds => {
            if (o.frozen) |x| return .{ .object = x };
            const list = try w.a.alloc(Value, o.thresholds.items.len);
            defer w.a.free(list);
            for (o.thresholds.items, list) |t, *v| v.* = bind.number(t);
            const v = try bind.frozen(rt, list);
            o.frozen = v.object;
            return v;
        },
    }
}

fn act(comptime name: []const u8, comptime f: js.NativeFn, comptime kind: Kind, comptime len: u32) bind.Method {
    return .{ .name = name, .f = f, .len = len, .magic = @intFromEnum(kind) };
}

pub const interfaces = blk: {
    var list: [3 + entries.len]bind.Interface = undefined;
    list[0] = .{ .id = .MutationObserver, .construct = construct, .construct_magic = 0, .len = 1, .methods = &.{ act("observe", observe, .mutation, 1), act("disconnect", disconnect, .mutation, 0), act("takeRecords", takeRecords, .mutation, 0) } };
    list[1] = .{ .id = .ResizeObserver, .construct = construct, .construct_magic = 1, .len = 1, .methods = &.{ act("observe", observe, .resize, 1), act("unobserve", unobserve, .resize, 1), act("disconnect", disconnect, .resize, 0) } };
    list[2] = .{
        .id = .IntersectionObserver,
        .construct = construct,
        .construct_magic = 2,
        .len = 1,
        .attributes = &.{ .{ .name = "root", .get = option, .magic = 0 }, .{ .name = "rootMargin", .get = option, .magic = 1 }, .{ .name = "thresholds", .get = option, .magic = 2 } },
        .methods = &.{ act("observe", observe, .intersection, 1), act("unobserve", unobserve, .intersection, 1), act("disconnect", disconnect, .intersection, 0), act("takeRecords", takeRecords, .intersection, 0) },
    };
    for (entries, 0..) |e, i| {
        var attributes: [e[1].len]bind.Attribute = undefined;
        for (e[1], 0..) |n, k| attributes[k] = .{ .name = n, .get = getEntry, .magic = @intCast(i << 8 | k) };
        const own = attributes;
        list[3 + i] = .{ .id = e[0], .attributes = &own };
    }
    const all = list;
    break :blk all;
};
