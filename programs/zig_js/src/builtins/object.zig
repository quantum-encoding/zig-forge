//! Object, Reflect, Error, Symbol and Boolean.
const std = @import("std");
const v = @import("../value.zig");
const obj = @import("../object.zig");
const string = @import("../string.zig");
const convert = @import("../convert.zig");
const vm = @import("../vm.zig");
const proxy = @import("proxy.zig");
const function = @import("function.zig");
const Runtime = @import("../runtime.zig").Runtime;
const Realm = @import("../realm.zig").Realm;
const Object = obj.Object;
const Call = obj.Call;
const Value = v.Value;
const Key = v.Key;
const Desc = v.Desc;
const Error = v.Error;
const Def = function.Def;

pub fn constructor(rt: *Runtime, c: *const Call) Error!Value {
    if (c.new_target) |nt| if (nt != c.func)
        return .{ .object = try Object.create(rt, try function.prototypeFor(rt, nt, .object_prototype), .ordinary) };
    const x = c.arg(0);
    return .{ .object = if (x.isNullish()) try rt.newObject() else try rt.toObject(x) };
}

fn assign(rt: *Runtime, c: *const Call) Error!Value {
    const to = try rt.toObject(c.arg(0));
    if (c.args.len > 1) for (c.args[1..]) |x| {
        if (x.isNullish()) continue;
        const from = try rt.toObject(x);
        var keys = try from.ownKeys(rt);
        defer keys.deinit(rt.gpa);
        const m = rt.heap.mark();
        for (keys.items) |k| {
            const p = (try from.getOwn(rt, k)) orelse continue;
            if (p.attr.enumerable) try to.set(rt, k, try from.get(rt, k));
            rt.heap.release(m);
            try rt.tick(1);
        }
    };
    return .{ .object = to };
}

fn create(rt: *Runtime, c: *const Call) Error!Value {
    const p = c.arg(0);
    if (p != .object and p != .null) return rt.throwType("Object prototype may only be an Object or null: {f}", .{rt.fmtValue(p)});
    const o = try Object.create(rt, p.asObject(), .ordinary);
    if (c.arg(1) != .undefined) try defineAll(rt, o, c.arg(1));
    return .{ .object = o };
}

fn defineAll(rt: *Runtime, o: *Object, props: Value) Error!void {
    const from = try rt.toObject(props);
    var keys = try from.ownKeys(rt);
    defer keys.deinit(rt.gpa);
    var list: std.ArrayList(struct { k: Key, d: Desc }) = .empty;
    defer list.deinit(rt.gpa);
    for (keys.items) |k| {
        try rt.tick(1);
        const p = (try from.getOwn(rt, k)) orelse continue;
        if (!p.attr.enumerable) continue;
        try list.append(rt.gpa, .{ .k = k, .d = try proxy.toDescriptor(rt, try from.get(rt, k)) });
    }
    for (list.items) |x| try o.defineOrThrow(rt, x.k, x.d);
}

fn defineProperties(rt: *Runtime, c: *const Call) Error!Value {
    if (c.arg(0) != .object) return rt.throwType("Object.defineProperties called on non-object", .{});
    try defineAll(rt, c.arg(0).object, c.arg(1));
    return c.arg(0);
}

fn defineProperty(rt: *Runtime, c: *const Call) Error!Value {
    const is_reflect = c.native().magic == 1;
    if (c.arg(0) != .object) return rt.throwType("defineProperty called on non-object", .{});
    const k = try rt.toKey(c.arg(1));
    const d = try proxy.toDescriptor(rt, c.arg(2));
    if (is_reflect) return .{ .bool = try c.arg(0).object.defineOwn(rt, k, d) };
    try c.arg(0).object.defineOrThrow(rt, k, d);
    return c.arg(0);
}

const Listing = enum(u32) { keys, values, entries };

fn listing(rt: *Runtime, c: *const Call) Error!Value {
    const how: Listing = @enumFromInt(c.native().magic);
    const o = try rt.toObject(c.arg(0));
    var keys = try o.ownKeys(rt);
    defer keys.deinit(rt.gpa);
    const out = try rt.newArray(&.{});
    const m = rt.heap.mark();
    for (keys.items) |k| {
        try rt.tick(1);
        if (k == .symbol) continue;
        const p = (try o.getOwn(rt, k)) orelse continue;
        if (!p.attr.enumerable) continue;
        const x: Value = switch (how) {
            .keys => try rt.keyToValue(k),
            .values => try o.get(rt, k),
            .entries => .{ .object = try rt.newArray(&.{ try rt.keyToValue(k), try o.get(rt, k) }) },
        };
        try out.put(rt, .{ .index = out.array_len }, x, .all);
        rt.heap.release(m);
    }
    return .{ .object = out };
}

const Integrity = enum(u32) { prevent, seal, freeze };

fn setIntegrity(rt: *Runtime, c: *const Call) Error!Value {
    const how: Integrity = @enumFromInt(c.native().magic);
    const x = c.arg(0);
    if (x != .object) return x;
    const o = x.object;
    if (!try o.preventExtensions(rt)) return rt.throwType("Cannot prevent extensions", .{});
    if (how == .prevent) return x;
    var keys = try o.ownKeys(rt);
    defer keys.deinit(rt.gpa);
    for (keys.items) |k| {
        try rt.tick(1);
        var d: Desc = .{ .configurable = false };
        if (how == .freeze) {
            const p = (try o.getOwn(rt, k)) orelse continue;
            if (!p.attr.accessor) d.writable = false;
        }
        try o.defineOrThrow(rt, k, d);
    }
    return x;
}

fn testIntegrity(rt: *Runtime, c: *const Call) Error!Value {
    const how: Integrity = @enumFromInt(c.native().magic);
    const x = c.arg(0);
    if (x != .object) return .{ .bool = how != .prevent };
    const ext = try x.object.isExtensible(rt);
    if (how == .prevent or ext) return .{ .bool = ext and how == .prevent };
    var keys = try x.object.ownKeys(rt);
    defer keys.deinit(rt.gpa);
    for (keys.items) |k| {
        try rt.tick(1);
        const p = (try x.object.getOwn(rt, k)) orelse continue;
        if (p.attr.configurable or (how == .freeze and !p.attr.accessor and p.attr.writable)) return .{ .bool = false };
    }
    return .{ .bool = true };
}

fn fromEntries(rt: *Runtime, c: *const Call) Error!Value {
    if (c.arg(0).isNullish()) return rt.throwType("{f} is not iterable", .{rt.fmtValue(c.arg(0))});
    const o = try rt.newObject();
    var it = try vm.Iterator.init(rt, c.arg(0));
    while (try it.next(rt)) |x| {
        entryInto(rt, o, x) catch |e| return it.fail(rt, e);
        it.release(rt);
    }
    return .{ .object = o };
}

fn entryInto(rt: *Runtime, o: *Object, x: Value) Error!void {
    if (x != .object) return rt.throwType("Iterator value {f} is not an entry object", .{rt.fmtValue(x)});
    const k = try x.object.get(rt, .{ .index = 0 });
    const y = try x.object.get(rt, .{ .index = 1 });
    try o.createData(rt, try rt.toKey(k), y);
}

fn getOwnDescriptor(rt: *Runtime, c: *const Call) Error!Value {
    if (c.native().magic == 1 and c.arg(0) != .object) return rt.throwType("Reflect.getOwnPropertyDescriptor called on non-object", .{});
    const o = try rt.toObject(c.arg(0));
    const p = (try o.getOwn(rt, try rt.toKey(c.arg(1)))) orelse return .undefined;
    return .{ .object = try proxy.fromDescriptor(rt, p.desc()) };
}

fn getOwnDescriptors(rt: *Runtime, c: *const Call) Error!Value {
    const o = try rt.toObject(c.arg(0));
    var keys = try o.ownKeys(rt);
    defer keys.deinit(rt.gpa);
    const out = try rt.newObject();
    for (keys.items) |k| {
        try rt.tick(1);
        const p = (try o.getOwn(rt, k)) orelse continue;
        try out.createData(rt, k, .{ .object = try proxy.fromDescriptor(rt, p.desc()) });
    }
    return .{ .object = out };
}

/// 0: names, 1: symbols, 2: both (Reflect.ownKeys).
fn ownKeyList(rt: *Runtime, c: *const Call) Error!Value {
    const which = c.native().magic;
    if (which == 2 and c.arg(0) != .object) return rt.throwType("Reflect.ownKeys called on non-object", .{});
    const o = try rt.toObject(c.arg(0));
    var keys = try o.ownKeys(rt);
    defer keys.deinit(rt.gpa);
    const out = try rt.newArray(&.{});
    for (keys.items) |k| {
        if (which != 2 and (k == .symbol) != (which == 1)) continue;
        try out.put(rt, .{ .index = out.array_len }, try rt.keyToValue(k), .all);
    }
    return .{ .object = out };
}

fn getPrototypeOf(rt: *Runtime, c: *const Call) Error!Value {
    if (c.native().magic == 1 and c.arg(0) != .object) return rt.throwType("Reflect.getPrototypeOf called on non-object", .{});
    return Value.from(try (try rt.toObject(c.arg(0))).getProto(rt));
}

fn setPrototypeOf(rt: *Runtime, c: *const Call) Error!Value {
    const is_reflect = c.native().magic == 1;
    const p = c.arg(1);
    if (c.arg(0).isNullish() or (is_reflect and c.arg(0) != .object)) return rt.throwType("setPrototypeOf called on non-object", .{});
    if (p != .object and p != .null) return rt.throwType("Object prototype may only be an Object or null: {f}", .{rt.fmtValue(p)});
    if (c.arg(0) != .object) return c.arg(0);
    const ok = try c.arg(0).object.setProto(rt, p.asObject());
    if (is_reflect) return .{ .bool = ok };
    if (!ok) return rt.throwType("Cannot set prototype", .{});
    return c.arg(0);
}

fn is(rt: *Runtime, c: *const Call) Error!Value {
    return .{ .bool = try rt.sameValue(c.arg(0), c.arg(1)) };
}

fn hasOwnStatic(rt: *Runtime, c: *const Call) Error!Value {
    const o = try rt.toObject(c.arg(0));
    return .{ .bool = try o.hasOwn(rt, try rt.toKey(c.arg(1))) };
}

/// `Object.groupBy`, and `Map.groupBy` with magic 1.
pub fn groupBy(rt: *Runtime, c: *const Call) Error!Value {
    const is_map = c.native().magic == 1;
    if (c.arg(0).isNullish()) return rt.throwType("{f} is not iterable", .{rt.fmtValue(c.arg(0))});
    const f = c.arg(1);
    if (!f.isCallable()) return rt.throwType("{f} is not a function", .{rt.fmtValue(f)});
    const groups = try rt.gpa.create(obj.MapData);
    groups.* = .{};
    const m = Object.create(rt, rt.realm.get(.map_prototype), .{ .map = groups }) catch |e| {
        rt.gpa.destroy(groups);
        return e;
    };
    var it = try vm.Iterator.init(rt, c.arg(0));
    var n: f64 = 0;
    while (try it.next(rt)) |x| : (n += 1) {
        group(rt, groups, f, x, n, is_map) catch |e| return it.fail(rt, e);
        it.release(rt);
        try rt.tick(1);
    }
    if (is_map) return .{ .object = m };
    const o = try Object.create(rt, null, .ordinary);
    for (groups.entries.items) |e| {
        try rt.tick(1);
        try o.createData(rt, try rt.toKey(e.key), e.value);
    }
    return .{ .object = o };
}

fn group(rt: *Runtime, groups: *obj.MapData, f: Value, x: Value, n: f64, is_map: bool) Error!void {
    var k = try rt.call(f, .undefined, &.{ x, .{ .number = n } });
    if (!is_map) {
        k = try rt.toPrimitive(k, .string);
        // By way of a name of its own: written straight into `k`, the tag would be there before `k` is read.
        if (k != .symbol) {
            const s = try rt.toStr(k);
            k = .{ .string = s };
        }
        try rt.rootValue(k);
    }
    if (try groups.find(rt, k)) |e| return @import("array.zig").append(rt, e.value.object, x);
    try groups.put(rt, k, .{ .object = try rt.newArray(&.{x}) });
}

fn isError(_: *Runtime, c: *const Call) Error!Value {
    return .{ .bool = c.arg(0) == .object and c.arg(0).object.data == .err };
}

pub const error_statics = [_]Def{.{ .name = "isError", .f = isError, .len = 1 }};

pub const statics = [_]Def{
    .{ .name = "assign", .f = assign, .len = 2 },
    .{ .name = "create", .f = create, .len = 2 },
    .{ .name = "defineProperties", .f = defineProperties, .len = 2 },
    .{ .name = "defineProperty", .f = defineProperty, .len = 3 },
    .{ .name = "entries", .f = listing, .len = 1, .magic = @intFromEnum(Listing.entries) },
    .{ .name = "freeze", .f = setIntegrity, .len = 1, .magic = @intFromEnum(Integrity.freeze) },
    .{ .name = "fromEntries", .f = fromEntries, .len = 1 },
    .{ .name = "getOwnPropertyDescriptor", .f = getOwnDescriptor, .len = 2 },
    .{ .name = "getOwnPropertyDescriptors", .f = getOwnDescriptors, .len = 1 },
    .{ .name = "getOwnPropertyNames", .f = ownKeyList, .len = 1, .magic = 0 },
    .{ .name = "getOwnPropertySymbols", .f = ownKeyList, .len = 1, .magic = 1 },
    .{ .name = "getPrototypeOf", .f = getPrototypeOf, .len = 1 },
    .{ .name = "groupBy", .f = groupBy, .len = 2 },
    .{ .name = "hasOwn", .f = hasOwnStatic, .len = 2 },
    .{ .name = "is", .f = is, .len = 2 },
    .{ .name = "isExtensible", .f = testIntegrity, .len = 1, .magic = @intFromEnum(Integrity.prevent) },
    .{ .name = "isFrozen", .f = testIntegrity, .len = 1, .magic = @intFromEnum(Integrity.freeze) },
    .{ .name = "isSealed", .f = testIntegrity, .len = 1, .magic = @intFromEnum(Integrity.seal) },
    .{ .name = "keys", .f = listing, .len = 1, .magic = @intFromEnum(Listing.keys) },
    .{ .name = "preventExtensions", .f = setIntegrity, .len = 1, .magic = @intFromEnum(Integrity.prevent) },
    .{ .name = "seal", .f = setIntegrity, .len = 1, .magic = @intFromEnum(Integrity.seal) },
    .{ .name = "setPrototypeOf", .f = setPrototypeOf, .len = 2 },
    .{ .name = "values", .f = listing, .len = 1, .magic = @intFromEnum(Listing.values) },
};

// Object.prototype ------------------------------------------------------------------------

fn hasOwnProperty(rt: *Runtime, c: *const Call) Error!Value {
    const k = try rt.toKey(c.arg(0));
    return .{ .bool = try (try rt.toObject(c.this)).hasOwn(rt, k) };
}

fn isPrototypeOf(rt: *Runtime, c: *const Call) Error!Value {
    if (c.arg(0) != .object) return .{ .bool = false };
    const o = try rt.toObject(c.this);
    var x = c.arg(0).object;
    while (try x.getProto(rt)) |p| : (x = p) {
        if (p == o) return .{ .bool = true };
        try rt.tick(1);
    }
    return .{ .bool = false };
}

fn propertyIsEnumerable(rt: *Runtime, c: *const Call) Error!Value {
    const k = try rt.toKey(c.arg(0));
    const p = try (try rt.toObject(c.this)).getOwn(rt, k);
    return .{ .bool = p != null and p.?.attr.enumerable };
}

pub fn toString(rt: *Runtime, c: *const Call) Error!Value {
    if (c.this == .undefined) return .{ .string = try rt.intern(.{ .latin1 = "[object Undefined]" }) };
    if (c.this == .null) return .{ .string = try rt.intern(.{ .latin1 = "[object Null]" }) };
    const o = try rt.toObject(c.this);
    const builtin: []const u8 = if (try convert.isArray(rt, .{ .object = o })) "Array" else if (o.flags.callable) "Function" else switch (o.data) {
        .arguments, .mapped_arguments => "Arguments",
        .err => "Error",
        .boolean => "Boolean",
        .number => "Number",
        .string => "String",
        .date => "Date",
        .regexp => "RegExp",
        else => "Object",
    };
    const t = try o.get(rt, rt.sym(.toStringTag));
    var b: string.Builder = .init(rt);
    defer b.deinit();
    try b.latin1("[object ");
    if (t == .string) try b.string(t.string) else try b.latin1(builtin);
    try b.unit(']');
    return .{ .string = try b.finish() };
}

fn toLocaleString(rt: *Runtime, c: *const Call) Error!Value {
    return rt.invoke(c.this, rt.key(.toString), &.{});
}

fn valueOf(rt: *Runtime, c: *const Call) Error!Value {
    return .{ .object = try rt.toObject(c.this) };
}

fn protoGet(rt: *Runtime, c: *const Call) Error!Value {
    return Value.from(try (try rt.toObject(c.this)).getProto(rt));
}

fn protoSet(rt: *Runtime, c: *const Call) Error!Value {
    if (c.this.isNullish()) return rt.throwType("Object.prototype.__proto__ called on null or undefined", .{});
    const p = c.arg(0);
    if ((p != .object and p != .null) or c.this != .object) return .undefined;
    if (!try c.this.object.setProto(rt, p.asObject())) return rt.throwType("Cannot set prototype", .{});
    return .undefined;
}

fn defineLegacy(rt: *Runtime, c: *const Call) Error!Value {
    const o = try rt.toObject(c.this);
    const f = c.arg(1);
    if (!f.isCallable()) return rt.throwType("Expecting function", .{});
    const k = try rt.toKey(c.arg(0));
    var d: Desc = .{ .enumerable = true, .configurable = true };
    if (c.native().magic == 0) d.get = f else d.set = f;
    try o.defineOrThrow(rt, k, d);
    return .undefined;
}

fn lookupLegacy(rt: *Runtime, c: *const Call) Error!Value {
    var o: ?*Object = try rt.toObject(c.this);
    const k = try rt.toKey(c.arg(0));
    while (o) |x| : (o = try x.getProto(rt)) {
        try rt.tick(1);
        if (try x.getOwn(rt, k)) |p| {
            if (!p.attr.accessor) return .undefined;
            return Value.orUndef(if (c.native().magic == 0) p.get else p.set);
        }
    }
    return .undefined;
}

pub const methods = [_]Def{
    .{ .name = "hasOwnProperty", .f = hasOwnProperty, .len = 1 },
    .{ .name = "isPrototypeOf", .f = isPrototypeOf, .len = 1 },
    .{ .name = "propertyIsEnumerable", .f = propertyIsEnumerable, .len = 1 },
    .{ .name = "toLocaleString", .f = toLocaleString },
    .{ .name = "toString", .f = toString },
    .{ .name = "valueOf", .f = valueOf },
    .{ .name = "__proto__", .f = protoGet, .kind = .getter },
    .{ .name = "__proto__", .f = protoSet, .len = 1, .kind = .setter },
    .{ .name = "__defineGetter__", .f = defineLegacy, .len = 2, .magic = 0 },
    .{ .name = "__defineSetter__", .f = defineLegacy, .len = 2, .magic = 1 },
    .{ .name = "__lookupGetter__", .f = lookupLegacy, .len = 1, .magic = 0 },
    .{ .name = "__lookupSetter__", .f = lookupLegacy, .len = 1, .magic = 1 },
};

// Reflect ---------------------------------------------------------------------------------

fn target(rt: *Runtime, c: *const Call) Error!*Object {
    if (c.arg(0) != .object) return rt.throwType("Reflect method called on non-object", .{});
    return c.arg(0).object;
}

fn reflectApply(rt: *Runtime, c: *const Call) Error!Value {
    if (!c.arg(0).isCallable()) return rt.throwType("{f} is not a function", .{rt.fmtValue(c.arg(0))});
    var list = try function.listFromArrayLike(rt, c.arg(2));
    defer list.deinit(rt.gpa);
    return rt.call(c.arg(0), c.arg(1), list.items);
}

fn reflectConstruct(rt: *Runtime, c: *const Call) Error!Value {
    if (!c.arg(0).isConstructor()) return rt.throwType("{f} is not a constructor", .{rt.fmtValue(c.arg(0))});
    const nt = if (c.args.len > 2) c.args[2] else c.arg(0);
    if (!nt.isConstructor()) return rt.throwType("{f} is not a constructor", .{rt.fmtValue(nt)});
    var list = try function.listFromArrayLike(rt, c.arg(1));
    defer list.deinit(rt.gpa);
    return rt.construct(c.arg(0).object, list.items, nt.object);
}

fn reflectDelete(rt: *Runtime, c: *const Call) Error!Value {
    const o = try target(rt, c);
    return .{ .bool = try o.delete(rt, try rt.toKey(c.arg(1))) };
}

fn reflectGet(rt: *Runtime, c: *const Call) Error!Value {
    const o = try target(rt, c);
    return o.getWith(rt, try rt.toKey(c.arg(1)), if (c.args.len > 2) c.args[2] else c.arg(0));
}

fn reflectSet(rt: *Runtime, c: *const Call) Error!Value {
    const o = try target(rt, c);
    return .{ .bool = try o.setWith(rt, try rt.toKey(c.arg(1)), c.arg(2), if (c.args.len > 3) c.args[3] else c.arg(0)) };
}

fn reflectHas(rt: *Runtime, c: *const Call) Error!Value {
    const o = try target(rt, c);
    return .{ .bool = try o.has(rt, try rt.toKey(c.arg(1))) };
}

fn reflectExtensible(rt: *Runtime, c: *const Call) Error!Value {
    const o = try target(rt, c);
    return .{ .bool = if (c.native().magic == 1) try o.preventExtensions(rt) else try o.isExtensible(rt) };
}

pub const reflect = [_]Def{
    .{ .name = "apply", .f = reflectApply, .len = 3 },
    .{ .name = "construct", .f = reflectConstruct, .len = 2 },
    .{ .name = "defineProperty", .f = defineProperty, .len = 3, .magic = 1 },
    .{ .name = "deleteProperty", .f = reflectDelete, .len = 2 },
    .{ .name = "get", .f = reflectGet, .len = 2 },
    .{ .name = "getOwnPropertyDescriptor", .f = getOwnDescriptor, .len = 2, .magic = 1 },
    .{ .name = "getPrototypeOf", .f = getPrototypeOf, .len = 1, .magic = 1 },
    .{ .name = "has", .f = reflectHas, .len = 2 },
    .{ .name = "isExtensible", .f = reflectExtensible, .len = 1, .magic = 0 },
    .{ .name = "ownKeys", .f = ownKeyList, .len = 1, .magic = 2 },
    .{ .name = "preventExtensions", .f = reflectExtensible, .len = 1, .magic = 1 },
    .{ .name = "set", .f = reflectSet, .len = 3 },
    .{ .name = "setPrototypeOf", .f = setPrototypeOf, .len = 2, .magic = 1 },
};

// Error -----------------------------------------------------------------------------------

pub fn errorConstructor(rt: *Runtime, c: *const Call) Error!Value {
    const slot: Realm.Slot = @enumFromInt(c.native().magic);
    const aggregate = slot == .aggregate_error_prototype;
    const args = if (aggregate and c.args.len > 0) c.args[1..] else c.args;
    const msg: Value = if (args.len > 0) args[0] else .undefined;
    const e = try Object.create(rt, try function.prototypeFor(rt, c.new_target orelse c.func, slot), .{ .err = rt.position() });
    if (msg != .undefined) try e.put(rt, rt.key(.message), .{ .string = try rt.toStr(msg) }, .hidden);
    if (args.len > 1 and args[1] == .object and try args[1].object.has(rt, rt.key(.cause)))
        try e.put(rt, rt.key(.cause), try args[1].object.get(rt, rt.key(.cause)), .hidden);
    if (aggregate) {
        const list = try rt.newArray(&.{});
        var it = try vm.Iterator.init(rt, c.arg(0));
        while (try it.next(rt)) |x| {
            try list.put(rt, .{ .index = list.array_len }, x, .all);
            it.release(rt);
        }
        try e.put(rt, rt.key(.errors), .{ .object = list }, .hidden);
    }
    return .{ .object = e };
}

pub fn errorToString(rt: *Runtime, c: *const Call) Error!Value {
    if (c.this != .object) return rt.throwType("Error.prototype.toString requires that 'this' be an Object", .{});
    const n = try c.this.object.get(rt, rt.key(.name));
    const name = if (n == .undefined) try rt.intern(.{ .latin1 = "Error" }) else try rt.toStr(n);
    const m = try c.this.object.get(rt, rt.key(.message));
    const msg = if (m == .undefined) rt.empty_string else try rt.toStr(m);
    if (name.len == 0) return .{ .string = msg };
    if (msg.len == 0) return .{ .string = name };
    var b: string.Builder = .init(rt);
    defer b.deinit();
    try b.string(name);
    try b.latin1(": ");
    try b.string(msg);
    return .{ .string = try b.finish() };
}

// Symbol ----------------------------------------------------------------------------------

pub fn symbolConstructor(rt: *Runtime, c: *const Call) Error!Value {
    if (c.new_target != null) return rt.throwType("Symbol is not a constructor", .{});
    return .{ .symbol = try rt.newSymbol(if (c.arg(0) == .undefined) null else try rt.toStr(c.arg(0))) };
}

fn symbolFor(rt: *Runtime, c: *const Call) Error!Value {
    const k = try rt.internString(try rt.toStr(c.arg(0)));
    if (rt.symbol_registry.get(k)) |s| return .{ .symbol = s };
    const s = try rt.newSymbol(k);
    s.registered = true;
    try rt.symbol_registry.put(rt.gpa, k, s);
    return .{ .symbol = s };
}

fn symbolKeyFor(rt: *Runtime, c: *const Call) Error!Value {
    if (c.arg(0) != .symbol) return rt.throwType("{f} is not a symbol", .{rt.fmtValue(c.arg(0))});
    const s = c.arg(0).symbol;
    return if (s.registered) .{ .string = s.description.? } else .undefined;
}

fn thisSymbol(rt: *Runtime, c: *const Call) Error!*v.Symbol {
    if (c.this == .symbol) return c.this.symbol;
    if (c.this == .object and c.this.object.data == .symbol) return c.this.object.data.symbol;
    return rt.throwType("{f} is not a symbol", .{rt.fmtValue(c.this)});
}

fn symbolToString(rt: *Runtime, c: *const Call) Error!Value {
    return .{ .string = try describe(rt, try thisSymbol(rt, c)) };
}

/// SymbolDescriptiveString.
pub fn describe(rt: *Runtime, s: *v.Symbol) Error!*string.String {
    var b: string.Builder = .init(rt);
    defer b.deinit();
    try b.latin1("Symbol(");
    if (s.description) |d| try b.string(d);
    try b.unit(')');
    return b.finish();
}

pub fn symbolValueOf(rt: *Runtime, c: *const Call) Error!Value {
    return .{ .symbol = try thisSymbol(rt, c) };
}

fn symbolDescription(rt: *Runtime, c: *const Call) Error!Value {
    const s = try thisSymbol(rt, c);
    return if (s.description) |d| .{ .string = d } else .undefined;
}

pub const symbol_statics = [_]Def{
    .{ .name = "for", .f = symbolFor, .len = 1 },
    .{ .name = "keyFor", .f = symbolKeyFor, .len = 1 },
};
pub const symbol_methods = [_]Def{
    .{ .name = "toString", .f = symbolToString },
    .{ .name = "valueOf", .f = symbolValueOf },
    .{ .name = "description", .f = symbolDescription, .kind = .getter },
};

// Boolean ---------------------------------------------------------------------------------

pub fn booleanConstructor(rt: *Runtime, c: *const Call) Error!Value {
    const b = rt.toBoolean(c.arg(0));
    const nt = c.new_target orelse return .{ .bool = b };
    return .{ .object = try Object.create(rt, try function.prototypeFor(rt, nt, .boolean_prototype), .{ .boolean = b }) };
}

fn booleanMethod(rt: *Runtime, c: *const Call) Error!Value {
    const b = if (c.this == .bool) c.this.bool else if (c.this == .object and c.this.object.data == .boolean) c.this.object.data.boolean else return rt.throwType("Boolean method called on incompatible receiver {f}", .{rt.fmtValue(c.this)});
    if (c.native().magic == 1) return .{ .bool = b };
    return .{ .string = rt.atom(if (b) .true else .false) };
}

pub const boolean_methods = [_]Def{
    .{ .name = "toString", .f = booleanMethod, .magic = 0 },
    .{ .name = "valueOf", .f = booleanMethod, .magic = 1 },
};
