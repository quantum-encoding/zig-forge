//! Generator, async generator and async function objects over `Coroutine`, and the adapter
//! that lets `for await` consume a sync iterator.
const std = @import("std");
const v = @import("../value.zig");
const vm = @import("../vm.zig");
const obj = @import("../object.zig");
const promise = @import("promise.zig");
const function = @import("function.zig");
const Runtime = @import("../runtime.zig").Runtime;
const Coroutine = @import("../coroutine.zig").Coroutine;
const Mode = @import("../coroutine.zig").Mode;
const Object = obj.Object;
const Call = obj.Call;
const Value = v.Value;
const Error = v.Error;
const Def = function.Def;

/// The object for a frame that is about to become a coroutine.
pub fn create(rt: *Runtime, f: *vm.Frame, kind: Coroutine.Kind) Error!*Object {
    const proto: ?*Object = switch (kind) {
        .generator => try function.prototypeFor(rt, f.func, .generator_prototype),
        .async_generator => try function.prototypeFor(rt, f.func, .async_generator_prototype),
        else => null,
    };
    const co = try rt.gpa.create(Coroutine);
    errdefer rt.gpa.destroy(co);
    co.* = .{ .kind = kind, .frame = f.* };
    return Object.create(rt, proto, .{ .coroutine = co });
}

fn thisGenerator(rt: *Runtime, c: *const Call) Error!*Object {
    if (c.this == .object and c.this.object.data == .coroutine and c.this.object.data.coroutine.kind == .generator)
        return c.this.object;
    return rt.throwType("next method called on incompatible receiver {f}", .{rt.fmtValue(c.this)});
}

pub fn generatorResume(rt: *Runtime, c: *const Call) Error!Value {
    const o = try thisGenerator(rt, c);
    const co = o.data.coroutine;
    const mode: Mode = @enumFromInt(c.native().magic);
    const x = c.arg(0);
    if (co.state == .running) return rt.throwType("Generator is already running", .{});
    if (co.state == .start and mode != .next) finish(rt, co);
    if (co.state == .done) return switch (mode) {
        .next => rt.iterResult(.undefined, true),
        .@"return" => rt.iterResult(x, true),
        .throw => rt.throwValue(x),
    };
    const r = try vm.resumeCoroutine(rt, o, mode, x);
    if (co.signal == .yield and co.raw) return r;
    return rt.iterResult(r, co.state == .done);
}

/// Drop a coroutine's saved stack: it will never run again.
fn finish(rt: *Runtime, co: *Coroutine) void {
    co.state = .done;
    rt.gpa.free(co.stack);
    co.stack = &.{};
}

/// Continue after an `await` settled.
pub fn resumeAwait(rt: *Runtime, o: *Object, ok: bool, x: Value) Error!void {
    const co = o.data.coroutine;
    const mode: Mode = if (ok) .next else .throw;
    if (co.kind == .async_generator) {
        if (co.state == .awaiting_return) {
            // `return(x)` on a finished generator awaited x.
            co.state = .done;
            try settleHead(rt, o, if (ok) .@"return" else .throw, x);
            return drain(rt, o);
        }
        return asyncStep(rt, o, mode, x);
    }
    if (co.kind == .module) return @import("../module.zig").resumeModule(rt, o, mode, x);
    _ = try vm.resumeCoroutine(rt, o, mode, x);
}

// Async generators ------------------------------------------------------------------------

/// Settle the oldest request: `next` for a yield, `return` for completion.
fn settleHead(rt: *Runtime, o: *Object, how: Mode, x: Value) Error!void {
    const r = o.data.coroutine.popRequest();
    try rt.heap.root(&r.promise.cell);
    try rt.rootValue(x);
    switch (how) {
        .throw => try promise.rejectPromise(rt, r.promise, x),
        else => try promise.resolvePromise(rt, r.promise, try rt.iterResult(x, how == .@"return")),
    }
}

/// Run the body until it awaits, yields or completes, and settle the head request.
fn asyncStep(rt: *Runtime, o: *Object, mode: Mode, x: Value) Error!void {
    const co = o.data.coroutine;
    const r = vm.resumeCoroutine(rt, o, mode, x) catch |e| {
        if (e != error.Throw) return e;
        try settleHead(rt, o, .throw, try rt.catchValue());
        return drain(rt, o);
    };
    switch (co.signal) {
        .await => {},
        .yield => {
            try settleHead(rt, o, .next, r);
            co.yielded = true;
            return drain(rt, o);
        },
        else => {
            try settleHead(rt, o, .@"return", r);
            return drain(rt, o);
        },
    }
}

/// Start queued requests while the generator is idle.
fn drain(rt: *Runtime, o: *Object) Error!void {
    const co = o.data.coroutine;
    try rt.checkStack();
    while (co.waiting().len > 0) {
        try rt.tick(1);
        const r = co.waiting()[0];
        if (co.state == .start and r.mode != .next) finish(rt, co);
        if (co.state != .done) {
            co.yielded = false;
            return asyncStep(rt, o, r.mode, r.value);
        }
        switch (r.mode) {
            .next => try settleHead(rt, o, .@"return", .undefined),
            .throw => try settleHead(rt, o, .throw, r.value),
            .@"return" => {
                co.state = .awaiting_return;
                promise.awaitValue(rt, o, r.value) catch |e| {
                    if (e != error.Throw) return e;
                    co.state = .done;
                    try settleHead(rt, o, .throw, try rt.catchValue());
                    continue;
                };
                return;
            },
        }
    }
}

fn asyncGeneratorResume(rt: *Runtime, c: *const Call) Error!Value {
    const p = try promise.newPromise(rt);
    const out: Value = .{ .object = p };
    const good = c.this == .object and c.this.object.data == .coroutine and c.this.object.data.coroutine.kind == .async_generator;
    if (!good) {
        const e = rt.throwType("next method called on incompatible receiver {f}", .{rt.fmtValue(c.this)});
        if (e != error.Throw) return e;
        try promise.rejectPromise(rt, p, try rt.catchValue());
        return out;
    }
    const o = c.this.object;
    const co = o.data.coroutine;
    try co.queue.append(rt.gpa, .{ .mode = @enumFromInt(c.native().magic), .value = c.arg(0), .promise = p });
    const idle = switch (co.state) {
        .start, .done => true,
        .suspended => co.yielded,
        else => false,
    };
    if (idle and co.waiting().len == 1) try drain(rt, o);
    return out;
}

// Async-from-sync iterators ---------------------------------------------------------------

pub fn asyncFromSync(rt: *Runtime, it: vm.Iterator) Error!vm.Iterator {
    const o = try Object.create(rt, rt.realm.get(.async_from_sync_prototype), .{ .sync_iter = .{ .iter = it.object, .next = it.next_method } });
    return vm.Iterator.fromObject(rt, o);
}

fn syncCall(rt: *Runtime, c: *const Call) Error!Value {
    const p = try promise.newPromise(rt);
    syncStep(rt, c, p) catch |e| {
        if (e != error.Throw) return e;
        try promise.rejectPromise(rt, p, try rt.catchValue());
    };
    return .{ .object = p };
}

fn syncStep(rt: *Runtime, c: *const Call, p: *Object) Error!void {
    if (c.this != .object or c.this.object.data != .sync_iter) return rt.throwType("next method called on incompatible receiver {f}", .{rt.fmtValue(c.this)});
    const s = c.this.object.data.sync_iter;
    const it: Value = .{ .object = s.iter };
    const mode: Mode = @enumFromInt(c.native().magic);
    const r = if (mode == .next) try rt.call(s.next, it, c.args) else blk: {
        const m = (try s.iter.getMethod(rt, rt.key(if (mode == .throw) .throw else .@"return"))) orelse {
            if (mode == .@"return") return promise.resolvePromise(rt, p, try rt.iterResult(c.arg(0), true));
            // No `throw`: close the iterator and report the protocol violation.
            try vm.closeIterator(rt, s.iter);
            return rt.throwType("The iterator does not provide a 'throw' method", .{});
        };
        break :blk try rt.call(.{ .object = m }, it, c.args);
    };
    if (r != .object) return rt.throwType("Iterator result {f} is not an object", .{rt.fmtValue(r)});
    const done = rt.toBoolean(try r.object.get(rt, rt.key(.done)));
    const x = try r.object.get(rt, rt.key(.value));
    const closes = !done and mode != .@"return";
    const w = promise.promiseResolve(rt, rt.realm.get(.promise), x) catch |e| {
        if (e == error.Throw and closes) {
            const saved = try rt.catchValue();
            try vm.closeIteratorQuietly(rt, s.iter);
            return rt.throwValue(saved);
        }
        return e;
    };
    const ok = try function.newNative(rt, unwrap, "", 1, @intFromBool(done), &.{.{ .object = p }});
    const err = try function.newNative(rt, rejected, "", 1, @intFromBool(closes), &.{ .{ .object = p }, it });
    try promise.thenNative(rt, w.object, .{ .object = ok }, .{ .object = err });
}

fn unwrap(rt: *Runtime, c: *const Call) Error!Value {
    const n = c.native();
    try promise.resolvePromise(rt, n.slots[0].object, try rt.iterResult(c.arg(0), n.magic == 1));
    return .undefined;
}

fn rejected(rt: *Runtime, c: *const Call) Error!Value {
    const n = c.native();
    if (n.magic == 1) try vm.closeIteratorQuietly(rt, n.slots[1].object);
    try promise.rejectPromise(rt, n.slots[0].object, c.arg(0));
    return .undefined;
}

fn modes(comptime f: obj.NativeFn, comptime with_len: bool) [3]Def {
    const n = if (with_len) 1 else 0;
    return .{
        .{ .name = "next", .f = f, .len = 1, .magic = @intFromEnum(Mode.next) },
        .{ .name = "return", .f = f, .len = n, .magic = @intFromEnum(Mode.@"return") },
        .{ .name = "throw", .f = f, .len = n, .magic = @intFromEnum(Mode.throw) },
    };
}
pub const methods = modes(generatorResume, true);
pub const async_methods = modes(asyncGeneratorResume, true);
pub const sync_methods = modes(syncCall, true);
