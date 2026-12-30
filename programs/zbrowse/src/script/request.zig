//! `fetch`, `Headers`, `Request` and `Response`, and the requests of a page that are under way.
//! What a page may ask for and see is decided on the host's side, in `network.zig`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const data_url = @import("../data_url.zig");
const abort = @import("abort.zig");
const address = @import("address.zig");
const bind = @import("bind.zig");
const blob = @import("blob.zig");
const console = @import("console.zig");
const exception = @import("exception.zig");
const forms = @import("forms.zig");
const host = @import("host.zig");
const mime = @import("mime.zig");
const network = @import("network.zig");
const pairs = @import("pairs.zig");
const policy = @import("policy.zig");
const reflect = @import("reflect.zig");
const stream = @import("stream.zig");
const js = bind.js;
const World = @import("world.zig").World;
const Value = js.Value;
const Object = js.Object;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;
const eql = std.ascii.eqlIgnoreCase;

// ---- under way --------------------------------------------------------------------------------------------

pub const Done = *const fn (w: *World, a: Value, answer: *const host.Answer) Error!void;

const Waiting = struct { id: u32, a: Value, done: Done, signal: ?*Object, sent: bool };

pub const Net = struct {
    list: std.ArrayList(Waiting) = .empty,
    /// Those not sent yet, since the page has as many under way as it may.
    line: std.ArrayList(Held) = .empty,
    under_way: u32 = 0,
    last: u32 = 0,

    const Held = struct { arena: std.heap.ArenaAllocator, request: host.Request };

    pub fn trace(n: *Net, h: *js.Heap) void {
        for (n.list.items) |x| {
            h.visitValue(x.a);
            if (x.signal) |s| h.visit(&s.cell);
        }
    }

    pub fn deinit(n: *Net, w: *World) void {
        for (n.line.items) |x| x.arena.deinit();
        n.line.deinit(w.a);
        n.list.deinit(w.a);
    }

    fn at(n: *const Net, id: u32) ?usize {
        for (n.list.items, 0..) |x, i| if (x.id == id) return i;
        return null;
    }
};

/// Send `r`; `done` gets the answer with `a`. Gives the request's number.
pub fn ask(w: *World, r_in: host.Request, a: Value, signal: ?*Object, done: Done) Error!u32 {
    const n = &w.net;
    if (n.list.items.len >= policy.limits.requests_waiting) return w.rt.throwType("The page has too many requests waiting", .{});
    n.last +%= 1;
    var r = r_in;
    r.id = n.last;
    const now = n.under_way < policy.limits.requests_at_once;
    try n.list.append(w.a, .{ .id = r.id, .a = a, .done = done, .signal = signal, .sent = now });
    if (now) {
        n.under_way += 1;
        try w.host.post(w.host.ctx, .{ .ask = r });
        return r.id;
    }
    var arena: std.heap.ArenaAllocator = .init(w.a);
    errdefer arena.deinit();
    const own = try r.copy(arena.allocator());
    try n.line.append(w.a, .{ .arena = arena, .request = own });
    return r.id;
}

fn sendNext(w: *World) Error!void {
    const n = &w.net;
    if (n.line.items.len == 0 or n.under_way >= policy.limits.requests_at_once) return;
    const x = n.line.orderedRemove(0);
    defer x.arena.deinit();
    n.list.items[n.at(x.request.id).?].sent = true;
    n.under_way += 1;
    try w.host.post(w.host.ctx, .{ .ask = x.request });
}

/// The host has the answer to request `id`. One nobody waits for any more is let go.
pub fn answered(w: *World, id: u32, answer: *const host.Answer) Error!void {
    const n = &w.net;
    const i = n.at(id) orelse return;
    const x = n.list.orderedRemove(i);
    std.debug.assert(x.sent);
    n.under_way -= 1;
    try w.rt.rootValue(x.a);
    try sendNext(w);
    try x.done(w, x.a, answer);
}

/// Forget request `id`.
pub fn drop(w: *World, id: u32) Error!void {
    const n = &w.net;
    const i = n.at(id) orelse return;
    const x = n.list.orderedRemove(i);
    if (x.sent) {
        n.under_way -= 1;
        try w.host.post(w.host.ctx, .{ .cancel = id });
        return sendNext(w);
    }
    for (n.line.items, 0..) |l, k| if (l.request.id == id) {
        l.arena.deinit();
        _ = n.line.orderedRemove(k);
        return;
    };
}

/// The owner of a request under way that `done` will hear about.
pub fn waitingFor(w: *const World, done: Done) ?Value {
    for (w.net.list.items) |x| if (x.done == done) return x.a;
    return null;
}

/// `window.stop`: the page's own fetches end as if aborted.
pub fn stopAll(w: *World) Error!void {
    while (waitingFor(w, fetched)) |a| {
        try w.rt.rootValue(a);
        const r = bind.cast(Request, a).?;
        for (w.net.list.items) |x| if (x.done == fetched and x.a.object == a.object) {
            try drop(w, x.id);
            break;
        };
        try js.promise.rejectPromise(w.rt, r.promise.?, try exception.create(w, .AbortError, "The page stopped loading"));
    }
}

fn onAbort(w: *World, s: *abort.Signal) Error!void {
    while (true) {
        const x = for (w.net.list.items) |x| {
            if (x.signal == s.base.object) break x;
        } else return;
        try w.rt.rootValue(x.a);
        try drop(w, x.id);
        try js.promise.rejectPromise(w.rt, bind.cast(Request, x.a).?.promise.?, s.reason);
    }
}

// ---- Headers ----------------------------------------------------------------------------------------------------

pub const Headers = struct {
    world: *World,
    object: *Object = undefined,
    arena: std.heap.ArenaAllocator,
    list: std.ArrayList(host.Header) = .empty,
    guard: enum { none, request, no_cors, response, immutable } = .none,

    pub fn deinit(h: *Headers) void {
        h.arena.deinit();
    }

    /// In order of the names, equal ones as one. `Set-Cookie` stays apart.
    pub fn pair(h: *Headers, i: usize) Error!?[2]Value {
        const rt = h.world.rt;
        var arena: std.heap.ArenaAllocator = .init(h.world.a);
        defer arena.deinit();
        const a = arena.allocator();
        try rt.tick(h.list.items.len);
        const all = try a.alloc(host.Header, h.list.items.len);
        for (all, h.list.items) |*to, x| to.* = .{ .name = try std.ascii.allocLowerString(a, x.name), .value = x.value };
        std.mem.sort(host.Header, all, {}, struct {
            fn less(_: void, x: host.Header, y: host.Header) bool {
                return std.mem.lessThan(u8, x.name, y.name);
            }
        }.less);
        var k: usize = 0;
        for (all, 0..) |x, j| {
            const first = j == 0 or !std.mem.eql(u8, all[j - 1].name, x.name) or std.mem.eql(u8, x.name, "set-cookie");
            if (!first) continue;
            if (k == i) {
                const name = try bind.string(rt, x.name);
                try rt.rootValue(name);
                const v = if (std.mem.eql(u8, x.name, "set-cookie")) x.value else (try h.get(a, x.name)).?;
                return .{ name, .{ .string = try js.string.fromLatin1(rt, v) } };
            }
            k += 1;
        }
        return null;
    }

    pub fn get(h: *const Headers, a: Allocator, name: []const u8) error{OutOfMemory}!?[]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var found = false;
        for (h.list.items) |x| if (eql(x.name, name)) {
            if (found) try out.appendSlice(a, ", ");
            found = true;
            try out.appendSlice(a, x.value);
        };
        return if (found) try out.toOwnedSlice(a) else null;
    }

    pub fn has(h: *const Headers, name: []const u8) bool {
        for (h.list.items) |x| if (eql(x.name, name)) return true;
        return false;
    }

    /// Without the checks a script's headers go through.
    pub fn put(h: *Headers, name: []const u8, value: []const u8) error{OutOfMemory}!void {
        const a = h.arena.allocator();
        try h.list.append(a, .{ .name = try a.dupe(u8, name), .value = try a.dupe(u8, value) });
    }

    fn remove(h: *Headers, name: []const u8) void {
        var n: usize = 0;
        for (h.list.items) |x| if (!eql(x.name, name)) {
            h.list.items[n] = x;
            n += 1;
        };
        h.list.shrinkRetainingCapacity(n);
    }

    /// Null: left out without a word, as the standard has it.
    fn checked(h: *Headers, name: []const u8, value: ?[]const u8, adds: bool) Error!bool {
        const rt = h.world.rt;
        if (!network.isToken(name)) return rt.throwType("Invalid header name", .{});
        if (value) |v| if (!network.isValue(v)) return rt.throwType("Invalid header value", .{});
        return switch (h.guard) {
            .immutable => rt.throwType("Headers are immutable", .{}),
            .request => !network.isForbidden(name, value orelse ""),
            .no_cors => blk: {
                const known = for ([_][]const u8{ "accept", "accept-language", "content-language", "content-type" }) |n| {
                    if (eql(name, n)) break true;
                } else false;
                const v = value orelse break :blk known;
                const was = if (adds) try h.get(h.world.a, name) else null;
                defer if (was) |x| h.world.a.free(x);
                const all = if (was) |x| try std.mem.concat(h.world.a, u8, &.{ x, ", ", v }) else null;
                defer if (all) |x| h.world.a.free(x);
                break :blk known and network.isSafe(.{ .name = name, .value = all orelse v });
            },
            .response => !eql(name, "set-cookie") and !eql(name, "set-cookie2"),
            .none => true,
        };
    }

    fn fill(h: *Headers, v: Value) Error!void {
        const w = h.world;
        if (v == .undefined) return;
        // One that a script gave an iterator of its own is read through that.
        if (bind.cast(Headers, v)) |from| if (try v.object.getOwn(w.rt, w.rt.sym(.iterator)) == null) {
            for (from.list.items) |x| if (try h.checked(x.name, x.value, true)) try h.put(x.name, x.value);
            return;
        };
        var arena: std.heap.ArenaAllocator = .init(w.a);
        defer arena.deinit();
        const a = arena.allocator();
        var list: std.ArrayList(pairs.Pair) = .empty;
        try pairs.read(w, a, v, true, &list);
        for (list.items) |x| {
            const value = try narrow(w, a, x.value);
            if (try h.checked(x.name, value, true)) try h.put(x.name, value);
        }
    }
};

/// A header's value: one byte for each character, without white space around.
pub fn narrow(w: *World, a: Allocator, s: []const u8) Error![]const u8 {
    if (bind.isAscii(s)) return std.mem.trim(u8, s, " \t\r\n");
    var out: std.ArrayList(u8) = .empty;
    var it = std.unicode.Utf8View.initUnchecked(s).iterator();
    while (it.nextCodepoint()) |c| try out.append(a, std.math.cast(u8, c) orelse return w.rt.throwType("Header value has a character outside of ISO-8859-1", .{}));
    return std.mem.trim(u8, out.items, " \t\r\n");
}

fn newHeaders(w: *World) Error!*Headers {
    const h = try bind.makeAs(Headers, w, .Headers, .{ .world = w, .arena = .init(w.a) });
    try w.rt.heap.root(&h.object.cell);
    return h;
}

fn constructHeaders(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const proto = try bind.protoFor(w, c, .Headers);
    const h = try bind.make(Headers, w, proto, .{ .world = w, .arena = .init(w.a) });
    try rt.heap.root(&h.object.cell);
    try h.fill(c.arg(0));
    return .{ .object = h.object };
}

const HeadersAct = enum { append, set, delete, get, has, getSetCookie };

fn headersAct(rt: *Runtime, c: *const Call) Error!Value {
    const h = try bind.self(Headers, rt, c);
    const w = h.world;
    const what: HeadersAct = @enumFromInt(c.native().magic);
    if (what == .getSetCookie) {
        var list: std.ArrayList(Value) = .empty;
        defer list.deinit(w.a);
        for (h.list.items) |x| if (eql(x.name, "set-cookie")) {
            const v: Value = .{ .string = try js.string.fromLatin1(rt, x.value) };
            try rt.rootValue(v);
            try list.append(w.a, v);
        };
        return .{ .object = try rt.newArray(list.items) };
    }
    const writes = what == .append or what == .set;
    try bind.need(rt, c, if (writes) 2 else 1);
    const name = try bind.text(rt, c.args[0]);
    defer name.deinit();
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    const a = arena.allocator();
    switch (what) {
        .append, .set => {
            const t = try bind.text(rt, c.args[1]);
            defer t.deinit();
            const v = try narrow(w, a, t.s);
            if (!try h.checked(name.s, v, what == .append)) return .undefined;
            if (what == .set) h.remove(name.s);
            try h.put(name.s, v);
        },
        .delete => if (try h.checked(name.s, null, false)) h.remove(name.s),
        .get, .has => {
            if (!network.isToken(name.s)) return rt.throwType("Invalid header name", .{});
            if (what == .has) return bind.boolean(h.has(name.s));
            const v = try h.get(a, name.s) orelse return .null;
            return .{ .string = try js.string.fromLatin1(rt, v) };
        },
        .getSetCookie => unreachable,
    }
    return .undefined;
}

// ---- bodies ---------------------------------------------------------------------------------------------------------

const Body = struct {
    bytes: []const u8 = "",
    there: bool = false,
    stream: ?*Object = null,
    /// The stream was made from `bytes`, for a script that asked for one.
    ours: bool = false,
    used: bool = false,
    /// Of the fetch it came from.
    signal: ?*Object = null,

    fn aborted(b: *const Body) ?*abort.Signal {
        const s = bind.cast(abort.Signal, .{ .object = b.signal orelse return null }).?;
        return if (s.aborted) s else null;
    }

    fn of(b: *const Body) ?*stream.Stream {
        return if (b.stream) |s| bind.cast(stream.Stream, .{ .object = s }).? else null;
    }

    fn isUsed(b: *const Body) bool {
        return b.used or if (b.of()) |s| s.disturbed else false;
    }

    fn isLocked(b: *const Body) bool {
        return if (b.of()) |s| s.reader != null else false;
    }
};

/// Take in what a script gave as a body. Its bytes are from `a`. Gives the content type.
fn extract(w: *World, a: Allocator, v: Value, b: *Body) Error!?[]const u8 {
    const rt = w.rt;
    b.there = true;
    if (bind.cast(stream.Stream, v)) |s| {
        if (s.reader != null or s.disturbed) return rt.throwType("The stream is locked or has been read", .{});
        b.stream = s.object;
        return null;
    }
    if (blob.bytesOf(v)) |x| {
        try rt.tick(x.len / 64);
        b.bytes = try a.dupe(u8, x);
        return null;
    }
    if (bind.cast(blob.Blob, v)) |x| {
        try rt.tick(x.bytes.len / 64);
        b.bytes = try a.dupe(u8, x.bytes);
        return if (x.kind.len > 0) try a.dupe(u8, x.kind) else null;
    }
    if (bind.cast(blob.FormData, v)) |x| {
        var out: std.ArrayList(u8) = .empty;
        const boundary = try blob.multipart(w, a, x, &out);
        b.bytes = out.items;
        return try std.fmt.allocPrint(a, "multipart/form-data; boundary={s}", .{boundary});
    }
    const t = try bind.text(rt, v);
    defer t.deinit();
    b.bytes = try a.dupe(u8, t.s);
    return if (bind.cast(address.Params, v) != null) "application/x-www-form-urlencoded;charset=UTF-8" else "text/plain;charset=UTF-8";
}

pub const Sent = struct { bytes: []const u8, kind: ?[]const u8 };

/// For senders without a `Body`. A stream is refused.
pub fn bytesFor(w: *World, a: Allocator, v: Value) Error!Sent {
    if (bind.cast(stream.Stream, v) != null) return w.rt.throwType("Sending a stream is not supported", .{});
    var b: Body = .{};
    const kind = try extract(w, a, v, &b);
    return .{ .bytes = b.bytes, .kind = kind };
}

const Take = enum { text, json, arrayBuffer, bytes, blob, formData };

fn bodyOf(rt: *Runtime, c: *const Call) Error!struct { *Body, *Object } {
    if (bind.cast(Response, c.this)) |r| return .{ &r.body, r.headers };
    if (bind.cast(Request, c.this)) |r| return .{ &r.body, r.headers };
    return rt.throwType("Illegal invocation", .{});
}

fn take(rt: *Runtime, c: *const Call) Error!*Object {
    const w = bind.ofRuntime(rt);
    const b, const h = try bodyOf(rt, c);
    if (b.isUsed()) return rt.throwType("body stream already read", .{});
    if (b.isLocked()) return rt.throwType("body stream is locked", .{});
    const what: Take = @enumFromInt(c.native().magic);
    const kind = try bind.cast(Headers, .{ .object = h }).?.get(w.a, "content-type") orelse "";
    defer w.a.free(kind);
    const p = try js.promise.newPromise(rt);
    try rt.heap.root(&p.cell);
    if (b.there) if (b.aborted()) |s| {
        try js.promise.rejectPromise(rt, p, s.reason);
        return p;
    };
    b.used = b.there;
    if (b.stream != null and !b.ours) {
        const r = try stream.hold(b.of().?);
        r.ours = true;
        const k = try bind.make(Collector, w, rt.realm.get(.object_prototype), .{ .world = w, .reader = r.object, .promise = p, .what = what, .arena = .init(w.a) });
        try rt.heap.root(&k.object.cell);
        k.kind = try k.arena.allocator().dupe(u8, kind);
        try k.next();
        return p;
    }
    // Who took the bytes keeps hold of the stream.
    if (b.of()) |s| {
        s.disturbed = true;
        _ = try stream.hold(s);
    }
    const v = try converted(w, what, b.bytes, kind);
    try js.promise.resolvePromise(rt, p, v);
    return p;
}

fn converted(w: *World, what: Take, bytes: []const u8, kind: []const u8) Error!Value {
    const rt = w.rt;
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    const a = arena.allocator();
    const v: Value = switch (what) {
        .text => try blob.textOf(w, bytes),
        .json => try rt.call(.{ .object = w.json_parse.? }, .undefined, &.{try blob.textOf(w, bytes)}),
        .arrayBuffer => try blob.newBuffer(w, bytes),
        .bytes => try blob.newBytes(w, bytes),
        .blob => blk: {
            const b = try blob.create(w, null, bytes, "", null);
            if (try mime.extract(a, kind)) |t| b.kind = try t.write(b.arena.allocator());
            break :blk .{ .object = b.object };
        },
        .formData => blk: {
            const t = try mime.extract(a, kind);
            if (mime.isEssence(t, "multipart/form-data")) {
                const f = try blob.readMultipart(w, bytes, t.?.get("boundary") orelse "") orelse return rt.throwType("The body is not valid multipart/form-data", .{});
                break :blk .{ .object = f.object };
            }
            if (!mime.isEssence(t, "application/x-www-form-urlencoded")) return rt.throwType("The body is not form data", .{});
            const f = try blob.createForm(w);
            const p = try bind.makeAs(address.Params, w, .URLSearchParams, .{ .world = w, .arena = .init(w.a) });
            try rt.heap.root(&p.object.cell);
            try p.fill(bytes);
            for (p.list.items) |x| try f.add(x.name, x.value);
            break :blk .{ .object = f.object };
        },
    };
    try rt.rootValue(v);
    return v;
}

/// Reads a stream a script made to its end.
const Collector = struct {
    world: *World,
    object: *Object = undefined,
    arena: std.heap.ArenaAllocator,
    out: std.ArrayList(u8) = .empty,
    kind: []const u8 = "",
    reader: *Object,
    promise: *Object,
    what: Take,

    pub fn trace(k: *Collector, h: *js.Heap) void {
        h.visit(&k.reader.cell);
        h.visit(&k.promise.cell);
    }

    pub fn deinit(k: *Collector) void {
        k.arena.deinit();
    }

    fn next(k: *Collector) Error!void {
        const rt = k.world.rt;
        const p = try bind.cast(stream.Reader, .{ .object = k.reader }).?.next();
        const ok = try js.function.newNative(rt, collected, "", 1, 0, &.{.{ .object = k.object }});
        try rt.heap.root(&ok.cell);
        const err = try js.function.newNative(rt, collected, "", 1, 1, &.{.{ .object = k.object }});
        try rt.heap.root(&err.cell);
        try js.promise.thenNative(rt, p, .{ .object = ok }, .{ .object = err });
    }
};

fn collected(rt: *Runtime, c: *const Call) Error!Value {
    const k = bind.cast(Collector, c.native().slots[0]).?;
    collect(k, c) catch |e| {
        if (e != error.Throw) return e;
        const v = try rt.catchValue();
        try rt.rootValue(v);
        try js.promise.rejectPromise(rt, k.promise, v);
    };
    return .undefined;
}

fn collect(k: *Collector, c: *const Call) Error!void {
    const rt = k.world.rt;
    if (c.native().magic == 1) return rt.throwValue(c.arg(0));
    if (rt.toBoolean(try bind.member(rt, c.arg(0), "done"))) {
        return js.promise.resolvePromise(rt, k.promise, try converted(k.world, k.what, k.out.items, k.kind));
    }
    const v = try bind.member(rt, c.arg(0), "value");
    if (v != .object or v.object.data != .typed_array or v.object.data.typed_array.kind != .u8) return rt.throwType("Received a chunk that is not a Uint8Array", .{});
    const b = blob.bytesOf(v).?;
    try rt.tick(b.len / 64 + 1);
    try k.out.appendSlice(k.arena.allocator(), b);
    try k.next();
}

fn bodyStream(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const b, _ = try bodyOf(rt, c);
    if (!b.there) return .null;
    if (b.stream == null) {
        const s = try stream.create(w);
        b.stream = s.object;
        b.ours = true;
        s.signal = b.signal;
        if (b.used) s.disturbed = true;
        if (b.bytes.len > 0 and !b.used) try s.put(try blob.newBytes(w, b.bytes));
        try s.end();
        if (b.used) _ = try stream.hold(s);
    }
    return .{ .object = b.stream.? };
}

fn bodyUsed(rt: *Runtime, c: *const Call) Error!Value {
    const b, _ = try bodyOf(rt, c);
    return bind.boolean(b.isUsed());
}

/// The body for a copy of its owner.
fn doubled(w: *World, a: Allocator, b: *Body) Error!Body {
    if (b.isUsed() or b.isLocked()) return w.rt.throwType("The body has been read already", .{});
    if (b.stream != null and !b.ours) {
        const two = try stream.tee(b.of().?, true);
        b.stream = two[0].object;
        return .{ .there = true, .stream = two[1].object };
    }
    try w.rt.tick(b.bytes.len / 64);
    return .{ .there = b.there, .bytes = try a.dupe(u8, b.bytes), .signal = b.signal };
}

fn taker(comptime what: Take) bind.Method {
    return .{ .name = @tagName(what), .f = stream.promising(take), .magic = @intFromEnum(what) };
}

const body_methods = [_]bind.Method{ taker(.text), taker(.json), taker(.arrayBuffer), taker(.bytes), taker(.blob), taker(.formData) };
const body_attributes = [_]bind.Attribute{ .{ .name = "body", .get = bodyStream }, .{ .name = "bodyUsed", .get = bodyUsed } };

// ---- Request -------------------------------------------------------------------------------------------------------

const Request = struct {
    world: *World,
    object: *Object = undefined,
    arena: std.heap.ArenaAllocator,
    method: []const u8 = "GET",
    url: []const u8 = "",
    headers: *Object,
    body: Body = .{},
    /// The one it was given.
    signal: ?*Object = null,
    /// What scripts see as its own, made when one looks.
    shown: ?*Object = null,
    /// Of `fetch`.
    promise: ?*Object = null,
    options: std.EnumArray(Option, []const u8) = .init(.{ .mode = "cors", .credentials = "same-origin", .cache = "default", .redirect = "follow", .referrer = "about:client", .referrerPolicy = "", .integrity = "", .priority = "auto" }),
    keepalive: bool = false,
    /// What a `blob:` address stood for when the request was made.
    blob: ?*Object = null,

    pub fn trace(r: *Request, h: *js.Heap) void {
        h.visit(&r.headers.cell);
        for ([_]?*Object{ r.signal, r.shown, r.promise, r.body.stream, r.body.signal, r.blob }) |o| if (o) |x| h.visit(&x.cell);
    }

    pub fn deinit(r: *Request) void {
        r.arena.deinit();
    }
};

const Option = enum { mode, credentials, cache, redirect, referrer, referrerPolicy, integrity, priority };

fn choices(o: Option) ?[]const []const u8 {
    return switch (o) {
        .mode => &.{ "cors", "no-cors", "same-origin" },
        .credentials => &.{ "omit", "same-origin", "include" },
        .cache => &.{ "default", "no-store", "reload", "no-cache", "force-cache", "only-if-cached" },
        .redirect => &.{ "follow", "error", "manual" },
        .referrerPolicy => &.{ "", "no-referrer", "no-referrer-when-downgrade", "same-origin", "origin", "strict-origin", "origin-when-cross-origin", "strict-origin-when-cross-origin", "unsafe-url" },
        .priority => &.{ "high", "low", "auto" },
        .referrer, .integrity => null,
    };
}

/// `new Request(input, init)`. Rooted.
fn newRequest(w: *World, proto: *Object, input: Value, init: Value) Error!*Request {
    const rt = w.rt;
    const h = try newHeaders(w);
    h.guard = .request;
    const r = try bind.make(Request, w, proto, .{ .world = w, .arena = .init(w.a), .headers = h.object });
    try rt.heap.root(&r.object.cell);
    const a = r.arena.allocator();
    const from = bind.cast(Request, input);
    if (from) |x| {
        r.url = try a.dupe(u8, x.url);
        r.method = try a.dupe(u8, x.method);
        for (std.enums.values(Option)) |o| r.options.set(o, try a.dupe(u8, x.options.get(o)));
        r.keepalive = x.keepalive;
        r.signal = x.signal;
        r.blob = x.blob;
    } else {
        const t = try bind.text(rt, input);
        defer t.deinit();
        const u = try reflect.resolve(w, a, try a.dupe(u8, t.s)) orelse return rt.throwType("Failed to parse URL from {s}", .{t.s});
        if (u.username.len > 0 or u.password.len > 0) return rt.throwType("Request cannot be constructed from a URL that includes credentials", .{});
        r.url = try u.toString(a);
        r.blob = blob.objectOf(w, r.url);
    }
    if (init != .undefined and init != .null and init != .object) return rt.throwType("The provided value is not of type 'RequestInit'", .{});
    if (!(try bind.member(rt, init, "window")).isNullish()) return rt.throwType("The member window can only be null", .{});
    const duplex = try bind.member(rt, init, "duplex");
    if (duplex != .undefined) {
        const t = try bind.text(rt, duplex);
        defer t.deinit();
        if (!std.mem.eql(u8, t.s, "half")) return rt.throwType("'{s}' is not a value of 'duplex'", .{t.s});
    }
    const m = try bind.member(rt, init, "method");
    if (m != .undefined) {
        const t = try bind.text(rt, m);
        defer t.deinit();
        r.method = try a.dupe(u8, network.normalized(t.s) orelse return rt.throwType("'{s}' is not a method that can be used", .{t.s}));
    }
    for (std.enums.values(Option)) |o| {
        const v = try bind.member(rt, init, @tagName(o));
        if (v == .undefined) continue;
        const t = try bind.text(rt, v);
        defer t.deinit();
        if (choices(o)) |list| {
            const ok = for (list) |x| {
                if (std.mem.eql(u8, x, t.s)) break true;
            } else false;
            if (!ok) return rt.throwType("'{s}' is not a value of '{t}'", .{ t.s, o });
        }
        r.options.set(o, try a.dupe(u8, if (o == .referrer) try referrer(w, a, t.s) else t.s));
    }
    if (std.mem.eql(u8, r.options.get(.mode), "no-cors")) {
        if (!network.isSimple(r.method)) return rt.throwType("'{s}' cannot be used with the mode 'no-cors'", .{r.method});
        h.guard = .no_cors;
    }
    if (std.mem.eql(u8, r.options.get(.cache), "only-if-cached") and !std.mem.eql(u8, r.options.get(.mode), "same-origin")) return rt.throwType("'only-if-cached' needs the mode 'same-origin'", .{});
    if (try bind.flag(rt, init, "keepalive")) r.keepalive = true;
    const s = try bind.member(rt, init, "signal");
    if (s == .null) r.signal = null else if (s != .undefined) {
        r.signal = (bind.cast(abort.Signal, s) orelse return rt.throwType("member signal is not of type 'AbortSignal'", .{})).base.object;
    }
    const given = try bind.member(rt, init, "headers");
    if (given != .undefined) try h.fill(given) else if (from) |x| for (bind.cast(Headers, .{ .object = x.headers }).?.list.items) |y| {
        if (h.guard != .no_cors or try h.checked(y.name, y.value, true)) try h.put(y.name, y.value);
    };
    const reads = std.mem.eql(u8, r.method, "GET") or std.mem.eql(u8, r.method, "HEAD");
    const v = try bind.member(rt, init, "body");
    if (!v.isNullish()) {
        if (reads) return rt.throwType("Request with GET/HEAD method cannot have body", .{});
        if (bind.cast(stream.Stream, v) != null) {
            if (duplex == .undefined) return rt.throwType("A body that is a stream needs duplex: 'half'", .{});
            if (r.keepalive) return rt.throwType("A body that is a stream cannot be kept alive", .{});
        }
        if (try extract(w, a, v, &r.body)) |kind| if (!h.has("content-type") and try h.checked("Content-Type", kind, true)) try h.put("Content-Type", kind);
    } else if (from) |x| if (x.body.there) {
        if (reads) return rt.throwType("Request with GET/HEAD method cannot have body", .{});
        r.body = try doubled(w, a, &x.body);
        x.body.used = true;
    };
    return r;
}

/// Fetch §5.4: a referrer from elsewhere counts as none given.
fn referrer(w: *World, a: Allocator, s: []const u8) Error![]const u8 {
    if (s.len == 0) return "";
    const u = try reflect.resolve(w, a, s) orelse return w.rt.throwType("Failed to parse the referrer's URL", .{});
    return if (u.sameOrigin(w.page_url)) u.toString(a) else "about:client";
}

fn constructRequest(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const proto = try bind.protoFor(w, c, .Request);
    try rt.heap.root(&proto.cell);
    try bind.need(rt, c, 1);
    return .{ .object = (try newRequest(w, proto, c.args[0], c.arg(1))).object };
}

const RequestGet = enum { method, url, headers, signal, keepalive, destination, duplex, isReloadNavigation, isHistoryNavigation };

fn requestGet(rt: *Runtime, c: *const Call) Error!Value {
    const r = try bind.self(Request, rt, c);
    return switch (@as(RequestGet, @enumFromInt(c.native().magic))) {
        .method => bind.name_(rt, r.method),
        .url => bind.string(rt, r.url),
        .headers => .{ .object = r.headers },
        .signal => blk: {
            if (r.shown == null) r.shown = (if (r.signal) |s| try abort.following(r.world, &.{.{ .object = s }}) else try abort.create(r.world)).base.object;
            break :blk .{ .object = r.shown.? };
        },
        .keepalive => bind.boolean(r.keepalive),
        .destination => bind.name_(rt, ""),
        .duplex => bind.name_(rt, "half"),
        .isReloadNavigation, .isHistoryNavigation => .{ .bool = false },
    };
}

fn optionOf(rt: *Runtime, c: *const Call) Error!Value {
    const r = try bind.self(Request, rt, c);
    return bind.string(rt, r.options.get(@enumFromInt(c.native().magic)));
}

fn cloneRequest(rt: *Runtime, c: *const Call) Error!Value {
    const r = try bind.self(Request, rt, c);
    const w = r.world;
    var body = try doubled(w, r.arena.allocator(), &r.body);
    const n = try newRequest(w, w.protos.get(.Request).?, c.this, .undefined);
    std.mem.swap(Body, &body, &r.body);
    return .{ .object = n.object };
}

// ---- fetch ------------------------------------------------------------------------------------------------------------

fn fetch(rt: *Runtime, c: *const Call) Error!*Object {
    const w = bind.ofRuntime(rt);
    try bind.need(rt, c, 1);
    const r = try newRequest(w, w.protos.get(.Request).?, c.args[0], c.arg(1));
    if (r.signal) |s| {
        const x = bind.cast(abort.Signal, .{ .object = s }).?;
        if (x.aborted) return rt.throwValue(x.reason);
    }
    const p = try js.promise.newPromise(rt);
    try rt.heap.root(&p.cell);
    r.promise = p;
    r.body.used = r.body.there;
    // As a stream it would need HTTP/2; other browsers refuse it over HTTP/1.1 too.
    if (r.body.stream != null) {
        try told(w, "Request failed", r.url, "A stream can only be sent over HTTP/2");
        return rt.throwType("Failed to fetch", .{});
    }
    if (data_url.is(r.url)) {
        const bytes = try data_url.read(w.a, r.url) orelse return rt.throwType("Failed to fetch", .{});
        defer w.a.free(bytes);
        const kind = try kindOfData(w.a, r.url);
        defer w.a.free(kind);
        const answer: host.Answer = .{ .status = 200, .status_text = "OK", .url = r.url, .headers = &.{.{ .name = "content-type", .value = kind }}, .body = bytes };
        try js.promise.resolvePromise(rt, p, .{ .object = (try fromAnswer(w, &answer, r.method)).object });
        return p;
    }
    if (blob.isObjectUrl(r.url)) {
        const b = if (r.blob) |o| bind.cast(blob.Blob, .{ .object = o }) else null;
        if (b == null or !std.mem.eql(u8, r.method, "GET")) {
            if (rt.throwType("Failed to fetch", .{}) != error.Throw) return error.OutOfMemory;
            try js.promise.rejectPromise(rt, p, try rt.catchValue());
            return p;
        }
        var made: FromBlob = .{};
        const answer = made.answer(b.?, r.url);
        try js.promise.resolvePromise(rt, p, .{ .object = (try fromAnswer(w, &answer, r.method)).object });
        return p;
    }
    const mode = r.options.get(.mode);
    _ = try ask(w, .{
        .id = 0,
        .kind = .fetch,
        .url = r.url,
        .method = r.method,
        .headers = bind.cast(Headers, .{ .object = r.headers }).?.list.items,
        .body = if (r.body.there) r.body.bytes else null,
        .mode = if (std.mem.eql(u8, mode, "no-cors")) .no_cors else if (std.mem.eql(u8, mode, "same-origin")) .same_origin else .cors,
        .redirect = std.meta.stringToEnum(@FieldType(host.Request, "redirect"), r.options.get(.redirect)).?,
        .credentials = if (std.mem.eql(u8, r.options.get(.credentials), "include")) .include else if (std.mem.eql(u8, r.options.get(.credentials), "omit")) .omit else .same_origin,
    }, .{ .object = r.object }, r.signal, fetched);
    return p;
}

/// Fetch §4.3, "blob".
pub const FromBlob = struct {
    buf: [24]u8 = undefined,
    headers: [2]host.Header = undefined,

    /// Good for as long as this and the blob are.
    pub fn answer(x: *FromBlob, b: *const blob.Blob, url: []const u8) host.Answer {
        x.headers = .{
            .{ .name = "content-length", .value = std.fmt.bufPrint(&x.buf, "{d}", .{b.bytes.len}) catch "" },
            .{ .name = "content-type", .value = b.kind },
        };
        return .{ .status = 200, .status_text = "OK", .url = url, .headers = &x.headers, .body = b.bytes };
    }
};

/// The media type a `data:` address names. The caller's.
pub fn kindOfData(gpa: Allocator, u: []const u8) error{OutOfMemory}![]const u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const comma = std.mem.indexOfScalar(u8, u, ',') orelse u.len;
    var s = std.mem.trim(u8, u["data:".len..@max(comma, "data:".len)], " ");
    if (std.ascii.endsWithIgnoreCase(s, "base64")) {
        const before = std.mem.trimEnd(u8, s[0 .. s.len - "base64".len], " ");
        if (std.mem.endsWith(u8, before, ";")) s = before[0 .. before.len - 1];
    }
    if (std.mem.startsWith(u8, s, ";")) s = try std.mem.concat(a, u8, &.{ "text/plain", s });
    const t = try mime.parse(a, s) orelse return gpa.dupe(u8, "text/plain;charset=US-ASCII");
    return gpa.dupe(u8, try t.write(a));
}

fn fetched(w: *World, a: Value, answer: *const host.Answer) Error!void {
    const rt = w.rt;
    const r = bind.cast(Request, a).?;
    const why = if (answer.failure.len > 0) answer.failure else if (!matches(r.options.get(.integrity), answer.body)) "The answer is not the one its integrity value names" else "";
    if (why.len > 0) {
        try told(w, "Request failed", r.url, why);
        if (rt.throwType("Failed to fetch", .{}) != error.Throw) return error.OutOfMemory;
        const v = try rt.catchValue();
        try rt.rootValue(v);
        return js.promise.rejectPromise(rt, r.promise.?, v);
    }
    const x = try fromAnswer(w, answer, r.method);
    x.body.signal = r.signal;
    try js.promise.resolvePromise(rt, r.promise.?, .{ .object = x.object });
}

/// The reason is for people: a script is told only that it failed.
pub fn told(w: *World, what: []const u8, url: []const u8, why: []const u8) Error!void {
    const s = try std.fmt.allocPrint(w.a, "{s}: {s}: {s}", .{ what, why, url });
    defer w.a.free(s);
    try console.line(w, .@"error", s, 0);
}

/// Subresource Integrity §3.3: the strongest algorithm named decides.
pub fn matches(want: []const u8, bytes: []const u8) bool {
    var best: usize = 0;
    var ok = true;
    var it = std.mem.tokenizeAny(u8, want, " \t\n\x0c\r");
    while (it.next()) |x| {
        inline for (.{ .{ "sha256-", std.crypto.hash.sha2.Sha256 }, .{ "sha384-", std.crypto.hash.sha2.Sha384 }, .{ "sha512-", std.crypto.hash.sha2.Sha512 } }) |h| {
            if (std.mem.startsWith(u8, x, h[0])) {
                const n = h[1].digest_length;
                if (n > best) {
                    best = n;
                    ok = false;
                }
                if (n == best and !ok) {
                    var digest: [n]u8 = undefined;
                    h[1].hash(bytes, &digest, .{});
                    var text: [std.base64.standard.Encoder.calcSize(n)]u8 = undefined;
                    const given = std.mem.trimEnd(u8, x[h[0].len .. std.mem.indexOfScalar(u8, x, '?') orelse x.len], "=");
                    // Both alphabets of base64, with padding or without.
                    const own = std.mem.trimEnd(u8, std.base64.standard.Encoder.encode(&text, &digest), "=");
                    ok = given.len == own.len and for (given, own) |g, o| {
                        if ((if (g == '-') '+' else if (g == '_') '/' else g) != o) break false;
                    } else true;
                }
            }
        }
    }
    return ok;
}

// ---- Response ------------------------------------------------------------------------------------------------------------

const Response = struct {
    world: *World,
    object: *Object = undefined,
    arena: std.heap.ArenaAllocator,
    status: u16 = 200,
    status_text: []const u8 = "",
    kind: []const u8 = "default",
    url: []const u8 = "",
    redirected: bool = false,
    headers: *Object,
    body: Body = .{},

    pub fn trace(r: *Response, h: *js.Heap) void {
        h.visit(&r.headers.cell);
        for ([_]?*Object{ r.body.stream, r.body.signal }) |o| if (o) |x| h.visit(&x.cell);
    }

    pub fn deinit(r: *Response) void {
        r.arena.deinit();
    }
};

fn newResponse(w: *World, proto: *Object) Error!*Response {
    const h = try newHeaders(w);
    h.guard = .response;
    const r = try bind.make(Response, w, proto, .{ .world = w, .arena = .init(w.a), .headers = h.object });
    try w.rt.heap.root(&r.object.cell);
    return r;
}

fn fromAnswer(w: *World, x: *const host.Answer, method: []const u8) Error!*Response {
    const r = try newResponse(w, w.protos.get(.Response).?);
    const a = r.arena.allocator();
    r.status = x.status;
    r.status_text = try a.dupe(u8, x.status_text);
    r.url = try a.dupe(u8, x.url[0 .. std.mem.indexOfScalar(u8, x.url, '#') orelse x.url.len]);
    r.redirected = x.redirected;
    r.kind = switch (x.kind) {
        .opaque_redirect => "opaqueredirect",
        inline else => |k| @tagName(k),
    };
    const h = bind.cast(Headers, .{ .object = r.headers }).?;
    for (x.headers) |y| try h.put(y.name, y.value);
    h.guard = .immutable;
    const none = std.mem.eql(u8, method, "HEAD") or isNull(x.status);
    r.body = .{ .there = x.kind != .@"opaque" and x.kind != .opaque_redirect and !none, .bytes = if (none) "" else try a.dupe(u8, x.body) };
    return r;
}

fn isNull(status: u16) bool {
    return status == 101 or status == 103 or status == 204 or status == 205 or status == 304;
}

/// `new Response(body, init)`, and `Response.json` with `kind`.
fn initResponse(w: *World, r: *Response, body: Value, init: Value, kind: ?[]const u8) Error!void {
    const rt = w.rt;
    const a = r.arena.allocator();
    const s = try bind.member(rt, init, "status");
    if (s != .undefined) {
        const n = try bind.long(rt, s);
        if (n < 200 or n > 599) return rt.throwRange("The status provided ({d}) is outside the range [200, 599]", .{n});
        r.status = @intCast(n);
    }
    const t = try bind.member(rt, init, "statusText");
    if (t != .undefined) {
        const x = try bind.text(rt, t);
        defer x.deinit();
        if (!network.isValue(x.s)) return rt.throwType("Invalid statusText", .{});
        var own: std.ArrayList(u8) = .empty;
        var it = std.unicode.Utf8View.initUnchecked(x.s).iterator();
        while (it.nextCodepoint()) |k| try own.append(a, std.math.cast(u8, k) orelse return rt.throwType("The statusText has a character outside of ISO-8859-1", .{}));
        r.status_text = own.items;
    }
    const h = bind.cast(Headers, .{ .object = r.headers }).?;
    try h.fill(try bind.member(rt, init, "headers"));
    if (body.isNullish()) return;
    if (isNull(r.status)) return rt.throwType("Response with null body status cannot have body", .{});
    const own = try extract(w, a, body, &r.body);
    if (kind orelse own) |k| if (!h.has("content-type")) try h.put("Content-Type", k);
}

fn constructResponse(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const proto = try bind.protoFor(w, c, .Response);
    try rt.heap.root(&proto.cell);
    const r = try newResponse(w, proto);
    try initResponse(w, r, c.arg(0), c.arg(1), null);
    return .{ .object = r.object };
}

const Make = enum { @"error", json, redirect };

fn makeResponse(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const r = try newResponse(w, w.protos.get(.Response).?);
    switch (@as(Make, @enumFromInt(c.native().magic))) {
        .@"error" => {
            r.status = 0;
            r.kind = "error";
            bind.cast(Headers, .{ .object = r.headers }).?.guard = .immutable;
        },
        .json => {
            try bind.need(rt, c, 1);
            const s = try rt.call(.{ .object = w.json_stringify.? }, .undefined, &.{c.args[0]});
            if (s != .string) return rt.throwType("The data is not JSON serializable", .{});
            try rt.rootValue(s);
            try initResponse(w, r, s, c.arg(1), "application/json");
        },
        .redirect => {
            try bind.need(rt, c, 1);
            const t = try bind.text(rt, c.args[0]);
            defer t.deinit();
            const u = try reflect.resolve(w, r.arena.allocator(), t.s) orelse return rt.throwType("Failed to parse URL from {s}", .{t.s});
            const n = if (c.arg(1) == .undefined) 302 else try bind.long(rt, c.args[1]);
            if (n != 301 and n != 302 and n != 303 and n != 307 and n != 308) return rt.throwRange("Invalid status code", .{});
            r.status = @intCast(n);
            const h = bind.cast(Headers, .{ .object = r.headers }).?;
            try h.put("Location", try u.toString(r.arena.allocator()));
            h.guard = .immutable;
        },
    }
    return .{ .object = r.object };
}

fn cloneResponse(rt: *Runtime, c: *const Call) Error!Value {
    const r = try bind.self(Response, rt, c);
    const w = r.world;
    const n = try newResponse(w, w.protos.get(.Response).?);
    const a = n.arena.allocator();
    n.body = try doubled(w, a, &r.body);
    n.status = r.status;
    n.status_text = try a.dupe(u8, r.status_text);
    n.url = try a.dupe(u8, r.url);
    n.kind = r.kind;
    n.redirected = r.redirected;
    const from = bind.cast(Headers, .{ .object = r.headers }).?;
    const to = bind.cast(Headers, .{ .object = n.headers }).?;
    for (from.list.items) |x| try to.put(x.name, x.value);
    to.guard = from.guard;
    return .{ .object = n.object };
}

const ResponseGet = enum { status, statusText, ok, headers, type, url, redirected };

fn responseGet(rt: *Runtime, c: *const Call) Error!Value {
    const r = try bind.self(Response, rt, c);
    return switch (@as(ResponseGet, @enumFromInt(c.native().magic))) {
        .status => bind.number(r.status),
        .statusText => .{ .string = try js.string.fromLatin1(rt, r.status_text) },
        .ok => bind.boolean(r.status >= 200 and r.status <= 299),
        .headers => .{ .object = r.headers },
        .type => bind.name_(rt, r.kind),
        .url => bind.string(rt, r.url),
        .redirected => bind.boolean(r.redirected),
    };
}

// ---- tables -------------------------------------------------------------------------------------------------------------

/// Keep the engine's own JSON functions: the page may replace those it sees.
pub fn install(w: *World) Error!void {
    const rt = w.rt;
    const json = try rt.realm.global.get(rt, try bind.keyOf(rt, "JSON"));
    w.json_parse = (try bind.member(rt, json, "parse")).object;
    w.json_stringify = (try bind.member(rt, json, "stringify")).object;
    w.object_freeze = (try bind.member(rt, try rt.realm.global.get(rt, try bind.keyOf(rt, "Object")), "freeze")).object;
    w.on_abort = onAbort;
}

pub const window_methods = [_]bind.Method{.{ .name = "fetch", .f = stream.promising(fetch), .len = 1 }};

fn attributes(comptime E: type, comptime get: js.NativeFn) [std.enums.values(E).len]bind.Attribute {
    var out: [std.enums.values(E).len]bind.Attribute = undefined;
    for (&out, std.enums.values(E)) |*x, v| x.* = .{ .name = @tagName(v), .get = get, .magic = @intFromEnum(v) };
    return out;
}

fn headersMethod(comptime what: HeadersAct, len: u32) bind.Method {
    return .{ .name = @tagName(what), .f = headersAct, .len = len, .magic = @intFromEnum(what) };
}

pub const interfaces = [_]bind.Interface{
    .{
        .id = .Headers,
        .construct = constructHeaders,
        .methods = &(.{ headersMethod(.append, 2), headersMethod(.set, 2), headersMethod(.delete, 1), headersMethod(.get, 1), headersMethod(.has, 1), headersMethod(.getSetCookie, 0) } ++ pairs.methods(Headers)),
    },
    .{
        .id = .Request,
        .construct = constructRequest,
        .len = 1,
        .attributes = &(attributes(RequestGet, requestGet) ++ attributes(Option, optionOf)[0..std.enums.values(Option).len - 1].* ++ body_attributes),
        .methods = &(body_methods ++ [_]bind.Method{.{ .name = "clone", .f = cloneRequest }}),
    },
    .{
        .id = .Response,
        .construct = constructResponse,
        .attributes = &(attributes(ResponseGet, responseGet) ++ body_attributes),
        .methods = &(body_methods ++ [_]bind.Method{.{ .name = "clone", .f = cloneResponse }}),
        .statics = &.{
            .{ .name = "error", .f = makeResponse, .magic = @intFromEnum(Make.@"error") },
            .{ .name = "json", .f = makeResponse, .len = 1, .magic = @intFromEnum(Make.json) },
            .{ .name = "redirect", .f = makeResponse, .len = 1, .magic = @intFromEnum(Make.redirect) },
        },
    },
};
