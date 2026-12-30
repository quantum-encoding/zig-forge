//! `postMessage`, `MessageChannel`, `BroadcastChannel` and `structuredClone`.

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
    closed: bool = false,
    /// The port this one became when it was sent on.
    moved: ?*js.Object = null,
    /// Messages that came before `start`.
    waiting: std.ArrayList(Value) = .empty,

    pub fn trace(p: *Port, h: *js.Heap) void {
        for ([_]?*js.Object{ p.other, p.moved }) |o| if (o) |x| h.visit(&x.cell);
        for (p.waiting.items) |v| h.visitValue(v);
    }

    pub fn deinit(p: *Port) void {
        p.waiting.deinit(p.world.a);
    }

    fn receive(p: *Port, sent: Value) Error!void {
        if (p.closed) return;
        if (!p.started) return p.waiting.append(p.world.a, sent);
        try p.world.loop.post(p.world, .{ .run = delivered, .a = .{ .object = p.base.object }, .b = sent });
    }

    fn start(p: *Port) Error!void {
        if (p.started or p.moved != null) return;
        p.started = true;
        for (p.waiting.items) |v| try p.receive(v);
        p.waiting.clearAndFree(p.world.a);
    }
};

pub fn isPort(v: Value) bool {
    return bind.cast(Port, v) != null;
}

/// Whether a port can be sent on: once.
pub fn canMove(v: Value) bool {
    const p = bind.cast(Port, v) orelse return false;
    return p.moved == null and !p.closed;
}

/// An empty port for one to arrive as. Rooted.
pub fn twin(w: *World) Error!*js.Object {
    const p = try bind.makeAs(Port, w, .MessagePort, .{ .world = w });
    try w.rt.heap.root(&p.base.object.cell);
    return p.base.object;
}

/// `from` becomes `to`, with the messages it has not given out.
pub fn move(from: Value, to: Value) Error!void {
    const a = bind.cast(Port, from).?;
    const b = bind.cast(Port, to).?;
    b.other = a.other;
    b.closed = a.closed;
    if (a.other) |o| bind.cast(Port, .{ .object = o }).?.other = to.object;
    std.mem.swap(std.ArrayList(Value), &a.waiting, &b.waiting);
    a.other = null;
    a.moved = to.object;
}

/// A message on its way: the copy and the ports sent with it. Rooted.
fn parcel(w: *World, v: Value, gives: Value) Error!Value {
    const rt = w.rt;
    var list: std.ArrayList(Value) = .empty;
    defer list.deinit(rt.gpa);
    if (!gives.isNullish() or gives == .null) try bind.sequence(rt, gives, &list);
    var ports: std.ArrayList(Value) = .empty;
    defer ports.deinit(rt.gpa);
    const data = try clone.transfer(w, v, list.items, &ports);
    try rt.rootValue(data);
    const all = try bind.frozen(rt, ports.items);
    try rt.rootValue(all);
    const p: Value = .{ .object = try rt.newArray(&.{ data, all }) };
    try rt.rootValue(p);
    return p;
}

/// What is sent along: a sequence, or the member `transfer` of an object that is not one.
fn transferOf(rt: *Runtime, v: Value) Error!Value {
    if (v.isNullish()) return .undefined;
    if (v != .object) return rt.throwType("The transfer list is not an object", .{});
    if (try v.object.getMethod(rt, rt.sym(.iterator)) != null) return v;
    return bind.member(rt, v, "transfer");
}

fn fire(w: *World, target: Value, what: Value) Error!void {
    const rt = w.rt;
    const e = try events.create(w, .MessageEvent, "message", .{});
    e.set(.MessageEvent, "data", try what.object.get(rt, .{ .index = 0 }));
    e.set(.MessageEvent, "ports", try what.object.get(rt, .{ .index = 1 }));
    if (!isPort(target)) {
        const o = try w.page_url.originString(w.a);
        defer w.a.free(o);
        e.set(.MessageEvent, "origin", try bind.string(rt, o));
    }
    if (target.object == rt.realm.global) e.set(.MessageEvent, "source", .{ .object = rt.realm.global_this });
    _ = try events.dispatch(w, e, target.object);
}

fn delivered(w: *World, target: Value, what: Value) Error!void {
    if (bind.cast(Port, target)) |p| {
        if (p.moved) |o| return bind.cast(Port, .{ .object = o }).?.receive(what);
        if (p.closed) return;
    }
    if (bind.cast(Broadcast, target)) |b| if (b.closed) return;
    try fire(w, target, what);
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
    try rt.heap.root(&proto.cell);
    const a = try twin(w);
    const b = try twin(w);
    bind.cast(Port, .{ .object = a }).?.other = b;
    bind.cast(Port, .{ .object = b }).?.other = a;
    return .{ .object = (try bind.make(Channel, w, proto, .{ .world = w, .ports = .{ a, b } })).object };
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
            const gives = try transferOf(rt, c.arg(1));
            if (gives == .object) {
                var list: std.ArrayList(Value) = .empty;
                defer list.deinit(rt.gpa);
                try bind.sequence(rt, gives, &list);
                for (list.items) |g| if (g == .object and g.object == p.base.object) return exception.throw(p.world, .DataCloneError, "A port cannot be sent through itself", .{});
            }
            const to = p.other;
            const what = try parcel(p.world, c.args[0], gives);
            // A port that was sent to itself is lost, and its messages with it.
            if (to) |o| if (canMove(.{ .object = o })) try bind.cast(Port, .{ .object = o }).?.receive(what);
        },
        .start => try p.start(),
        .close => {
            p.closed = true;
            p.other = null;
        },
    }
    return .undefined;
}

// ---- BroadcastChannel -------------------------------------------------------------------------------------

/// Reaches the others of its name in this page, the only page there is.
const Broadcast = struct {
    world: *World,
    base: bind.Base = .{},
    name: []const u8 = "",
    closed: bool = false,

    pub fn deinit(b: *Broadcast) void {
        b.world.a.free(b.name);
    }
};

fn newBroadcast(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const proto = try bind.protoFor(w, c, .BroadcastChannel);
    try rt.heap.root(&proto.cell);
    try bind.need(rt, c, 1);
    const t = try bind.text(rt, c.args[0]);
    defer t.deinit();
    const b = try bind.make(Broadcast, w, proto, .{ .world = w });
    try rt.heap.root(&b.base.object.cell);
    b.name = try w.a.dupe(u8, t.s);
    try w.channels.append(w.a, b.base.object);
    return .{ .object = b.base.object };
}

const Cast = enum { postMessage, close };

fn cast(rt: *Runtime, c: *const Call) Error!Value {
    const b = try bind.self(Broadcast, rt, c);
    const w = b.world;
    switch (@as(Cast, @enumFromInt(c.native().magic))) {
        .postMessage => {
            try bind.need(rt, c, 1);
            if (b.closed) return exception.throw(w, .InvalidStateError, "The channel is closed", .{});
            const first = try parcel(w, c.args[0], .undefined);
            var used = false;
            // A getter in the message may have opened or closed some.
            for (w.channels.items) |o| {
                const x = bind.cast(Broadcast, .{ .object = o }).?;
                if (x == b or !std.mem.eql(u8, x.name, b.name)) continue;
                const what = if (used) try parcel(w, try first.object.get(rt, .{ .index = 0 }), .undefined) else first;
                used = true;
                try w.loop.post(w, .{ .run = delivered, .a = .{ .object = o }, .b = what });
            }
        },
        .close => {
            b.closed = true;
            if (std.mem.indexOfScalar(*js.Object, w.channels.items, b.base.object)) |i| _ = w.channels.orderedRemove(i);
        },
    }
    return .undefined;
}

fn broadcastName(rt: *Runtime, c: *const Call) Error!Value {
    return bind.string(rt, (try bind.self(Broadcast, rt, c)).name);
}

// ---- handlers ---------------------------------------------------------------------------------------------------

const handled = [_][]const u8{ "message", "messageerror" };

fn handler(rt: *Runtime, c: *const Call) Error!Value {
    const p = bind.cast(Port, c.this);
    const base = if (p) |x| &x.base else &(try bind.self(Broadcast, rt, c)).base;
    const magic = c.native().magic;
    const k = try rt.intern(.{ .latin1 = handled[magic / 2] });
    if (magic % 2 == 0) return events.handler(base, k);
    try events.setHandler(bind.ofRuntime(rt), base, k, c.arg(0));
    // Setting the handler starts the port; `addEventListener` does not.
    if (p) |x| if (magic == 1) try x.start();
    return .undefined;
}

const handlers = [_]bind.Attribute{
    .{ .name = "onmessage", .get = handler, .set = handler, .magic = 0, .set_magic = 1 },
    .{ .name = "onmessageerror", .get = handler, .set = handler, .magic = 2, .set_magic = 3 },
};

/// `window.postMessage(data, origin, transfer)`: to this page itself, the only window there is.
fn postMessage(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    try bind.need(rt, c, 1);
    const options = c.arg(1) == .object or c.arg(1).isNullish();
    const to = if (options) try bind.member(rt, c.arg(1), "targetOrigin") else c.arg(1);
    const gives = if (options) try bind.member(rt, c.arg(1), "transfer") else c.arg(2);
    const what = try parcel(w, c.args[0], gives);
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
    try w.loop.post(w, .{ .run = delivered, .a = .{ .object = rt.realm.global }, .b = what });
    return .undefined;
}

fn structuredClone(rt: *Runtime, c: *const Call) Error!Value {
    try bind.need(rt, c, 1);
    if (!c.arg(1).isNullish() and c.arg(1) != .object) return rt.throwType("The options are not an object", .{});
    const what = try parcel(bind.ofRuntime(rt), c.args[0], try bind.member(rt, c.arg(1), "transfer"));
    return what.object.get(rt, .{ .index = 0 });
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
        .attributes = &handlers,
        .methods = &.{
            .{ .name = "postMessage", .f = act, .len = 1, .magic = @intFromEnum(Act.postMessage) },
            .{ .name = "start", .f = act, .magic = @intFromEnum(Act.start) },
            .{ .name = "close", .f = act, .magic = @intFromEnum(Act.close) },
        },
    },
    .{
        .id = .BroadcastChannel,
        .parent = .EventTarget,
        .construct = newBroadcast,
        .len = 1,
        .attributes = &([_]bind.Attribute{.{ .name = "name", .get = broadcastName }} ++ handlers),
        .methods = &.{
            .{ .name = "postMessage", .f = cast, .len = 1, .magic = @intFromEnum(Cast.postMessage) },
            .{ .name = "close", .f = cast, .magic = @intFromEnum(Cast.close) },
        },
    },
};
