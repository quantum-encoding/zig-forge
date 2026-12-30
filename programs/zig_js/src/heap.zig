//! Precise, non-moving mark and sweep.
//!
//! Every garbage-collected type starts with a `Cell`. A collection can start only inside
//! `Heap.create` (or an explicit `collect`), never inside a plain allocation, so native code may
//! hold an object half-built between two side allocations.
//!
//! Rooting: `create` pushes the new cell on `temps`, and so do the engine calls that hand
//! native code a value it did not hold before. The interpreter drops them after each
//! instruction and native calls drop them on return, so native code is safe by default and
//! only loops need an explicit `mark`/`release`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const trace = @import("trace.zig");
const Value = @import("value.zig").Value;

pub const Kind = enum(u8) { shape, string, symbol, bigint, accessor, object, env, code, realm, module };

pub const Cell = struct {
    next: ?*Cell = null,
    /// Link in the gray list; marking needs no allocation and no recursion.
    gray: ?*Cell = null,
    kind: Kind,
    marked: bool = false,
    /// Key of at least one WeakMap entry: marking it must visit `Heap.ephemerons`.
    weak_key: bool = false,
};

const Object = @import("object.zig").Object;

pub const Heap = struct {
    parent: Allocator,
    /// Bytes handed out through `allocator()`, cells and side allocations together.
    bytes: usize = 0,
    limit: usize,
    /// Collect at the next `create` once `bytes` passes this.
    threshold: usize = 1 << 20,
    /// Collect at every `create`: the GC stress mode.
    stress: bool = false,
    disabled: u32 = 0,
    collections: u64 = 0,
    lists: [@typeInfo(Kind).@"enum".field_names.len]?*Cell = @splat(null),
    gray: ?*Cell = null,
    /// Cells the current collection has marked or swept, to charge for it.
    visited: u64 = 0,
    temps: std.ArrayList(*Cell) = .empty,
    /// Every live WeakMap, WeakSet, WeakRef and FinalizationRegistry.
    weaks: std.ArrayList(*Object) = .empty,
    /// WeakMap key -> the maps holding it; keeps ephemeron marking linear.
    ephemerons: std.AutoHashMapUnmanaged(*Cell, std.ArrayList(*Object)) = .empty,
    ephemerons_gone: u32 = 0,

    pub fn allocator(h: *Heap) Allocator {
        return .{ .ptr = h, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, a: Alignment, ra: usize) ?[*]u8 {
        const h: *Heap = @ptrCast(@alignCast(ctx));
        if (len > h.limit or h.bytes > h.limit - len) return null;
        const p = h.parent.rawAlloc(len, a, ra) orelse return null;
        h.bytes += len;
        // Whatever is allocated is also filled, and later freed.
        trace.runtimeOf(h).charge(len / 32);
        return p;
    }

    fn resize(ctx: *anyopaque, mem: []u8, a: Alignment, new: usize, ra: usize) bool {
        const h: *Heap = @ptrCast(@alignCast(ctx));
        if (new > mem.len and (new - mem.len > h.limit or h.bytes > h.limit - (new - mem.len))) return false;
        if (!h.parent.rawResize(mem, a, new, ra)) return false;
        h.bytes = h.bytes - mem.len + new;
        return true;
    }

    fn remap(ctx: *anyopaque, mem: []u8, a: Alignment, new: usize, ra: usize) ?[*]u8 {
        const h: *Heap = @ptrCast(@alignCast(ctx));
        if (new > mem.len and (new - mem.len > h.limit or h.bytes > h.limit - (new - mem.len))) return null;
        const p = h.parent.rawRemap(mem, a, new, ra) orelse return null;
        trace.runtimeOf(h).charge(new / 32);
        h.bytes = h.bytes - mem.len + new;
        return p;
    }

    fn free(ctx: *anyopaque, mem: []u8, a: Alignment, ra: usize) void {
        const h: *Heap = @ptrCast(@alignCast(ctx));
        h.parent.rawFree(mem, a, ra);
        h.bytes -= mem.len;
    }

    /// Allocate a cell holding `init`, rooted in `temps`. May collect first, so everything
    /// `init` points at must already be reachable from a root.
    pub fn create(h: *Heap, comptime T: type, kind: Kind, init: T) error{OutOfMemory}!*T {
        if (h.stress or h.bytes >= h.threshold) h.collect();
        const gpa = h.allocator();
        try h.temps.ensureUnusedCapacity(gpa, 1);
        const p = gpa.create(T) catch blk: {
            h.collect();
            break :blk try gpa.create(T);
        };
        p.* = init;
        p.cell = .{ .kind = kind, .next = h.lists[@intFromEnum(kind)] };
        h.lists[@intFromEnum(kind)] = &p.cell;
        // zig-lens-ignore: ASSUME-CAPACITY reserved above in this function
        h.temps.appendAssumeCapacity(&p.cell);
        return p;
    }

    /// Collect when a large side allocation would not fit, so garbage never causes a refusal.
    pub fn reserve(h: *Heap, len: usize) void {
        if (h.stress or h.bytes +| len >= h.threshold) h.collect();
    }

    pub fn root(h: *Heap, c: *Cell) error{OutOfMemory}!void {
        try h.temps.append(h.allocator(), c);
    }

    pub fn mark(h: *const Heap) usize {
        return h.temps.items.len;
    }

    pub fn release(h: *Heap, m: usize) void {
        h.temps.shrinkRetainingCapacity(m);
    }

    pub fn visit(h: *Heap, c: *Cell) void {
        if (c.marked) return;
        c.marked = true;
        c.gray = h.gray;
        h.gray = c;
    }

    pub fn visitValue(h: *Heap, v: Value) void {
        switch (v) {
            .string => |p| h.visit(&p.cell),
            .symbol => |p| h.visit(&p.cell),
            .bigint => |p| h.visit(&p.cell),
            .object => |p| h.visit(&p.cell),
            .accessor => |p| h.visit(&p.cell),
            .env => |p| if (p) |e| h.visit(&e.cell),
            else => {},
        }
    }

    pub fn drain(h: *Heap) void {
        while (h.gray) |c| {
            h.visited += 1;
            h.gray = c.gray;
            c.gray = null;
            trace.children(h, c);
        }
    }

    pub fn collect(h: *Heap) void {
        if (h.disabled != 0) return;
        h.collections += 1;
        h.visited = 0;
        for (h.temps.items) |c| h.visit(c);
        trace.roots(h);
        h.drain();
        trace.weak(h);
        const rt = trace.runtimeOf(h);
        if (rt.host.marked) |f| f(rt.host.ctx, h);
        h.sweep();
        // Next collection after the live heap doubles, but always before the limit.
        h.threshold = @max(1 << 20, h.bytes *| 2);
        h.threshold = @min(h.threshold, @max(h.limit - h.limit / 16, h.bytes +| h.limit / 64));
        // A script near its memory limit can force one collection after another.
        if (!h.stress) trace.runtimeOf(h).charge(h.visited);
    }

    fn sweep(h: *Heap) void {
        // Shapes first: a dying shape leaves its living parent's transition table.
        var s = h.lists[@intFromEnum(Kind.shape)];
        while (s) |c| : (s = c.next) if (!c.marked) trace.detachShape(c);
        for (&h.lists) |*list| {
            var link: *?*Cell = list;
            while (link.*) |c| {
                h.visited += 1;
                if (c.marked) {
                    c.marked = false;
                    link = &c.next;
                } else {
                    link.* = c.next;
                    trace.destroy(h, c);
                }
            }
        }
    }

    /// Free every cell. Nothing may use the heap afterwards.
    pub fn deinit(h: *Heap) void {
        const gpa = h.allocator();
        for (&h.lists) |*list| {
            while (list.*) |c| {
                list.* = c.next;
                trace.destroy(h, c);
            }
        }
        var it = h.ephemerons.valueIterator();
        while (it.next()) |l| l.deinit(gpa);
        h.ephemerons.deinit(gpa);
        h.weaks.deinit(gpa);
        h.temps.deinit(gpa);
    }
};
