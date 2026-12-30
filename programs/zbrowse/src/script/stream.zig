//! `ReadableStream` with its default reader and controller, by the Streams standard §4. There are
//! no byte readers and no `pipeTo`.

const std = @import("std");
const abort = @import("abort.zig");
const bind = @import("bind.zig");
const js = bind.js;
const World = @import("world.zig").World;
const Value = js.Value;
const Object = js.Object;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;

pub const Stream = struct {
    world: *World,
    object: *Object = undefined,
    state: enum { readable, closed, errored } = .readable,
    /// The error of a stream that has one.
    reason: Value = .undefined,
    queue: std.ArrayList(Value) = .empty,
    head: usize = 0,
    reader: ?*Object = null,
    controller: ?*Object = null,
    source: Value = .undefined,
    pull: Value = .undefined,
    cancel: Value = .undefined,
    /// Something was read or cancelled.
    disturbed: bool = false,
    started: bool = false,
    pulling: bool = false,
    pull_again: bool = false,
    /// No more will come; what is queued can still be read.
    ending: bool = false,
    high: f64 = 1,
    /// Of the fetch it came from: what has not been read when that is aborted is gone.
    signal: ?*Object = null,

    pub fn trace(s: *Stream, h: *js.Heap) void {
        for ([_]Value{ s.reason, s.source, s.pull, s.cancel }) |v| h.visitValue(v);
        for (s.queue.items[s.head..]) |v| h.visitValue(v);
        for ([_]?*Object{ s.reader, s.controller, s.signal }) |o| if (o) |x| h.visit(&x.cell);
    }

    pub fn deinit(s: *Stream) void {
        s.queue.deinit(s.world.a);
    }

    fn size(s: *const Stream) usize {
        return s.queue.items.len - s.head;
    }

    fn waiting(s: *const Stream) ?*Reader {
        const r = bind.cast(Reader, .{ .object = s.reader orelse return null }).?;
        return if (r.pending.items.len > r.head) r else null;
    }

    fn accepts(s: *const Stream) bool {
        return s.state == .readable and !s.ending;
    }

    pub fn put(s: *Stream, chunk: Value) Error!void {
        if (s.waiting()) |r| try r.settle(chunk, false) else try s.queue.append(s.world.a, chunk);
        try s.fill();
    }

    pub fn end(s: *Stream) Error!void {
        s.ending = true;
        if (s.size() == 0) try s.finish();
    }

    fn finish(s: *Stream) Error!void {
        s.state = .closed;
        s.queue.clearAndFree(s.world.a);
        s.head = 0;
        const o = s.reader orelse return;
        const r = bind.cast(Reader, .{ .object = o }).?;
        while (r.pending.items.len > r.head) try r.settle(.undefined, true);
        try js.promise.resolvePromise(s.world.rt, r.closed, .undefined);
    }

    fn fail(s: *Stream, e: Value) Error!void {
        if (s.state != .readable) return;
        s.state = .errored;
        s.reason = e;
        s.queue.clearAndFree(s.world.a);
        s.head = 0;
        const o = s.reader orelse return;
        const r = bind.cast(Reader, .{ .object = o }).?;
        while (r.take()) |p| try js.promise.rejectPromise(s.world.rt, p, e);
        try js.promise.rejectPromise(s.world.rt, r.closed, e);
    }

    /// Ask the source for more when somebody waits or there is room.
    fn fill(s: *Stream) Error!void {
        if (!s.started or !s.accepts() or s.pull == .undefined) return;
        if (s.waiting() == null and s.high - @as(f64, @floatFromInt(s.size())) <= 0) return;
        if (s.pulling) {
            s.pull_again = true;
            return;
        }
        s.pulling = true;
        try after(s, s.pull, .{ .object = s.controller.? }, .pulled);
    }

    /// The next piece, as a promise of `{ value, done }`. Rooted.
    fn read(s: *Stream, r: *Reader) Error!*Object {
        const rt = s.world.rt;
        s.disturbed = true;
        if (s.signal) |o| {
            const x = bind.cast(abort.Signal, .{ .object = o }).?;
            if (x.aborted) try s.fail(x.reason);
        }
        const p = try js.promise.newPromise(rt);
        try rt.heap.root(&p.cell);
        switch (s.state) {
            .closed => try js.promise.resolvePromise(rt, p, try r.piece(.undefined, true)),
            .errored => try js.promise.rejectPromise(rt, p, s.reason),
            .readable => if (s.size() > 0) {
                const v = s.queue.items[s.head];
                try rt.rootValue(v);
                s.head += 1;
                if (s.head == s.queue.items.len) {
                    s.queue.clearRetainingCapacity();
                    s.head = 0;
                }
                if (s.ending and s.size() == 0) try s.finish() else try s.fill();
                try js.promise.resolvePromise(rt, p, try r.piece(v, false));
            } else {
                try r.pending.append(s.world.a, p);
                try s.fill();
            },
        }
        return p;
    }

    /// Nothing more is wanted. A promise of the source's answer. Rooted.
    fn stop(s: *Stream, reason: Value) Error!*Object {
        const rt = s.world.rt;
        s.disturbed = true;
        const p = try js.promise.newPromise(rt);
        try rt.heap.root(&p.cell);
        switch (s.state) {
            .closed => try js.promise.resolvePromise(rt, p, .undefined),
            .errored => try js.promise.rejectPromise(rt, p, s.reason),
            .readable => {
                try s.finish();
                if (s.cancel == .undefined) {
                    try js.promise.resolvePromise(rt, p, .undefined);
                } else {
                    const answer = try called(s, s.cancel, reason);
                    const ok = try js.function.newNative(rt, stopped, "", 1, 0, &.{.{ .object = p }});
                    try rt.heap.root(&ok.cell);
                    const err = try js.function.newNative(rt, stopped, "", 1, 1, &.{.{ .object = p }});
                    try rt.heap.root(&err.cell);
                    try js.promise.thenNative(rt, answer, .{ .object = ok }, .{ .object = err });
                }
            },
        }
        return p;
    }
};

fn stopped(rt: *Runtime, c: *const Call) Error!Value {
    const n = c.native();
    if (n.magic == 0) try js.promise.resolvePromise(rt, n.slots[0].object, .undefined) else try js.promise.rejectPromise(rt, n.slots[0].object, c.arg(0));
    return .undefined;
}

const Next = enum { started, pulled };

/// Call one of the source's functions; what it gives, or throws, as a promise. Rooted.
fn called(s: *Stream, f: Value, arg: Value) Error!*Object {
    const rt = s.world.rt;
    const v = rt.call(f, s.source, &.{arg}) catch |e| {
        if (e != error.Throw) return e;
        const p = try js.promise.newPromise(rt);
        try rt.heap.root(&p.cell);
        try js.promise.rejectPromise(rt, p, try rt.catchValue());
        return p;
    };
    return settled(s, v);
}

fn settled(s: *Stream, v: Value) Error!*Object {
    const rt = s.world.rt;
    try rt.rootValue(v);
    const p = try js.promise.promiseResolve(rt, rt.realm.get(.promise), v);
    try rt.rootValue(p);
    return p.object;
}

fn after(s: *Stream, f: Value, arg: Value, next: Next) Error!void {
    try then(s, try called(s, f, arg), next);
}

fn then(s: *Stream, p: *Object, next: Next) Error!void {
    const rt = s.world.rt;
    const ok = try js.function.newNative(rt, went, "", 1, @intFromEnum(next), &.{.{ .object = s.object }});
    try rt.heap.root(&ok.cell);
    const err = try js.function.newNative(rt, went, "", 1, 9, &.{.{ .object = s.object }});
    try rt.heap.root(&err.cell);
    try js.promise.thenNative(rt, p, .{ .object = ok }, .{ .object = err });
}

fn went(rt: *Runtime, c: *const Call) Error!Value {
    const n = c.native();
    const s = bind.cast(Stream, n.slots[0]).?;
    if (n.magic == 9) {
        try rt.rootValue(c.arg(0));
        try s.fail(c.arg(0));
        return .undefined;
    }
    switch (@as(Next, @enumFromInt(n.magic))) {
        .started => {
            s.started = true;
            try s.fill();
        },
        .pulled => {
            s.pulling = false;
            const again = s.pull_again;
            s.pull_again = false;
            if (again) try s.fill();
        },
    }
    return .undefined;
}

/// An empty stream without a source; `put` and `end` fill it. Rooted.
pub fn create(w: *World) Error!*Stream {
    const s = try bind.makeAs(Stream, w, .ReadableStream, .{ .world = w, .started = true });
    try w.rt.heap.root(&s.object.cell);
    return s;
}

fn construct(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const s = try bind.make(Stream, w, try bind.protoFor(w, c, .ReadableStream), .{ .world = w });
    try rt.heap.root(&s.object.cell);
    const source = c.arg(0);
    if (source != .undefined and source != .object) return rt.throwType("parameter 1 is not of type 'object'", .{});
    if (try bind.member(rt, source, "type") != .undefined) return rt.throwType("ReadableStream: byte streams are not supported", .{});
    const high = try bind.member(rt, c.arg(1), "highWaterMark");
    if (high != .undefined) {
        s.high = try rt.toNumber(high);
        if (std.math.isNan(s.high) or s.high < 0) return rt.throwRange("Invalid highWaterMark", .{});
    }
    s.source = source;
    const start = try method(rt, source, "start");
    s.pull = try method(rt, source, "pull");
    s.cancel = try method(rt, source, "cancel");
    const k = try bind.makeAs(Controller, w, .ReadableStreamDefaultController, .{ .world = w, .stream = s.object });
    s.controller = k.object;
    // An exception in `start` is the constructor's.
    const v: Value = if (start == .undefined) .undefined else try rt.call(start, source, &.{.{ .object = k.object }});
    try then(s, try settled(s, v), .started);
    return .{ .object = s.object };
}

fn method(rt: *Runtime, o: Value, name: []const u8) Error!Value {
    const f = try bind.member(rt, o, name);
    if (f != .undefined and !f.isCallable()) return rt.throwType("The source's '{s}' is not a function", .{name});
    try rt.rootValue(f);
    return f;
}

fn locked(rt: *Runtime, c: *const Call) Error!Value {
    return bind.boolean((try bind.self(Stream, rt, c)).reader != null);
}

pub const Reader = struct {
    world: *World,
    object: *Object = undefined,
    stream: ?*Object,
    closed: *Object,
    /// Promises of reads that came before their pieces.
    pending: std.ArrayList(*Object) = .empty,
    head: usize = 0,
    /// The browser itself reads: what it is given has no prototype a page could put a `then` in.
    ours: bool = false,

    pub fn trace(r: *Reader, h: *js.Heap) void {
        if (r.stream) |s| h.visit(&s.cell);
        h.visit(&r.closed.cell);
        for (r.pending.items[r.head..]) |p| h.visit(&p.cell);
    }

    pub fn deinit(r: *Reader) void {
        r.pending.deinit(r.world.a);
    }

    fn take(r: *Reader) ?*Object {
        if (r.head == r.pending.items.len) return null;
        const p = r.pending.items[r.head];
        r.head += 1;
        if (r.head == r.pending.items.len) {
            r.pending.clearRetainingCapacity();
            r.head = 0;
        }
        return p;
    }

    fn settle(r: *Reader, v: Value, done: bool) Error!void {
        const rt = r.world.rt;
        const p = r.take() orelse return;
        try rt.heap.root(&p.cell);
        try js.promise.resolvePromise(rt, p, try r.piece(v, done));
    }

    fn piece(r: *Reader, v: Value, done: bool) Error!Value {
        const rt = r.world.rt;
        if (!r.ours) return rt.iterResult(v, done);
        const o = try Object.create(rt, null, .ordinary);
        try rt.heap.root(&o.cell);
        try o.put(rt, rt.key(.value), v, .all);
        try o.put(rt, rt.key(.done), bind.boolean(done), .all);
        return .{ .object = o };
    }

    pub fn next(r: *Reader) Error!*Object {
        const s = r.stream orelse return r.world.rt.throwType("This reader has been released", .{});
        return bind.cast(Stream, .{ .object = s }).?.read(r);
    }
};

/// Take hold of the stream. Rooted.
pub fn hold(s: *Stream) Error!*Reader {
    const w = s.world;
    const rt = w.rt;
    if (s.reader != null) return rt.throwType("ReadableStream is locked to a reader", .{});
    const p = try js.promise.newPromise(rt);
    try rt.heap.root(&p.cell);
    // Nobody has to look at `closed`.
    p.data.promise.handled = true;
    switch (s.state) {
        .readable => {},
        .closed => try js.promise.resolvePromise(rt, p, .undefined),
        .errored => try js.promise.rejectPromise(rt, p, s.reason),
    }
    const r = try bind.makeAs(Reader, w, .ReadableStreamDefaultReader, .{ .world = w, .stream = s.object, .closed = p });
    try rt.heap.root(&r.object.cell);
    s.reader = r.object;
    return r;
}

fn getReader(rt: *Runtime, c: *const Call) Error!Value {
    const s = try bind.self(Stream, rt, c);
    if (try bind.member(rt, c.arg(0), "mode") != .undefined) return rt.throwType("ReadableStream: byte readers are not supported", .{});
    return .{ .object = (try hold(s)).object };
}

fn constructReader(rt: *Runtime, c: *const Call) Error!Value {
    if (c.new_target == null) return rt.throwType("Please use the 'new' operator", .{});
    const s = bind.cast(Stream, c.arg(0)) orelse return rt.throwType("parameter 1 is not of type 'ReadableStream'", .{});
    return .{ .object = (try hold(s)).object };
}

/// A function that gives a promise throws nothing: exceptions become its rejection.
pub fn promising(comptime f: fn (rt: *Runtime, c: *const Call) Error!*Object) js.NativeFn {
    return struct {
        fn g(rt: *Runtime, c: *const Call) Error!Value {
            const p = f(rt, c) catch |e| {
                if (e != error.Throw) return e;
                const v = try rt.catchValue();
                try rt.rootValue(v);
                const p = try js.promise.newPromise(rt);
                try rt.heap.root(&p.cell);
                try js.promise.rejectPromise(rt, p, v);
                return .{ .object = p };
            };
            return .{ .object = p };
        }
    }.g;
}

fn cancelStream(rt: *Runtime, c: *const Call) Error!*Object {
    const s = try bind.self(Stream, rt, c);
    if (s.reader != null) return rt.throwType("Cannot cancel a locked stream", .{});
    return s.stop(c.arg(0));
}

fn read(rt: *Runtime, c: *const Call) Error!*Object {
    return (try bind.self(Reader, rt, c)).next();
}

fn cancelReader(rt: *Runtime, c: *const Call) Error!*Object {
    const r = try bind.self(Reader, rt, c);
    const s = r.stream orelse return rt.throwType("This reader has been released", .{});
    return bind.cast(Stream, .{ .object = s }).?.stop(c.arg(0));
}

fn closed(rt: *Runtime, c: *const Call) Error!*Object {
    return (try bind.self(Reader, rt, c)).closed;
}

fn release(r: *Reader) Error!void {
    const rt = r.world.rt;
    const s = bind.cast(Stream, .{ .object = r.stream orelse return }).?;
    s.reader = null;
    r.stream = null;
    if (r.pending.items.len > r.head) {
        if (rt.throwType("The reader was released", .{}) != error.Throw) return error.OutOfMemory;
        const v = try rt.catchValue();
        try rt.rootValue(v);
        while (r.take()) |p| try js.promise.rejectPromise(rt, p, v);
    }
}

fn releaseLock(rt: *Runtime, c: *const Call) Error!Value {
    try release(try bind.self(Reader, rt, c));
    return .undefined;
}

// ---- tee -------------------------------------------------------------------------------------------------------

/// Two streams that each give all of a third. Streams §4.10.
const Tee = struct {
    world: *World,
    object: *Object = undefined,
    reader: *Object,
    branches: [2]?*Object = .{ null, null },
    gone: [2]bool = .{ false, false },
    reasons: [2]Value = .{ .undefined, .undefined },
    /// Of the last `cancel`: settled once both have been.
    cancelled: *Object,
    reading: bool = false,
    again: bool = false,
    /// The second branch gets copies, as the bodies of a request and its clone must not share.
    copies: bool,

    pub fn trace(t: *Tee, h: *js.Heap) void {
        for ([_]*Object{ t.reader, t.cancelled }) |o| h.visit(&o.cell);
        for (t.branches) |b| if (b) |o| h.visit(&o.cell);
        for (t.reasons) |v| h.visitValue(v);
    }

    fn pull(t: *Tee) Error!void {
        if (t.reading) {
            t.again = true;
            return;
        }
        t.reading = true;
        const rt = t.world.rt;
        const p = try bind.cast(Reader, .{ .object = t.reader }).?.next();
        const ok = try js.function.newNative(rt, arrived, "", 1, 0, &.{.{ .object = t.object }});
        try rt.heap.root(&ok.cell);
        const err = try js.function.newNative(rt, arrived, "", 1, 1, &.{.{ .object = t.object }});
        try rt.heap.root(&err.cell);
        try js.promise.thenNative(rt, p, .{ .object = ok }, .{ .object = err });
    }

    fn arrived(rt: *Runtime, c: *const Call) Error!Value {
        const t = bind.cast(Tee, c.native().slots[0]).?;
        t.reading = false;
        const failed = c.native().magic == 1;
        const last = !failed and rt.toBoolean(try bind.member(rt, c.arg(0), "done"));
        const v = if (failed) c.arg(0) else try bind.member(rt, c.arg(0), "value");
        try rt.rootValue(v);
        for (t.branches, 0..) |b, i| {
            const s = bind.cast(Stream, .{ .object = b.? }).?;
            if (failed) try s.fail(v) else if (t.gone[i]) continue else if (last) try s.end() else {
                const own = if (i == 1 and t.copies) try @import("clone.zig").copy(t.world, v) else v;
                try s.put(own);
            }
        }
        if (failed or last) try js.promise.resolvePromise(rt, t.cancelled, .undefined);
        if (t.again and !failed and !last) {
            t.again = false;
            try t.pull();
        }
        return .undefined;
    }

    fn wanted(_: *Runtime, c: *const Call) Error!Value {
        try bind.cast(Tee, c.native().slots[0]).?.pull();
        return .undefined;
    }

    fn unwanted(rt: *Runtime, c: *const Call) Error!Value {
        const t = bind.cast(Tee, c.native().slots[0]).?;
        const i = c.native().magic;
        t.gone[i] = true;
        t.reasons[i] = c.arg(0);
        if (t.gone[1 - i]) {
            const why: Value = .{ .object = try rt.newArray(&t.reasons) };
            try rt.rootValue(why);
            const s = bind.cast(Reader, .{ .object = t.reader }).?.stream.?;
            const p = try bind.cast(Stream, .{ .object = s }).?.stop(why);
            try js.promise.resolvePromise(rt, t.cancelled, .{ .object = p });
        }
        return .{ .object = t.cancelled };
    }
};

/// Rooted. `s` is locked from then on.
pub fn tee(s: *Stream, copies: bool) Error![2]*Stream {
    const w = s.world;
    const rt = w.rt;
    const r = try hold(s);
    r.ours = true;
    const p = try js.promise.newPromise(rt);
    try rt.heap.root(&p.cell);
    const t = try bind.make(Tee, w, rt.realm.get(.object_prototype), .{ .world = w, .reader = r.object, .cancelled = p, .copies = copies });
    try rt.heap.root(&t.object.cell);
    var out: [2]*Stream = undefined;
    for (&out, 0..) |*x, i| {
        x.* = try create(w);
        t.branches[i] = x.*.object;
        const k = try bind.makeAs(Controller, w, .ReadableStreamDefaultController, .{ .world = w, .stream = x.*.object });
        x.*.controller = k.object;
        x.*.pull = .{ .object = try js.function.newNative(rt, Tee.wanted, "", 0, 0, &.{.{ .object = t.object }}) };
        x.*.cancel = .{ .object = try js.function.newNative(rt, Tee.unwanted, "", 1, @intCast(i), &.{.{ .object = t.object }}) };
    }
    for (out) |x| try x.fill();
    return out;
}

fn teeStream(rt: *Runtime, c: *const Call) Error!Value {
    const two = try tee(try bind.self(Stream, rt, c), false);
    return .{ .object = try rt.newArray(&.{ .{ .object = two[0].object }, .{ .object = two[1].object } }) };
}

// ---- for await ---------------------------------------------------------------------------------------------

fn iterate(rt: *Runtime, c: *const Call) Error!Value {
    const s = try bind.self(Stream, rt, c);
    const keep = try bind.flag(rt, c.arg(0), "preventCancel");
    const r = try hold(s);
    const o = try rt.newObject();
    try rt.heap.root(&o.cell);
    for ([_]struct { []const u8, js.NativeFn }{ .{ "next", promising(step) }, .{ "return", promising(leave) }, .{ "@@asyncIterator", js.function.returnThis } }) |m| {
        const f = try js.function.newNative(rt, m[1], if (m[0][0] == '@') "[Symbol.asyncIterator]" else m[0], 0, @intFromBool(keep), &.{.{ .object = r.object }});
        try rt.heap.root(&f.cell);
        try o.put(rt, try bind.keyOf(rt, m[0]), .{ .object = f }, .hidden);
    }
    return .{ .object = o };
}

fn step(rt: *Runtime, c: *const Call) Error!*Object {
    const r = bind.cast(Reader, c.native().slots[0]).?;
    if (r.stream == null) {
        const p = try js.promise.newPromise(rt);
        try rt.heap.root(&p.cell);
        try js.promise.resolvePromise(rt, p, try rt.iterResult(.undefined, true));
        return p;
    }
    return r.next();
}

fn leave(rt: *Runtime, c: *const Call) Error!*Object {
    const r = bind.cast(Reader, c.native().slots[0]).?;
    if (r.stream) |s| {
        if (c.native().magic == 0) _ = try bind.cast(Stream, .{ .object = s }).?.stop(c.arg(0));
        try release(r);
    }
    const p = try js.promise.newPromise(rt);
    try rt.heap.root(&p.cell);
    try js.promise.resolvePromise(rt, p, try rt.iterResult(c.arg(0), true));
    return p;
}

// ---- the controller ------------------------------------------------------------------------------------------

const Controller = struct {
    world: *World,
    object: *Object = undefined,
    stream: *Object,

    pub fn trace(k: *Controller, h: *js.Heap) void {
        h.visit(&k.stream.cell);
    }
};

const Control = enum { enqueue, close, @"error" };

fn control(rt: *Runtime, c: *const Call) Error!Value {
    const s = bind.cast(Stream, .{ .object = (try bind.self(Controller, rt, c)).stream }).?;
    const what: Control = @enumFromInt(c.native().magic);
    if (what == .@"error") {
        try s.fail(c.arg(0));
        return .undefined;
    }
    if (!s.accepts()) return rt.throwType("The stream is closed or has failed", .{});
    if (what == .enqueue) try s.put(c.arg(0)) else try s.end();
    return .undefined;
}

fn desiredSize(rt: *Runtime, c: *const Call) Error!Value {
    const s = bind.cast(Stream, .{ .object = (try bind.self(Controller, rt, c)).stream }).?;
    return switch (s.state) {
        .errored => .null,
        .closed => bind.number(0),
        .readable => bind.number(s.high - @as(f64, @floatFromInt(s.size()))),
    };
}

pub const interfaces = [_]bind.Interface{
    .{
        .id = .ReadableStream,
        .construct = construct,
        .attributes = &.{.{ .name = "locked", .get = locked }},
        .methods = &.{
            .{ .name = "tee", .f = teeStream },
            .{ .name = "getReader", .f = getReader },
            .{ .name = "cancel", .f = promising(cancelStream) },
            .{ .name = "values", .f = iterate },
            .{ .name = "@@asyncIterator", .f = iterate },
        },
    },
    .{
        .id = .ReadableStreamDefaultReader,
        .construct = constructReader,
        .len = 1,
        .attributes = &.{.{ .name = "closed", .get = promising(closed) }},
        .methods = &.{ .{ .name = "read", .f = promising(read) }, .{ .name = "cancel", .f = promising(cancelReader) }, .{ .name = "releaseLock", .f = releaseLock } },
    },
    .{
        .id = .ReadableStreamDefaultController,
        .attributes = &.{.{ .name = "desiredSize", .get = desiredSize }},
        .methods = &.{
            .{ .name = "enqueue", .f = control, .magic = @intFromEnum(Control.enqueue) },
            .{ .name = "close", .f = control, .magic = @intFromEnum(Control.close) },
            .{ .name = "error", .f = control, .len = 1, .magic = @intFromEnum(Control.@"error") },
        },
    },
};
