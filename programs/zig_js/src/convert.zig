//! Abstract operations of ECMA-262 section 7: conversions and comparisons. Exposed as
//! methods of `Runtime`.
const std = @import("std");
const v = @import("value.zig");
const string = @import("string.zig");
const number = @import("number.zig");
const bigint = @import("bigint.zig");
const function = @import("builtins/function.zig");
const Runtime = @import("runtime.zig").Runtime;
const Object = @import("object.zig").Object;
const String = string.String;
const BigInt = bigint.BigInt;
const Value = v.Value;
const Key = v.Key;
const Error = v.Error;

pub const Hint = enum { default, number, string };

pub fn toPrimitive(rt: *Runtime, x: Value, hint: Hint) Error!Value {
    if (x != .object) return x;
    const o = x.object;
    if (try o.getMethod(rt, rt.sym(.toPrimitive))) |f| {
        const h: Value = .{ .string = rt.atom(switch (hint) {
            .default => .default,
            .number => .number,
            .string => .string,
        }) };
        const r = try rt.call(.{ .object = f }, x, &.{h});
        if (r == .object) return rt.throwType("Cannot convert object to primitive value", .{});
        return r;
    }
    const order: [2]Key = if (hint == .string)
        .{ rt.key(.toString), rt.key(.valueOf) }
    else
        .{ rt.key(.valueOf), rt.key(.toString) };
    for (order) |k| {
        const f = try o.get(rt, k);
        if (!f.isCallable()) continue;
        const r = try rt.call(f, x, &.{});
        if (r != .object) return r;
    }
    return rt.throwType("Cannot convert object to primitive value", .{});
}

pub fn toBoolean(_: *Runtime, x: Value) bool {
    return switch (x) {
        .undefined, .null => false,
        .bool => |b| b,
        .number => |n| n == n and n != 0,
        .string => |s| s.len != 0,
        .bigint => |b| !b.isZero(),
        .symbol => true,
        .object => |o| !o.flags.html_dda,
        else => false,
    };
}

pub fn toNumber(rt: *Runtime, x: Value) Error!f64 {
    return switch (x) {
        .number => |n| n,
        .undefined => std.math.nan(f64),
        .null => 0,
        .bool => |b| if (b) 1 else 0,
        .string => |s| blk: {
            try rt.tick(s.len / 2);
            break :blk try number.fromString(rt.gpa, try s.view(rt));
        },
        .symbol => rt.throwType("Cannot convert a Symbol value to a number", .{}),
        .bigint => rt.throwType("Cannot convert a BigInt value to a number", .{}),
        .object => toNumber(rt, try toPrimitive(rt, x, .number)),
        else => std.math.nan(f64),
    };
}

/// A number or a BigInt value.
pub fn toNumeric(rt: *Runtime, x: Value) Error!Value {
    if (x == .number) return x;
    const p = try toPrimitive(rt, x, .number);
    if (p == .bigint) return p;
    return .{ .number = try toNumber(rt, p) };
}

/// ToIntegerOrInfinity.
pub fn toInteger(rt: *Runtime, x: Value) Error!f64 {
    const n = try toNumber(rt, x);
    if (n != n) return 0;
    return @trunc(n) + 0.0;
}

/// ToLength: 0 to 2^53 - 1.
pub fn toLength(rt: *Runtime, x: Value) Error!u64 {
    const n = try toInteger(rt, x);
    if (n <= 0) return 0;
    return @intFromFloat(@min(n, 9007199254740991.0));
}

pub fn toIndex(rt: *Runtime, x: Value) Error!u64 {
    const n = try toInteger(rt, x);
    if (n < 0 or n > 9007199254740991.0) return rt.throwRange("Invalid index", .{});
    return @intFromFloat(n);
}

pub fn toUint32(rt: *Runtime, x: Value) Error!u32 {
    return number.toUint32(try toNumber(rt, x));
}

pub fn toInt32(rt: *Runtime, x: Value) Error!i32 {
    return number.toInt32(try toNumber(rt, x));
}

/// ToString. The result is rooted in temps when it is new.
pub fn toStr(rt: *Runtime, x: Value) Error!*String {
    return switch (x) {
        .string => |s| s,
        .undefined => rt.atom(.undefined),
        .null => rt.atom(.null),
        .bool => |b| rt.atom(if (b) .true else .false),
        .number => |n| rt.numberString(n),
        .bigint => |b| bigint.toString(rt, b, 10),
        .symbol => rt.throwType("Cannot convert a Symbol value to a string", .{}),
        .object => toStr(rt, try toPrimitive(rt, x, .string)),
        else => rt.empty_string,
    };
}

pub fn toKey(rt: *Runtime, x: Value) Error!Key {
    switch (x) {
        .string => |s| return rt.toKeyString(s),
        .symbol => |s| return .{ .symbol = s },
        .number => |n| if (n >= 0 and n < 4294967295.0 and n == @trunc(n)) return .{ .index = @intFromFloat(n) },
        .object => return toKey(rt, try toPrimitive(rt, x, .string)),
        else => {},
    }
    return rt.toKeyString(try toStr(rt, x));
}

/// A key for an integer that may exceed the array index range.
pub fn indexKey(rt: *Runtime, i: u64) Error!Key {
    if (i < 0xffffffff) return .{ .index = @intCast(i) };
    return toKey(rt, .{ .number = @floatFromInt(i) });
}

pub fn toObject(rt: *Runtime, x: Value) Error!*Object {
    const r = rt.realm;
    return switch (x) {
        .object => |o| o,
        .undefined, .null => rt.throwType("Cannot convert undefined or null to object", .{}),
        .string => |s| Object.create(rt, r.get(.string_prototype), .{ .string = s }),
        .number => |n| Object.create(rt, r.get(.number_prototype), .{ .number = n }),
        .bool => |b| Object.create(rt, r.get(.boolean_prototype), .{ .boolean = b }),
        .symbol => |s| Object.create(rt, r.get(.symbol_prototype), .{ .symbol = s }),
        .bigint => |b| Object.create(rt, r.get(.bigint_prototype), .{ .bigint = b }),
        else => unreachable,
    };
}

pub fn strictEquals(rt: *Runtime, a: Value, b: Value) Error!bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .number => |x| x == b.number,
        .string => |x| string.eql(rt, x, b.string),
        .bool => |x| x == b.bool,
        .object => |x| x == b.object,
        .symbol => |x| x == b.symbol,
        .bigint => |x| blk: {
            try rt.tick(x.limbs.len / 4);
            break :blk x.eql(b.bigint);
        },
        else => true,
    };
}

pub fn sameValueZero(rt: *Runtime, a: Value, b: Value) Error!bool {
    if (a == .number and b == .number) return a.number == b.number or (a.number != a.number and b.number != b.number);
    return strictEquals(rt, a, b);
}

pub fn sameValue(rt: *Runtime, a: Value, b: Value) Error!bool {
    if (a == .number and b == .number) {
        const x = a.number;
        const y = b.number;
        if (x != x) return y != y;
        return x == y and std.math.signbit(x) == std.math.signbit(y);
    }
    return strictEquals(rt, a, b);
}

fn isNullishLike(x: Value) bool {
    return x.isNullish() or (x == .object and x.object.flags.html_dda);
}

pub fn looseEquals(rt: *Runtime, a: Value, b: Value) Error!bool {
    if (std.meta.activeTag(a) == std.meta.activeTag(b)) return strictEquals(rt, a, b);
    if (a.isNullish()) return isNullishLike(b);
    if (b.isNullish()) return isNullishLike(a);
    if (a == .object) return looseEquals(rt, try toPrimitive(rt, a, .default), b);
    if (b == .object) return looseEquals(rt, a, try toPrimitive(rt, b, .default));
    if (a == .bool) return looseEquals(rt, .{ .number = if (a.bool) 1 else 0 }, b);
    if (b == .bool) return looseEquals(rt, a, .{ .number = if (b.bool) 1 else 0 });
    if (a == .symbol or b == .symbol) return false;
    if (a == .bigint) {
        if (b == .string) {
            const n = (try bigint.fromString(rt, try b.string.view(rt))) orelse return false;
            return n.eql(a.bigint);
        }
        return (try bigint.orderFloat(rt, a.bigint, b.number)) == .eq;
    }
    if (b == .bigint) return looseEquals(rt, b, a);
    // One is a number and the other a string.
    return try toNumber(rt, a) == try toNumber(rt, b);
}

/// a < b, or null when undefined (NaN). `left_first` fixes the conversion order.
pub fn less(rt: *Runtime, a: Value, b: Value, left_first: bool) Error!?bool {
    var x = a;
    var y = b;
    if (left_first) {
        x = try toPrimitive(rt, a, .number);
        y = try toPrimitive(rt, b, .number);
    } else {
        y = try toPrimitive(rt, b, .number);
        x = try toPrimitive(rt, a, .number);
    }
    if (x == .string and y == .string) try rt.tick(@min(x.string.len, y.string.len) / 4);
    if (x == .bigint) try rt.tick(x.bigint.limbs.len / 4);
    if (x == .string and y == .string) return (try x.string.view(rt)).order(try y.string.view(rt)) == .lt;
    if (x == .bigint and y == .string) {
        const n = (try bigint.fromString(rt, try y.string.view(rt))) orelse return null;
        return x.bigint.toConst().order(n.toConst()) == .lt;
    }
    if (x == .string and y == .bigint) {
        const n = (try bigint.fromString(rt, try x.string.view(rt))) orelse return null;
        return n.toConst().order(y.bigint.toConst()) == .lt;
    }
    x = try toNumeric(rt, x);
    y = try toNumeric(rt, y);
    if (x == .bigint) {
        if (y == .bigint) return x.bigint.toConst().order(y.bigint.toConst()) == .lt;
        return ((try bigint.orderFloat(rt, x.bigint, y.number)) orelse return null) == .lt;
    }
    if (y == .bigint) return ((try bigint.orderFloat(rt, y.bigint, x.number)) orelse return null) == .gt;
    if (x.number != x.number or y.number != y.number) return null;
    return x.number < y.number;
}

pub fn typeOf(rt: *Runtime, x: Value) *String {
    return rt.atom(switch (x) {
        .undefined => .undefined,
        .null => .object,
        .bool => .boolean,
        .number => .number,
        .string => .string,
        .symbol => .symbol,
        .bigint => .bigint,
        .object => |o| if (o.flags.html_dda) .undefined else if (o.flags.callable) .function else .object,
        else => .undefined,
    });
}

pub fn isArray(rt: *Runtime, x: Value) Error!bool {
    if (x != .object) return false;
    var o = x.object;
    while (o.data == .proxy) {
        o = o.data.proxy.target orelse return rt.throwType("Cannot perform 'IsArray' on a proxy that has been revoked", .{});
        try rt.tick(1);
    }
    return o.data == .array;
}

pub fn instanceOf(rt: *Runtime, x: Value, c: Value) Error!bool {
    if (c != .object) return rt.throwType("Right-hand side of 'instanceof' is not an object", .{});
    const own = try rt.instance_cache.load(rt, c.object, rt.sym(.hasInstance));
    if (own == .object and own.object.data == .native and own.object.data.native.f == function.hasInstance and own.object.data.native.realm == rt.realm) {
        try rt.tick(1);
        return ordinaryHasInstance(rt, c, x);
    }
    if (!own.isNullish() and !own.isCallable()) return rt.throwType("Symbol.hasInstance is not a function", .{});
    if (if (own == .object) own.object else null) |f|
        return rt.toBoolean(try rt.call(.{ .object = f }, c, &.{x}));
    if (!c.isCallable()) return rt.throwType("Right-hand side of 'instanceof' is not callable", .{});
    return ordinaryHasInstance(rt, c, x);
}

pub fn ordinaryHasInstance(rt: *Runtime, c: Value, x: Value) Error!bool {
    if (!c.isCallable()) return false;
    if (c.object.data == .bound) {
        try rt.checkStack();
        return instanceOf(rt, x, .{ .object = c.object.data.bound.target });
    }
    if (x != .object) return false;
    const p = try rt.prototype_cache.load(rt, c.object, rt.key(.prototype));
    if (p != .object) return rt.throwType("Function has non-object prototype in instanceof check", .{});
    var o = x.object;
    while (try o.getProto(rt)) |q| : (o = q) {
        if (q == p.object) return true;
        try rt.tick(1);
    }
    return false;
}

/// SpeciesConstructor.
pub fn speciesConstructor(rt: *Runtime, o: *Object, default: *Object) Error!*Object {
    const c = try o.get(rt, rt.key(.constructor));
    if (c == .undefined) return default;
    if (c != .object) return rt.throwType("object.constructor is not an object", .{});
    const s = try c.object.get(rt, rt.sym(.species));
    if (s.isNullish()) return default;
    if (!s.isConstructor()) return rt.throwType("object.constructor[Symbol.species] is not a constructor", .{});
    return s.object;
}
