//! `Element.animate` and `Animation` (Web Animations §4). An animation takes its time and tells of
//! its end; what it would show on the way is not drawn.

const std = @import("std");
const dom = @import("../html/dom.zig");
const bind = @import("bind.zig");
const element = @import("element.zig");
const events = @import("events.zig");
const exception = @import("exception.zig");
const js = bind.js;
const World = @import("world.zig").World;
const Value = js.Value;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;

const State = enum { idle, running, paused, finished };

pub const Animation = struct {
    world: *World,
    base: bind.Base = .{},
    target: dom.Ref,
    state: State = .idle,
    /// From the start to the end of the last repeat, with the delays.
    length: f64,
    rate: f64 = 1,
    /// Page time at which it was at 0, while it runs.
    began: f64 = 0,
    /// How far it is, while it does not run.
    at: f64 = 0,
    /// Goes up when the timer that is set no longer counts.
    turn: u32 = 0,
    finished: *js.Object,
    ready: *js.Object,
    name: Value,
    effect: Value = .null,

    pub fn trace(x: *Animation, h: *js.Heap) void {
        h.visit(&x.finished.cell);
        h.visit(&x.ready.cell);
        h.visitValue(x.name);
        h.visitValue(x.effect);
    }

    pub fn deinit(x: *Animation) void {
        const l = &x.world.animations;
        if (std.mem.indexOfScalar(*Animation, l.items, x)) |i| _ = l.swapRemove(i);
    }

    fn now(x: *const Animation) f64 {
        return x.world.host.now(x.world.host.ctx);
    }

    fn time(x: *const Animation) f64 {
        return if (x.state == .running) std.math.clamp((x.now() - x.began) * x.rate, 0, x.length) else x.at;
    }

    fn play(x: *Animation) Error!void {
        const w = x.world;
        const from = x.time();
        if (x.state == .finished or x.state == .idle and from >= x.length) {
            x.finished = try promiseOf(w);
            x.at = if (x.rate < 0) x.length else 0;
        } else x.at = from;
        x.state = .running;
        try x.set(x.at);
    }

    /// Run from `at` on.
    fn set(x: *Animation, at: f64) Error!void {
        const w = x.world;
        const rt = w.rt;
        x.turn +%= 1;
        x.at = at;
        if (x.state != .running) return;
        x.began = x.now() - if (x.rate == 0) 0 else at / x.rate;
        const left = if (x.rate > 0) (x.length - at) / x.rate else if (x.rate < 0) at / -x.rate else std.math.inf(f64);
        if (!std.math.isFinite(left)) return;
        const f = try js.function.newNative(rt, due, "", 0, 0, &.{ .{ .object = x.base.object }, bind.number(x.turn) });
        try rt.heap.root(&f.cell);
        try w.loop.after(w, .{ .object = f }, @max(0, left));
    }

    fn end(x: *Animation) Error!void {
        const w = x.world;
        x.at = if (x.rate < 0) 0 else x.length;
        x.state = .finished;
        x.turn +%= 1;
        try js.promise.resolvePromise(w.rt, x.finished, .{ .object = x.base.object });
        try w.loop.post(w, .{ .run = tell, .a = .{ .object = x.base.object }, .b = .{ .bool = true } });
    }

    fn cancel(x: *Animation) Error!void {
        const w = x.world;
        if (x.state == .idle) return;
        const old = x.finished;
        try w.rt.heap.root(&old.cell);
        const was = x.state;
        x.finished = try promiseOf(w);
        x.state = .idle;
        x.at = 0;
        x.turn +%= 1;
        if (was != .finished) try js.promise.rejectPromise(w.rt, old, try exception.create(w, .AbortError, "The animation was cancelled"));
        try w.loop.post(w, .{ .run = tell, .a = .{ .object = x.base.object }, .b = .{ .bool = false } });
    }
};

/// One whose rejection is nobody's fault when nobody listens.
fn promiseOf(w: *World) Error!*js.Object {
    const rt = w.rt;
    const p = try js.promise.newPromise(rt);
    try rt.heap.root(&p.cell);
    p.data.promise.handled = true;
    return p;
}

fn due(_: *Runtime, c: *const Call) Error!Value {
    const slots = c.native().slots;
    const x = bind.cast(Animation, slots[0]).?;
    if (x.state == .running and slots[1].number == @as(f64, @floatFromInt(x.turn))) try x.end();
    return .undefined;
}

fn tell(w: *World, v: Value, finished: Value) Error!void {
    const x = bind.cast(Animation, v).?;
    const e = try events.create(w, .AnimationPlaybackEvent, if (finished.bool) "finish" else "cancel", .{});
    e.set(.AnimationPlaybackEvent, "currentTime", if (finished.bool) bind.number(x.at) else .null);
    e.set(.AnimationPlaybackEvent, "timelineTime", bind.number(x.now()));
    _ = try events.dispatch(w, e, x.base.object);
}

/// A number of the timing options, `or_` when it is not given.
fn option(rt: *Runtime, d: Value, name: []const u8, or_: f64) Error!f64 {
    const v = try bind.member(rt, d, name);
    if (v == .undefined or v == .string) return or_;
    const x = try rt.toNumber(v);
    if (std.math.isNan(x)) return rt.throwType("'{s}' is not a number", .{name});
    return x;
}

/// `element.animate(keyframes, options)`.
fn animate(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try element.this(rt, c);
    try bind.need(rt, c, 1);
    if (c.args[0] != .object and c.args[0] != .null) return rt.throwType("The keyframes are neither an object nor null", .{});
    const o = c.arg(1);
    const duration = if (o == .object) try option(rt, o, "duration", 0) else if (o == .undefined) 0 else try rt.toNumber(o);
    const times = try option(rt, o, "iterations", 1);
    if (!(duration >= 0) or !(times >= 0)) return rt.throwType("The duration and the iterations must not be negative", .{});
    const whole = if (duration == 0 or times == 0) 0 else duration * times;
    const length = try option(rt, o, "delay", 0) + whole + try option(rt, o, "endDelay", 0);
    const name = try bind.member(rt, o, "id");
    const label: Value = .{ .string = if (name == .undefined) rt.empty_string else try rt.toStr(name) };
    try rt.rootValue(label);
    const ready = try js.promise.newPromise(rt);
    try rt.heap.root(&ready.cell);
    const x = try bind.makeAs(Animation, w, .Animation, .{ .world = w, .target = w.doc.ref(id), .length = @max(0, length), .finished = try promiseOf(w), .ready = ready, .name = label });
    try w.animations.append(w.a, x);
    try js.promise.resolvePromise(rt, ready, .{ .object = x.base.object });
    x.state = .running;
    try x.set(0);
    return .{ .object = x.base.object };
}

/// `getAnimations()` of an element, or of the document.
fn animations(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const id = try @import("node.zig").this(rt, c);
    const under = w.doc.get(id).kind == .document or try bind.flag(rt, c.arg(0), "subtree");
    const l = try rt.newArray(&.{});
    try rt.heap.root(&l.cell);
    var n: u32 = 0;
    for (w.animations.items) |x| {
        if (x.state != .running and x.state != .paused) continue;
        var t = w.doc.deref(x.target);
        while (under and t != dom.none and t != id) : (t = w.doc.get(t).parent) try rt.tick(1);
        if (t == dom.none or t != id) continue;
        try l.put(rt, .{ .index = n }, .{ .object = x.base.object }, .all);
        n += 1;
    }
    return .{ .object = l };
}

const Act = enum { play, pause, finish, cancel, reverse, updatePlaybackRate, commitStyles, persist };

fn act(rt: *Runtime, c: *const Call) Error!Value {
    const x = try bind.self(Animation, rt, c);
    switch (@as(Act, @enumFromInt(c.native().magic))) {
        .play => try x.play(),
        .pause => if (x.state != .paused) {
            x.at = x.time();
            x.state = .paused;
            x.turn +%= 1;
        },
        .finish => {
            if (x.rate == 0 or x.rate > 0 and !std.math.isFinite(x.length)) return exception.throw(x.world, .InvalidStateError, "The animation has no end", .{});
            if (x.state != .finished) try x.end();
        },
        .cancel => try x.cancel(),
        .reverse => {
            const at = x.time();
            x.rate = -x.rate;
            if (x.state == .running) try x.set(at) else {
                x.state = .running;
                try x.set(if (x.rate < 0 and at == 0) x.length else at);
            }
        },
        .updatePlaybackRate => {
            const at = x.time();
            x.rate = try bind.finite(rt, c.arg(0));
            try x.set(at);
        },
        .commitStyles, .persist => {},
    }
    return .undefined;
}

const Field = enum { playState, currentTime, startTime, playbackRate, finished, ready, id, effect, pending, replaceState, onfinish, oncancel };

fn get(rt: *Runtime, c: *const Call) Error!Value {
    const x = try bind.self(Animation, rt, c);
    return switch (@as(Field, @enumFromInt(c.native().magic))) {
        .playState => bind.name_(rt, @tagName(x.state)),
        .currentTime => if (x.state == .idle) .null else bind.number(x.time()),
        .startTime => if (x.state == .running) bind.number(x.began) else .null,
        .playbackRate => bind.number(x.rate),
        .finished => .{ .object = x.finished },
        .ready => .{ .object = x.ready },
        .id => x.name,
        .effect => x.effect,
        .pending => bind.boolean(false),
        .replaceState => bind.name_(rt, "active"),
        .onfinish => events.handler(&x.base, try rt.intern(.{ .latin1 = "finish" })),
        .oncancel => events.handler(&x.base, try rt.intern(.{ .latin1 = "cancel" })),
    };
}

fn put(rt: *Runtime, c: *const Call) Error!Value {
    const x = try bind.self(Animation, rt, c);
    const v = c.arg(0);
    switch (@as(Field, @enumFromInt(c.native().magic))) {
        .currentTime => if (v != .null) {
            const at = try bind.finite(rt, v);
            if (x.state == .idle) x.state = .paused;
            if (x.state == .finished and at < x.length) x.state = .running;
            try x.set(@max(0, at));
        },
        .startTime => if (v != .null) {
            const at = (x.now() - try bind.finite(rt, v)) * x.rate;
            x.state = .running;
            try x.set(std.math.clamp(at, 0, x.length));
        },
        .playbackRate => {
            const at = x.time();
            x.rate = try bind.finite(rt, v);
            try x.set(at);
        },
        .id => x.name = .{ .string = try rt.toStr(v) },
        // Without its effect there is nothing left to wait for.
        .effect => {
            x.effect = v;
            if (v == .null and x.state == .running) try x.end();
        },
        .onfinish => try events.setHandler(x.world, &x.base, try rt.intern(.{ .latin1 = "finish" }), v),
        .oncancel => try events.setHandler(x.world, &x.base, try rt.intern(.{ .latin1 = "cancel" }), v),
        else => unreachable,
    }
    return .undefined;
}

pub const element_methods = [_]bind.Method{ .{ .name = "animate", .f = animate, .len = 1 }, .{ .name = "getAnimations", .f = animations } };
pub const document_methods = [_]bind.Method{.{ .name = "getAnimations", .f = animations }};

pub const interfaces = [_]bind.Interface{.{
    .id = .Animation,
    .parent = .EventTarget,
    .attributes = blk: {
        const all = std.enums.values(Field);
        var l: [all.len]bind.Attribute = undefined;
        for (all, 0..) |f, i| l[i] = .{ .name = @tagName(f), .get = get, .magic = i, .set = switch (f) {
            .playState, .finished, .ready, .pending, .replaceState => null,
            else => put,
        } };
        const done = l;
        break :blk &done;
    },
    .methods = blk: {
        const all = std.enums.values(Act);
        var l: [all.len]bind.Method = undefined;
        for (all, 0..) |f, i| l[i] = .{ .name = @tagName(f), .f = act, .magic = i, .len = if (f == .updatePlaybackRate) 1 else 0 };
        const done = l;
        break :blk &done;
    },
}};
