//! `FileReader` (File API §6). The bytes are here already, so one task reads them all.

const std = @import("std");
const charset = @import("../charset.zig");
const bind = @import("bind.zig");
const blob = @import("blob.zig");
const events = @import("events.zig");
const exception = @import("exception.zig");
const js = bind.js;
const World = @import("world.zig").World;
const Value = js.Value;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;

const State = enum(u8) { empty, loading, done };
const Way = enum { readAsText, readAsArrayBuffer, readAsDataURL, readAsBinaryString };

const Reader = struct {
    world: *World,
    base: bind.Base = .{},
    state: State = .empty,
    result: Value = .null,
    /// Goes up with every read and `abort`, so that a task knows whether it is still wanted.
    turn: u32 = 0,
    way: Way = .readAsText,
    label: ?*js.string.String = null,
    /// The task of the read under way; an older one finds another here.
    task: ?*js.Object = null,

    pub fn trace(x: *Reader, h: *js.Heap) void {
        h.visitValue(x.result);
        if (x.label) |s| h.visit(&s.cell);
        if (x.task) |o| h.visit(&o.cell);
    }

    fn fire(x: *Reader, name: []const u8, n: usize) Error!void {
        const e = try events.create(x.world, .ProgressEvent, name, .{});
        e.set(.ProgressEvent, "loaded", bind.number(n));
        e.set(.ProgressEvent, "total", bind.number(n));
        e.set(.ProgressEvent, "lengthComputable", bind.boolean(true));
        _ = try events.dispatch(x.world, e, x.base.object);
    }
};

fn construct(rt: *Runtime, c: *const Call) Error!Value {
    const w = bind.ofRuntime(rt);
    return .{ .object = (try bind.make(Reader, w, try bind.protoFor(w, c, .FileReader), .{ .world = w })).base.object };
}

fn read(rt: *Runtime, c: *const Call) Error!Value {
    const x = try bind.self(Reader, rt, c);
    const w = x.world;
    try bind.need(rt, c, 1);
    const b = bind.cast(blob.Blob, c.args[0]) orelse return rt.throwType("parameter 1 is not of type 'Blob'", .{});
    const how: Way = @enumFromInt(c.native().magic);
    const label = if (how == .readAsText and c.arg(1) != .undefined) try rt.toStr(c.args[1]) else null;
    if (x.state == .loading) return exception.throw(w, .InvalidStateError, "The object is already busy reading Blobs", .{});
    x.state = .loading;
    x.result = .null;
    x.turn += 1;
    x.way = how;
    x.label = label;
    const task = try rt.newArray(&.{.{ .object = b.object }});
    x.task = task;
    try w.loop.post(w, .{ .run = started, .a = .{ .object = x.base.object }, .b = .{ .object = task } });
    return .undefined;
}

fn started(w: *World, target: Value, from: Value) Error!void {
    const x = bind.cast(Reader, target).?;
    const b = bind.cast(blob.Blob, try from.object.get(w.rt, .{ .index = 0 })).?;
    // `abort` and another read since then leave this task nothing to do.
    if (x.state != .loading or x.task != from.object) return;
    const turn = x.turn;
    try x.fire("loadstart", 0);
    if (x.turn != turn) return;
    if (b.bytes.len > 0) try x.fire("progress", b.bytes.len);
    if (x.turn != turn) return;
    const v = try made(w, x, b);
    x.result = v;
    x.state = .done;
    try x.fire("load", b.bytes.len);
    if (x.turn == turn) try x.fire("loadend", b.bytes.len);
}

fn made(w: *World, x: *Reader, b: *const blob.Blob) Error!Value {
    const rt = w.rt;
    try rt.tick(b.bytes.len / 8);
    switch (x.way) {
        .readAsArrayBuffer => return blob.newBuffer(w, b.bytes),
        .readAsBinaryString => return .{ .string = try js.string.fromLatin1(rt, b.bytes) },
        .readAsDataURL => {
            const code = std.base64.standard.Encoder;
            const kind = if (b.kind.len > 0) b.kind else "application/octet-stream";
            const out = try w.a.alloc(u8, 5 + kind.len + 8 + code.calcSize(b.bytes.len));
            defer w.a.free(out);
            const at = (std.fmt.bufPrint(out, "data:{s};base64,", .{kind}) catch return error.OutOfMemory).len;
            _ = code.encode(out[at..], b.bytes);
            return .{ .string = try js.string.fromLatin1(rt, out) };
        },
        .readAsText => {
            const asked = if (x.label) |s| try bind.text(rt, .{ .string = s }) else null;
            defer if (asked) |t| t.deinit();
            const label = blk: {
                if (asked) |t| if (charset.fromLabel(t.s)) |k| if (charset.isKnown(k)) break :blk k;
                if (charset.fromContentType(b.kind)) |k| if (charset.isKnown(k)) break :blk k;
                break :blk "utf-8";
            };
            // A byte-order mark says more than any label.
            const marks = [_]struct { []const u8, []const u8 }{ .{ "\xFE\xFF", "utf-16be" }, .{ "\xFF\xFE", "utf-16le" }, .{ "\xEF\xBB\xBF", "utf-8" } };
            const mark = for (marks) |m| {
                if (std.mem.startsWith(u8, b.bytes, m[0])) break m;
            } else .{ "", label };
            if (std.ascii.eqlIgnoreCase(mark[1], "utf-8")) return blob.textOf(w, b.bytes);
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(w.a);
            _ = try charset.decodeRaw(w.a, &out, b.bytes[mark[0].len..], mark[1]);
            return bind.string(rt, out.items);
        },
    }
}

fn abort(rt: *Runtime, c: *const Call) Error!Value {
    const x = try bind.self(Reader, rt, c);
    x.result = .null;
    if (x.state != .loading) return .undefined;
    x.state = .done;
    x.turn += 1;
    const turn = x.turn;
    try x.fire("abort", 0);
    if (x.turn == turn) try x.fire("loadend", 0);
    return .undefined;
}

const Get = enum { readyState, result, @"error" };

fn get(rt: *Runtime, c: *const Call) Error!Value {
    const x = try bind.self(Reader, rt, c);
    return switch (@as(Get, @enumFromInt(c.native().magic))) {
        .readyState => bind.number(@intFromEnum(x.state)),
        .result => x.result,
        .@"error" => .null,
    };
}

const handled = [_][]const u8{ "onloadstart", "onprogress", "onload", "onabort", "onerror", "onloadend" };

fn handler(rt: *Runtime, c: *const Call) Error!Value {
    const x = try bind.self(Reader, rt, c);
    const magic = c.native().magic;
    const kind = try rt.intern(.{ .latin1 = handled[magic / 2][2..] });
    if (magic % 2 == 0) return events.handler(&x.base, kind);
    try events.setHandler(x.world, &x.base, kind, c.arg(0));
    return .undefined;
}

const attributes = blk: {
    var out: [3 + handled.len]bind.Attribute = undefined;
    for (std.enums.values(Get), out[0..3]) |g, *a| a.* = .{ .name = @tagName(g), .get = get, .magic = @intFromEnum(g) };
    for (handled, out[3..], 0..) |n, *a, i| a.* = .{ .name = n, .get = handler, .set = handler, .magic = i * 2, .set_magic = i * 2 + 1 };
    const found = out;
    break :blk found;
};

fn way(comptime k: Way) bind.Method {
    return .{ .name = @tagName(k), .f = read, .len = 1, .magic = @intFromEnum(k) };
}

pub const interfaces = [_]bind.Interface{.{
    .id = .FileReader,
    .parent = .EventTarget,
    .construct = construct,
    .attributes = &attributes,
    .methods = &.{ way(.readAsText), way(.readAsArrayBuffer), way(.readAsDataURL), way(.readAsBinaryString), .{ .name = "abort", .f = abort } },
    .constants = &.{ .{ "EMPTY", 0 }, .{ "LOADING", 1 }, .{ "DONE", 2 } },
}};
