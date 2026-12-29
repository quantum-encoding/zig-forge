//! `postMessage`, `MessageChannel` and `structuredClone`.

const std = @import("std");
const bind = @import("bind.zig");
const clone = @import("clone.zig");
const events = @import("events.zig");
const exception = @import("exception.zig");
const js = bind.js;
const World = @import("world.zig").World;
const Value = js.Value;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;

const Port = struct {
    world: *World,
    base: bind.Base = .{},
    other: ?*js.Object = null,
    started: bool = false,
    /// Messages that came before `start`.
    waiting: std.ArrayList(Value) = .empty,

    pub fn trace(p: *Port, h: *js.Heap) void {
        if (p.other) |o| h.visit(&o.cell);
        for (p.waiting.items) |v| h.visitValue(v);
    }

    pub fn deinit(p: *Port) void {
        p.waiting.deinit(p.world.a);
    }

    fn receive(p: *Port, data: Value) Error!void {
        if (!p.started) return p.waiting.append(p.world.a, data);
        try p.world.loop.post(p.world, .{ .run = deliver, .a = .{ .object = p.base.object }, .b = data });
    }

    fn start(p: *Port) Error!void {
        if (p.started) return;
        p.started = true;
        for (p.waiting.items) |v| try p.receive(v);
        p.waiting.clearAndFree(p.world.a);
    }
};

fn deliver(w: *World, target: Value, data: Value) Error!void {
    const e = try events.create(w, .MessageEvent, "message", .{});
    e.set(.MessageEvent, "data", data);
    if (target.object == w.rt.realm.global) {
        const o = try w.page_url.originString(w.a);
        defer w.a.free(o);
        e.set(.MessageEvent, "origin", try bind.string(w.rt, o));
        e.set(.MessageEvent, "source", .{ .object = w.rt.realm.global_this });
    }
    _ = try events.dispatch(w, e, target.object);
}

const Channel = struct {
    world: *World,
    object: *js.Object = undefined,
    ports: [2]*js.Object,

    pub fn trace(c: *Channel, h: *js.Heap) void {
        for (c.ports) |p| h.visit(&p.cell);
    }
};

fn newChannel(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const proto = try bind.protoFor(w, c, .MessageChannel);
    const a = try bind.makeAs(Port, w, .MessagePort, .{ .world = w });
    try rt.heap.root(&a.base.object.cell);
    const b = try bind.makeAs(Port, w, .MessagePort, .{ .world = w });
    try rt.heap.root(&b.base.object.cell);
    a.other = b.base.object;
    b.other = a.base.object;
    return .{ .object = (try bind.make(Channel, w, proto, .{ .world = w, .ports = .{ a.base.object, b.base.object } })).object };
}

fn port(rt: *Runtime, c: *const Call) Error!Value {
    return .{ .object = (try bind.self(Channel, rt, c)).ports[c.native().magic] };
}

const Act = enum { postMessage, start, close };

fn act(rt: *Runtime, c: *const Call) Error!Value {
    const p = try bind.self(Port, rt, c);
    switch (@as(Act, @enumFromInt(c.native().magic))) {
        .postMessage => {
            try bind.need(rt, c, 1);
            const v = try clone.copy(p.world, c.args[0]);
            if (p.other) |o| try bind.cast(Port, .{ .object = o }).?.receive(v);
        },
        .start => try p.start(),
        .close => {
            if (p.other) |o| bind.cast(Port, .{ .object = o }).?.other = null;
            p.other = null;
        },
    }
    return .undefined;
}

fn onMessage(rt: *Runtime, c: *const Call) Error!Value {
    const p = try bind.self(Port, rt, c);
    const k = try rt.intern(.{ .latin1 = "message" });
    if (c.native().magic == 0) return events.handler(&p.base, k);
    try events.setHandler(p.world, &p.base, k, c.arg(0));
    // Setting the handler starts the port; `addEventListener` does not.
    try p.start();
    return .undefined;
}

/// `window.postMessage(data, origin)`: to this page itself, the only window there is.
fn postMessage(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    try bind.need(rt, c, 1);
    const to = if (c.arg(1) == .object) try bind.member(rt, c.arg(1), "targetOrigin") else c.arg(1);
    if (to != .undefined) {
        const t = try bind.text(rt, to);
        defer t.deinit();
        if (!std.mem.eql(u8, t.s, "*") and !std.mem.eql(u8, t.s, "/")) {
            var arena: std.heap.ArenaAllocator = .init(w.a);
            defer arena.deinit();
            const u = @import("../url.zig").parse(arena.allocator(), t.s, null) catch |e| switch (e) {
                error.InvalidUrl => return exception.throw(w, .SyntaxError, "Invalid target origin '{s}'", .{t.s}),
                error.OutOfMemory => return error.OutOfMemory,
            };
            if (!u.sameOrigin(w.page_url)) return .undefined;
        }
    }
    const v = try clone.copy(w, c.args[0]);
    try w.loop.post(w, .{ .run = deliver, .a = .{ .object = rt.realm.global }, .b = v });
    return .undefined;
}

fn structuredClone(rt: *Runtime, c: *const Call) Error!Value {
    try bind.need(rt, c, 1);
    return clone.copy(bind.ofRuntime(rt), c.args[0]);
}

pub const window_methods = [_]bind.Method{
    .{ .name = "postMessage", .f = postMessage, .len = 1 },
    .{ .name = "structuredClone", .f = structuredClone, .len = 1 },
};

pub const interfaces = [_]bind.Interface{
    .{ .id = .MessageChannel, .construct = newChannel, .attributes = &.{ .{ .name = "port1", .get = port, .magic = 0 }, .{ .name = "port2", .get = port, .magic = 1 } } },
    .{
        .id = .MessagePort,
        .parent = .EventTarget,
        .attributes = &.{.{ .name = "onmessage", .get = onMessage, .set = onMessage, .magic = 0, .set_magic = 1 }},
        .methods = &.{
            .{ .name = "postMessage", .f = act, .len = 1, .magic = @intFromEnum(Act.postMessage) },
            .{ .name = "start", .f = act, .magic = @intFromEnum(Act.start) },
            .{ .name = "close", .f = act, .magic = @intFromEnum(Act.close) },
        },
    },
};
