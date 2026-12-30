//! Array, Array.prototype and array iterators. Everything is generic over array-likes, and
//! every loop is charged, since a script can claim a length of 2^53 - 1.
const std = @import("std");
const v = @import("../value.zig");
const obj = @import("../object.zig");
const string = @import("../string.zig");
const convert = @import("../convert.zig");
const vm = @import("../vm.zig");
const typed = @import("typed_array.zig");
const function = @import("function.zig");
const Runtime = @import("../runtime.zig").Runtime;
const Object = obj.Object;
const Call = obj.Call;
const Value = v.Value;
const Key = v.Key;
const Error = v.Error;
const Def = function.Def;
const indexKey = convert.indexKey;

const max_safe: u64 = (1 << 53) - 1;

/// Push onto an array this engine just made (no setters or holes to respect).
pub fn append(rt: *Runtime, a: *Object, x: Value) Error!void {
    if (a.array_len == std.math.maxInt(u32)) return rt.throwRange("Invalid array length", .{});
    try a.put(rt, .{ .index = a.array_len }, x, .all);
}

pub fn lengthOf(rt: *Runtime, o: *Object) Error!u64 {
    if (o.data == .array) return o.array_len;
    return rt.toLength(try o.get(rt, rt.key(.length)));
}

fn setLength(rt: *Runtime, o: *Object, n: u64) Error!void {
    if (o.data == .array and o.array_len == n and o.flags.length_writable) return;
    try o.set(rt, rt.key(.length), .num(n));
}

fn getAt(rt: *Runtime, o: *Object, i: u64) Error!Value {
    if (o.data == .array and i < o.elements.items.len and o.elements.items[@intCast(i)] != .empty) return o.elements.items[@intCast(i)];
    return o.get(rt, try indexKey(rt, i));
}

/// The element if the property exists.
fn getIf(rt: *Runtime, o: *Object, i: u64) Error!?Value {
    if (o.data == .array and i < o.elements.items.len and o.elements.items[@intCast(i)] != .empty) return o.elements.items[@intCast(i)];
    const k = try indexKey(rt, i);
    if (!try o.has(rt, k)) return null;
    return try o.get(rt, k);
}

fn setAt(rt: *Runtime, o: *Object, i: u64, x: Value) Error!void {
    try o.set(rt, try indexKey(rt, i), x);
}

fn deleteAt(rt: *Runtime, o: *Object, i: u64) Error!void {
    try o.deleteOrThrow(rt, try indexKey(rt, i));
}

fn callback(rt: *Runtime, c: *const Call) Error!Value {
    if (!c.arg(0).isCallable()) return rt.throwType("{f} is not a function", .{rt.fmtValue(c.arg(0))});
    return c.arg(0);
}

/// A relative index argument clamped to [0, len].
pub fn relative(rt: *Runtime, x: Value, len: u64, default: u64) Error!u64 {
    if (x == .undefined) return default;
    const n = try rt.toInteger(x);
    const l: f64 = @floatFromInt(len);
    return @intFromFloat(if (n < 0) @max(l + n, 0) else @min(n, l));
}

pub fn arrayCreate(rt: *Runtime, n: u64) Error!*Object {
    if (n > 0xffffffff) return rt.throwRange("Invalid array length", .{});
    const a = try rt.newArray(&.{});
    a.array_len = @intCast(n);
    return a;
}

pub fn constructor(rt: *Runtime, c: *const Call) Error!Value {
    const proto = try function.prototypeFor(rt, c.new_target orelse c.func, .array_prototype);
    const a = try rt.newArray(&.{});
    a.proto = proto;
    if (c.args.len == 1) {
        if (c.args[0] == .number) {
            const n = c.args[0].number;
            if (!(n >= 0 and n <= 4294967295 and n == @trunc(n))) return rt.throwRange("Invalid array length", .{});
            a.array_len = @intFromFloat(n);
        } else try append(rt, a, c.args[0]);
    } else {
        try a.elements.appendSlice(rt.gpa, c.args);
        a.array_len = @intCast(c.args.len);
    }
    return .{ .object = a };
}

fn speciesCreate(rt: *Runtime, o: *Object, n: u64) Error!*Object {
    if (!try convert.isArray(rt, .{ .object = o })) return arrayCreate(rt, n);
    var k = try o.get(rt, rt.key(.constructor));
    if (k.isConstructor()) {
        // Another realm's plain Array counts as this realm's.
        const r = try k.object.realmOf(rt);
        if (r != rt.realm and k.object == r.get(.array)) k = .undefined;
    }
    if (k == .object) {
        k = try k.object.get(rt, rt.sym(.species));
        if (k == .null) k = .undefined;
    }
    if (k == .undefined) return arrayCreate(rt, n);
    if (!k.isConstructor()) return rt.throwType("object.constructor[Symbol.species] is not a constructor", .{});
    return (try rt.construct(k.object, &.{.num(n)}, k.object)).object;
}

fn from(rt: *Runtime, c: *const Call) Error!Value {
    const f = c.arg(1);
    if (f != .undefined and !f.isCallable()) return rt.throwType("{f} is not a function", .{rt.fmtValue(f)});
    const items = c.arg(0);
    const method = try rt.asMethod(try rt.getV(items, rt.sym(.iterator)), rt.sym(.iterator));
    if (method) |g| {
        const a = if (c.this.isConstructor()) (try rt.construct(c.this.object, &.{}, c.this.object)).object else try rt.newArray(&.{});
        var it = try vm.Iterator.fromMethod(rt, items, g);
        var i: u64 = 0;
        while (try it.next(rt)) |x| : (i += 1) {
            fromStep(rt, a, i, x, f, c.arg(2)) catch |e| return it.fail(rt, e);
            it.release(rt);
        }
        try setLength(rt, a, i);
        return .{ .object = a };
    }
    const src = try rt.toObject(items);
    const n = try lengthOf(rt, src);
    const a = if (c.this.isConstructor()) (try rt.construct(c.this.object, &.{.num(n)}, c.this.object)).object else try arrayCreate(rt, n);
    const m = rt.heap.mark();
    var i: u64 = 0;
    while (i < n) : (i += 1) {
        try rt.tick(1);
        try fromStep(rt, a, i, try getAt(rt, src, i), f, c.arg(2));
        rt.heap.release(m);
    }
    try setLength(rt, a, n);
    return .{ .object = a };
}

fn fromStep(rt: *Runtime, a: *Object, i: u64, x: Value, f: Value, this: Value) Error!void {
    const y = if (f == .undefined) x else try rt.call(f, this, &.{ x, .num(i) });
    try a.createData(rt, try indexKey(rt, i), y);
}

fn isArrayFn(rt: *Runtime, c: *const Call) Error!Value {
    return .{ .bool = try convert.isArray(rt, c.arg(0)) };
}

fn of(rt: *Runtime, c: *const Call) Error!Value {
    const n: Value = .num(c.args.len);
    const a = if (c.this.isConstructor()) (try rt.construct(c.this.object, &.{n}, c.this.object)).object else try rt.newArray(&.{});
    for (c.args, 0..) |x, i| try a.createData(rt, try indexKey(rt, i), x);
    try setLength(rt, a, c.args.len);
    return .{ .object = a };
}

pub const statics = [_]Def{
    .{ .name = "from", .f = from, .len = 1 },
    .{ .name = "isArray", .f = isArrayFn, .len = 1 },
    .{ .name = "of", .f = of },
};

// Prototype -------------------------------------------------------------------------------

fn at(rt: *Runtime, c: *const Call) Error!Value {
    const o = try rt.toObject(c.this);
    const n = try lengthOf(rt, o);
    const r = try rt.toInteger(c.arg(0));
    const i = if (r >= 0) r else @as(f64, @floatFromInt(n)) + r;
    if (i < 0 or i >= @as(f64, @floatFromInt(n))) return .undefined;
    return getAt(rt, o, @intFromFloat(i));
}

fn concat(rt: *Runtime, c: *const Call) Error!Value {
    const o = try rt.toObject(c.this);
    const a = try speciesCreate(rt, o, 0);
    var n: u64 = 0;
    const m = rt.heap.mark();
    for (0..c.args.len + 1) |j| {
        const x: Value = if (j == 0) .{ .object = o } else c.args[j - 1];
        if (try spreadable(rt, x)) {
            const src = x.object;
            const len = try lengthOf(rt, src);
            if (n + len > max_safe) return rt.throwType("Array length exceeds the maximum", .{});
            var i: u64 = 0;
            while (i < len) : (i += 1) {
                try rt.tick(1);
                if (try getIf(rt, src, i)) |y| try a.createData(rt, try indexKey(rt, n + i), y);
                rt.heap.release(m);
            }
            n += len;
        } else {
            if (n >= max_safe) return rt.throwType("Array length exceeds the maximum", .{});
            try a.createData(rt, try indexKey(rt, n), x);
            n += 1;
        }
    }
    try setLength(rt, a, n);
    return .{ .object = a };
}

fn spreadable(rt: *Runtime, x: Value) Error!bool {
    if (x != .object) return false;
    const s = try x.object.get(rt, rt.sym(.isConcatSpreadable));
    if (s != .undefined) return rt.toBoolean(s);
    return convert.isArray(rt, x);
}

fn copyWithin(rt: *Runtime, c: *const Call) Error!Value {
    const o = try rt.toObject(c.this);
    const n = try lengthOf(rt, o);
    var to = try relative(rt, c.arg(0), n, 0);
    var src = try relative(rt, c.arg(1), n, 0);
    const end = try relative(rt, c.arg(2), n, n);
    var count = @min(end -| src, n - to);
    const back = src < to and to < src + count;
    if (back) {
        src += count;
        to += count;
    }
    const m = rt.heap.mark();
    while (count > 0) : (count -= 1) {
        try rt.tick(1);
        if (back) {
            src -= 1;
            to -= 1;
        }
        if (try getIf(rt, o, src)) |x| try setAt(rt, o, to, x) else try deleteAt(rt, o, to);
        if (!back) {
            src += 1;
            to += 1;
        }
        rt.heap.release(m);
    }
    return .{ .object = o };
}

const Each = enum(u32) { for_each, map, filter, some, every };

fn each(rt: *Runtime, c: *const Call) Error!Value {
    const how: Each = @enumFromInt(c.native().magic);
    const o = try rt.toObject(c.this);
    const n = try lengthOf(rt, o);
    const f = try callback(rt, c);
    const out: ?*Object = switch (how) {
        .map => try speciesCreate(rt, o, n),
        .filter => try speciesCreate(rt, o, 0),
        else => null,
    };
    var kept: u64 = 0;
    const m = rt.heap.mark();
    var i: u64 = 0;
    while (i < n) : (i += 1) {
        try rt.tick(1);
        defer rt.heap.release(m);
        const x = (try getIf(rt, o, i)) orelse continue;
        const r = try rt.call(f, c.arg(1), &.{ x, .num(i), .{ .object = o } });
        switch (how) {
            .for_each => {},
            .map => try out.?.createData(rt, try indexKey(rt, i), r),
            .filter => if (rt.toBoolean(r)) {
                try out.?.createData(rt, try indexKey(rt, kept), x);
                kept += 1;
            },
            .some => if (rt.toBoolean(r)) return .{ .bool = true },
            .every => if (!rt.toBoolean(r)) return .{ .bool = false },
        }
    }
    return switch (how) {
        .for_each => .undefined,
        .map, .filter => .{ .object = out.? },
        .some => .{ .bool = false },
        .every => .{ .bool = true },
    };
}

fn fill(rt: *Runtime, c: *const Call) Error!Value {
    const o = try rt.toObject(c.this);
    const n = try lengthOf(rt, o);
    var i = try relative(rt, c.arg(1), n, 0);
    const end = try relative(rt, c.arg(2), n, n);
    while (i < end) : (i += 1) {
        try rt.tick(1);
        try setAt(rt, o, i, c.arg(0));
    }
    return .{ .object = o };
}

/// Bit 0: return the index; bit 1: search from the end.
fn find(rt: *Runtime, c: *const Call) Error!Value {
    const how = c.native().magic;
    const o = try rt.toObject(c.this);
    const n = try lengthOf(rt, o);
    const f = try callback(rt, c);
    const m = rt.heap.mark();
    var j: u64 = 0;
    while (j < n) : (j += 1) {
        try rt.tick(1);
        const i = if (how & 2 != 0) n - 1 - j else j;
        const x = try getAt(rt, o, i);
        if (rt.toBoolean(try rt.call(f, c.arg(1), &.{ x, .num(i), .{ .object = o } }))) return if (how & 1 != 0) .num(i) else x;
        rt.heap.release(m);
    }
    return if (how & 1 != 0) .num(-1) else .undefined;
}

fn flat(rt: *Runtime, c: *const Call) Error!Value {
    const o = try rt.toObject(c.this);
    const n = try lengthOf(rt, o);
    const depth = if (c.arg(0) == .undefined) 1 else @max(0, try rt.toInteger(c.arg(0)));
    const a = try speciesCreate(rt, o, 0);
    var at_index: u64 = 0;
    try flatten(rt, a, o, n, &at_index, depth, null, .undefined);
    return .{ .object = a };
}

fn flatMap(rt: *Runtime, c: *const Call) Error!Value {
    const o = try rt.toObject(c.this);
    const n = try lengthOf(rt, o);
    const f = try callback(rt, c);
    const a = try speciesCreate(rt, o, 0);
    var at_index: u64 = 0;
    try flatten(rt, a, o, n, &at_index, 1, f, c.arg(1));
    return .{ .object = a };
}

fn flatten(rt: *Runtime, a: *Object, o: *Object, n: u64, to: *u64, depth: f64, f: ?Value, this: Value) Error!void {
    try rt.checkStack();
    const m = rt.heap.mark();
    var i: u64 = 0;
    while (i < n) : (i += 1) {
        try rt.tick(1);
        defer rt.heap.release(m);
        var x = (try getIf(rt, o, i)) orelse continue;
        if (f) |g| x = try rt.call(g, this, &.{ x, .num(i), .{ .object = o } });
        if (depth > 0 and try convert.isArray(rt, x)) {
            try flatten(rt, a, x.object, try lengthOf(rt, x.object), to, depth - 1, null, .undefined);
            continue;
        }
        if (to.* >= max_safe) return rt.throwType("Array length exceeds the maximum", .{});
        try a.createData(rt, try indexKey(rt, to.*), x);
        to.* += 1;
    }
}

fn includes(rt: *Runtime, c: *const Call) Error!Value {
    const o = try rt.toObject(c.this);
    const n = try lengthOf(rt, o);
    if (n == 0) return .{ .bool = false };
    var i = try relative(rt, c.arg(1), n, 0);
    const m = rt.heap.mark();
    while (i < n) : (i += 1) {
        try rt.tick(1);
        if (try rt.sameValueZero(try getAt(rt, o, i), c.arg(0))) return .{ .bool = true };
        rt.heap.release(m);
    }
    return .{ .bool = false };
}

fn indexOf(rt: *Runtime, c: *const Call) Error!Value {
    const o = try rt.toObject(c.this);
    const n = try lengthOf(rt, o);
    if (n == 0) return .num(-1);
    var i = try relative(rt, c.arg(1), n, 0);
    const m = rt.heap.mark();
    while (i < n) : (i += 1) {
        try rt.tick(1);
        if (try getIf(rt, o, i)) |x| if (try rt.strictEquals(x, c.arg(0))) return .num(i);
        rt.heap.release(m);
    }
    return .num(-1);
}

fn lastIndexOf(rt: *Runtime, c: *const Call) Error!Value {
    const o = try rt.toObject(c.this);
    const n = try lengthOf(rt, o);
    if (n == 0) return .num(-1);
    const l: f64 = @floatFromInt(n);
    const r = if (c.args.len > 1) try rt.toInteger(c.args[1]) else l - 1;
    const start = if (r >= 0) @min(r, l - 1) else l + r;
    if (start < 0) return .num(-1);
    var i: u64 = @intFromFloat(start);
    const m = rt.heap.mark();
    while (true) : (i -= 1) {
        try rt.tick(1);
        if (try getIf(rt, o, i)) |x| if (try rt.strictEquals(x, c.arg(0))) return .num(i);
        rt.heap.release(m);
        if (i == 0) return .num(-1);
    }
}

pub fn join(rt: *Runtime, c: *const Call) Error!Value {
    const o = try rt.toObject(c.this);
    const n = try lengthOf(rt, o);
    const sep = if (c.arg(0) == .undefined) try rt.charString(',') else try rt.toStr(c.arg(0));
    return joinWith(rt, o, n, sep, null);
}

fn joinWith(rt: *Runtime, o: *Object, n: u64, sep: *string.String, locale: ?[]const Value) Error!Value {
    try rt.checkStack();
    // An array inside itself joins as the empty string.
    for (rt.joining.items) |x| if (x == o) return .{ .string = rt.empty_string };
    try rt.joining.append(rt.gpa, o);
    defer _ = rt.joining.pop();
    var b: string.Builder = .init(rt);
    defer b.deinit();
    const m = rt.heap.mark();
    var i: u64 = 0;
    while (i < n) : (i += 1) {
        try rt.tick(1);
        if (i > 0) try b.string(sep);
        const x = try getAt(rt, o, i);
        if (!x.isNullish()) try b.string(try rt.toStr(if (locale) |args| try rt.invoke(x, rt.key(.toLocaleString), args) else x));
        rt.heap.release(m);
    }
    return .{ .string = try b.finish() };
}

fn toLocaleString(rt: *Runtime, c: *const Call) Error!Value {
    const o = try rt.toObject(c.this);
    return joinWith(rt, o, try lengthOf(rt, o), try rt.charString(','), &.{ c.arg(0), c.arg(1) });
}

fn toStringFn(rt: *Runtime, c: *const Call) Error!Value {
    const o = try rt.toObject(c.this);
    const f = try o.get(rt, rt.key(.join));
    if (f.isCallable()) return rt.call(f, .{ .object = o }, &.{});
    const d: Call = .{ .this = .{ .object = o }, .args = &.{}, .func = c.func };
    return @import("object.zig").toString(rt, &d);
}

fn pop(rt: *Runtime, c: *const Call) Error!Value {
    const o = try rt.toObject(c.this);
    const n = try lengthOf(rt, o);
    if (n == 0) {
        try setLength(rt, o, 0);
        return .undefined;
    }
    const x = try getAt(rt, o, n - 1);
    try deleteAt(rt, o, n - 1);
    try setLength(rt, o, n - 1);
    return x;
}

fn push(rt: *Runtime, c: *const Call) Error!Value {
    const o = try rt.toObject(c.this);
    const n = try lengthOf(rt, o);
    if (n + c.args.len > max_safe) return rt.throwType("Array length exceeds the maximum", .{});
    for (c.args, 0..) |x, i| if (!try o.appendDense(rt, n + i, x)) try setAt(rt, o, n + i, x);
    try setLength(rt, o, n + c.args.len);
    return .num(n + c.args.len);
}

fn reduce(rt: *Runtime, c: *const Call) Error!Value {
    const right = c.native().magic == 1;
    const o = try rt.toObject(c.this);
    const n = try lengthOf(rt, o);
    const f = try callback(rt, c);
    var acc: ?Value = if (c.args.len > 1) c.args[1] else null;
    const m = rt.heap.mark();
    var j: u64 = 0;
    while (j < n) : (j += 1) {
        try rt.tick(1);
        const i = if (right) n - 1 - j else j;
        const x = (try getIf(rt, o, i)) orelse continue;
        acc = if (acc) |a| try rt.call(f, .undefined, &.{ a, x, .num(i), .{ .object = o } }) else x;
        rt.heap.release(m);
        try rt.rootValue(acc.?);
    }
    return acc orelse rt.throwType("Reduce of empty array with no initial value", .{});
}

fn reverse(rt: *Runtime, c: *const Call) Error!Value {
    const o = try rt.toObject(c.this);
    const n = try lengthOf(rt, o);
    const m = rt.heap.mark();
    var i: u64 = 0;
    while (i < n / 2) : (i += 1) {
        try rt.tick(1);
        const j = n - 1 - i;
        const a = try getIf(rt, o, i);
        const b = try getIf(rt, o, j);
        if (b) |x| try setAt(rt, o, i, x) else if (a != null) try deleteAt(rt, o, i);
        if (a) |x| try setAt(rt, o, j, x) else if (b != null) try deleteAt(rt, o, j);
        rt.heap.release(m);
    }
    return .{ .object = o };
}

fn shift(rt: *Runtime, c: *const Call) Error!Value {
    const o = try rt.toObject(c.this);
    const n = try lengthOf(rt, o);
    if (n == 0) {
        try setLength(rt, o, 0);
        return .undefined;
    }
    const first = try getAt(rt, o, 0);
    // A plain dense array moves as one block.
    if (o.data == .array and o.elements.items.len == n and o.flags.extensible and o.flags.length_writable and !hasHoles(o))
    {
        try rt.tick(n / 16);
        _ = o.elements.orderedRemove(0);
        o.array_len -= 1;
        return first;
    }
    try move(rt, o, 1, 0, n - 1);
    try deleteAt(rt, o, n - 1);
    try setLength(rt, o, n - 1);
    return first;
}

fn hasHoles(o: *Object) bool {
    for (o.elements.items) |x| if (x == .empty) return true;
    return false;
}

/// Move `count` elements from `src` to `to`, holes included.
fn move(rt: *Runtime, o: *Object, src: u64, to: u64, count: u64) Error!void {
    const m = rt.heap.mark();
    var j: u64 = 0;
    while (j < count) : (j += 1) {
        try rt.tick(1);
        const i = if (to > src) count - 1 - j else j;
        if (try getIf(rt, o, src + i)) |x| try setAt(rt, o, to + i, x) else try deleteAt(rt, o, to + i);
        rt.heap.release(m);
    }
}

fn unshift(rt: *Runtime, c: *const Call) Error!Value {
    const o = try rt.toObject(c.this);
    const n = try lengthOf(rt, o);
    const k = c.args.len;
    if (k > 0) {
        if (n + k > max_safe) return rt.throwType("Array length exceeds the maximum", .{});
        try move(rt, o, 0, k, n);
        for (c.args, 0..) |x, i| try setAt(rt, o, i, x);
    }
    try setLength(rt, o, n + k);
    return .num(n + k);
}

fn slice(rt: *Runtime, c: *const Call) Error!Value {
    const o = try rt.toObject(c.this);
    const n = try lengthOf(rt, o);
    var i = try relative(rt, c.arg(0), n, 0);
    const end = try relative(rt, c.arg(1), n, n);
    const a = try speciesCreate(rt, o, end -| i);
    var to: u64 = 0;
    const m = rt.heap.mark();
    while (i < end) : (i += 1) {
        try rt.tick(1);
        if (try getIf(rt, o, i)) |x| try a.createData(rt, try indexKey(rt, to), x);
        to += 1;
        rt.heap.release(m);
    }
    try setLength(rt, a, to);
    return .{ .object = a };
}

fn spliceCount(rt: *Runtime, c: *const Call, n: u64, start: u64) Error!u64 {
    if (c.args.len == 0) return 0;
    if (c.args.len == 1) return n - start;
    const d = try rt.toInteger(c.args[1]);
    return @intFromFloat(std.math.clamp(d, 0, @as(f64, @floatFromInt(n - start))));
}

fn splice(rt: *Runtime, c: *const Call) Error!Value {
    const o = try rt.toObject(c.this);
    const n = try lengthOf(rt, o);
    const start = try relative(rt, c.arg(0), n, 0);
    const items = if (c.args.len > 2) c.args[2..] else &.{};
    const del = try spliceCount(rt, c, n, start);
    if (n - del + items.len > max_safe) return rt.throwType("Array length exceeds the maximum", .{});
    const a = try speciesCreate(rt, o, del);
    const m = rt.heap.mark();
    var i: u64 = 0;
    while (i < del) : (i += 1) {
        try rt.tick(1);
        if (try getIf(rt, o, start + i)) |x| try a.createData(rt, try indexKey(rt, i), x);
        rt.heap.release(m);
    }
    try setLength(rt, a, del);
    if (items.len != del) try move(rt, o, start + del, start + items.len, n - del - start);
    if (items.len < del) {
        i = n;
        while (i > n - del + items.len) {
            i -= 1;
            try rt.tick(1);
            try deleteAt(rt, o, i);
        }
    }
    for (items, 0..) |x, j| try setAt(rt, o, start + j, x);
    try setLength(rt, o, n - del + items.len);
    return .{ .object = a };
}

/// Merge sort: stable, and safe with a comparator that lies.
pub fn sortValues(rt: *Runtime, list: []Value, cmp: Value) Error!void {
    if (list.len < 2) return;
    const tmp = try rt.gpa.alloc(Value, list.len);
    defer rt.gpa.free(tmp);
    var width: usize = 1;
    while (width < list.len) : (width *|= 2) {
        var lo: usize = 0;
        while (lo < list.len) : (lo += width * 2) {
            const mid = @min(lo + width, list.len);
            const hi = @min(mid + width, list.len);
            var i = lo;
            var j = mid;
            for (tmp[lo..hi]) |*out| {
                const right = i >= mid or (j < hi and try order(rt, list[i], list[j], cmp) > 0);
                out.* = if (right) list[j] else list[i];
                if (right) j += 1 else i += 1;
            }
            if (lo + width * 2 < lo) break;
        }
        @memcpy(list, tmp);
    }
}

fn order(rt: *Runtime, a: Value, b: Value, cmp: Value) Error!f64 {
    try rt.tick(1);
    if (a == .undefined or b == .undefined)
        return @floatFromInt(@as(i32, @intFromBool(a == .undefined)) - @as(i32, @intFromBool(b == .undefined)));
    const m = rt.heap.mark();
    defer rt.heap.release(m);
    if (cmp != .undefined) {
        const r = try rt.toNumber(try rt.call(cmp, .undefined, &.{ a, b }));
        return if (r != r) 0 else r;
    }
    const x = try rt.toStr(a);
    const y = try rt.toStr(b);
    try rt.tick(@min(x.len, y.len) / 4);
    return switch ((try x.view(rt)).order(try y.view(rt))) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
}

fn collect(rt: *Runtime, o: *Object, n: u64, skip_holes: bool) Error!std.ArrayList(Value) {
    var list: std.ArrayList(Value) = .empty;
    errdefer list.deinit(rt.gpa);
    var i: u64 = 0;
    while (i < n) : (i += 1) {
        try rt.tick(1);
        if (skip_holes) {
            if (try getIf(rt, o, i)) |x| try list.append(rt.gpa, x);
        } else try list.append(rt.gpa, try getAt(rt, o, i));
    }
    return list;
}

fn sort(rt: *Runtime, c: *const Call) Error!Value {
    const f = c.arg(0);
    if (f != .undefined and !f.isCallable()) return rt.throwType("The comparison function must be either a function or undefined", .{});
    const o = try rt.toObject(c.this);
    const n = try lengthOf(rt, o);
    if (n < 2) return .{ .object = o };
    var list = try collect(rt, o, n, true);
    defer list.deinit(rt.gpa);
    try sortValues(rt, list.items, f);
    for (list.items, 0..) |x, i| try setAt(rt, o, i, x);
    var i: u64 = list.items.len;
    while (i < n) : (i += 1) {
        try rt.tick(1);
        try deleteAt(rt, o, i);
    }
    return .{ .object = o };
}

fn toReversed(rt: *Runtime, c: *const Call) Error!Value {
    const o = try rt.toObject(c.this);
    const n = try lengthOf(rt, o);
    const a = try arrayCreate(rt, n);
    var i: u64 = 0;
    while (i < n) : (i += 1) {
        try rt.tick(1);
        try a.createData(rt, .{ .index = @intCast(i) }, try getAt(rt, o, n - 1 - i));
    }
    return .{ .object = a };
}

fn toSorted(rt: *Runtime, c: *const Call) Error!Value {
    const f = c.arg(0);
    if (f != .undefined and !f.isCallable()) return rt.throwType("The comparison function must be either a function or undefined", .{});
    const o = try rt.toObject(c.this);
    const n = try lengthOf(rt, o);
    _ = try arrayCreate(rt, n);
    var list = try collect(rt, o, n, false);
    defer list.deinit(rt.gpa);
    try sortValues(rt, list.items, f);
    return .{ .object = try rt.newArray(list.items) };
}

fn toSpliced(rt: *Runtime, c: *const Call) Error!Value {
    const o = try rt.toObject(c.this);
    const n = try lengthOf(rt, o);
    const start = try relative(rt, c.arg(0), n, 0);
    const items = if (c.args.len > 2) c.args[2..] else &.{};
    const del = try spliceCount(rt, c, n, start);
    const total = n - del + items.len;
    if (total > max_safe) return rt.throwType("Array length exceeds the maximum", .{});
    const a = try arrayCreate(rt, total);
    a.array_len = 0;
    var i: u64 = 0;
    while (i < start) : (i += 1) {
        try rt.tick(1);
        try append(rt, a, try getAt(rt, o, i));
    }
    for (items) |x| try append(rt, a, x);
    i = start + del;
    while (i < n) : (i += 1) {
        try rt.tick(1);
        try append(rt, a, try getAt(rt, o, i));
    }
    return .{ .object = a };
}

fn with(rt: *Runtime, c: *const Call) Error!Value {
    const o = try rt.toObject(c.this);
    const n = try lengthOf(rt, o);
    const r = try rt.toInteger(c.arg(0));
    const l: f64 = @floatFromInt(n);
    const idx = if (r >= 0) r else l + r;
    if (idx < 0 or idx >= l) return rt.throwRange("Invalid index", .{});
    const a = try arrayCreate(rt, n);
    a.array_len = 0;
    var i: u64 = 0;
    while (i < n) : (i += 1) {
        try rt.tick(1);
        try append(rt, a, if (@as(f64, @floatFromInt(i)) == idx) c.arg(1) else try getAt(rt, o, i));
    }
    return .{ .object = a };
}

// Iterators -------------------------------------------------------------------------------

fn iterate(rt: *Runtime, c: *const Call) Error!Value {
    const o = try rt.toObject(c.this);
    return .{ .object = try Object.create(rt, rt.realm.get(.array_iterator_prototype), .{ .array_iter = .{ .target = o, .kind = @enumFromInt(c.native().magic) } }) };
}

pub fn iteratorNext(rt: *Runtime, c: *const Call) Error!Value {
    if (c.this != .object or c.this.object.data != .array_iter) return rt.throwType("next method called on incompatible receiver {f}", .{rt.fmtValue(c.this)});
    const x = try iteratorStep(rt, c.this.object);
    return rt.iterResult(x orelse .undefined, x == null);
}

/// The next value of an array iterator, or null at its end.
pub fn iteratorStep(rt: *Runtime, iterator: *Object) Error!?Value {
    const it = &iterator.data.array_iter;
    const o = it.target orelse return null;
    // Reading the length may re-enter `next`; the index is the one from before that.
    const i = it.index;
    const n: u64 = if (o.data == .typed_array)
        typed.length(o.data.typed_array) orelse return rt.throwType("Cannot perform %ArrayIteratorPrototype%.next on a detached ArrayBuffer", .{})
    else
        try lengthOf(rt, o);
    if (i >= n) {
        it.target = null;
        return null;
    }
    it.index = i + 1;
    return switch (it.kind) {
        .keys => .num(i),
        .values => try getAt(rt, o, i),
        .entries => .{ .object = try rt.newArray(&.{ .num(i), try getAt(rt, o, i) }) },
    };
}

pub const methods = [_]Def{
    .{ .name = "at", .f = at, .len = 1 },
    .{ .name = "concat", .f = concat, .len = 1 },
    .{ .name = "copyWithin", .f = copyWithin, .len = 2 },
    .{ .name = "entries", .f = iterate, .magic = @intFromEnum(obj.IterKind.entries) },
    .{ .name = "every", .f = each, .len = 1, .magic = @intFromEnum(Each.every) },
    .{ .name = "fill", .f = fill, .len = 1 },
    .{ .name = "filter", .f = each, .len = 1, .magic = @intFromEnum(Each.filter) },
    .{ .name = "find", .f = find, .len = 1, .magic = 0 },
    .{ .name = "findIndex", .f = find, .len = 1, .magic = 1 },
    .{ .name = "findLast", .f = find, .len = 1, .magic = 2 },
    .{ .name = "findLastIndex", .f = find, .len = 1, .magic = 3 },
    .{ .name = "flat", .f = flat },
    .{ .name = "flatMap", .f = flatMap, .len = 1 },
    .{ .name = "forEach", .f = each, .len = 1, .magic = @intFromEnum(Each.for_each) },
    .{ .name = "includes", .f = includes, .len = 1 },
    .{ .name = "indexOf", .f = indexOf, .len = 1 },
    .{ .name = "join", .f = join, .len = 1 },
    .{ .name = "keys", .f = iterate, .magic = @intFromEnum(obj.IterKind.keys) },
    .{ .name = "lastIndexOf", .f = lastIndexOf, .len = 1 },
    .{ .name = "map", .f = each, .len = 1, .magic = @intFromEnum(Each.map) },
    .{ .name = "pop", .f = pop },
    .{ .name = "push", .f = push, .len = 1 },
    .{ .name = "reduce", .f = reduce, .len = 1, .magic = 0 },
    .{ .name = "reduceRight", .f = reduce, .len = 1, .magic = 1 },
    .{ .name = "reverse", .f = reverse },
    .{ .name = "shift", .f = shift },
    .{ .name = "slice", .f = slice, .len = 2 },
    .{ .name = "some", .f = each, .len = 1, .magic = @intFromEnum(Each.some) },
    .{ .name = "sort", .f = sort, .len = 1 },
    .{ .name = "splice", .f = splice, .len = 2 },
    .{ .name = "toLocaleString", .f = toLocaleString },
    .{ .name = "toReversed", .f = toReversed },
    .{ .name = "toSorted", .f = toSorted, .len = 1 },
    .{ .name = "toSpliced", .f = toSpliced, .len = 2 },
    .{ .name = "toString", .f = toStringFn },
    .{ .name = "unshift", .f = unshift, .len = 1 },
    .{ .name = "values", .f = iterate, .magic = @intFromEnum(obj.IterKind.values) },
    .{ .name = "with", .f = with, .len = 2 },
};
