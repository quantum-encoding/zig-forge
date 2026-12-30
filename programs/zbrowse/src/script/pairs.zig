//! Lists of names and values that scripts walk like a map: `URLSearchParams`, `Headers`, `FormData`.

const std = @import("std");
const bind = @import("bind.zig");
const js = bind.js;
const World = @import("world.zig").World;
const Value = js.Value;
const Runtime = js.Runtime;
const Call = js.Call;
const Error = bind.Error;

const What = enum { entries, keys, values, forEach };

/// The iterator of a `T`, which has `fn pair(t: *T, i: usize) Error!?[2]Value`. What is added or
/// removed meanwhile counts, as Web IDL has it.
fn Iterator(comptime T: type) type {
    return struct {
        world: *World,
        object: *js.Object = undefined,
        of: ?*T,
        at: usize = 0,
        what: What,

        const Self = @This();

        pub fn trace(s: *Self, h: *js.Heap) void {
            if (s.of) |t| h.visit(&t.object.cell);
        }

        fn next(rt: *Runtime, c: *const Call) Error!Value {
            const s = try bind.self(Self, rt, c);
            const o = try js.Object.create(rt, rt.realm.get(.object_prototype), .ordinary);
            try rt.heap.root(&o.cell);
            const p = if (s.of) |t| try t.pair(s.at) else null;
            s.at += 1;
            var v: Value = .undefined;
            if (p) |x| {
                for (x) |y| try rt.rootValue(y);
                v = switch (s.what) {
                    .keys => x[0],
                    .values => x[1],
                    else => .{ .object = try rt.newArray(&x) },
                };
                try rt.rootValue(v);
            } else s.of = null;
            try o.put(rt, rt.key(.value), v, .all);
            try o.put(rt, rt.key(.done), bind.boolean(p == null), .all);
            return .{ .object = o };
        }
    };
}

fn walk(comptime T: type) js.NativeFn {
    return struct {
        fn f(rt: *Runtime, c: *const Call) Error!Value {
            const w = bind.ofRuntime(rt);
            const t = try bind.self(T, rt, c);
            const what: What = @enumFromInt(c.native().magic);
            if (what == .forEach) {
                if (!c.arg(0).isCallable()) return rt.throwType("parameter 1 is not of type 'Function'", .{});
                var i: usize = 0;
                while (try t.pair(i)) |p| : (i += 1) {
                    const m = rt.heap.mark();
                    defer rt.heap.release(m);
                    for (p) |x| try rt.rootValue(x);
                    _ = try rt.call(c.args[0], c.arg(1), &.{ p[1], p[0], c.this });
                }
                return .undefined;
            }
            const proto = try js.Object.create(rt, rt.realm.get(.iterator_prototype), .ordinary);
            try rt.heap.root(&proto.cell);
            try bind.putMethod(rt, proto, .{ .name = "next", .f = Iterator(T).next });
            return .{ .object = (try bind.make(Iterator(T), w, proto, .{ .world = w, .of = t, .what = what })).object };
        }
    }.f;
}

pub fn methods(comptime T: type) [5]bind.Method {
    const f = walk(T);
    return .{
        .{ .name = "entries", .f = f, .magic = @intFromEnum(What.entries) },
        .{ .name = "keys", .f = f, .magic = @intFromEnum(What.keys) },
        .{ .name = "values", .f = f, .magic = @intFromEnum(What.values) },
        .{ .name = "forEach", .f = f, .len = 1, .magic = @intFromEnum(What.forEach) },
        .{ .name = "@@iterator", .f = f, .magic = @intFromEnum(What.entries) },
    };
}

pub const Pair = struct { name: []const u8, value: []const u8 };

/// Read what a constructor takes: a sequence of pairs, or an object's own properties. The strings
/// are from `a`.
///
/// With `narrow` a character above U+00FF is an error as soon as it is met.
pub fn read(w: *World, a: std.mem.Allocator, v: Value, narrow: bool, out: *std.ArrayList(Pair)) Error!void {
    const rt = w.rt;
    if (v != .object) return rt.throwType("The provided value cannot be converted to a list of pairs", .{});
    if (try v.object.getMethod(rt, rt.sym(.iterator)) != null) {
        var items: std.ArrayList(Value) = .empty;
        defer items.deinit(rt.gpa);
        try bind.sequence(rt, v, &items);
        for (items.items) |x| {
            var two: std.ArrayList(Value) = .empty;
            defer two.deinit(rt.gpa);
            try bind.sequence(rt, x, &two);
            if (two.items.len != 2) return rt.throwType("Each pair must be a name and a value", .{});
            try out.append(a, .{ .name = try own(rt, a, two.items[0], narrow), .value = try own(rt, a, two.items[1], narrow) });
        }
        return;
    }
    var keys = try v.object.ownKeys(rt);
    defer keys.deinit(rt.gpa);
    for (keys.items) |k| {
        const p = try v.object.getOwn(rt, k) orelse continue;
        if (!p.attr.enumerable) continue;
        if (k == .symbol) return rt.throwType("A name cannot be a symbol", .{});
        const name = try own(rt, a, if (k == .index) bind.number(k.index) else Value{ .string = k.string }, narrow);
        try out.append(a, .{ .name = name, .value = try own(rt, a, try v.object.get(rt, k), narrow) });
    }
}

fn own(rt: *Runtime, a: std.mem.Allocator, v: Value, narrow: bool) Error![]const u8 {
    const t = try bind.text(rt, v);
    defer t.deinit();
    if (narrow) for (t.s) |b| if (b > 0xC3) return rt.throwType("A name or value has a character outside of ISO-8859-1", .{});
    return a.dupe(u8, t.s);
}
