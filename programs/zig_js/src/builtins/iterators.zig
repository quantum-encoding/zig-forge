//! `Iterator`, `Iterator.from` and the helpers on `Iterator.prototype` (ECMA-262 section 27.1).
const std = @import("std");
const v = @import("../value.zig");
const obj = @import("../object.zig");
const convert = @import("../convert.zig");
const vm = @import("../vm.zig");
const function = @import("function.zig");
const array = @import("array.zig");
const Runtime = @import("../runtime.zig").Runtime;
const Realm = @import("../realm.zig").Realm;
const Object = obj.Object;
const Helper = obj.Helper;
const Call = obj.Call;
const Value = v.Value;
const Key = v.Key;
const Error = v.Error;
const Def = function.Def;

pub fn constructor(rt: *Runtime, c: *const Call) Error!Value {
    const nt = c.new_target orelse return rt.throwType("Constructor Iterator requires 'new'", .{});
    if (nt == c.func) return rt.throwType("Abstract class Iterator not directly constructable", .{});
    return .{ .object = try Object.create(rt, try function.prototypeFor(rt, nt, .iterator_prototype), .ordinary) };
}

fn this(rt: *Runtime, c: *const Call) Error!*Object {
    return if (c.this == .object) c.this.object else rt.throwType("Iterator.prototype method called on incompatible receiver {f}", .{rt.fmtValue(c.this)});
}

/// Close `o`, whose `next` has not been looked at, because an argument is no good.
fn refuse(rt: *Runtime, o: *Object, e: Error) Error {
    var it: vm.Iterator = .{ .object = o, .next_method = .undefined };
    return it.fail(rt, e);
}

fn callback(rt: *Runtime, c: *const Call, o: *Object) Error!Value {
    if (c.arg(0).isCallable()) return c.arg(0);
    return refuse(rt, o, rt.throwType("{f} is not a function", .{rt.fmtValue(c.arg(0))}));
}

// Those that go through it at once --------------------------------------------------------------

const Eager = enum(u32) { every, find, for_each, some, to_array, reduce };

fn eager(rt: *Runtime, c: *const Call) Error!Value {
    const how: Eager = @enumFromInt(c.native().magic);
    const o = try this(rt, c);
    const f = if (how == .to_array) .undefined else try callback(rt, c, o);
    const list = if (how == .to_array) try rt.newArray(&.{}) else null;
    // What `reduce` has so far, where the collector sees it.
    const so_far = if (how == .reduce) try rt.newArray(&.{.undefined}) else null;
    var it = try vm.Iterator.fromObject(rt, o);
    var n: f64 = 0;
    if (how == .reduce) {
        if (c.args.len >= 2) {
            so_far.?.elements.items[0] = c.args[1];
        } else {
            so_far.?.elements.items[0] = try it.next(rt) orelse return rt.throwType("Reduce of a done iterator with no initial value", .{});
            n = 1;
        }
    }
    while (try it.next(rt)) |x| : (n += 1) {
        switch (how) {
            .to_array => try array.append(rt, list.?, x),
            .reduce => so_far.?.elements.items[0] = rt.call(f, .undefined, &.{ so_far.?.elements.items[0], x, .{ .number = n } }) catch |e| return it.fail(rt, e),
            else => {
                const r = rt.toBoolean(rt.call(f, .undefined, &.{ x, .{ .number = n } }) catch |e| return it.fail(rt, e));
                const over = switch (how) {
                    .every => !r,
                    .find, .some => r,
                    else => false,
                };
                if (over) {
                    try rt.rootValue(x);
                    try it.close(rt);
                    return if (how == .find) x else .{ .bool = how == .some };
                }
            },
        }
        it.release(rt);
        try rt.tick(1);
    }
    return switch (how) {
        .to_array => .{ .object = list.? },
        .reduce => so_far.?.elements.items[0],
        .every, .some => .{ .bool = how == .every },
        .find, .for_each => .undefined,
    };
}

// Those that make another iterator --------------------------------------------------------------

fn make(rt: *Runtime, slot: Realm.Slot, h: Helper) Error!Value {
    const p = try rt.gpa.create(Helper);
    p.* = h;
    return .{ .object = Object.create(rt, rt.realm.get(slot), .{ .helper = p }) catch |e| {
        rt.gpa.destroy(p);
        return e;
    } };
}

fn lazy(rt: *Runtime, c: *const Call) Error!Value {
    const kind: Helper.Kind = @enumFromInt(c.native().magic);
    const o = try this(rt, c);
    var h: Helper = .{ .kind = kind, .iter = o, .next = .undefined };
    switch (kind) {
        .take, .drop => {
            const n = rt.toNumber(c.arg(0)) catch |e| return refuse(rt, o, e);
            h.remaining = if (n != n) -1 else @trunc(n);
            if (std.math.isFinite(n) and n > std.math.maxInt(u53)) return refuse(rt, o, rt.throwRange("{f} is too large", .{rt.fmtValue(c.arg(0))}));
            if (h.remaining < 0) return refuse(rt, o, rt.throwRange("{f} must be positive", .{rt.fmtValue(c.arg(0))}));
        },
        else => h.func = try callback(rt, c, o),
    }
    h.next = try o.get(rt, rt.key(.next));
    return make(rt, .iterator_helper_prototype, h);
}

fn helper(rt: *Runtime, c: *const Call, wrap: bool) Error!*Helper {
    if (c.this == .object and c.this.object.data == .helper and (c.this.object.data.helper.kind == .wrap) == wrap) return c.this.object.data.helper;
    return rt.throwType("next method called on incompatible receiver {f}", .{rt.fmtValue(c.this)});
}

fn next(rt: *Runtime, c: *const Call) Error!Value {
    const h = try helper(rt, c, false);
    if (h.running) return rt.throwType("Generator is already running", .{});
    if (h.done) return rt.iterResult(.undefined, true);
    h.running = true;
    h.started = true;
    defer h.running = false;
    const x = advance(rt, h) catch |e| {
        h.done = true;
        return e;
    };
    if (x == null) h.done = true;
    return rt.iterResult(x orelse .undefined, x == null);
}

fn advance(rt: *Runtime, h: *Helper) Error!?Value {
    var it: vm.Iterator = .{ .object = h.iter, .next_method = h.next, .m = rt.heap.mark() };
    if (h.kind == .take) {
        if (h.remaining == 0) {
            try it.close(rt);
            return null;
        }
        h.remaining -= 1;
        return it.next(rt);
    }
    while (true) {
        try rt.tick(1);
        if (h.inner) |o| {
            var inner: vm.Iterator = .{ .object = o, .next_method = h.inner_next, .m = it.m };
            if (inner.next(rt) catch |e| return it.fail(rt, e)) |x| return x;
            h.inner = null;
            h.inner_next = .undefined;
            it.release(rt);
        }
        if (h.kind == .drop) {
            if (h.remaining == 0) return it.next(rt);
            _ = try it.step(rt) orelse return null;
            h.remaining -= 1;
            it.release(rt);
            continue;
        }
        const x = try it.next(rt) orelse return null;
        const r = rt.call(h.func, .undefined, &.{ x, .{ .number = h.counter } }) catch |e| return it.fail(rt, e);
        h.counter += 1;
        switch (h.kind) {
            .map => return r,
            .filter => if (rt.toBoolean(r)) return x,
            .flat_map => {
                const inner = flattenable(rt, r, false) catch |e| return it.fail(rt, e);
                h.inner = inner.object;
                h.inner_next = inner.next_method;
            },
            else => unreachable,
        }
        it.release(rt);
    }
}

fn end(rt: *Runtime, c: *const Call) Error!Value {
    const h = try helper(rt, c, false);
    if (h.running) return rt.throwType("Generator is already running", .{});
    if (h.done) return rt.iterResult(.undefined, true);
    h.done = true;
    // One that has not begun is over before the other is closed.
    h.running = h.started;
    defer h.running = false;
    if (h.inner) |o| {
        h.inner = null;
        try rt.heap.root(&o.cell);
        vm.closeIterator(rt, o) catch |e| return refuse(rt, h.iter, e);
    }
    try vm.closeIterator(rt, h.iter);
    return rt.iterResult(.undefined, true);
}

/// GetIteratorFlattenable.
fn flattenable(rt: *Runtime, x: Value, strings: bool) Error!vm.Iterator {
    if (x != .object and !(strings and x == .string)) return rt.throwType("{f} is not an object", .{rt.fmtValue(x)});
    const m = try rt.asMethod(try rt.getV(x, rt.sym(.iterator)), rt.sym(.iterator));
    if (m) |g| return vm.Iterator.fromMethod(rt, x, g);
    if (x != .object) return rt.throwType("{f} is not an object", .{rt.fmtValue(x)});
    return vm.Iterator.fromObject(rt, x.object);
}

// Iterator.from --------------------------------------------------------------------------------------

fn from(rt: *Runtime, c: *const Call) Error!Value {
    const it = try flattenable(rt, c.arg(0), true);
    if (try convert.ordinaryHasInstance(rt, .{ .object = rt.realm.get(.iterator) }, .{ .object = it.object })) return .{ .object = it.object };
    return make(rt, .iterator_wrap_prototype, .{ .kind = .wrap, .iter = it.object, .next = it.next_method });
}

fn wrapNext(rt: *Runtime, c: *const Call) Error!Value {
    const h = try helper(rt, c, true);
    return rt.call(h.next, .{ .object = h.iter }, &.{});
}

fn wrapReturn(rt: *Runtime, c: *const Call) Error!Value {
    const h = try helper(rt, c, true);
    const f = try h.iter.getMethod(rt, rt.key(.@"return")) orelse return rt.iterResult(.undefined, true);
    return rt.call(.{ .object = f }, .{ .object = h.iter }, &.{});
}

// Two accessors that look like data, for pages that assign to them on their own prototypes ----------

pub fn install(rt: *Runtime, r: *Realm) Error!void {
    for ([_]Key{ rt.sym(.toStringTag), rt.key(.constructor) }, 0..) |k, i| {
        const name = if (i == 0) "[Symbol.toStringTag]" else "constructor";
        const get = try function.newNative(rt, weirdGet, "", 0, @intCast(i), &.{});
        const set = try function.newNative(rt, weirdSet, "", 1, @intCast(i), &.{});
        for ([_]*Object{ get, set }, [_][]const u8{ "get ", "set " }) |f, p| {
            var b: @import("../string.zig").Builder = .init(rt);
            defer b.deinit();
            try b.latin1(p);
            try b.latin1(name);
            try f.put(rt, rt.key(.name), .{ .string = try b.finish() }, .config);
        }
        const proto = r.get(.iterator_prototype);
        _ = try proto.delete(rt, k);
        try proto.putAccessor(rt, k, get, set, .config);
    }
}

fn weirdGet(rt: *Runtime, c: *const Call) Error!Value {
    if (c.native().magic == 1) return .{ .object = rt.realm.get(.iterator) };
    return .{ .string = try rt.intern(.{ .latin1 = "Iterator" }) };
}

/// SetterThatIgnoresPrototypeProperties.
fn weirdSet(rt: *Runtime, c: *const Call) Error!Value {
    const k = if (c.native().magic == 1) rt.key(.constructor) else rt.sym(.toStringTag);
    const o = try this(rt, c);
    if (o == rt.realm.get(.iterator_prototype)) return rt.throwType("Cannot assign to read only property '{f}'", .{rt.fmtKey(k)});
    if (try o.getOwn(rt, k) == null) try o.createData(rt, k, c.arg(0)) else try o.set(rt, k, c.arg(0));
    return .undefined;
}

fn eagerDef(name: []const u8, how: Eager) Def {
    return .{ .name = name, .f = eager, .len = if (how == .to_array) 0 else 1, .magic = @intFromEnum(how) };
}

fn lazyDef(name: []const u8, kind: Helper.Kind) Def {
    return .{ .name = name, .f = lazy, .len = 1, .magic = @intFromEnum(kind) };
}

pub const statics = [_]Def{.{ .name = "from", .f = from, .len = 1 }};
pub const methods = [_]Def{
    lazyDef("drop", .drop),
    eagerDef("every", .every),
    lazyDef("filter", .filter),
    eagerDef("find", .find),
    lazyDef("flatMap", .flat_map),
    eagerDef("forEach", .for_each),
    lazyDef("map", .map),
    eagerDef("reduce", .reduce),
    eagerDef("some", .some),
    lazyDef("take", .take),
    eagerDef("toArray", .to_array),
};
pub const helper_methods = [_]Def{ .{ .name = "next", .f = next }, .{ .name = "return", .f = end } };
pub const wrap_methods = [_]Def{ .{ .name = "next", .f = wrapNext }, .{ .name = "return", .f = wrapReturn } };
