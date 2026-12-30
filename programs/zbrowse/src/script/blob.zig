//! Bytes as scripts hold them: `Blob`, `File`, `FormData`, `TextEncoder`, `TextDecoder`, `btoa`,
//! `atob` and `crypto.getRandomValues`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const charset = @import("../charset.zig");
const dom = @import("../html/dom.zig");
const bind = @import("bind.zig");
const policy = @import("policy.zig");
const events = @import("events.zig");
const exception = @import("exception.zig");
const forms = @import("forms.zig");
const pairs = @import("pairs.zig");
const world = @import("world.zig");
const js = bind.js;
const stream = @import("stream.zig");
const World = world.World;
const Value = js.Value;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;

// ---- buffers -----------------------------------------------------------------------------------------------

/// The bytes of an `ArrayBuffer` or a view of one, until a script runs again. Null: `v` is neither.
pub fn bytesOf(v: Value) ?[]u8 {
    if (v != .object) return null;
    return switch (v.object.data) {
        .array_buffer => |b| if (b.detached) &.{} else b.slice(),
        .typed_array => |t| part(t.buffer, t.offset, if (t.len) |n| n * t.kind.size() else null),
        .data_view => |t| part(t.buffer, t.offset, t.len),
        else => null,
    };
}

fn part(buffer: *js.Object, offset: usize, len: ?usize) []u8 {
    const b = buffer.data.array_buffer;
    if (b.detached or offset > b.len) return &.{};
    const room = b.len - offset;
    const n = len orelse room;
    return if (n > room) &.{} else b.slice()[offset..][0..n];
}

/// A new `ArrayBuffer` with a copy of `bytes`. Rooted.
pub fn newBuffer(w: *World, bytes: []const u8) Error!Value {
    const rt = w.rt;
    try rt.tick(bytes.len / 64);
    const o = try js.binary.newBuffer(rt, rt.realm.get(.array_buffer_prototype), bytes.len, false);
    try rt.heap.root(&o.cell);
    @memcpy(o.data.array_buffer.slice(), bytes);
    return .{ .object = o };
}

/// The same as a `Uint8Array`.
pub fn newBytes(w: *World, bytes: []const u8) Error!Value {
    const rt = w.rt;
    const b = try newBuffer(w, bytes);
    const t = try rt.gpa.create(js.object.Typed);
    t.* = .{ .buffer = b.object, .offset = 0, .len = bytes.len, .kind = .u8 };
    const o = js.Object.create(rt, rt.realm.typed[@intFromEnum(t.kind)][1].?, .{ .typed_array = t }) catch |e| {
        rt.gpa.destroy(t);
        return e;
    };
    try rt.heap.root(&o.cell);
    return .{ .object = o };
}

/// "UTF-8 decode": a byte-order mark is dropped, damage becomes U+FFFD.
pub fn textOf(w: *World, bytes: []const u8) Error!Value {
    try w.rt.tick(bytes.len / 8);
    const s = if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes[3..] else bytes;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(w.a);
    try charset.utf8(w.a, &out, s);
    const v = try bind.string(w.rt, out.items);
    try w.rt.rootValue(v);
    return v;
}

// ---- Blob, File ---------------------------------------------------------------------------------------------

pub const Blob = struct {
    world: *World,
    object: *js.Object = undefined,
    arena: std.heap.ArenaAllocator,
    bytes: []const u8 = "",
    /// Of ASCII, in small letters.
    kind: []const u8 = "",
    /// Of a `File`.
    name: ?[]const u8 = null,
    modified: f64 = 0,

    pub fn deinit(b: *Blob) void {
        b.arena.deinit();
    }
};

/// A new `Blob`, or `File` when it has a name. Rooted.
pub fn create(w: *World, proto: ?*js.Object, bytes: []const u8, kind: []const u8, name: ?[]const u8) Error!*Blob {
    const b = try bind.make(Blob, w, proto orelse w.protos.get(if (name == null) .Blob else .File).?, .{ .world = w, .arena = .init(w.a) });
    try w.rt.heap.root(&b.object.cell);
    const a = b.arena.allocator();
    b.bytes = try a.dupe(u8, bytes);
    const plain = for (kind) |c| {
        if (c < 0x20 or c > 0x7e) break false;
    } else true;
    if (plain) b.kind = try std.ascii.allocLowerString(a, kind);
    if (name) |n| b.name = try a.dupe(u8, n);
    b.modified = @floor(w.host.epoch + w.host.now(w.host.ctx));
    return b;
}

/// `URL.createObjectURL` and `URL.revokeObjectURL`.
pub fn objectUrl(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    try bind.need(rt, c, 1);
    if (c.native().magic == 1) {
        const t = try bind.text(rt, c.args[0]);
        defer t.deinit();
        if (w.object_urls.fetchOrderedRemove(t.s)) |x| w.a.free(x.key);
        return .undefined;
    }
    const b = bind.cast(Blob, c.args[0]) orelse return rt.throwType("parameter 1 is not of type 'Blob'", .{});
    if (w.object_urls.count() >= policy.limits.object_urls) return rt.throwRange("The page has too many object URLs", .{});
    const id = try uuid(w);
    const origin = try w.page_url.originString(w.a);
    defer w.a.free(origin);
    const s = try std.fmt.allocPrint(w.a, "blob:{s}/{s}", .{ origin, id });
    errdefer w.a.free(s);
    try w.object_urls.put(w.a, s, b.object);
    return bind.string(rt, s);
}

/// What an object URL of this page stands for.
pub fn ofUrl(w: *const World, url: []const u8) ?*const Blob {
    return bind.cast(Blob, .{ .object = objectOf(w, url) orelse return null });
}

pub fn objectOf(w: *const World, url: []const u8) ?*js.Object {
    if (!isObjectUrl(url)) return null;
    return w.object_urls.get(url[0 .. std.mem.indexOfScalar(u8, url, '#') orelse url.len]);
}

pub fn isObjectUrl(url: []const u8) bool {
    return std.mem.startsWith(u8, url, "blob:");
}

fn construct(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const file = c.native().magic == 1;
    const proto = try bind.protoFor(w, c, if (file) .File else .Blob);
    try rt.heap.root(&proto.cell);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(w.a);
    if (file) try bind.need(rt, c, 2);
    const options = c.arg(if (file) 2 else 1);
    if (!options.isNullish() and options != .object) return rt.throwType("The options are not an object", .{});
    const endings = try bind.member(rt, options, "endings");
    const native = endings != .undefined and blk: {
        const t = try bind.text(rt, endings);
        defer t.deinit();
        if (std.mem.eql(u8, t.s, "transparent")) break :blk false;
        if (std.mem.eql(u8, t.s, "native")) break :blk true;
        return rt.throwType("The value '{s}' is not one of 'transparent', 'native'", .{t.s[0..@min(t.s.len, 100)]});
    };
    if (c.arg(0) != .undefined) {
        var list: std.ArrayList(Value) = .empty;
        defer list.deinit(rt.gpa);
        try bind.sequence(rt, c.args[0], &list);
        for (list.items) |v| {
            if (bytesOf(v)) |b| {
                try rt.tick(b.len / 64);
                try out.appendSlice(w.a, b);
            } else if (bind.cast(Blob, v)) |b| {
                try rt.tick(b.bytes.len / 64);
                try out.appendSlice(w.a, b.bytes);
            } else {
                const t = try bind.text(rt, v);
                defer t.deinit();
                try rt.tick(t.s.len / 64);
                if (!native) {
                    try out.appendSlice(w.a, t.s);
                } else for (t.s, 0..) |b, i| if (b != '\r') {
                    if (b != '\n' or i == 0 or t.s[i - 1] != '\r') try out.append(w.a, b);
                } else try out.append(w.a, '\n');
            }
        }
    }
    const k = try bind.member(rt, options, "type");
    const kind = if (k == .undefined) null else try bind.text(rt, k);
    defer if (kind) |t| t.deinit();
    const m = if (file) try bind.member(rt, options, "lastModified") else .undefined;
    const at = if (m == .undefined) null else try rt.toNumber(m);
    const name = if (file) try bind.text(rt, c.args[1]) else null;
    defer if (name) |t| t.deinit();
    const b = try create(w, proto, out.items, if (kind) |t| t.s else "", if (name) |t| t.s else null);
    if (at) |x| b.modified = if (std.math.isFinite(x)) @trunc(x) else 0;
    return .{ .object = b.object };
}

const BlobGet = enum { size, type, name, lastModified, webkitRelativePath };

fn blobGet(rt: *Runtime, c: *const Call) Error!Value {
    const b = try bind.self(Blob, rt, c);
    return switch (@as(BlobGet, @enumFromInt(c.native().magic))) {
        .size => bind.number(b.bytes.len),
        .type => bind.string(rt, b.kind),
        .name => bind.string(rt, b.name orelse ""),
        .lastModified => bind.number(b.modified),
        .webkitRelativePath => bind.string(rt, ""),
    };
}

/// To the nearest whole number, and from the middle to the even one: Web IDL's `[Clamp]`.
fn evenly(x: f64) f64 {
    const low = @floor(x);
    if (x - low == 0.5) return if (@mod(low, 2) == 0) low else low + 1;
    return @floor(x + 0.5);
}

fn slice(rt: *Runtime, c: *const Call) Error!Value {
    const b = try bind.self(Blob, rt, c);
    const n: f64 = @floatFromInt(b.bytes.len);
    var at: [2]usize = undefined;
    for ([_]f64{ 0, n }, 0..) |default, i| {
        const x = if (c.arg(i) == .undefined) default else try rt.toNumber(c.args[i]);
        const y = if (std.math.isNan(x)) 0 else evenly(x);
        at[i] = @intFromFloat(std.math.clamp(if (y < 0) n + y else y, 0, n));
    }
    const kind = if (c.arg(2) == .undefined) null else try bind.text(rt, c.args[2]);
    defer if (kind) |t| t.deinit();
    return .{ .object = (try create(b.world, null, b.bytes[at[0]..@max(at[0], at[1])], if (kind) |t| t.s else "", null)).object };
}

const Read = enum { text, arrayBuffer, bytes };

fn read(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const p = try js.promise.newPromise(rt);
    try rt.heap.root(&p.cell);
    const b = bind.cast(Blob, c.this) orelse {
        if (rt.throwType("Illegal invocation", .{}) != error.Throw) return error.OutOfMemory;
        try js.promise.rejectPromise(rt, p, try rt.catchValue());
        return .{ .object = p };
    };
    try js.promise.resolvePromise(rt, p, switch (@as(Read, @enumFromInt(c.native().magic))) {
        .text => try textOf(w, b.bytes),
        .arrayBuffer => try newBuffer(w, b.bytes),
        .bytes => try newBytes(w, b.bytes),
    });
    return .{ .object = p };
}

fn blobStream(rt: *Runtime, c: *const Call) Error!Value {
    const b = try bind.self(Blob, rt, c);
    const s = try stream.create(b.world);
    if (b.bytes.len > 0) try s.put(try newBytes(b.world, b.bytes));
    try s.end();
    return .{ .object = s.object };
}

// ---- FormData --------------------------------------------------------------------------------------------------

pub const FormData = struct {
    world: *World,
    object: *js.Object = undefined,
    /// Two JavaScript values each: a string, and a string or `File`.
    list: std.ArrayList([2]Value) = .empty,

    pub fn trace(f: *FormData, h: *js.Heap) void {
        for (f.list.items) |x| for (x) |v| h.visitValue(v);
    }

    pub fn deinit(f: *FormData) void {
        f.list.deinit(f.world.a);
    }

    pub fn pair(f: *FormData, i: usize) Error!?[2]Value {
        return if (i < f.list.items.len) f.list.items[i] else null;
    }

    pub fn add(f: *FormData, name: []const u8, value: []const u8) Error!void {
        const rt = f.world.rt;
        const n = try bind.string(rt, name);
        try rt.rootValue(n);
        const v = try bind.string(rt, value);
        try rt.rootValue(v);
        try f.list.append(f.world.a, .{ n, v });
    }
};

pub fn createForm(w: *World) Error!*FormData {
    const f = try bind.makeAs(FormData, w, .FormData, .{ .world = w });
    try w.rt.heap.root(&f.object.cell);
    return f;
}

fn constructForm(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const f = try bind.make(FormData, w, try bind.protoFor(w, c, .FormData), .{ .world = w });
    try rt.heap.root(&f.object.cell);
    if (c.arg(0) == .undefined) return .{ .object = f.object };
    const form = bind.cast(world.Wrap, c.args[0]) orelse return rt.throwType("parameter 1 is not of type 'HTMLFormElement'", .{});
    if (!w.doc.isHtml(form.id, .form)) return rt.throwType("parameter 1 is not of type 'HTMLFormElement'", .{});
    var by: dom.NodeId = dom.none;
    if (!c.arg(1).isNullish()) {
        const s = bind.cast(world.Wrap, c.args[1]) orelse return rt.throwType("parameter 2 is not of type 'HTMLElement'", .{});
        if (!forms.isSubmit(w.doc, s.id)) return rt.throwType("The specified element is not a submit button", .{});
        by = s.id;
        if (forms.formOf(w.doc, by) != form.id) return exception.throw(w, .NotFoundError, "The specified element is not owned by this form element", .{});
    }
    const sent = try ofForm(w, form.id, by) orelse return exception.throw(w, .InvalidStateError, "The form is constructing entry list", .{});
    try f.list.appendSlice(w.a, sent.list.items);
    return .{ .object = f.object };
}

/// "Construct the entry list": what a form sends, after its `formdata` listeners have had it.
/// Rooted. Null while one of those is running.
pub fn ofForm(w: *World, form: dom.NodeId, by: dom.NodeId) Error!?*FormData {
    for (w.collecting.items) |x| if (x == form) return null;
    // The event keeps the form, and so its number, for as long as it is on the list.
    try w.collecting.append(w.a, form);
    defer _ = w.collecting.pop();
    const f = try createForm(w);
    var arena: std.heap.ArenaAllocator = .init(w.a);
    defer arena.deinit();
    for (try forms.entries(w, arena.allocator(), form, by)) |e| if (e.file) |o| {
        const name = try bind.string(w.rt, e.name);
        try w.rt.rootValue(name);
        try f.list.append(w.a, .{ name, .{ .object = o } });
    } else try f.add(e.name, e.value);
    const e = try events.create(w, .FormDataEvent, "formdata", .{ .bubbles = true });
    e.set(.FormDataEvent, "formData", .{ .object = f.object });
    _ = try events.dispatch(w, e, (try w.wrap(form)).base.object);
    return f;
}

pub fn isFile(v: Value) bool {
    return if (bind.cast(Blob, v)) |b| b.name != null else false;
}

pub fn isForm(v: Value) bool {
    return bind.cast(FormData, v) != null;
}

const FormAct = enum { append, set, delete, get, getAll, has };

fn formAct(rt: *Runtime, c: *const Call) Error!Value {
    const f = try bind.self(FormData, rt, c);
    const w = f.world;
    const what: FormAct = @enumFromInt(c.native().magic);
    try bind.need(rt, c, if (what == .append or what == .set) 2 else 1);
    const name = try rt.toStr(c.args[0]);
    try rt.heap.root(&name.cell);
    var value: Value = .undefined;
    if (what == .append or what == .set) {
        if (bind.cast(Blob, c.args[1])) |b| {
            const as = if (c.arg(2) == .undefined) null else try bind.text(rt, c.args[2]);
            defer if (as) |t| t.deinit();
            if (b.name != null and as == null) value = c.args[1] else {
                const named = try create(w, null, b.bytes, b.kind, if (as) |t| t.s else "blob");
                if (b.name != null) named.modified = b.modified;
                value = .{ .object = named.object };
            }
        } else if (c.args.len > 2) return rt.throwType("parameter 2 is not of type 'Blob'", .{}) else value = .{ .string = try rt.toStr(c.args[1]) };
        try rt.rootValue(value);
    }
    var found: std.ArrayList(Value) = .empty;
    defer found.deinit(w.a);
    var i: usize = 0;
    while (i < f.list.items.len) {
        try rt.tick(1);
        const x = f.list.items[i];
        const same = try js.string.eql(rt, x[0].string, name);
        if (same) switch (what) {
            .append => {},
            .has => return bind.boolean(true),
            .get => return x[1],
            .getAll => try found.append(w.a, x[1]),
            .set, .delete => {
                if (what == .set and value != .undefined) {
                    f.list.items[i][1] = value;
                    value = .undefined;
                } else {
                    _ = f.list.orderedRemove(i);
                    continue;
                }
            },
        };
        i += 1;
    }
    switch (what) {
        .append, .set => if (value != .undefined) try f.list.append(w.a, .{ .{ .string = name }, value }),
        .has => return bind.boolean(false),
        .get => return .null,
        .getAll => return .{ .object = try rt.newArray(found.items) },
        .delete => {},
    }
    return .undefined;
}

/// What `multipart` writes, read again. Null: `bytes` is something else.
pub fn readMultipart(w: *World, bytes: []const u8, name: []const u8) Error!?*FormData {
    if (name.len == 0 or name.len > 200) return null;
    try w.rt.tick(bytes.len / 16);
    var buf: [204]u8 = undefined;
    const mark = std.fmt.bufPrint(&buf, "\r\n--{s}", .{name}) catch return null;
    const f = try createForm(w);
    if (!std.mem.startsWith(u8, bytes, mark[2..])) return null;
    var rest = bytes[mark.len - 2 ..];
    while (!std.mem.startsWith(u8, rest, "--")) {
        rest = std.mem.trimStart(u8, rest, " \t");
        if (!std.mem.startsWith(u8, rest, "\r\n")) return null;
        rest = rest[2..];
        const end = std.mem.indexOf(u8, rest, "\r\n\r\n") orelse return null;
        var field: ?[]const u8 = null;
        var file: ?[]const u8 = null;
        var type_: []const u8 = "text/plain";
        var heads = std.mem.splitSequence(u8, rest[0..end], "\r\n");
        while (heads.next()) |h| {
            const colon = std.mem.indexOfScalar(u8, h, ':') orelse return null;
            const v = std.mem.trim(u8, h[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(h[0..colon], "content-type")) type_ = v;
            if (!std.ascii.eqlIgnoreCase(h[0..colon], "content-disposition")) continue;
            if (!std.ascii.startsWithIgnoreCase(v, "form-data")) return null;
            field = parameter(v, "name");
            file = parameter(v, "filename");
        }
        rest = rest[end + 4 ..];
        const stop = std.mem.indexOf(u8, rest, mark) orelse return null;
        const m = w.rt.heap.mark();
        defer w.rt.heap.release(m);
        const own = try unquoted(w, field orelse return null);
        defer w.a.free(own);
        if (file) |x| {
            const called = try unquoted(w, x);
            defer w.a.free(called);
            const key = try bind.string(w.rt, own);
            try w.rt.rootValue(key);
            const b = try create(w, null, rest[0..stop], type_, called);
            try f.list.append(w.a, .{ key, .{ .object = b.object } });
        } else try f.add(own, rest[0..stop]);
        rest = rest[stop + mark.len ..];
    }
    const tail = std.mem.trimStart(u8, rest[2..], " \t");
    return if (tail.len == 0 or std.mem.startsWith(u8, tail, "\r\n")) f else null;
}

/// The value of `; name="value"`. Quotes in it are written as `%22`.
fn parameter(s: []const u8, name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, s, i, ';')) |at| {
        const from = at + 1 + (std.mem.indexOfNone(u8, s[at + 1 ..], " \t") orelse return null);
        const open = std.mem.indexOfScalarPos(u8, s, from, '"') orelse return null;
        const shut = std.mem.indexOfScalarPos(u8, s, open + 1, '"') orelse return null;
        if (s[open - 1] == '=' and open > from and std.ascii.eqlIgnoreCase(s[from .. open - 1], name)) return s[open + 1 .. shut];
        i = shut + 1;
    }
    return null;
}

fn unquoted(w: *World, s: []const u8) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(w.a);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const three = s[i..@min(s.len, i + 3)];
        const b: u8 = if (std.ascii.eqlIgnoreCase(three, "%0a")) '\n' else if (std.ascii.eqlIgnoreCase(three, "%0d")) '\r' else if (std.mem.eql(u8, three, "%22")) '"' else {
            try out.append(w.a, s[i]);
            continue;
        };
        try out.append(w.a, b);
        i += 2;
    }
    return out.toOwnedSlice(w.a);
}

/// `multipart/form-data`, HTML §4.10.21.8. From `a`; gives the boundary.
pub fn multipart(w: *World, a: Allocator, f: *const FormData, out: *std.ArrayList(u8)) Error![]const u8 {
    var random: [16]u8 = undefined;
    w.host.random(w.host.ctx, &random);
    const boundary = try std.fmt.allocPrint(a, "----zbrowse{x}", .{&random});
    for (f.list.items) |x| {
        const name = try bind.text(w.rt, x[0]);
        defer name.deinit();
        try out.print(a, "--{s}\r\nContent-Disposition: form-data; name=\"", .{boundary});
        try quoted(a, out, name.s, true);
        if (bind.cast(Blob, x[1])) |b| {
            try w.rt.tick(b.bytes.len / 64);
            try out.appendSlice(a, "\"; filename=\"");
            try quoted(a, out, b.name orelse "blob", false);
            try out.print(a, "\"\r\nContent-Type: {s}\r\n\r\n", .{if (b.kind.len > 0) b.kind else "application/octet-stream"});
            try out.appendSlice(a, b.bytes);
        } else {
            const v = try bind.text(w.rt, x[1]);
            defer v.deinit();
            try w.rt.tick(v.s.len / 16);
            try out.appendSlice(a, "\"\r\n\r\n");
            try lines(a, out, v.s);
        }
        try out.appendSlice(a, "\r\n");
    }
    try out.print(a, "--{s}--\r\n", .{boundary});
    return boundary;
}

fn quoted(a: Allocator, out: *std.ArrayList(u8), s: []const u8, is_name: bool) Error!void {
    var own: std.ArrayList(u8) = .empty;
    if (is_name) try lines(a, &own, s) else try own.appendSlice(a, s);
    for (own.items) |c| switch (c) {
        '\n' => try out.appendSlice(a, "%0A"),
        '\r' => try out.appendSlice(a, "%0D"),
        '"' => try out.appendSlice(a, "%22"),
        else => try out.append(a, c),
    };
}

/// With every line ending as CRLF.
fn lines(a: Allocator, out: *std.ArrayList(u8), s: []const u8) Error!void {
    for (s, 0..) |c, i| switch (c) {
        '\r' => try out.appendSlice(a, "\r\n"),
        '\n' => if (i == 0 or s[i - 1] != '\r') try out.appendSlice(a, "\r\n"),
        else => try out.append(a, c),
    };
}

// ---- TextEncoder, TextDecoder -----------------------------------------------------------------------------------

const Encoder = struct { world: *World, object: *js.Object = undefined };

fn constructEncoder(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    return .{ .object = (try bind.make(Encoder, w, try bind.protoFor(w, c, .TextEncoder), .{ .world = w })).object };
}

fn encoderName(rt: *Runtime, c: *const Call) Error!Value {
    _ = try bind.self(Encoder, rt, c);
    return bind.name_(rt, "utf-8");
}

fn encode(rt: *Runtime, c: *const Call) Error!Value {
    const e = try bind.self(Encoder, rt, c);
    if (c.arg(0) == .undefined) return newBytes(e.world, "");
    const t = try bind.text(rt, c.args[0]);
    defer t.deinit();
    return newBytes(e.world, t.s);
}

fn encodeInto(rt: *Runtime, c: *const Call) Error!Value {
    _ = try bind.self(Encoder, rt, c);
    try bind.need(rt, c, 2);
    const t = try bind.text(rt, c.args[0]);
    defer t.deinit();
    if (c.args[1] != .object or c.args[1].object.data != .typed_array or c.args[1].object.data.typed_array.kind != .u8) return rt.throwType("parameter 2 is not of type 'Uint8Array'", .{});
    const to = bytesOf(c.args[1]).?;
    var n: usize = 0;
    var units: usize = 0;
    var it = std.unicode.Utf8View.initUnchecked(t.s).iterator();
    while (it.nextCodepointSlice()) |s| {
        if (n + s.len > to.len) break;
        @memcpy(to[n..][0..s.len], s);
        n += s.len;
        units += if (s.len == 4) 2 else 1;
    }
    try rt.tick(n / 8);
    const o = try rt.newObject();
    try rt.heap.root(&o.cell);
    try o.put(rt, try bind.keyOf(rt, "read"), bind.number(units), .all);
    try o.put(rt, try bind.keyOf(rt, "written"), bind.number(n), .all);
    return .{ .object = o };
}

const Decoder = struct {
    world: *World,
    object: *js.Object = undefined,
    /// A name of the Encoding standard, from the table.
    encoding: []const u8,
    fatal: bool,
    keep_mark: bool,
    /// The start of a character whose rest is still to come.
    held: [4]u8 = undefined,
    held_len: u3 = 0,
    started: bool = false,
};

fn constructDecoder(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    const proto = try bind.protoFor(w, c, .TextDecoder);
    try rt.heap.root(&proto.cell);
    var name: []const u8 = "utf-8";
    if (c.arg(0) != .undefined) {
        const t = try bind.text(rt, c.args[0]);
        defer t.deinit();
        name = charset.fromLabel(t.s) orelse return rt.throwRange("The encoding label provided ('{s}') is invalid", .{t.s});
        if (!charset.isKnown(name)) return rt.throwRange("The encoding '{s}' is not supported", .{name});
    }
    const fatal = try bind.flag(rt, c.arg(1), "fatal");
    const keep = try bind.flag(rt, c.arg(1), "ignoreBOM");
    return .{ .object = (try bind.make(Decoder, w, proto, .{ .world = w, .encoding = name, .fatal = fatal, .keep_mark = keep })).object };
}

fn decoderGet(rt: *Runtime, c: *const Call) Error!Value {
    const d = try bind.self(Decoder, rt, c);
    return switch (c.native().magic) {
        0 => bind.string(rt, d.encoding),
        1 => bind.boolean(d.fatal),
        else => bind.boolean(d.keep_mark),
    };
}

fn decode(rt: *Runtime, c: *const Call) Error!Value {
    const d = try bind.self(Decoder, rt, c);
    const a = d.world.a;
    const more = try bind.flag(rt, c.arg(1), "stream");
    const given: []const u8 = if (c.arg(0) == .undefined) "" else bytesOf(c.args[0]) orelse return rt.throwType("The provided value is not of type '(ArrayBuffer or ArrayBufferView)'", .{});
    try rt.tick(given.len / 8);
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(a);
    try all.appendSlice(a, d.held[0..d.held_len]);
    try all.appendSlice(a, given);
    d.held_len = 0;
    if (more) {
        const n = charset.unfinished(d.encoding, all.items);
        @memcpy(d.held[0..n], all.items[all.items.len - n ..]);
        d.held_len = @intCast(n);
        all.shrinkRetainingCapacity(all.items.len - n);
    }
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    const whole = try charset.decodeRaw(a, &out, all.items, d.encoding);
    if (d.fatal and !whole) {
        d.started = false;
        d.held_len = 0;
        return rt.throwType("The encoded data was not valid for encoding {s}", .{d.encoding});
    }
    var s: []const u8 = out.items;
    if (!d.started and !d.keep_mark and std.mem.startsWith(u8, d.encoding, "utf-") and std.mem.startsWith(u8, s, "\u{feff}")) s = s[3..];
    d.started = more and (d.started or out.items.len > 0);
    return bind.string(rt, s);
}

// ---- btoa, atob, crypto --------------------------------------------------------------------------------------------

fn btoa(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    try bind.need(rt, c, 1);
    const s = try rt.toStr(c.args[0]);
    try rt.heap.root(&s.cell);
    const view = try s.view(rt);
    try rt.tick(view.len() / 8);
    const bytes = try w.a.alloc(u8, view.len());
    defer w.a.free(bytes);
    for (bytes, 0..) |*b, i| b.* = std.math.cast(u8, view.at(i)) orelse return exception.throw(w, .InvalidCharacterError, "The string to be encoded contains characters outside of the Latin1 range", .{});
    const e = std.base64.standard.Encoder;
    const out = try w.a.alloc(u8, e.calcSize(bytes.len));
    defer w.a.free(out);
    return bind.string(rt, e.encode(out, bytes));
}

fn atob(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    try bind.need(rt, c, 1);
    const t = try bind.text(rt, c.args[0]);
    defer t.deinit();
    var s: std.ArrayList(u8) = .empty;
    defer s.deinit(w.a);
    for (t.s) |x| if (std.mem.indexOfScalar(u8, " \t\n\x0c\r", x) == null) try s.append(w.a, x);
    if (s.items.len % 4 == 0) for (0..2) |_| if (s.items.len > 0 and s.items[s.items.len - 1] == '=') {
        s.items.len -= 1;
    };
    const out = unbase(w.a, s.items) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return exception.throw(w, .InvalidCharacterError, "The string to be decoded is not correctly encoded", .{});
    };
    defer w.a.free(out);
    return .{ .string = try js.string.fromLatin1(rt, out) };
}

/// Forgiving about bits left over at the end, as the standard is and `std.base64` is not.
fn unbase(a: Allocator, s: []const u8) error{ OutOfMemory, Bad }![]u8 {
    if (s.len % 4 == 1) return error.Bad;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var bits: u32 = 0;
    var n: u5 = 0;
    for (s) |c| {
        const x = std.mem.indexOfScalar(u8, &std.base64.standard_alphabet_chars, c) orelse return error.Bad;
        bits = (bits << 6 | @as(u32, @intCast(x))) & 0xffff;
        n += 6;
        if (n >= 8) {
            n -= 8;
            try out.append(a, @truncate(bits >> n));
        }
    }
    return out.toOwnedSlice(a);
}

const Crypto = struct { world: *World, object: *js.Object = undefined };

fn getRandomValues(rt: *Runtime, c: *const Call) Error!Value {
    const x = try bind.self(Crypto, rt, c);
    try bind.need(rt, c, 1);
    const whole = c.args[0] == .object and c.args[0].object.data == .typed_array and switch (c.args[0].object.data.typed_array.kind) {
        .f32, .f64 => false,
        else => |k| !std.mem.startsWith(u8, k.name(), "Float"),
    };
    if (!whole) return exception.throw(x.world, .TypeMismatchError, "The provided value is not an integer typed array", .{});
    const b = bytesOf(c.args[0]).?;
    if (b.len > 65536) return exception.throw(x.world, .QuotaExceededError, "The ArrayBufferView's byte length ({d}) exceeds 65536", .{b.len});
    x.world.host.random(x.world.host.ctx, b);
    return c.args[0];
}

fn randomUUID(rt: *Runtime, c: *const Call) Error!Value {
    const x = try bind.self(Crypto, rt, c);
    return bind.string(rt, &try uuid(x.world));
}

/// RFC 9562 version 4.
fn uuid(w: *World) Error![36]u8 {
    var b: [16]u8 = undefined;
    w.host.random(w.host.ctx, &b);
    b[6] = b[6] & 0x0f | 0x40;
    b[8] = b[8] & 0x3f | 0x80;
    var out: [36]u8 = undefined;
    _ = std.fmt.bufPrint(&out, "{x}-{x}-{x}-{x}-{x}", .{ b[0..4], b[4..6], b[6..8], b[8..10], b[10..16] }) catch return error.OutOfMemory;
    return out;
}

/// `window.crypto`. It has no `subtle`.
pub fn install(w: *World) Error!void {
    const o = try bind.makeAs(Crypto, w, .Crypto, .{ .world = w });
    try w.rt.heap.root(&o.object.cell);
    try w.rt.realm.global.put(w.rt, try bind.keyOf(w.rt, "crypto"), .{ .object = o.object }, .all);
}

pub const window_methods = [_]bind.Method{
    .{ .name = "btoa", .f = btoa, .len = 1 },
    .{ .name = "atob", .f = atob, .len = 1 },
};

fn act(comptime name: []const u8, len: u32) bind.Method {
    return .{ .name = name, .f = formAct, .len = len, .magic = @intFromEnum(@field(FormAct, name)) };
}

fn got(comptime name: []const u8) bind.Attribute {
    return .{ .name = name, .get = blobGet, .magic = @intFromEnum(@field(BlobGet, name)) };
}

pub const interfaces = [_]bind.Interface{
    .{
        .id = .Blob,
        .construct = construct,
        .attributes = &.{ got("size"), got("type") },
        .methods = &.{
            .{ .name = "slice", .f = slice },
            .{ .name = "text", .f = read, .magic = @intFromEnum(Read.text) },
            .{ .name = "arrayBuffer", .f = read, .magic = @intFromEnum(Read.arrayBuffer) },
            .{ .name = "bytes", .f = read, .magic = @intFromEnum(Read.bytes) },
            .{ .name = "stream", .f = blobStream },
        },
    },
    .{ .id = .File, .parent = .Blob, .construct = construct, .construct_magic = 1, .len = 2, .attributes = &.{ got("name"), got("lastModified"), got("webkitRelativePath") } },
    .{
        .id = .FormData,
        .construct = constructForm,
        .methods = &(.{ act("append", 2), act("set", 2), act("delete", 1), act("get", 1), act("getAll", 1), act("has", 1) } ++ pairs.methods(FormData)),
    },
    .{
        .id = .TextEncoder,
        .construct = constructEncoder,
        .attributes = &.{.{ .name = "encoding", .get = encoderName }},
        .methods = &.{ .{ .name = "encode", .f = encode }, .{ .name = "encodeInto", .f = encodeInto, .len = 2 } },
    },
    .{
        .id = .TextDecoder,
        .construct = constructDecoder,
        .attributes = &.{ .{ .name = "encoding", .get = decoderGet, .magic = 0 }, .{ .name = "fatal", .get = decoderGet, .magic = 1 }, .{ .name = "ignoreBOM", .get = decoderGet, .magic = 2 } },
        .methods = &.{.{ .name = "decode", .f = decode }},
    },
    .{ .id = .Crypto, .methods = &.{ .{ .name = "getRandomValues", .f = getRandomValues, .len = 1 }, .{ .name = "randomUUID", .f = randomUUID } } },
};
