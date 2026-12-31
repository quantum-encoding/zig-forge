//! What a page does later: tasks, timers and animation frames, in the order of the HTML standard's
//! event loop. Time is the page's own (`Host.now`), which a command may move ahead.
//!
//! Tasks and timers share one line. A timer joins it at the moment it is due, a task at the moment
//! it is posted; of two at the same moment the one asked for first goes first.

const std = @import("std");
const bind = @import("bind.zig");
const loader = @import("loader.zig");
const policy = @import("policy.zig");
const js = bind.js;
const World = @import("world.zig").World;
const Value = js.Value;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;

const Timer = struct {
    id: u32,
    due: f64,
    order: u64,
    /// Milliseconds between runs; null for one run.
    every: ?f64,
    /// How many timers set one another, up to this one.
    level: u32,
    callback: Value,
    args: []Value,
    /// Of a callback that is text: what its imports are relative to. Owned.
    base: []const u8 = "",

    fn free(t: *const Timer, w: *World) void {
        w.a.free(t.args);
        w.a.free(t.base);
    }
};

pub const Task = struct {
    run: *const fn (w: *World, a: Value, b: Value) Error!void,
    a: Value = .undefined,
    b: Value = .undefined,
    at: f64 = 0,
    order: u64 = 0,
};

const Frame = struct { id: u32, callback: Value };
const Idle = struct { id: u32, callback: Value, due: ?f64 };

pub const Loop = struct {
    timers: std.ArrayList(Timer) = .empty,
    tasks: std.ArrayList(Task) = .empty,
    /// The first of `tasks` that has not run.
    head: usize = 0,
    frames: std.ArrayList(Frame) = .empty,
    /// From `requestIdleCallback`: they run when nothing else is due.
    idle: std.ArrayList(Idle) = .empty,
    last_id: u32 = 0,
    last_frame: u32 = 0,
    order: u64 = 0,
    /// Level of the timer that is running.
    level: u32 = 0,
    /// The interval that is running, until it is cleared.
    running: ?u32 = null,

    pub fn trace(l: *Loop, h: *js.Heap) void {
        for (l.timers.items) |t| {
            h.visitValue(t.callback);
            for (t.args) |x| h.visitValue(x);
        }
        for (l.tasks.items[l.head..]) |t| {
            h.visitValue(t.a);
            h.visitValue(t.b);
        }
        for (l.frames.items) |f| h.visitValue(f.callback);
        for (l.idle.items) |f| h.visitValue(f.callback);
    }

    pub fn deinit(l: *Loop, w: *World) void {
        for (l.timers.items) |*t| t.free(w);
        l.timers.deinit(w.a);
        l.tasks.deinit(w.a);
        l.frames.deinit(w.a);
        l.idle.deinit(w.a);
    }

    pub fn post(l: *Loop, w: *World, t: Task) Error!void {
        l.order += 1;
        var own = t;
        own.at = w.host.now(w.host.ctx);
        own.order = l.order;
        try l.tasks.append(w.a, own);
    }

    /// Call `f` once, `ms` from now.
    pub fn after(l: *Loop, w: *World, f: Value, ms: f64) Error!void {
        if (l.timers.items.len >= policy.limits.timers) return w.rt.throwRange("The page has too many timers", .{});
        l.last_id += 1;
        l.order += 1;
        try l.timers.append(w.a, .{ .id = l.last_id, .due = w.host.now(w.host.ctx) + ms, .order = l.order, .every = null, .level = 1, .callback = f, .args = &.{} });
    }

    fn soonest(l: *const Loop) ?usize {
        var best: ?usize = null;
        for (l.timers.items, 0..) |t, i| {
            const b = if (best) |k| l.timers.items[k] else {
                best = i;
                continue;
            };
            if (t.due < b.due or t.due == b.due and t.order < b.order) best = i;
        }
        return best;
    }

    /// Milliseconds until there is something to do; null when nothing is waiting. Frames are not
    /// counted.
    pub fn wait(l: *const Loop, w: *const World, now: f64) ?f64 {
        if (l.head < l.tasks.items.len or l.idle.items.len > 0) return 0;
        const moved = w.motion.next(now);
        const i = l.soonest() orelse return if (moved) |t| @max(0, t - now) else null;
        return @max(0, @min(l.timers.items[i].due, moved orelse std.math.inf(f64)) - now);
    }

    /// Run the first thing in line. False when nothing is due.
    pub fn step(l: *Loop, w: *World) Error!bool {
        const now = w.host.now(w.host.ctx);
        const task: ?Task = if (l.head < l.tasks.items.len) l.tasks.items[l.head] else null;
        const first = l.soonest();
        if (w.motion.next(now)) |t| if (t <= now and (task == null or t <= task.?.at) and (first == null or t <= l.timers.items[first.?].due)) {
            if (try w.motion.turn(w)) return true;
        };
        if (first) |i| {
            const t = l.timers.items[i];
            if (t.due <= now and (task == null or t.due < task.?.at or t.due == task.?.at and t.order < task.?.order)) {
                try l.fire(w, i);
                return true;
            }
        }
        const t = task orelse return l.runIdle(w, now);
        const rt = w.rt;
        try rt.rootValue(t.a);
        try rt.rootValue(t.b);
        l.head += 1;
        if (l.head == l.tasks.items.len) {
            l.tasks.clearRetainingCapacity();
            l.head = 0;
        } else if (l.head > 1000 and l.head > l.tasks.items.len / 2) {
            const rest = l.tasks.items.len - l.head;
            std.mem.copyForwards(Task, l.tasks.items[0..rest], l.tasks.items[l.head..]);
            l.tasks.shrinkRetainingCapacity(rest);
            l.head = 0;
        }
        try t.run(w, t.a, t.b);
        return true;
    }

    fn fire(l: *Loop, w: *World, i: usize) Error!void {
        const rt = w.rt;
        const t = l.timers.orderedRemove(i);
        var kept = false;
        defer if (!kept) t.free(w);
        try rt.rootValue(t.callback);
        for (t.args) |x| try rt.rootValue(x);
        l.level = t.level;
        l.running = if (t.every != null) t.id else null;
        defer {
            l.level = 0;
            l.running = null;
        }
        if (t.callback == .object) {
            _ = try w.callback(t.callback, .{ .object = rt.realm.global_this }, t.args);
        } else {
            const s = try bind.text(rt, t.callback);
            defer s.deinit();
            _ = w.runSource(s.s, "", 1, t.base) catch |e| {
                if (e != error.Throw) return e;
                try w.report(try rt.catchValue());
            };
        }
        const every = t.every orelse return;
        if (l.running == null) return;
        l.order += 1;
        const level = t.level +| 1;
        try l.timers.append(w.a, .{ .id = t.id, .due = w.host.now(w.host.ctx) + clamped(every, level), .order = l.order, .every = every, .level = level, .callback = t.callback, .args = t.args, .base = t.base });
        kept = true;
    }

    fn runIdle(l: *Loop, w: *World, now: f64) Error!bool {
        if (l.idle.items.len == 0) return false;
        const f = l.idle.orderedRemove(0);
        try w.rt.rootValue(f.callback);
        const next = if (l.soonest()) |i| l.timers.items[i].due else now + 50;
        const d = try bind.makeAs(Deadline, w, .IdleDeadline, .{ .world = w, .end = @min(next, now + 50), .late = f.due != null and f.due.? <= now });
        _ = try w.callback(f.callback, .undefined, &.{.{ .object = d.object }});
        return true;
    }

    /// Run the callbacks asked for with `requestAnimationFrame`. What they ask for in turn waits
    /// for the next frame.
    pub fn frame(l: *Loop, w: *World) Error!void {
        const rt = w.rt;
        const last = l.last_frame;
        const now = w.host.now(w.host.ctx);
        while (l.frames.items.len > 0 and l.frames.items[0].id <= last) {
            const f = l.frames.orderedRemove(0);
            const m = rt.heap.mark();
            defer rt.heap.release(m);
            try rt.rootValue(f.callback);
            _ = try w.callback(f.callback, .undefined, &.{bind.number(now)});
        }
        try @import("input.zig").loseFocus(w);
    }
};

/// HTML §8.7: timers that keep setting timers wait at least 4 ms.
fn clamped(ms: f64, level: u32) f64 {
    return if (level > 5) @max(ms, 4) else ms;
}

fn set(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const l = &w.loop;
    try bind.need(rt, c, 1);
    const repeats = c.native().magic == 1;
    var f = c.args[0];
    if (!f.isCallable()) f = .str(try rt.toStr(f));
    try rt.rootValue(f);
    const ms: f64 = @floatFromInt(@max(0, try bind.long(rt, c.arg(1))));
    if (l.timers.items.len >= policy.limits.timers) return rt.throwRange("The page has too many timers", .{});
    const level = l.level + 1;
    const args = try w.a.dupe(Value, if (c.args.len > 2) c.args[2..] else &.{});
    errdefer w.a.free(args);
    const base: []const u8 = if (f == .object) "" else try loader.activeBase(w);
    errdefer w.a.free(base);
    l.last_id += 1;
    l.order += 1;
    try l.timers.append(w.a, .{ .id = l.last_id, .due = w.host.now(w.host.ctx) + clamped(ms, level), .order = l.order, .every = if (repeats) ms else null, .level = level, .callback = f, .args = args, .base = base });
    return bind.number(l.last_id);
}

fn clear(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const l = &w.loop;
    const id = try bind.long(rt, c.arg(0));
    if (id <= 0) return .undefined;
    if (l.running) |r| if (r == id) {
        l.running = null;
    };
    for (l.timers.items, 0..) |t, i| if (t.id == id) {
        t.free(w);
        _ = l.timers.orderedRemove(i);
        break;
    };
    return .undefined;
}

fn callable(rt: *Runtime, c: *const Call) Error!Value {
    try bind.need(rt, c, 1);
    if (!c.args[0].isCallable()) return rt.throwType("parameter 1 is not of type 'Function'", .{});
    return c.args[0];
}

fn requestAnimationFrame(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const f = try callable(rt, c);
    if (w.loop.frames.items.len >= policy.limits.timers) return rt.throwRange("The page has too many animation frames waiting", .{});
    w.loop.last_frame += 1;
    try w.loop.frames.append(w.a, .{ .id = w.loop.last_frame, .callback = f });
    return bind.number(w.loop.last_frame);
}

fn cancelAnimationFrame(rt: *Runtime, c: *const Call) Error!Value {
    const l = &bind.ofRuntime(rt).loop;
    const id = try bind.long(rt, c.arg(0));
    for (l.frames.items, 0..) |f, i| if (f.id == id) {
        _ = l.frames.orderedRemove(i);
        break;
    };
    return .undefined;
}

const Deadline = struct { world: *World, object: *js.Object = undefined, end: f64, late: bool };

fn requestIdleCallback(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const f = try callable(rt, c);
    const l = &w.loop;
    const t = try bind.member(rt, c.arg(1), "timeout");
    const due: ?f64 = if (t == .undefined) null else w.host.now(w.host.ctx) + @as(f64, @floatFromInt(try rt.toUint32(t)));
    if (l.idle.items.len >= policy.limits.timers) return rt.throwRange("The page has too many idle callbacks waiting", .{});
    l.last_frame += 1;
    try l.idle.append(w.a, .{ .id = l.last_frame, .callback = f, .due = due });
    return bind.number(l.last_frame);
}

fn cancelIdleCallback(rt: *Runtime, c: *const Call) Error!Value {
    const l = &bind.ofRuntime(rt).loop;
    const id = try bind.long(rt, c.arg(0));
    for (l.idle.items, 0..) |f, i| if (f.id == id) {
        _ = l.idle.orderedRemove(i);
        break;
    };
    return .undefined;
}

fn didTimeout(rt: *Runtime, c: *const Call) Error!Value {
    return bind.boolean((try bind.self(Deadline, rt, c)).late);
}

fn timeRemaining(rt: *Runtime, c: *const Call) Error!Value {
    const d = try bind.self(Deadline, rt, c);
    return bind.number(@max(0, d.end - d.world.host.now(d.world.host.ctx)));
}

pub const interfaces = [_]bind.Interface{.{
    .id = .IdleDeadline,
    .attributes = &.{.{ .name = "didTimeout", .get = didTimeout }},
    .methods = &.{.{ .name = "timeRemaining", .f = timeRemaining }},
}};

fn queueMicrotask(rt: *Runtime, c: *const Call) Error!Value {
    const f = try callable(rt, c);
    // An exception in it is reported, where one in a promise's job settles the promise.
    const job = try js.function.newNative(rt, microtask, "", 0, 0, &.{f});
    try rt.enqueue(.{ .kind = .host, .realm = rt.realm, .a = .{ .object = job } });
    return .undefined;
}

fn microtask(rt: *Runtime, c: *const Call) Error!Value {
    _ = try bind.ofRuntime(rt).callback(c.native().slots[0], .undefined, &.{});
    return .undefined;
}

fn reportError(rt: *Runtime, c: *const Call) Error!Value {
    try bind.need(rt, c, 1);
    const v = c.args[0];
    if (v != .object or v.object.data != .err) rt.thrown = .{ .value = v, .at = rt.position() };
    try bind.ofRuntime(rt).report(v);
    return .undefined;
}

pub const window_methods = [_]bind.Method{
    .{ .name = "setTimeout", .f = set, .len = 1, .magic = 0 },
    .{ .name = "setInterval", .f = set, .len = 1, .magic = 1 },
    .{ .name = "clearTimeout", .f = clear },
    .{ .name = "clearInterval", .f = clear },
    .{ .name = "requestAnimationFrame", .f = requestAnimationFrame, .len = 1 },
    .{ .name = "cancelAnimationFrame", .f = cancelAnimationFrame, .len = 1 },
    .{ .name = "requestIdleCallback", .f = requestIdleCallback, .len = 1 },
    .{ .name = "cancelIdleCallback", .f = cancelIdleCallback, .len = 1 },
    .{ .name = "queueMicrotask", .f = queueMicrotask, .len = 1 },
    .{ .name = "reportError", .f = reportError, .len = 1 },
};
