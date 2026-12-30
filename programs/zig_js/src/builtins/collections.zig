//! Map, Set, WeakMap, WeakSet, WeakRef and FinalizationRegistry.
const std = @import("std");
const v = @import("../value.zig");
const heap = @import("../heap.zig");
const obj = @import("../object.zig");
const vm = @import("../vm.zig");
const function = @import("function.zig");
const Runtime = @import("../runtime.zig").Runtime;
const Object = obj.Object;
const Call = obj.Call;
const Value = v.Value;
const Error = v.Error;
const Def = function.Def;

pub const Which = enum(u32) { map, set, weak_map, weak_set };

fn wrong(rt: *Runtime, c: *const Call) Error {
    return rt.throwType("Method called on incompatible receiver {f}", .{rt.fmtValue(c.this)});
}

pub fn constructor(rt: *Runtime, c: *const Call) Error!Value {
    const which: Which = @enumFromInt(c.native().magic);
    const nt = c.new_target orelse return rt.throwType("Constructor requires 'new'", .{});
    const proto = try function.prototypeFor(rt, nt, switch (which) {
        .map => .map_prototype,
        .set => .set_prototype,
        .weak_map => .weak_map_prototype,
        .weak_set => .weak_set_prototype,
    });
    const o = switch (which) {
        .map, .set => blk: {
            const d = try rt.gpa.create(obj.MapData);
            errdefer rt.gpa.destroy(d);
            d.* = .{};
            break :blk try Object.create(rt, proto, if (which == .map) .{ .map = d } else .{ .set = d });
        },
        else => blk: {
            const d = try rt.gpa.create(obj.WeakData);
            d.* = .{};
            const x = Object.create(rt, proto, if (which == .weak_map) .{ .weak_map = d } else .{ .weak_set = d }) catch |e| {
                rt.gpa.destroy(d);
                return e;
            };
            try rt.heap.weaks.append(rt.gpa, x);
            break :blk x;
        },
    };
    if (c.arg(0).isNullish()) return .{ .object = o };
    const keyed = which == .map or which == .weak_map;
    const adder = try o.get(rt, .{ .string = try rt.intern(.{ .latin1 = if (keyed) "set" else "add" }) });
    if (!adder.isCallable()) return rt.throwType("{f} is not a function", .{rt.fmtValue(adder)});
    var it = try vm.Iterator.init(rt, c.arg(0));
    while (try it.next(rt)) |x| {
        addEntry(rt, o, adder, x, keyed) catch |e| return it.fail(rt, e);
        it.release(rt);
    }
    return .{ .object = o };
}

fn addEntry(rt: *Runtime, o: *Object, adder: Value, x: Value, keyed: bool) Error!void {
    if (!keyed) {
        _ = try rt.call(adder, .{ .object = o }, &.{x});
        return;
    }
    if (x != .object) return rt.throwType("Iterator value {f} is not an entry object", .{rt.fmtValue(x)});
    const k = try x.object.get(rt, .{ .index = 0 });
    const y = try x.object.get(rt, .{ .index = 1 });
    _ = try rt.call(adder, .{ .object = o }, &.{ k, y });
}

fn data(rt: *Runtime, c: *const Call, is_map: bool) Error!*obj.MapData {
    if (c.this == .object) switch (c.this.object.data) {
        .map => |m| if (is_map) return m,
        .set => |m| if (!is_map) return m,
        else => {},
    };
    return wrong(rt, c);
}

/// The same to change it.
fn own(rt: *Runtime, c: *const Call) Error!*obj.MapData {
    const m = try data(rt, c, isMap(c));
    return if (m.guarded) wrong(rt, c) else m;
}

fn isMap(c: *const Call) bool {
    return c.native().magic & 1 == 0;
}

fn get(rt: *Runtime, c: *const Call) Error!Value {
    const e = (try (try data(rt, c, true)).find(rt, c.arg(0))) orelse return .undefined;
    return e.value;
}

fn has(rt: *Runtime, c: *const Call) Error!Value {
    return .{ .bool = try (try data(rt, c, isMap(c))).find(rt, c.arg(0)) != null };
}

fn put(rt: *Runtime, c: *const Call) Error!Value {
    const m = try own(rt, c);
    try m.put(rt, c.arg(0), if (isMap(c)) c.arg(1) else .undefined);
    return c.this;
}

fn delete(rt: *Runtime, c: *const Call) Error!Value {
    return .{ .bool = try (try own(rt, c)).delete(rt, c.arg(0)) };
}

fn clear(rt: *Runtime, c: *const Call) Error!Value {
    (try own(rt, c)).clear(rt);
    return .undefined;
}

fn size(rt: *Runtime, c: *const Call) Error!Value {
    return .num((try data(rt, c, isMap(c))).index.size);
}

fn forEach(rt: *Runtime, c: *const Call) Error!Value {
    const d = try data(rt, c, isMap(c));
    if (!c.arg(0).isCallable()) return rt.throwType("{f} is not a function", .{rt.fmtValue(c.arg(0))});
    var seq: u64 = 0;
    const m = rt.heap.mark();
    while (d.at(rt, seq)) |e| {
        seq = e.seq + 1;
        const k = e.key;
        _ = try rt.call(c.arg(0), c.arg(1), &.{ if (isMap(c)) e.value else k, k, c.this });
        rt.heap.release(m);
        try rt.tick(1);
    }
    return .undefined;
}

/// Magic: bit 0 set, bits 1.. the iteration kind.
fn iterate(rt: *Runtime, c: *const Call) Error!Value {
    const n = c.native().magic;
    _ = try data(rt, c, isMap(c));
    const proto = rt.realm.get(if (isMap(c)) .map_iterator_prototype else .set_iterator_prototype);
    return .{ .object = try Object.create(rt, proto, .{ .map_iter = .{ .target = c.this.object, .kind = @enumFromInt(n >> 1), .is_map = isMap(c) } }) };
}

pub fn iteratorNext(rt: *Runtime, c: *const Call) Error!Value {
    if (c.this != .object or c.this.object.data != .map_iter) return wrong(rt, c);
    if (c.this.object.data.map_iter.is_map != isMap(c)) return wrong(rt, c);
    const x = try iteratorStep(rt, c.this.object);
    return rt.iterResult(x orelse .undefined, x == null);
}

/// The next value of a Map or Set iterator, or null at its end.
pub fn iteratorStep(rt: *Runtime, iterator: *Object) Error!?Value {
    const it = &iterator.data.map_iter;
    const o = it.target orelse return null;
    const d = if (it.is_map) o.data.map else o.data.set;
    const e = d.at(rt, it.seq) orelse {
        it.target = null;
        return null;
    };
    it.seq = e.seq + 1;
    const k = e.key;
    const x = if (it.is_map) e.value else k;
    return switch (it.kind) {
        .keys => k,
        .values => x,
        .entries => .{ .object = try rt.newArray(&.{ k, x }) },
    };
}

fn kindMagic(k: obj.IterKind, set: u32) u32 {
    return @as(u32, @intFromEnum(k)) << 1 | set;
}

/// getOrInsert, or getOrInsertComputed with bit 1.
fn getOrInsert(rt: *Runtime, c: *const Call) Error!Value {
    const m = try data(rt, c, true);
    const computed = c.native().magic & 2 != 0;
    if (computed and !c.arg(1).isCallable()) return rt.throwType("{f} is not a function", .{rt.fmtValue(c.arg(1))});
    if (try m.find(rt, c.arg(0))) |e| return e.value;
    const k: Value = if (c.arg(0) == .number and c.arg(0).number == 0) .zero else c.arg(0);
    const x = if (computed) try rt.call(c.arg(1), .undefined, &.{k}) else c.arg(1);
    try m.put(rt, k, x);
    return x;
}

// Set methods -----------------------------------------------------------------------------

/// GetSetRecord: anything with `size`, `has` and `keys`.
const Record = struct {
    object: *Object,
    size: f64,
    has: Value,
    keys: Value,

    fn of(rt: *Runtime, x: Value) Error!Record {
        if (x != .object) return rt.throwType("{f} is not an object", .{rt.fmtValue(x)});
        const n = try rt.toNumber(try x.object.get(rt, .{ .string = try rt.intern(.{ .latin1 = "size" }) }));
        if (n != n) return rt.throwType("The 'size' property must be a number", .{});
        const whole = @trunc(n);
        if (whole < 0) return rt.throwRange("'{d}' is an invalid size", .{whole});
        const h = try x.object.get(rt, .{ .string = try rt.intern(.{ .latin1 = "has" }) });
        if (!h.isCallable()) return rt.throwType("The 'has' property must be a function", .{});
        try rt.rootValue(h);
        const k = try x.object.get(rt, .{ .string = try rt.intern(.{ .latin1 = "keys" }) });
        if (!k.isCallable()) return rt.throwType("The 'keys' property must be a function", .{});
        try rt.rootValue(k);
        return .{ .object = x.object, .size = whole, .has = h, .keys = k };
    }

    fn holds(r: Record, rt: *Runtime, x: Value) Error!bool {
        return rt.toBoolean(try rt.call(r.has, .{ .object = r.object }, &.{x}));
    }

    fn iterate_(r: Record, rt: *Runtime) Error!vm.Iterator {
        return vm.Iterator.fromMethod(rt, .{ .object = r.object }, r.keys.object);
    }
};

const SetOp = enum(u32) { union_, intersection, difference, symmetric, subset, superset, disjoint };

fn setOp(rt: *Runtime, c: *const Call) Error!Value {
    const op: SetOp = @enumFromInt(c.native().magic);
    const mine = if (c.this == .object and c.this.object.data == .set) c.this.object.data.set else return wrong(rt, c);
    const other = try Record.of(rt, c.arg(0));
    const small = @as(f64, @floatFromInt(mine.index.size)) <= other.size;
    if (op == .subset and !small) return .{ .bool = false };
    if (op == .superset and @as(f64, @floatFromInt(mine.index.size)) < other.size) return .{ .bool = false };

    const made = switch (op) {
        .subset, .superset, .disjoint => null,
        else => try rt.gpa.create(obj.MapData),
    };
    const out = if (made) |d| blk: {
        d.* = .{};
        break :blk Object.create(rt, rt.realm.get(.set_prototype), .{ .set = d }) catch |e| {
            rt.gpa.destroy(d);
            return e;
        };
    } else null;
    const by_own = switch (op) {
        .intersection, .difference, .disjoint => small,
        .subset => true,
        else => false,
    };
    var it: ?vm.Iterator = if (by_own) null else try other.iterate_(rt);
    if (op == .union_ or op == .difference or op == .symmetric) {
        var seq: u64 = 0;
        while (mine.at(rt, seq)) |e| {
            seq = e.seq + 1;
            try rt.tick(1);
            try made.?.put(rt, e.key, .undefined);
        }
    }
    const m = rt.heap.mark();
    if (it) |*i| {
        i.m = m;
        while (try i.next(rt)) |x| {
            const there = try mine.find(rt, x) != null;
            switch (op) {
                .union_ => try made.?.put(rt, x, .undefined),
                .intersection => if (there) try made.?.put(rt, x, .undefined),
                .difference => _ = try made.?.delete(rt, x),
                .symmetric => if (there) {
                    _ = try made.?.delete(rt, x);
                } else try made.?.put(rt, x, .undefined),
                .superset, .disjoint => if (there == (op == .disjoint)) {
                    try i.close(rt);
                    return .{ .bool = false };
                },
                .subset => unreachable,
            }
            i.release(rt);
            try rt.tick(1);
        }
    } else {
        var seq: u64 = 0;
        while (mine.at(rt, seq)) |e| {
            seq = e.seq + 1;
            const x = e.key;
            try rt.rootValue(x);
            const theirs = try other.holds(rt, x);
            switch (op) {
                .intersection => if (theirs) try made.?.put(rt, x, .undefined),
                .difference => if (theirs) {
                    _ = try made.?.delete(rt, x);
                },
                .subset, .disjoint => if (theirs == (op == .disjoint)) return .{ .bool = false },
                else => unreachable,
            }
            rt.heap.release(m);
            try rt.tick(1);
        }
    }
    return if (out) |o| .{ .object = o } else .{ .bool = true };
}

fn setDef(name: []const u8, op: SetOp) Def {
    return .{ .name = name, .f = setOp, .len = 1, .magic = @intFromEnum(op) };
}

pub const map_statics = [_]Def{.{ .name = "groupBy", .f = @import("object.zig").groupBy, .len = 2, .magic = 1 }};
pub const map_methods = [_]Def{
    .{ .name = "getOrInsert", .f = getOrInsert, .len = 2 },
    .{ .name = "getOrInsertComputed", .f = getOrInsert, .len = 2, .magic = 2 },
    .{ .name = "clear", .f = clear },
    .{ .name = "delete", .f = delete, .len = 1 },
    .{ .name = "entries", .f = iterate, .magic = kindMagic(.entries, 0) },
    .{ .name = "forEach", .f = forEach, .len = 1 },
    .{ .name = "get", .f = get, .len = 1 },
    .{ .name = "has", .f = has, .len = 1 },
    .{ .name = "keys", .f = iterate, .magic = kindMagic(.keys, 0) },
    .{ .name = "set", .f = put, .len = 2 },
    .{ .name = "size", .f = size, .kind = .getter },
    .{ .name = "values", .f = iterate, .magic = kindMagic(.values, 0) },
};
pub const set_methods = [_]Def{
    setDef("difference", .difference),
    setDef("intersection", .intersection),
    setDef("isDisjointFrom", .disjoint),
    setDef("isSubsetOf", .subset),
    setDef("isSupersetOf", .superset),
    setDef("symmetricDifference", .symmetric),
    setDef("union", .union_),
    .{ .name = "add", .f = put, .len = 1, .magic = 1 },
    .{ .name = "clear", .f = clear, .magic = 1 },
    .{ .name = "delete", .f = delete, .len = 1, .magic = 1 },
    .{ .name = "entries", .f = iterate, .magic = kindMagic(.entries, 1) },
    .{ .name = "forEach", .f = forEach, .len = 1, .magic = 1 },
    .{ .name = "has", .f = has, .len = 1, .magic = 1 },
    .{ .name = "size", .f = size, .kind = .getter, .magic = 1 },
    .{ .name = "values", .f = iterate, .magic = kindMagic(.values, 1) },
};
pub const map_iterator = [_]Def{.{ .name = "next", .f = iteratorNext, .magic = 0 }};
pub const set_iterator = [_]Def{.{ .name = "next", .f = iteratorNext, .magic = 1 }};

// Weak collections ------------------------------------------------------------------------

/// CanBeHeldWeakly: objects and unregistered symbols.
fn weakCell(x: Value) ?*heap.Cell {
    return switch (x) {
        .object => |o| &o.cell,
        .symbol => |s| if (s.registered) null else &s.cell,
        else => null,
    };
}

fn weakData(rt: *Runtime, c: *const Call) Error!*obj.WeakData {
    if (c.this == .object) switch (c.this.object.data) {
        .weak_map => |m| if (isMap(c)) return m,
        .weak_set => |m| if (!isMap(c)) return m,
        else => {},
    };
    return wrong(rt, c);
}

fn weakGet(rt: *Runtime, c: *const Call) Error!Value {
    const d = try weakData(rt, c);
    return d.map.get(weakCell(c.arg(0)) orelse return .undefined) orelse .undefined;
}

fn weakHas(rt: *Runtime, c: *const Call) Error!Value {
    const d = try weakData(rt, c);
    return .{ .bool = d.map.contains(weakCell(c.arg(0)) orelse return .{ .bool = false }) };
}

fn weakDelete(rt: *Runtime, c: *const Call) Error!Value {
    const d = try weakData(rt, c);
    // The ephemeron index entry stays; a lookup through it simply finds nothing.
    return .{ .bool = d.remove(weakCell(c.arg(0)) orelse return .{ .bool = false }) };
}

fn weakPut(rt: *Runtime, c: *const Call) Error!Value {
    const d = try weakData(rt, c);
    const k = weakCell(c.arg(0)) orelse return rt.throwType("Invalid value used as weak collection key: {f}", .{rt.fmtValue(c.arg(0))});
    if (!d.map.contains(k) and isMap(c)) {
        const g = try rt.heap.ephemerons.getOrPut(rt.gpa, k);
        if (!g.found_existing) g.value_ptr.* = .empty;
        const o = c.this.object;
        try rt.tick(g.value_ptr.items.len / 2);
        if (std.mem.indexOfScalar(*Object, g.value_ptr.items, o) == null) try g.value_ptr.append(rt.gpa, o);
        k.weak_key = true;
    }
    try d.map.put(rt.gpa, k, if (isMap(c)) c.arg(1) else .undefined);
    return c.this;
}

fn weakGetOrInsert(rt: *Runtime, c: *const Call) Error!Value {
    const d = try weakData(rt, c);
    const k = weakCell(c.arg(0)) orelse return rt.throwType("Invalid value used as weak collection key: {f}", .{rt.fmtValue(c.arg(0))});
    const computed = c.native().magic & 2 != 0;
    if (computed and !c.arg(1).isCallable()) return rt.throwType("{f} is not a function", .{rt.fmtValue(c.arg(1))});
    if (d.map.get(k)) |x| return x;
    var given = c.*;
    const x = if (computed) try rt.call(c.arg(1), .undefined, &.{c.arg(0)}) else c.arg(1);
    given.args = &.{ c.arg(0), x };
    _ = try weakPut(rt, &given);
    return x;
}

pub const weak_map_methods = [_]Def{
    .{ .name = "getOrInsert", .f = weakGetOrInsert, .len = 2 },
    .{ .name = "getOrInsertComputed", .f = weakGetOrInsert, .len = 2, .magic = 2 },
    .{ .name = "delete", .f = weakDelete, .len = 1 },
    .{ .name = "get", .f = weakGet, .len = 1 },
    .{ .name = "has", .f = weakHas, .len = 1 },
    .{ .name = "set", .f = weakPut, .len = 2 },
};
pub const weak_set_methods = [_]Def{
    .{ .name = "add", .f = weakPut, .len = 1, .magic = 1 },
    .{ .name = "delete", .f = weakDelete, .len = 1, .magic = 1 },
    .{ .name = "has", .f = weakHas, .len = 1, .magic = 1 },
};

pub fn weakRefConstructor(rt: *Runtime, c: *const Call) Error!Value {
    const nt = c.new_target orelse return rt.throwType("Constructor WeakRef requires 'new'", .{});
    const t = weakCell(c.arg(0)) orelse return rt.throwType("WeakRef: target must be an object", .{});
    const o = try Object.create(rt, try function.prototypeFor(rt, nt, .weak_ref_prototype), .{ .weak_ref = t });
    try rt.heap.weaks.append(rt.gpa, o);
    try rt.kept_alive.append(rt.gpa, t);
    return .{ .object = o };
}

fn deref(rt: *Runtime, c: *const Call) Error!Value {
    if (c.this != .object or c.this.object.data != .weak_ref) return wrong(rt, c);
    const t = c.this.object.data.weak_ref orelse return .undefined;
    // Kept alive until the current job ends, once per reference is enough.
    if (std.mem.indexOfScalar(*heap.Cell, rt.kept_alive.items[rt.kept_alive.items.len -| 8..], t) == null)
        try rt.kept_alive.append(rt.gpa, t);
    return if (t.kind == .object)
        .{ .object = @alignCast(@fieldParentPtr("cell", t)) }
    else
        .{ .symbol = @alignCast(@fieldParentPtr("cell", t)) };
}

pub const weak_ref_methods = [_]Def{.{ .name = "deref", .f = deref }};

pub fn registryConstructor(rt: *Runtime, c: *const Call) Error!Value {
    const nt = c.new_target orelse return rt.throwType("Constructor FinalizationRegistry requires 'new'", .{});
    if (!c.arg(0).isCallable()) return rt.throwType("FinalizationRegistry: cleanup must be callable", .{});
    const proto = try function.prototypeFor(rt, nt, .fin_reg_prototype);
    const f = try rt.gpa.create(obj.FinReg);
    f.* = .{ .cleanup = c.arg(0).object, .realm = rt.realm };
    const o = Object.create(rt, proto, .{ .fin_reg = f }) catch |e| {
        rt.gpa.destroy(f);
        return e;
    };
    try rt.heap.weaks.append(rt.gpa, o);
    return .{ .object = o };
}

fn registry(rt: *Runtime, c: *const Call) Error!*obj.FinReg {
    if (c.this == .object and c.this.object.data == .fin_reg) return c.this.object.data.fin_reg;
    return wrong(rt, c);
}

fn register(rt: *Runtime, c: *const Call) Error!Value {
    const f = try registry(rt, c);
    const t = weakCell(c.arg(0)) orelse return rt.throwType("FinalizationRegistry.prototype.register: invalid target", .{});
    if (try rt.sameValue(c.arg(0), c.arg(1))) return rt.throwType("FinalizationRegistry.prototype.register: target and holdings must not be same", .{});
    const token = weakCell(c.arg(2));
    if (token == null and c.arg(2) != .undefined) return rt.throwType("FinalizationRegistry.prototype.register: invalid unregister token", .{});
    try f.items.append(rt.gpa, .{ .target = t, .held = c.arg(1), .token = token });
    return .undefined;
}

fn unregister(rt: *Runtime, c: *const Call) Error!Value {
    const f = try registry(rt, c);
    const t = weakCell(c.arg(0)) orelse return rt.throwType("Invalid unregisterToken", .{});
    var w: usize = 0;
    const before = f.items.items.len;
    try rt.tick(before);
    for (f.items.items) |i| if (i.token != t) {
        f.items.items[w] = i;
        w += 1;
    };
    f.items.shrinkRetainingCapacity(w);
    return .{ .bool = w != before };
}

pub const registry_methods = [_]Def{
    .{ .name = "register", .f = register, .len = 2 },
    .{ .name = "unregister", .f = unregister, .len = 1 },
};
