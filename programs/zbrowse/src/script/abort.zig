//! `AbortController` and `AbortSignal`, by the DOM standard §3.

const std = @import("std");
const bind = @import("bind.zig");
const events = @import("events.zig");
const exception = @import("exception.zig");
const js = bind.js;
const World = @import("world.zig").World;
const Value = js.Value;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;

pub const Signal = struct {
    world: *World,
    base: bind.Base = .{},
    aborted: bool = false,
    reason: Value = .undefined,
    /// Signals made from this one with `AbortSignal.any`.
    dependents: std.ArrayList(*js.Object) = .empty,
    /// For a signal made with `AbortSignal.any`: those it follows, none of which was made so.
    sources: std.ArrayList(*js.Object) = .empty,

    pub fn trace(s: *Signal, h: *js.Heap) void {
        h.visitValue(s.reason);
        for ([_][]const *js.Object{ s.dependents.items, s.sources.items }) |l| for (l) |o| h.visit(&o.cell);
    }

    pub fn deinit(s: *Signal) void {
        s.dependents.deinit(s.world.a);
        s.sources.deinit(s.world.a);
    }
};

const Controller = struct {
    world: *World,
    object: *js.Object = undefined,
    signal: *js.Object,

    pub fn trace(c: *Controller, h: *js.Heap) void {
        h.visit(&c.signal.cell);
    }
};

pub fn create(w: *World) Error!*Signal {
    return bind.makeAs(Signal, w, .AbortSignal, .{ .world = w });
}

/// `undefined` as the reason stands for an `AbortError`.
pub fn signalAbort(w: *World, s: *Signal, reason_in: Value) Error!void {
    if (s.aborted) return;
    const reason = if (reason_in == .undefined) try exception.create(w, .AbortError, "signal is aborted without reason") else reason_in;
    const m = w.rt.heap.mark();
    defer w.rt.heap.release(m);
    try w.rt.heap.root(&s.base.object.cell);
    s.aborted = true;
    s.reason = reason;
    // All are aborted before any script hears of it. Those made from others have none themselves.
    var list: std.ArrayList(*js.Object) = .empty;
    defer list.deinit(w.a);
    for (s.dependents.items) |o| {
        const d = bind.cast(Signal, .{ .object = o }).?;
        if (d.aborted) continue;
        d.aborted = true;
        d.reason = reason;
        try w.rt.heap.root(&o.cell);
        try list.append(w.a, o);
    }
    try tell(w, s);
    for (list.items) |o| try tell(w, bind.cast(Signal, .{ .object = o }).?);
}

fn tell(w: *World, s: *Signal) Error!void {
    if (w.on_abort) |f| try f(w, s);
    const e = try events.create(w, .Event, "abort", .{});
    _ = try events.dispatch(w, e, s.base.object);
}

fn construct(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const proto = try bind.protoFor(w, c, .AbortController);
    try rt.heap.root(&proto.cell);
    const s = try create(w);
    const o = try bind.make(Controller, w, proto, .{ .world = w, .signal = s.base.object });
    return .{ .object = o.object };
}

fn signal(rt: *Runtime, c: *const Call) Error!Value {
    return .{ .object = (try bind.self(Controller, rt, c)).signal };
}

fn abortIt(rt: *Runtime, c: *const Call) Error!Value {
    const o = try bind.self(Controller, rt, c);
    try signalAbort(o.world, bind.cast(Signal, .{ .object = o.signal }).?, c.arg(0));
    return .undefined;
}

fn aborted(rt: *Runtime, c: *const Call) Error!Value {
    return bind.boolean((try bind.self(Signal, rt, c)).aborted);
}

fn reasonOf(rt: *Runtime, c: *const Call) Error!Value {
    return (try bind.self(Signal, rt, c)).reason;
}

fn throwIfAborted(rt: *Runtime, c: *const Call) Error!Value {
    const s = try bind.self(Signal, rt, c);
    return if (s.aborted) rt.throwValue(s.reason) else .undefined;
}

fn onabort(rt: *Runtime, c: *const Call) Error!Value {
    const s = try bind.self(Signal, rt, c);
    const kind = try rt.intern(.{ .latin1 = "abort" });
    if (c.native().magic == 0) return events.handler(&s.base, kind);
    try events.setHandler(s.world, &s.base, kind, c.arg(0));
    return .undefined;
}

fn abortStatic(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const s = try create(w);
    s.reason = if (c.arg(0) == .undefined) try exception.create(w, .AbortError, "signal is aborted without reason") else c.arg(0);
    s.aborted = true;
    return .{ .object = s.base.object };
}

fn timeout(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    try bind.need(rt, c, 1);
    const ms = @trunc(try rt.toNumber(c.args[0]));
    if (!(ms >= 0 and ms <= 9007199254740991)) return rt.throwType("The time is not a whole number that is not negative", .{});
    const s = try create(w);
    const f = try js.function.newNative(rt, timedOut, "", 0, 0, &.{.{ .object = s.base.object }});
    try w.loop.after(w, .{ .object = f }, ms);
    return .{ .object = s.base.object };
}

fn timedOut(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const reason = try exception.create(w, .TimeoutError, "signal timed out");
    try rt.rootValue(reason);
    try signalAbort(w, bind.cast(Signal, c.native().slots[0]).?, reason);
    return .undefined;
}

fn any(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    var list: std.ArrayList(Value) = .empty;
    defer list.deinit(rt.gpa);
    try bind.sequence(rt, c.arg(0), &list);
    for (list.items) |v| if (bind.cast(Signal, v) == null) return rt.throwType("Failed to convert value to 'AbortSignal'", .{});
    return .{ .object = (try following(w, list.items)).base.object };
}

/// A signal that is aborted when one of `list`, all signals, is.
pub fn following(w: *World, list: []const Value) Error!*Signal {
    const rt = w.rt;
    const s = try create(w);
    for (list) |v| {
        const from = bind.cast(Signal, v).?;
        if (from.aborted) {
            s.aborted = true;
            s.reason = from.reason;
            return s;
        }
    }
    for (list) |v| {
        const from = bind.cast(Signal, v).?;
        const one = [_]*js.Object{from.base.object};
        for (if (from.sources.items.len > 0) from.sources.items else &one) |o| {
            if (std.mem.indexOfScalar(*js.Object, s.sources.items, o) != null) continue;
            try rt.tick(s.sources.items.len / 8 + 1);
            try s.sources.append(w.a, o);
            try bind.cast(Signal, .{ .object = o }).?.dependents.append(w.a, s.base.object);
        }
    }
    return s;
}

pub const interfaces = [_]bind.Interface{
    .{
        .id = .AbortSignal,
        .parent = .EventTarget,
        .attributes = &.{
            .{ .name = "aborted", .get = aborted },
            .{ .name = "reason", .get = reasonOf },
            .{ .name = "onabort", .get = onabort, .set = onabort, .set_magic = 1 },
        },
        .methods = &.{.{ .name = "throwIfAborted", .f = throwIfAborted }},
        .statics = &.{ .{ .name = "abort", .f = abortStatic }, .{ .name = "any", .f = any, .len = 1 }, .{ .name = "timeout", .f = timeout, .len = 1 } },
    },
    .{
        .id = .AbortController,
        .construct = construct,
        .attributes = &.{.{ .name = "signal", .get = signal }},
        .methods = &.{.{ .name = "abort", .f = abortIt }},
    },
};
