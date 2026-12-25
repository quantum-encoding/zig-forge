//! What each cell kind points at, the root set, weak processing, and destruction.
const std = @import("std");
const churn = @import("churn.zig");
const heap = @import("heap.zig");
const v = @import("value.zig");
const Runtime = @import("runtime.zig").Runtime;
const Object = @import("object.zig").Object;
const obj = @import("object.zig");
const Shape = @import("shape.zig").Shape;
const String = @import("string.zig").String;
const BigInt = @import("bigint.zig").BigInt;
const Env = @import("env.zig").Env;
const Code = @import("bytecode.zig").Code;
const Realm = @import("realm.zig").Realm;
const Module = @import("module.zig").Module;
const Heap = heap.Heap;
const Cell = heap.Cell;

fn as(comptime T: type, c: *Cell) *T {
    return @alignCast(@fieldParentPtr("cell", c));
}

pub fn runtimeOf(h: *Heap) *Runtime {
    return @alignCast(@fieldParentPtr("heap", h));
}

pub fn roots(h: *Heap) void {
    runtimeOf(h).traceRoots(h);
}

pub fn children(h: *Heap, c: *Cell) void {
    if (c.weak_key) if (h.ephemerons.get(c)) |maps| {
        for (maps.items) |m| if (m.cell.marked) {
            if (m.data.weak_map.map.get(c)) |x| h.visitValue(x);
        };
    };
    switch (c.kind) {
        .shape => as(Shape, c).trace(h),
        .string => switch (as(String, c).data) {
            .rope => |r| {
                h.visit(&r[0].cell);
                h.visit(&r[1].cell);
            },
            else => {},
        },
        .symbol => if (as(v.Symbol, c).description) |d| h.visit(&d.cell),
        .bigint => {},
        .accessor => {
            const a = as(v.Accessor, c);
            if (a.get) |x| h.visit(&x.cell);
            if (a.set) |x| h.visit(&x.cell);
        },
        .object => as(Object, c).trace(h),
        .env => {
            const e = as(Env, c);
            if (e.parent) |p| h.visit(&p.cell);
            if (e.code) |x| h.visit(&x.cell);
            if (e.object) |x| h.visit(&x.cell);
            for (e.slots) |x| h.visitValue(x);
        },
        .code => as(Code, c).trace(h),
        .realm => as(Realm, c).trace(h),
        .module => as(Module, c).trace(h),
    }
}

/// After marking: clear weak references to dead cells and queue finalization jobs.
pub fn weak(h: *Heap) void {
    const rt = runtimeOf(h);
    var w: usize = 0;
    for (h.weaks.items) |o| {
        if (!o.cell.marked) continue;
        h.weaks.items[w] = o;
        w += 1;
        switch (o.data) {
            .weak_map, .weak_set => |d| d.prune(),
            .weak_ref => |t| if (t) |c| if (!c.marked) {
                o.data.weak_ref = null;
            },
            .fin_reg => |f| {
                for (f.items.items) |*i| {
                    if (i.token) |t| if (!t.marked) {
                        i.token = null;
                    };
                    if (i.target) |t| if (!t.marked) {
                        i.target = null;
                        if (!f.queued) {
                            f.queued = true;
                            rt.finalizers_pending = true;
                        }
                    };
                }
            },
            else => {},
        }
    }
    h.weaks.shrinkRetainingCapacity(w);
    if (h.ephemerons.count() == 0) return;
    // Removing while iterating is safe: removal leaves a tombstone in place.
    var gone: u32 = 0;
    var it = h.ephemerons.iterator();
    while (it.next()) |e| {
        const list = e.value_ptr;
        var n: usize = 0;
        if (e.key_ptr.*.marked) for (list.items) |m| if (m.cell.marked) {
            list.items[n] = m;
            n += 1;
        };
        list.shrinkRetainingCapacity(n);
        if (n == 0) {
            if (e.key_ptr.*.marked) e.key_ptr.*.weak_key = false;
            list.deinit(h.allocator());
            h.ephemerons.removeByPtr(e.key_ptr);
            gone += 1;
        }
    }
    if (gone != 0) churn.removed(&h.ephemerons, &h.ephemerons_gone, gone, std.hash_map.AutoContext(*Cell){});
}

pub fn detachShape(c: *Cell) void {
    as(Shape, c).detach();
}

pub fn destroy(h: *Heap, c: *Cell) void {
    const gpa = h.allocator();
    switch (c.kind) {
        .shape => {
            as(Shape, c).deinit(gpa);
            gpa.destroy(as(Shape, c));
        },
        .string => {
            const s = as(String, c);
            if (s.atom) runtimeOf(h).atoms.remove(s);
            switch (s.data) {
                inline .latin1, .wide => |d| gpa.free(d),
                .rope => {},
            }
            gpa.destroy(s);
        },
        .symbol => gpa.destroy(as(v.Symbol, c)),
        .bigint => {
            gpa.free(as(BigInt, c).limbs);
            gpa.destroy(as(BigInt, c));
        },
        .accessor => gpa.destroy(as(v.Accessor, c)),
        .object => {
            as(Object, c).deinit(gpa);
            gpa.destroy(as(Object, c));
        },
        .env => {
            gpa.free(as(Env, c).slots);
            gpa.destroy(as(Env, c));
        },
        .code => {
            as(Code, c).deinit(gpa);
            gpa.destroy(as(Code, c));
        },
        .realm => {
            as(Realm, c).deinit(gpa);
            gpa.destroy(as(Realm, c));
        },
        .module => {
            as(Module, c).deinit(gpa);
            gpa.destroy(as(Module, c));
        },
    }
}
