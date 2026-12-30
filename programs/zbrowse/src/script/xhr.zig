//! `XMLHttpRequest`. Only asynchronous: a page may not hold up the browser while it waits.

const std = @import("std");
const charset = @import("../charset.zig");
const bind = @import("bind.zig");
const blob = @import("blob.zig");
const data_url = @import("../data_url.zig");
const dom = @import("../html/dom.zig");
const events = @import("events.zig");
const exception = @import("exception.zig");
const host = @import("host.zig");
const markup = @import("markup.zig");
const mime = @import("mime.zig");
const network = @import("network.zig");
const reflect = @import("reflect.zig");
const request = @import("request.zig");
const js = bind.js;
const address = @import("address.zig");
const world = @import("world.zig");
const World = world.World;
const Value = js.Value;
const Object = js.Object;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;
const eql = std.ascii.eqlIgnoreCase;

const State = enum(u8) { unsent, opened, headers_received, loading, done };
const Type = enum { default, arraybuffer, blob, document, json, text };

const Upload = struct { world: *World, base: bind.Base = .{} };

const Xhr = struct {
    world: *World,
    base: bind.Base = .{},
    /// Of the request: emptied by each `open`.
    asked: std.heap.ArenaAllocator,
    method: []const u8 = "",
    url: []const u8 = "",
    headers: std.ArrayList(host.Header) = .empty,
    /// Counts the calls of `open`: an event may have made another request of this object.
    round: u32 = 0,
    /// How much is sent, until all of it is.
    sending: usize = 0,
    /// Something listened to `upload` when the request was sent.
    upload_heard: bool = false,
    /// Of the answer.
    given: std.heap.ArenaAllocator,
    status: u16 = 0,
    status_text: []const u8 = "",
    final: []const u8 = "",
    answer_headers: []const host.Header = &.{},
    bytes: []const u8 = "",
    state: State = .unsent,
    kind: Type = .default,
    /// Set by `overrideMimeType`.
    media: ?*js.string.String = null,
    sent: bool = false,
    id: u32 = 0,
    timeout: f64 = 0,
    timer: u32 = 0,
    credentials: bool = false,
    upload: ?*Object = null,
    /// What `response` gave, so that it gives the same again.
    made: Value = .undefined,
    /// What a `blob:` address stood for at `open`.
    blob: ?*js.Object = null,

    pub fn trace(x: *Xhr, h: *js.Heap) void {
        if (x.upload) |u| h.visit(&u.cell);
        h.visitValue(x.made);
        if (x.blob) |o| h.visit(&o.cell);
        if (x.media) |m| h.visit(&m.cell);
    }

    pub fn deinit(x: *Xhr) void {
        x.asked.deinit();
        x.given.deinit();
    }

    fn clear(x: *Xhr) void {
        _ = x.given.reset(.free_all);
        x.status = 0;
        x.status_text = "";
        x.final = "";
        x.answer_headers = &.{};
        x.bytes = "";
        x.made = .undefined;
    }

    fn header(x: *const Xhr, name: []const u8) ?[]const u8 {
        for (x.answer_headers) |h| if (eql(h.name, name)) return h.value;
        return null;
    }

    fn fire(x: *Xhr, comptime name: []const u8) Error!void {
        const e = try events.create(x.world, .Event, name, .{});
        _ = try events.dispatch(x.world, e, x.base.object);
    }

    fn progress(x: *Xhr, name: []const u8) Error!void {
        // Of a packed body only the packed length is known.
        const all = if (x.header("content-encoding") != null) null else x.header("content-length");
        return x.tell(x.base.object, name, x.bytes.len, std.fmt.parseInt(usize, all orelse "0", 10) catch 0);
    }

    fn tell(x: *Xhr, target: *Object, name: []const u8, loaded: usize, total: usize) Error!void {
        const e = try events.create(x.world, .ProgressEvent, name, .{});
        e.set(.ProgressEvent, "loaded", bind.number(loaded));
        e.set(.ProgressEvent, "total", bind.number(total));
        e.set(.ProgressEvent, "lengthComputable", bind.boolean(total > 0));
        _ = try events.dispatch(x.world, e, target);
    }

    /// The body has gone out, or with a name of `abort`, `error` or `timeout` never will.
    fn uploaded(x: *Xhr, name: []const u8) Error!void {
        const n = x.sending;
        x.sending = 0;
        if (n == 0 or !x.upload_heard) return;
        const all = std.mem.eql(u8, name, "load");
        if (all) try x.tell(x.upload.?, "progress", n, n);
        for ([_][]const u8{ name, "loadend" }) |k| try x.tell(x.upload.?, k, if (all) n else 0, if (all) n else 0);
    }

    fn enter(x: *Xhr, s: State) Error!void {
        x.state = s;
        try x.fire("readystatechange");
    }

    /// Stop waiting. The events follow only if a request was under way.
    fn stop(x: *Xhr) Error!void {
        if (x.id != 0) try request.drop(x.world, x.id);
        x.id = 0;
    }

    fn fail(x: *Xhr, name: []const u8) Error!void {
        x.clear();
        x.sent = false;
        try x.enter(.done);
        try x.uploaded(name);
        try x.progress(name);
        try x.progress("loadend");
    }
};

fn construct(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const x = try bind.make(Xhr, w, try bind.protoFor(w, c, .XMLHttpRequest), .{ .world = w, .asked = .init(w.a), .given = .init(w.a) });
    return .{ .object = x.base.object };
}

const Act = enum { open, setRequestHeader, send, abort, getResponseHeader, getAllResponseHeaders, overrideMimeType };

fn act(rt: *Runtime, c: *const Call) Error!Value {
    const x = try bind.self(Xhr, rt, c);
    const w = x.world;
    switch (@as(Act, @enumFromInt(c.native().magic))) {
        .open => {
            try bind.need(rt, c, 2);
            const m = try bind.text(rt, c.args[0]);
            defer m.deinit();
            const u = try bind.text(rt, c.args[1]);
            defer u.deinit();
            const user = try bind.optionalText(rt, c.arg(3));
            defer if (user) |t| t.deinit();
            const password = try bind.optionalText(rt, c.arg(4));
            defer if (password) |t| t.deinit();
            if (!network.isToken(m.s)) return exception.throw(w, .SyntaxError, "'{s}' is not a valid HTTP method", .{m.s});
            const known = network.normalized(m.s) orelse return exception.throw(w, .SecurityError, "'{s}' HTTP method is unsupported", .{m.s});
            if (c.args.len > 2 and !rt.toBoolean(c.args[2])) return exception.throw(w, .NotSupportedError, "Synchronous requests are not supported", .{});
            try x.stop();
            x.clear();
            _ = x.asked.reset(.free_all);
            const a = x.asked.allocator();
            x.headers = .empty;
            x.sent = false;
            x.method = try a.dupe(u8, known);
            var to = try reflect.resolve(w, a, try a.dupe(u8, u.s)) orelse return exception.throw(w, .SyntaxError, "Invalid URL", .{});
            if (user) |t| to = try address.with(a, &to, .username, t.s) orelse to;
            if (password) |t| to = try address.with(a, &to, .password, t.s) orelse to;
            x.round +%= 1;
            x.url = try to.toString(a);
            x.blob = blob.objectOf(w, x.url);
            if (x.state != .opened) try x.enter(.opened);
        },
        .setRequestHeader => {
            try bind.need(rt, c, 2);
            if (x.state != .opened or x.sent) return exception.throw(w, .InvalidStateError, "The object's state must be OPENED", .{});
            const n = try bind.text(rt, c.args[0]);
            defer n.deinit();
            const v = try bind.text(rt, c.args[1]);
            defer v.deinit();
            var arena: std.heap.ArenaAllocator = .init(w.a);
            defer arena.deinit();
            _ = try request.narrow(w, arena.allocator(), n.s);
            const value = try request.narrow(w, arena.allocator(), v.s);
            if (!network.isToken(n.s) or !network.isValue(value)) return exception.throw(w, .SyntaxError, "The header is not valid", .{});
            if (network.isForbidden(n.s, value)) return .undefined;
            const a = x.asked.allocator();
            for (x.headers.items) |*h| if (eql(h.name, n.s)) {
                h.value = try std.mem.concat(a, u8, &.{ h.value, ", ", value });
                return .undefined;
            };
            try x.headers.append(a, .{ .name = try a.dupe(u8, n.s), .value = try a.dupe(u8, value) });
        },
        .send => {
            if (x.state != .opened or x.sent) return exception.throw(w, .InvalidStateError, "The object's state must be OPENED", .{});
            const reads = std.mem.eql(u8, x.method, "GET") or std.mem.eql(u8, x.method, "HEAD");
            var body: ?[]const u8 = null;
            if (!reads and !c.arg(0).isNullish()) {
                const node_ = if (bind.cast(world.Wrap, c.args[0])) |n| n.id else dom.none;
                const b: request.Sent = if (node_ != dom.none and w.doc.get(node_).kind == .document) blk: {
                    const s = try markup.write(w, node_, false);
                    defer w.a.free(s);
                    break :blk .{ .bytes = try x.asked.allocator().dupe(u8, s), .kind = "text/html;charset=UTF-8" };
                } else try request.bytesFor(w, x.asked.allocator(), c.args[0]);
                // Making text of it may have run a script that sent something.
                if (x.state != .opened or x.sent) return exception.throw(w, .InvalidStateError, "The object's state must be OPENED", .{});
                body = b.bytes;
                const own = for (x.headers.items) |*h| {
                    if (eql(h.name, "content-type")) break h;
                } else null;
                if (own) |h| {
                    // Text goes out as UTF-8, whatever the script said.
                    if (std.mem.endsWith(u8, b.kind orelse "", ";charset=UTF-8")) h.value = try inUtf8(x.asked.allocator(), h.value);
                } else if (b.kind) |k| try x.headers.append(x.asked.allocator(), .{ .name = "Content-Type", .value = k });
            }
            x.sent = true;
            x.sending = if (body) |b| b.len else 0;
            x.upload_heard = if (x.upload) |o| w.baseOf(.{ .object = o }).?.listeners.items.len > 0 else false;
            const round = x.round;
            try x.progress("loadstart");
            if (x.sending > 0 and x.upload_heard) try x.tell(x.upload.?, "loadstart", 0, x.sending);
            if (x.round != round or x.state != .opened or !x.sent) return .undefined;
            if (blob.isObjectUrl(x.url) or data_url.is(x.url)) {
                try w.loop.post(w, .{ .run = atHand, .a = .{ .object = x.base.object }, .b = bind.number(x.round) });
                return .undefined;
            }
            x.id = try request.ask(w, .{ .id = 0, .kind = .fetch, .url = x.url, .method = x.method, .headers = x.headers.items, .body = body, .credentials = if (x.credentials) .include else .same_origin, .ask_first = x.upload_heard and body != null }, .{ .object = x.base.object }, null, came);
            if (x.timeout > 0) try wait(x);
        },
        .abort => {
            try abort(x);
        },
        .getResponseHeader => {
            const n = try bind.text(rt, c.arg(0));
            defer n.deinit();
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(w.a);
            var found = false;
            for (x.answer_headers) |h| if (eql(h.name, n.s)) {
                if (found) try out.appendSlice(w.a, ", ");
                found = true;
                try out.appendSlice(w.a, h.value);
            };
            return if (found) .{ .string = try js.string.fromLatin1(rt, out.items) } else .null;
        },
        .getAllResponseHeaders => {
            var arena: std.heap.ArenaAllocator = .init(w.a);
            defer arena.deinit();
            const a = arena.allocator();
            const list = try a.alloc(host.Header, x.answer_headers.len);
            for (list, x.answer_headers) |*to, h| to.* = .{ .name = try std.ascii.allocLowerString(a, h.name), .value = h.value };
            std.mem.sort(host.Header, list, {}, struct {
                fn less(_: void, p: host.Header, q: host.Header) bool {
                    // By upper case, so that `_` comes after the letters.
                    for (p.name[0..@min(p.name.len, q.name.len)], q.name[0..@min(p.name.len, q.name.len)]) |m, n| {
                        if (m != n) return std.ascii.toUpper(m) < std.ascii.toUpper(n);
                    }
                    return p.name.len < q.name.len;
                }
            }.less);
            var out: std.ArrayList(u8) = .empty;
            for (list, 0..) |h, i| {
                const again = i > 0 and std.mem.eql(u8, list[i - 1].name, h.name);
                if (again) out.items.len -= 2;
                try out.print(a, "{s}{s}{s}\r\n", .{ if (again) "" else h.name, if (again) ", " else ": ", h.value });
            }
            return .{ .string = try js.string.fromLatin1(rt, out.items) };
        },
        .overrideMimeType => {
            if (x.state == .loading or x.state == .done) return exception.throw(w, .InvalidStateError, "The response is already there", .{});
            const t = try bind.text(rt, c.arg(0));
            defer t.deinit();
            var arena: std.heap.ArenaAllocator = .init(w.a);
            defer arena.deinit();
            try rt.tick(t.s.len / 4);
            const own = try mime.parse(arena.allocator(), if (bind.isAscii(t.s)) t.s else "");
            x.media = try rt.intern(.{ .latin1 = if (own) |m| try m.write(arena.allocator()) else "application/octet-stream" });
        },
    }
    return .undefined;
}

/// A media type with the charset it names, if any, made UTF-8.
fn inUtf8(a: std.mem.Allocator, value: []const u8) error{OutOfMemory}![]const u8 {
    var t = try mime.parse(a, value) orelse return value;
    const c = t.get("charset") orelse return value;
    if (eql(c, "utf-8")) return value;
    const params = try a.dupe(mime.Type.Param, t.params);
    for (params) |*p| if (std.mem.eql(u8, p.name, "charset")) {
        p.value = "UTF-8";
    };
    t.params = params;
    return t.write(a);
}

fn abort(x: *Xhr) Error!void {
    const under_way = x.sent;
    try x.stop();
    if (under_way) try x.fail("abort");
    if (x.state == .done) {
        x.clear();
        x.state = .unsent;
    }
}

/// `window.stop`. The page is told by a task, unless it has opened the request anew by then.
pub fn stopAll(w: *World) Error!void {
    var n = w.net.list.items.len;
    while (n > 0) : (n -= 1) {
        const a = request.waitingFor(w, came) orelse return;
        try w.rt.rootValue(a);
        const x = bind.cast(Xhr, a).?;
        try x.stop();
        try w.loop.post(w, .{ .run = stopped, .a = a, .b = bind.number(x.round) });
    }
}

fn stopped(_: *World, a: Value, round: Value) Error!void {
    const x = bind.cast(Xhr, a).?;
    if (x.sent and @as(f64, @floatFromInt(x.round)) == round.number) try abort(x);
}

fn wait(x: *Xhr) Error!void {
    const rt = x.world.rt;
    const f = try js.function.newNative(rt, late, "", 0, 0, &.{ .{ .object = x.base.object }, bind.number(x.id) });
    try rt.heap.root(&f.cell);
    try x.world.loop.after(x.world, .{ .object = f }, x.timeout);
}

fn late(rt: *Runtime, c: *const Call) Error!Value {
    const s = c.native().slots;
    const x = bind.cast(Xhr, s[0]).?;
    if (x.id == 0 or @as(f64, @floatFromInt(x.id)) != s[1].number) return .undefined;
    try rt.rootValue(s[0]);
    try x.stop();
    try x.fail("timeout");
    return .undefined;
}

/// An address that holds what it names.
fn atHand(w: *World, target: Value, round: Value) Error!void {
    const x = bind.cast(Xhr, target).?;
    if (!x.sent or @as(f64, @floatFromInt(x.round)) != round.number) return;
    if (data_url.is(x.url)) {
        const bytes = try data_url.read(w.a, x.url) orelse return x.fail("error");
        defer w.a.free(bytes);
        const kind = try request.kindOfData(w.a, x.url);
        defer w.a.free(kind);
        const answer: host.Answer = .{ .status = 200, .status_text = "OK", .url = x.url, .headers = &.{.{ .name = "content-type", .value = kind }}, .body = if (std.mem.eql(u8, x.method, "HEAD")) "" else bytes };
        return came(w, target, &answer);
    }
    const b = bind.cast(blob.Blob, .{ .object = x.blob orelse return x.fail("error") }).?;
    if (!std.mem.eql(u8, x.method, "GET")) return x.fail("error");
    var here: request.FromBlob = .{};
    const answer = here.answer(b, x.url);
    try came(w, target, &answer);
}

fn came(w: *World, target: Value, answer: *const host.Answer) Error!void {
    const x = bind.cast(Xhr, target).?;
    x.id = 0;
    if (answer.failure.len > 0) {
        try request.told(w, "Request failed", x.url, answer.failure);
        return x.fail("error");
    }
    x.clear();
    const a = x.given.allocator();
    x.status = answer.status;
    x.status_text = try a.dupe(u8, answer.status_text);
    x.final = try a.dupe(u8, answer.url[0 .. std.mem.indexOfScalar(u8, answer.url, '#') orelse answer.url.len]);
    const list = try a.alloc(host.Header, answer.headers.len);
    for (list, answer.headers) |*to, h| to.* = .{ .name = try a.dupe(u8, h.name), .value = try a.dupe(u8, h.value) };
    x.answer_headers = list;
    const round = x.round;
    try x.uploaded("load");
    // Each event may have aborted the request or opened another.
    if (x.state != .opened or !x.sent or x.round != round) return;
    try x.enter(.headers_received);
    if (x.state != .headers_received or x.round != round) return;
    x.bytes = try x.given.allocator().dupe(u8, answer.body);
    if (x.bytes.len > 0) {
        try x.enter(.loading);
        if (x.state != .loading or x.round != round) return;
    }
    try x.progress("progress");
    if (x.round != round or !x.sent) return;
    x.sent = false;
    try x.enter(.done);
    if (x.state != .done or x.round != round) return;
    try x.progress("load");
    if (x.state != .done or x.round != round) return;
    try x.progress("loadend");
}

/// XMLHttpRequest §3.6.6, "final MIME type", with the "final charset" as its parameter.
fn mediaOf(x: *const Xhr, a: std.mem.Allocator) error{OutOfMemory}!mime.Type {
    const theirs = try mime.extract(a, x.header("content-type") orelse "") orelse mime.Type{ .essence = "text/xml" };
    var t = try mime.parse(a, if (x.media) |m| m.flat().latin1 else return theirs) orelse return theirs;
    if (t.get("charset") == null) if (theirs.get("charset")) |c| {
        t.params = try std.mem.concat(a, mime.Type.Param, &.{ t.params, &.{.{ .name = "charset", .value = c }} });
    };
    return t;
}

fn textOf(x: *Xhr) Error!Value {
    const w = x.world;
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    for ([_][2][]const u8{ .{ "\xfe\xff", "utf-16be" }, .{ "\xff\xfe", "utf-16le" } }) |mark| if (std.mem.startsWith(u8, x.bytes, mark[0])) {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(w.a);
        try w.rt.tick(x.bytes.len / 8);
        _ = try charset.decodeRaw(w.a, &out, x.bytes[2..], mark[1]);
        return bind.string(w.rt, out.items);
    };
    const label = charset.fromLabel((try mediaOf(x, arena.allocator())).get("charset") orelse "") orelse "utf-8";
    if (std.mem.eql(u8, label, "utf-8") or !charset.isKnown(label)) return blob.textOf(w, x.bytes);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(w.a);
    try w.rt.tick(x.bytes.len / 8);
    _ = try charset.decodeRaw(w.a, &out, x.bytes, label);
    return bind.string(w.rt, out.items);
}

/// The answer as a document; null when it is none that can be read.
fn documentOf(x: *Xhr) Error!Value {
    if (x.made != .undefined) return x.made;
    x.made = .null;
    const w = x.world;
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    const media = try mediaOf(x, arena.allocator());
    const kind = media.essence;
    if (x.state != .done or x.bytes.len == 0) return .null;
    if (!eql(kind, "text/html")) {
        if (eql(kind, "text/xml") or eql(kind, "application/xml") or std.ascii.endsWithIgnoreCase(kind, "+xml")) try request.told(w, "No document made", x.url, "XML is not supported");
        return .null;
    }
    // Only one who asks for a document gets a page as one.
    if (x.kind != .document) return .null;
    try w.rt.tick(x.bytes.len);
    const t = try charset.decodeText(w.a, x.bytes, try media.write(arena.allocator()), charset.prescan(x.bytes) orelse "utf-8");
    defer w.a.free(t.text);
    const m = w.pins.items.len;
    defer w.pins.shrinkRetainingCapacity(m);
    x.made = try w.value(try markup.document(w, t.text, false));
    return x.made;
}

const Get = enum { readyState, status, statusText, responseURL, responseText, response, responseXML, responseType, timeout, withCredentials, upload };

fn get(rt: *Runtime, c: *const Call) Error!Value {
    const x = try bind.self(Xhr, rt, c);
    const w = x.world;
    switch (@as(Get, @enumFromInt(c.native().magic))) {
        .readyState => return bind.number(@intFromEnum(x.state)),
        .status => return bind.number(x.status),
        .statusText => return bind.string(rt, x.status_text),
        .responseURL => return bind.string(rt, x.final),
        .responseText => {
            if (x.kind != .default and x.kind != .text) return exception.throw(w, .InvalidStateError, "The value is only accessible if responseType is '' or 'text'", .{});
            return textOf(x);
        },
        .responseXML => {
            if (x.kind != .default and x.kind != .document) return exception.throw(w, .InvalidStateError, "The value is only accessible if responseType is '' or 'document'", .{});
            return documentOf(x);
        },
        .responseType => return bind.name_(rt, if (x.kind == .default) "" else @tagName(x.kind)),
        .timeout => return bind.number(x.timeout),
        .withCredentials => return bind.boolean(x.credentials),
        .upload => {
            if (x.upload == null) x.upload = (try bind.makeAs(Upload, w, .XMLHttpRequestUpload, .{ .world = w })).base.object;
            return .{ .object = x.upload.? };
        },
        .response => {
            if (x.kind == .default or x.kind == .text) return textOf(x);
            if (x.state != .done or x.status == 0) return .null;
            if (x.kind == .document) return documentOf(x);
            if (x.made == .undefined) x.made = switch (x.kind) {
                .arraybuffer => try blob.newBuffer(w, x.bytes),
                .blob => blk: {
                    const b = try blob.create(w, null, x.bytes, "", null);
                    const a = b.arena.allocator();
                    b.kind = try (try mediaOf(x, a)).write(a);
                    break :blk .{ .object = b.object };
                },
                .json => rt.call(.{ .object = w.json_parse.? }, .undefined, &.{try blob.textOf(w, x.bytes)}) catch |e| blk: {
                    if (e != error.Throw) return e;
                    _ = try rt.catchValue();
                    break :blk .null;
                },
                else => unreachable,
            };
            return x.made;
        },
    }
}

fn set(rt: *Runtime, c: *const Call) Error!Value {
    const x = try bind.self(Xhr, rt, c);
    switch (@as(Get, @enumFromInt(c.native().magic))) {
        .responseType => {
            if (x.state == .loading or x.state == .done) return exception.throw(x.world, .InvalidStateError, "The response is already there", .{});
            const t = try bind.text(rt, c.arg(0));
            defer t.deinit();
            // Values that are none are passed over, as for every enumeration.
            x.kind = if (t.s.len == 0) .default else if (std.mem.eql(u8, t.s, "default")) x.kind else std.meta.stringToEnum(Type, t.s) orelse x.kind;
        },
        .timeout => x.timeout = @floatFromInt(@max(0, try bind.long(rt, c.arg(0)))),
        .withCredentials => {
            if (x.sent or x.state != .unsent and x.state != .opened) return exception.throw(x.world, .InvalidStateError, "The request has been sent", .{});
            x.credentials = rt.toBoolean(c.arg(0));
        },
        else => unreachable,
    }
    return .undefined;
}

const handled = [_][]const u8{ "onreadystatechange", "onloadstart", "onprogress", "onabort", "onerror", "onload", "ontimeout", "onloadend" };

fn handler(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const magic = c.native().magic;
    const b = w.baseOf(c.this) orelse return rt.throwType("Illegal invocation", .{});
    const kind = try rt.intern(.{ .latin1 = handled[magic / 2][2..] });
    if (magic % 2 == 0) return events.handler(b, kind);
    try events.setHandler(w, b, kind, c.arg(0));
    return .undefined;
}

fn handlers(comptime from: usize, comptime to: usize) [to - from]bind.Attribute {
    var out: [to - from]bind.Attribute = undefined;
    for (&out, from..) |*x, i| x.* = .{ .name = handled[i], .get = handler, .set = handler, .magic = i * 2, .set_magic = i * 2 + 1 };
    return out;
}

const attributes = blk: {
    const all = std.enums.values(Get);
    var out: [all.len]bind.Attribute = undefined;
    for (&out, all) |*x, g| x.* = .{ .name = @tagName(g), .get = get, .magic = @intFromEnum(g), .set = switch (g) {
        .responseType, .timeout, .withCredentials => set,
        else => null,
    } };
    const found = out;
    break :blk found;
};

fn method(comptime a: Act, len: u32) bind.Method {
    return .{ .name = @tagName(a), .f = act, .len = len, .magic = @intFromEnum(a) };
}

pub const interfaces = [_]bind.Interface{
    .{ .id = .XMLHttpRequestEventTarget, .parent = .EventTarget, .attributes = &handlers(1, handled.len) },
    .{ .id = .XMLHttpRequestUpload, .parent = .XMLHttpRequestEventTarget },
    .{
        .id = .XMLHttpRequest,
        .parent = .XMLHttpRequestEventTarget,
        .construct = construct,
        .attributes = &(attributes ++ handlers(0, 1)),
        .methods = &.{ method(.open, 2), method(.setRequestHeader, 2), method(.send, 0), method(.abort, 0), method(.getResponseHeader, 1), method(.getAllResponseHeaders, 0), method(.overrideMimeType, 1) },
        .constants = &.{ .{ "UNSENT", 0 }, .{ "OPENED", 1 }, .{ "HEADERS_RECEIVED", 2 }, .{ "LOADING", 3 }, .{ "DONE", 4 } },
    },
};
