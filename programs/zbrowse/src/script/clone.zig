//! Structured cloning, HTML §2.7: `structuredClone`, messages and `history.state`. What cannot be
//! copied (functions, symbols, nodes) is a DataCloneError.

const std = @import("std");
const bind = @import("bind.zig");
const blob = @import("blob.zig");
const exception = @import("exception.zig");
const message = @import("message.zig");
const js = bind.js;
const obj = js.object;
const World = @import("world.zig").World;
const Value = js.Value;
const Object = js.Object;
const Error = bind.Error;

const Copier = struct {
    w: *World,
    /// Copies by original, so that shared parts stay shared and cycles close.
    made: std.AutoHashMapUnmanaged(*Object, *Object) = .empty,

    fn refuse(c: *Copier, v: Value) Error {
        return exception.throw(c.w, .DataCloneError, "{f} could not be cloned", .{c.w.rt.fmtValue(v)});
    }

    fn keep(c: *Copier, from: *Object, to: *Object) Error!void {
        // Rooted for as long as the outermost call: the table is not seen by the collector.
        try c.w.rt.heap.root(&to.cell);
        try c.made.put(c.w.a, from, to);
    }

    fn value(c: *Copier, v: Value) Error!Value {
        return switch (v) {
            .symbol => c.refuse(v),
            .object => |o| .{ .object = try c.object(o) },
            else => v,
        };
    }

    fn object(c: *Copier, o: *Object) Error!*Object {
        const rt = c.w.rt;
        if (c.made.get(o)) |x| return x;
        try rt.checkStack();
        try rt.tick(2);
        const realm = rt.realm;
        switch (o.data) {
            inline .boolean, .number, .string, .bigint, .date => |x, tag| {
                const n = try Object.create(rt, realm.get(switch (tag) {
                    .boolean => .boolean_prototype,
                    .number => .number_prototype,
                    .string => .string_prototype,
                    .bigint => .bigint_prototype,
                    else => .date_prototype,
                }), @unionInit(obj.Data, @tagName(tag), x));
                try c.keep(o, n);
                return n;
            },
            .regexp => |r| {
                const n = try js.regexp.compileNew(rt, realm.get(.regexp_prototype), r.source, r.flags);
                try c.keep(o, n);
                return n;
            },
            .array_buffer => |b| {
                if (b.detached or b.shared) return c.refuse(.{ .object = o });
                try rt.tick(b.len / 64);
                const n = try js.binary.newBuffer(rt, realm.get(.array_buffer_prototype), b.len, false);
                n.data.array_buffer.max_len = b.max_len;
                @memcpy(n.data.array_buffer.slice(), b.slice());
                try c.keep(o, n);
                return n;
            },
            .typed_array => |t| {
                if (js.typed_array.length(t) == null) return c.refuse(.{ .object = o });
                const buffer = try c.object(t.buffer);
                const own = try rt.gpa.create(obj.Typed);
                own.* = t.*;
                own.buffer = buffer;
                const n = Object.create(rt, realm.typed[@intFromEnum(t.kind)][1].?, .{ .typed_array = own }) catch |e| {
                    rt.gpa.destroy(own);
                    return e;
                };
                try c.keep(o, n);
                return n;
            },
            .data_view => |t| {
                if (js.typed_array.viewLength(t) == null) return c.refuse(.{ .object = o });
                const buffer = try c.object(t.buffer);
                const own = try rt.gpa.create(obj.DataView);
                own.* = t.*;
                own.buffer = buffer;
                const n = Object.create(rt, realm.get(.data_view_prototype), .{ .data_view = own }) catch |e| {
                    rt.gpa.destroy(own);
                    return e;
                };
                try c.keep(o, n);
                return n;
            },
            .map, .set => |m| {
                const d = try rt.gpa.create(obj.MapData);
                d.* = .{};
                const is_map = o.data == .map;
                const n = Object.create(rt, realm.get(if (is_map) .map_prototype else .set_prototype), if (is_map) .{ .map = d } else .{ .set = d }) catch |e| {
                    rt.gpa.destroy(d);
                    return e;
                };
                try c.keep(o, n);
                // Cloning a member may run a getter that changes the collection, so copy it first.
                var list: std.ArrayList([2]Value) = .empty;
                defer list.deinit(c.w.a);
                for (m.entries.items) |e| if (e.live) {
                    try rt.rootValue(e.key);
                    try rt.rootValue(e.value);
                    try list.append(c.w.a, .{ e.key, e.value });
                };
                for (list.items) |e| {
                    const k = try c.value(e[0]);
                    try d.put(rt, k, if (is_map) try c.value(e[1]) else k);
                }
                return n;
            },
            .err => {
                const name = try o.get(rt, rt.key(.name));
                const t = try bind.text(rt, name);
                defer t.deinit();
                const kinds = std.StaticStringMap(js.Realm.Slot).initComptime(.{
                    .{ "EvalError", .eval_error_prototype },     .{ "RangeError", .range_error_prototype }, .{ "ReferenceError", .reference_error_prototype },
                    .{ "SyntaxError", .syntax_error_prototype }, .{ "TypeError", .type_error_prototype },   .{ "URIError", .uri_error_prototype },
                });
                const n = try Object.create(rt, realm.get(kinds.get(t.s) orelse .error_prototype), .{ .err = o.data.err });
                try c.keep(o, n);
                const k = try bind.keyOf(rt, "message");
                if (try o.getOwn(rt, k)) |p| if (!p.attr.accessor) {
                    try n.put(rt, k, .{ .string = try rt.toStr(p.value) }, .hidden);
                };
                return n;
            },
            .ordinary, .array, .arguments, .mapped_arguments => {
                const n = if (o.data == .array) try rt.newArray(&.{}) else try Object.create(rt, realm.get(.object_prototype), .ordinary);
                try c.keep(o, n);
                if (o.data == .array) try n.set(rt, rt.key(.length), try o.get(rt, rt.key(.length)));
                var keys = try o.ownKeys(rt);
                defer keys.deinit(rt.gpa);
                for (keys.items) |k| if (k == .string) try rt.heap.root(&k.string.cell);
                for (keys.items) |k| {
                    if (k == .symbol) continue;
                    const p = try o.getOwn(rt, k) orelse continue;
                    if (!p.attr.enumerable) continue;
                    try n.put(rt, k, try c.value(try o.get(rt, k)), .all);
                }
                return n;
            },
            .host => if (bind.cast(exception.DOMException, .{ .object = o })) |e| {
                const n = try exception.copy(c.w, e);
                try c.keep(o, n);
                return n;
            } else if (bind.cast(blob.Blob, .{ .object = o })) |b| {
                const n = try blob.create(c.w, null, b.bytes, b.kind, b.name);
                n.modified = b.modified;
                try c.keep(o, n.object);
                return n.object;
            } else return c.refuse(.{ .object = o }),
            else => return c.refuse(.{ .object = o }),
        }
    }
};

/// A copy of `v` in which `gives`, buffers and ports, are handed over: here they are empty from then
/// on. The ports as they arrive go to `ports`. Everything is rooted. HTML §2.7.7.
pub fn transfer(w: *World, v: Value, gives: []const Value, ports: *std.ArrayList(Value)) Error!Value {
    var c: Copier = .{ .w = w };
    defer c.made.deinit(w.a);
    const refused = struct {
        fn f(x: *World) Error {
            return exception.throw(x, .DataCloneError, "A value in the transfer list cannot be handed over", .{});
        }
    }.f;
    for (gives, 0..) |g, i| {
        for (gives[0..i]) |x| if (x == .object and g == .object and x.object == g.object) return refused(w);
        const is_buffer = g == .object and g.object.data == .array_buffer and !g.object.data.array_buffer.shared;
        if (!is_buffer and !message.canMove(g)) return refused(w);
        // Named before it moves, so that the copy speaks of the port that arrives.
        if (!is_buffer) try c.keep(g.object, try message.twin(w));
    }
    const out = try c.value(v);
    for (gives) |g| if (g.object.data == .array_buffer) {
        // A getter in `v` may have given it away.
        if (g.object.data.array_buffer.detached) return refused(w);
        _ = try c.object(g.object);
    } else if (!message.canMove(g)) return refused(w);
    for (gives) |g| if (g.object.data == .array_buffer) js.binary.detach(w.rt, g.object) else {
        const to: Value = .{ .object = c.made.get(g.object).? };
        try message.move(g, to);
        try ports.append(w.rt.gpa, to);
    };
    return out;
}

/// A copy that shares nothing with `v`. Rooted.
pub fn copy(w: *World, v: Value) Error!Value {
    var c: Copier = .{ .w = w };
    defer c.made.deinit(w.a);
    return c.value(v);
}
