//! Promises and the jobs that settle them (ECMA-262 section 27.2), awaiting, and
//! FinalizationRegistry clean-up.
const std = @import("std");
const v = @import("../value.zig");
const obj = @import("../object.zig");
const convert = @import("../convert.zig");
const vm = @import("../vm.zig");
const function = @import("function.zig");
const generator = @import("generator.zig");
const rtm = @import("../runtime.zig");
const Runtime = rtm.Runtime;
const Realm = @import("../realm.zig").Realm;
const Object = obj.Object;
const Call = obj.Call;
const Value = v.Value;
const Error = v.Error;
const Def = function.Def;

pub const Capability = struct { promise: Value, resolve: Value, reject: Value };

fn create(rt: *Runtime, proto: *Object) Error!*Object {
    const p = try rt.gpa.create(obj.Promise);
    errdefer rt.gpa.destroy(p);
    p.* = .{};
    return Object.create(rt, proto, .{ .promise = p });
}

pub fn newPromise(rt: *Runtime) Error!*Object {
    return create(rt, rt.realm.get(.promise_prototype));
}

fn settle(rt: *Runtime, o: *Object, ok: bool, value: Value) Error!void {
    const p = o.data.promise;
    if (p.state != .pending) return;
    var reactions = p.reactions;
    p.reactions = .empty;
    defer reactions.deinit(rt.gpa);
    p.state = if (ok) .fulfilled else .rejected;
    p.result = value;
    if (!ok and !p.handled) if (rt.host.rejection) |f| f(rt.host.ctx, rt, .{ .object = o }, value, false);
    for (reactions.items) |r| try queue(rt, r, ok, value);
}

fn queue(rt: *Runtime, r: obj.Reaction, ok: bool, value: Value) Error!void {
    const h = if (ok) r.on_fulfilled else r.on_rejected;
    const realm: ?*Realm = if (h == .object) (h.object.realmOf(rt) catch |e| switch (e) {
        // A revoked proxy has no realm; the job then runs in the current one.
        error.Throw => blk: {
            rt.exception = .undefined;
            break :blk rt.realm;
        },
        else => return e,
    }) else rt.realm;
    try rt.enqueue(.{ .kind = .reaction, .realm = realm, .reaction = r, .ok = ok, .value = value });
}

pub fn rejectPromise(rt: *Runtime, o: *Object, reason: Value) Error!void {
    return settle(rt, o, false, reason);
}

/// The promise resolve function's algorithm.
pub fn resolvePromise(rt: *Runtime, o: *Object, x: Value) Error!void {
    if (x != .object) return settle(rt, o, true, x);
    if (x.object == o) {
        const e = rt.throwType("Chaining cycle detected for promise", .{});
        if (e != error.Throw) return e;
        return settle(rt, o, false, try rt.catchValue());
    }
    const then = x.object.get(rt, rt.key(.then)) catch |e| {
        if (e != error.Throw) return e;
        return settle(rt, o, false, try rt.catchValue());
    };
    if (!then.isCallable()) return settle(rt, o, true, x);
    try rt.enqueue(.{ .kind = .thenable, .realm = try then.object.realmOf(rt), .value = .{ .object = o }, .a = x, .b = then });
}

/// Resolving functions share one flag cell: an object both hold.
fn resolvingFunctions(rt: *Runtime, o: *Object) Error![2]Value {
    const flag = try Object.create(rt, null, .{ .boolean = false });
    const slots = [_]Value{ .{ .object = o }, .{ .object = flag } };
    const a = try function.newNative(rt, resolvingCall, "", 1, 1, &slots);
    const b = try function.newNative(rt, resolvingCall, "", 1, 0, &slots);
    return .{ .{ .object = a }, .{ .object = b } };
}

fn resolvingCall(rt: *Runtime, c: *const Call) Error!Value {
    const n = c.native();
    const flag = n.slots[1].object;
    if (flag.data.boolean) return .undefined;
    flag.data.boolean = true;
    const o = n.slots[0].object;
    if (n.magic == 1) try resolvePromise(rt, o, c.arg(0)) else try rejectPromise(rt, o, c.arg(0));
    return .undefined;
}

pub fn newCapability(rt: *Runtime, c: Value) Error!Capability {
    if (!c.isConstructor()) return rt.throwType("{f} is not a constructor", .{rt.fmtValue(c)});
    if (c.object == rt.realm.get(.promise)) {
        const p = try newPromise(rt);
        const f = try resolvingFunctions(rt, p);
        return .{ .promise = .{ .object = p }, .resolve = f[0], .reject = f[1] };
    }
    const ex = try function.newNative(rt, capabilityExecutor, "", 2, 0, &.{ .undefined, .undefined });
    const p = try rt.construct(c.object, &.{.{ .object = ex }}, c.object);
    const s = ex.data.native.slots;
    if (!s[0].isCallable() or !s[1].isCallable()) return rt.throwType("Promise resolve or reject function is not callable", .{});
    return .{ .promise = p, .resolve = s[0], .reject = s[1] };
}

fn capabilityExecutor(rt: *Runtime, c: *const Call) Error!Value {
    const s = c.native().slots;
    if (s[0] != .undefined or s[1] != .undefined) return rt.throwType("Promise executor has already been invoked", .{});
    s[0] = c.arg(0);
    s[1] = c.arg(1);
    return .undefined;
}

/// PromiseResolve(C, x).
pub fn promiseResolve(rt: *Runtime, c: *Object, x: Value) Error!Value {
    if (x == .object and x.object.data == .promise) {
        const k = try x.object.get(rt, rt.key(.constructor));
        if (k == .object and k.object == c) return x;
    }
    const cap = try newCapability(rt, .{ .object = c });
    _ = try rt.call(cap.resolve, .undefined, &.{x});
    return cap.promise;
}

pub fn addReaction(rt: *Runtime, o: *Object, r: obj.Reaction) Error!void {
    const p = o.data.promise;
    switch (p.state) {
        .pending => try p.reactions.append(rt.gpa, r),
        .fulfilled => try queue(rt, r, true, p.result),
        .rejected => {
            if (!p.handled) if (rt.host.rejection) |f| f(rt.host.ctx, rt, .{ .object = o }, p.result, true);
            try queue(rt, r, false, p.result);
        },
    }
    p.handled = true;
}

/// Await: resume `co` with the settled value of `x`.
pub fn awaitValue(rt: *Runtime, co: *Object, x: Value) Error!void {
    const p = try promiseResolve(rt, rt.realm.get(.promise), x);
    try addReaction(rt, p.object, .{ .kind = .coroutine, .coroutine = co });
}

/// PerformPromiseThen with native callbacks and no result promise.
pub fn thenNative(rt: *Runtime, o: *Object, on_ok: Value, on_err: Value) Error!void {
    try addReaction(rt, o, .{ .kind = .then, .on_fulfilled = on_ok, .on_rejected = on_err });
}

pub fn runJob(rt: *Runtime, j: rtm.Job) Error!void {
    switch (j.kind) {
        .reaction => {
            const r = j.reaction;
            if (r.kind == .coroutine) return generator.resumeAwait(rt, r.coroutine.?, j.ok, j.value);
            const h = if (j.ok) r.on_fulfilled else r.on_rejected;
            var ok = j.ok;
            var x = j.value;
            if (h.isCallable()) {
                ok = true;
                x = rt.call(h, .undefined, &.{x}) catch |e| blk: {
                    if (e != error.Throw) return e;
                    ok = false;
                    break :blk try rt.catchValue();
                };
            }
            if (r.promise == .undefined) return;
            _ = try rt.call(if (ok) r.resolve else r.reject, .undefined, &.{x});
        },
        .thenable => {
            const f = try resolvingFunctions(rt, j.value.object);
            _ = rt.call(j.b, j.a, &f) catch |e| {
                if (e != error.Throw) return e;
                _ = try rt.call(f[1], .undefined, &.{try rt.catchValue()});
            };
        },
        .import => try @import("../module.zig").finishImport(rt, j.module.?, j.value.object),
        .module => try @import("../module.zig").runSettled(rt, j.module.?, j.ok, j.value),
        .host => _ = try rt.call(j.a, .undefined, &.{j.value}),
    }
}

pub fn runFinalizers(rt: *Runtime) Error!void {
    const list = try rt.gpa.dupe(*Object, rt.heap.weaks.items);
    defer rt.gpa.free(list);
    for (list) |o| if (o.data == .fin_reg) try rt.heap.root(&o.cell);
    for (list) |o| if (o.data == .fin_reg and o.data.fin_reg.queued) {
        o.data.fin_reg.queued = false;
        cleanup(rt, o, .{ .object = o.data.fin_reg.cleanup }) catch |e| {
            if (e != error.Throw) return e;
            rt.exception = .undefined;
        };
    };
}

pub fn cleanup(rt: *Runtime, o: *Object, callback: Value) Error!void {
    const f = o.data.fin_reg;
    const m = rt.heap.mark();
    // A callback may take items away and so move unvisited ones back: go round again until a
    // pass finds nothing.
    var found = true;
    while (found) {
        found = false;
        var i: usize = 0;
        while (i < f.items.items.len) {
            try rt.tick(1);
            if (f.items.items[i].target != null) {
                i += 1;
                continue;
            }
            const item = f.items.swapRemove(i);
            try rt.rootValue(item.held);
            _ = try rt.call(callback, .undefined, &.{item.held});
            rt.heap.release(m);
            found = true;
        }
    }
}

// Constructor -----------------------------------------------------------------------------

pub fn constructor(rt: *Runtime, c: *const Call) Error!Value {
    const nt = c.new_target orelse return rt.throwType("Promise constructor cannot be invoked without 'new'", .{});
    if (!c.arg(0).isCallable()) return rt.throwType("Promise resolver {f} is not a function", .{rt.fmtValue(c.arg(0))});
    const o = try create(rt, try function.prototypeFor(rt, nt, .promise_prototype));
    const f = try resolvingFunctions(rt, o);
    _ = rt.call(c.arg(0), .undefined, &f) catch |e| {
        if (e != error.Throw) return e;
        _ = try rt.call(f[1], .undefined, &.{try rt.catchValue()});
    };
    return .{ .object = o };
}

fn resolveOrReject(rt: *Runtime, c: *const Call) Error!Value {
    if (c.native().magic == 1) {
        if (c.this != .object) return rt.throwType("PromiseResolve called on non-object", .{});
        return promiseResolve(rt, c.this.object, c.arg(0));
    }
    const cap = try newCapability(rt, c.this);
    _ = try rt.call(cap.reject, .undefined, &.{c.arg(0)});
    return cap.promise;
}

fn withResolvers(rt: *Runtime, c: *const Call) Error!Value {
    const cap = try newCapability(rt, c.this);
    const o = try rt.newObject();
    inline for (.{ "promise", "resolve", "reject" }) |n| try o.put(rt, .{ .string = try rt.intern(.{ .latin1 = n }) }, @field(cap, n), .all);
    return .{ .object = o };
}

fn tryFn(rt: *Runtime, c: *const Call) Error!Value {
    if (c.this != .object) return rt.throwType("Promise.try called on non-object", .{});
    const x = rt.call(c.arg(0), .undefined, if (c.args.len > 1) c.args[1..] else &.{}) catch |e| {
        if (e != error.Throw) return e;
        const why = try rt.catchValue();
        try rt.rootValue(why);
        const cap = try newCapability(rt, c.this);
        _ = try rt.call(cap.reject, .undefined, &.{why});
        return cap.promise;
    };
    return promiseResolve(rt, c.this.object, x);
}

const Combinator = enum(u32) { all, all_settled, any, race };

fn combinator(rt: *Runtime, c: *const Call) Error!Value {
    const how: Combinator = @enumFromInt(c.native().magic);
    const cap = try newCapability(rt, c.this);
    return combine(rt, c.this.object, c.arg(0), how, cap) catch |e| {
        if (e != error.Throw) return e;
        _ = try rt.call(cap.reject, .undefined, &.{try rt.catchValue()});
        return cap.promise;
    };
}

fn combine(rt: *Runtime, c: *Object, iterable: Value, how: Combinator, cap: Capability) Error!Value {
    const resolve = try c.get(rt, rt.key(.resolve));
    if (!resolve.isCallable()) return rt.throwType("Promise resolve or reject function is not callable", .{});
    var it = try vm.Iterator.init(rt, iterable);
    // [values, remaining], shared by every element function. The count starts at one so it
    // cannot reach zero before the iteration ends.
    const values = try rt.newArray(&.{});
    const count = try Object.create(rt, null, .{ .number = 1 });
    it.m = rt.heap.mark();
    var index: u32 = 0;
    while (try it.next(rt)) |x| : (index += 1) {
        step(rt, c, resolve, x, how, cap, values, count, index) catch |e| return it.fail(rt, e);
        it.release(rt);
    }
    if (how != .race) {
        count.data.number -= 1;
        if (count.data.number == 0) try finish(rt, how, cap.resolve, cap.reject, values);
    }
    return cap.promise;
}

fn step(rt: *Runtime, c: *Object, resolve: Value, x: Value, how: Combinator, cap: Capability, values: *Object, count: *Object, index: u32) Error!void {
    if (how != .race) try values.put(rt, .{ .index = index }, .undefined, .all);
    const p = try rt.call(resolve, .{ .object = c }, &.{x});
    var on_ok = cap.resolve;
    var on_err = cap.reject;
    if (how != .race) {
        const called = try Object.create(rt, null, .{ .boolean = false });
        const slots = [_]Value{ .{ .object = called }, .{ .object = values }, .{ .object = count }, cap.resolve, cap.reject, .num(index) };
        const m = @intFromEnum(how);
        if (how != .any) on_ok = .{ .object = try function.newNative(rt, elementCall, "", 1, m << 1, &slots) };
        if (how != .all) on_err = .{ .object = try function.newNative(rt, elementCall, "", 1, m << 1 | 1, &slots) };
        count.data.number += 1;
    }
    _ = try rt.invoke(p, rt.key(.then), &.{ on_ok, on_err });
}

fn elementCall(rt: *Runtime, c: *const Call) Error!Value {
    const n = c.native();
    const s = n.slots;
    if (s[0].object.data.boolean) return .undefined;
    s[0].object.data.boolean = true;
    const how: Combinator = @enumFromInt(n.magic >> 1);
    const rejected = n.magic & 1 != 0;
    var x = c.arg(0);
    if (how == .all_settled) {
        const o = try rt.newObject();
        try o.put(rt, rt.key(.status), .{ .string = rt.atom(if (rejected) .rejected else .fulfilled) }, .all);
        try o.put(rt, rt.key(if (rejected) .reason else .value), x, .all);
        x = .{ .object = o };
    }
    const values = s[1].object;
    try values.put(rt, .{ .index = @intFromFloat(s[5].number) }, x, .all);
    const count = s[2].object;
    count.data.number -= 1;
    if (count.data.number == 0) try finish(rt, how, s[3], s[4], values);
    return .undefined;
}

fn finish(rt: *Runtime, how: Combinator, resolve: Value, reject: Value, values: *Object) Error!void {
    if (how != .any) {
        _ = try rt.call(resolve, .undefined, &.{.{ .object = values }});
        return;
    }
    const e = try Object.create(rt, rt.realm.get(.aggregate_error_prototype), .{ .err = rt.position() });
    try e.put(rt, rt.key(.message), .{ .string = try rt.intern(.{ .latin1 = "All promises were rejected" }) }, .hidden);
    try e.put(rt, rt.key(.errors), .{ .object = values }, .hidden);
    _ = try rt.call(reject, .undefined, &.{.{ .object = e }});
}

// Prototype -------------------------------------------------------------------------------

fn thenFn(rt: *Runtime, c: *const Call) Error!Value {
    if (c.this != .object or c.this.object.data != .promise)
        return rt.throwType("Method Promise.prototype.then called on incompatible receiver {f}", .{rt.fmtValue(c.this)});
    const o = c.this.object;
    const k = try convert.speciesConstructor(rt, o, rt.realm.get(.promise));
    const cap = try newCapability(rt, .{ .object = k });
    try addReaction(rt, o, .{
        .kind = .then,
        .promise = cap.promise,
        .resolve = cap.resolve,
        .reject = cap.reject,
        .on_fulfilled = if (c.arg(0).isCallable()) c.arg(0) else .undefined,
        .on_rejected = if (c.arg(1).isCallable()) c.arg(1) else .undefined,
    });
    return cap.promise;
}

fn catchFn(rt: *Runtime, c: *const Call) Error!Value {
    return rt.invoke(c.this, rt.key(.then), &.{ .undefined, c.arg(0) });
}

fn finallyFn(rt: *Runtime, c: *const Call) Error!Value {
    if (c.this != .object) return rt.throwType("Promise.prototype.finally called on a non-object", .{});
    const k = try convert.speciesConstructor(rt, c.this.object, rt.realm.get(.promise));
    const f = c.arg(0);
    if (!f.isCallable()) return rt.invoke(c.this, rt.key(.then), &.{ f, f });
    const slots = [_]Value{ f, .{ .object = k } };
    const a = try function.newNative(rt, finallyCall, "", 1, 0, &slots);
    const b = try function.newNative(rt, finallyCall, "", 1, 1, &slots);
    return rt.invoke(c.this, rt.key(.then), &.{ .{ .object = a }, .{ .object = b } });
}

fn finallyCall(rt: *Runtime, c: *const Call) Error!Value {
    const n = c.native();
    const r = try rt.call(n.slots[0], .undefined, &.{});
    const p = try promiseResolve(rt, n.slots[1].object, r);
    const f = try function.newNative(rt, finallyValue, "", 0, n.magic, &.{c.arg(0)});
    return rt.invoke(p, rt.key(.then), &.{.{ .object = f }});
}

fn finallyValue(rt: *Runtime, c: *const Call) Error!Value {
    const n = c.native();
    return if (n.magic == 1) rt.throwValue(n.slots[0]) else n.slots[0];
}

pub const statics = [_]Def{
    .{ .name = "all", .f = combinator, .len = 1, .magic = @intFromEnum(Combinator.all) },
    .{ .name = "allSettled", .f = combinator, .len = 1, .magic = @intFromEnum(Combinator.all_settled) },
    .{ .name = "any", .f = combinator, .len = 1, .magic = @intFromEnum(Combinator.any) },
    .{ .name = "race", .f = combinator, .len = 1, .magic = @intFromEnum(Combinator.race) },
    .{ .name = "reject", .f = resolveOrReject, .len = 1, .magic = 0 },
    .{ .name = "resolve", .f = resolveOrReject, .len = 1, .magic = 1 },
    .{ .name = "try", .f = tryFn, .len = 1 },
    .{ .name = "withResolvers", .f = withResolvers },
};
pub const methods = [_]Def{
    .{ .name = "then", .f = thenFn, .len = 2 },
    .{ .name = "catch", .f = catchFn, .len = 1 },
    .{ .name = "finally", .f = finallyFn, .len = 1 },
};
