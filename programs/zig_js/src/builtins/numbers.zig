//! Number, BigInt, Math, and the numeric globals.
const std = @import("std");
const intl = @import("../intl/number.zig");
const v = @import("../value.zig");
const obj = @import("../object.zig");
const string = @import("../string.zig");
const number = @import("../number.zig");
const bigint = @import("../bigint.zig");
const vm = @import("../vm.zig");
const typed = @import("typed_array.zig");
const function = @import("function.zig");
const Runtime = @import("../runtime.zig").Runtime;
const Object = obj.Object;
const Call = obj.Call;
const Value = v.Value;
const Error = v.Error;
const Def = function.Def;

pub fn constructor(rt: *Runtime, c: *const Call) Error!Value {
    var n: f64 = 0;
    if (c.args.len > 0) {
        const p = try rt.toNumeric(c.args[0]);
        n = if (p == .bigint) bigint.toFloat(p.bigint) else p.number;
    }
    const nt = c.new_target orelse return .{ .number = n };
    return .{ .object = try Object.create(rt, try function.prototypeFor(rt, nt, .number_prototype), .{ .number = n }) };
}

fn self(rt: *Runtime, c: *const Call) Error!f64 {
    if (c.this == .number) return c.this.number;
    if (c.this == .object and c.this.object.data == .number) return c.this.object.data.number;
    return rt.throwType("Number.prototype method requires that 'this' be a Number", .{});
}

const Test = enum(u32) { finite, integer, nan, safe };

fn testNumber(_: *Runtime, c: *const Call) Error!Value {
    if (c.arg(0) != .number) return .{ .bool = false };
    const n = c.arg(0).number;
    return .{ .bool = switch (@as(Test, @enumFromInt(c.native().magic))) {
        .finite => std.math.isFinite(n),
        .integer => std.math.isFinite(n) and n == @trunc(n),
        .nan => n != n,
        .safe => n == @trunc(n) and @abs(n) <= 9007199254740991,
    } };
}

pub const statics = [_]Def{
    .{ .name = "isFinite", .f = testNumber, .len = 1, .magic = @intFromEnum(Test.finite) },
    .{ .name = "isInteger", .f = testNumber, .len = 1, .magic = @intFromEnum(Test.integer) },
    .{ .name = "isNaN", .f = testNumber, .len = 1, .magic = @intFromEnum(Test.nan) },
    .{ .name = "isSafeInteger", .f = testNumber, .len = 1, .magic = @intFromEnum(Test.safe) },
};
pub const constants = .{
    .{ "EPSILON", std.math.floatEps(f64) },
    .{ "MAX_SAFE_INTEGER", 9007199254740991.0 },
    .{ "MAX_VALUE", std.math.floatMax(f64) },
    .{ "MIN_SAFE_INTEGER", -9007199254740991.0 },
    .{ "MIN_VALUE", std.math.floatTrueMin(f64) },
    .{ "NaN", std.math.nan(f64) },
    .{ "NEGATIVE_INFINITY", -std.math.inf(f64) },
    .{ "POSITIVE_INFINITY", std.math.inf(f64) },
};

const Format = enum(u32) { exponential, fixed, precision };

fn format(rt: *Runtime, c: *const Call) Error!Value {
    const how: Format = @enumFromInt(c.native().magic);
    const x = try self(rt, c);
    const d = try rt.toInteger(c.arg(0));
    const none = c.arg(0) == .undefined;
    if (how != .fixed and (!std.math.isFinite(x) or (how == .precision and none))) return .{ .string = try rt.numberString(x) };
    if (d < @as(f64, if (how == .precision) 1 else 0) or d > 100) return rt.throwRange("digits argument must be between 0 and 100", .{});
    if (!std.math.isFinite(x) or (how == .fixed and @abs(x) >= 1e21)) return .{ .string = try rt.numberString(x) };
    var buf: [160]u8 = undefined;
    const n: i32 = @intFromFloat(d);
    return .{ .string = try string.fromLatin1(rt, switch (how) {
        .exponential => number.toExponential(&buf, x, if (none) null else n),
        .fixed => number.toFixed(&buf, x, n),
        .precision => number.toPrecision(&buf, x, n),
    }) };
}

fn radixArg(rt: *Runtime, x: Value) Error!u8 {
    if (x == .undefined) return 10;
    const r = try rt.toInteger(x);
    if (r < 2 or r > 36) return rt.throwRange("toString() radix must be between 2 and 36", .{});
    return @intFromFloat(r);
}

fn toString(rt: *Runtime, c: *const Call) Error!Value {
    const x = try self(rt, c);
    const r = try radixArg(rt, c.arg(0));
    if (r == 10) return .{ .string = try rt.numberString(x) };
    var buf: [2300]u8 = undefined;
    return .{ .string = try string.fromLatin1(rt, number.toRadix(&buf, x, r)) };
}

fn toLocaleString(rt: *Runtime, c: *const Call) Error!Value {
    return intl.toLocaleString(rt, .{ .number = try self(rt, c) }, c.arg(0), c.arg(1));
}

fn valueOf(rt: *Runtime, c: *const Call) Error!Value {
    return .{ .number = try self(rt, c) };
}

pub const methods = [_]Def{
    .{ .name = "toExponential", .f = format, .len = 1, .magic = @intFromEnum(Format.exponential) },
    .{ .name = "toFixed", .f = format, .len = 1, .magic = @intFromEnum(Format.fixed) },
    .{ .name = "toLocaleString", .f = toLocaleString },
    .{ .name = "toPrecision", .f = format, .len = 1, .magic = @intFromEnum(Format.precision) },
    .{ .name = "toString", .f = toString, .len = 1 },
    .{ .name = "valueOf", .f = valueOf },
};

// Globals ---------------------------------------------------------------------------------

fn parseFloat(rt: *Runtime, c: *const Call) Error!Value {
    const s = try rt.toStr(c.arg(0));
    try rt.tick(s.len / 2);
    return .{ .number = try number.parseFloatPrefix(rt.gpa, try s.view(rt)) };
}

fn parseInt(rt: *Runtime, c: *const Call) Error!Value {
    const s = try rt.toStr(c.arg(0));
    try rt.heap.root(&s.cell);
    var r = try rt.toInt32(c.arg(1));
    try rt.tick(s.len / 2);
    var w = number.trim(try s.view(rt));
    var sign: f64 = 1;
    if (w.len() > 0 and (w.at(0) == '+' or w.at(0) == '-')) {
        if (w.at(0) == '-') sign = -1;
        w = w.slice(1, w.len());
    }
    if (r != 0 and (r < 2 or r > 36)) return .nan;
    if ((r == 0 or r == 16) and w.len() >= 2 and w.at(0) == '0' and w.at(1) | 0x20 == 'x') {
        w = w.slice(2, w.len());
        r = 16;
    }
    if (r == 0) r = 10;
    var n: usize = 0;
    while (n < w.len() and (number.digit(w.at(n)) orelse 99) < r) n += 1;
    if (n == 0) return .nan;
    return .{ .number = sign * number.parseRadix(w.slice(0, n), @intCast(r)) };
}

fn globalTest(rt: *Runtime, c: *const Call) Error!Value {
    const n = try rt.toNumber(c.arg(0));
    return .{ .bool = if (c.native().magic == 0) n != n else std.math.isFinite(n) };
}

pub const parsers = [_]Def{
    .{ .name = "parseFloat", .f = parseFloat, .len = 1 },
    .{ .name = "parseInt", .f = parseInt, .len = 2 },
};
pub const globals = [_]Def{
    .{ .name = "isNaN", .f = globalTest, .len = 1, .magic = 0 },
    .{ .name = "isFinite", .f = globalTest, .len = 1, .magic = 1 },
};

// BigInt ----------------------------------------------------------------------------------

pub fn bigintConstructor(rt: *Runtime, c: *const Call) Error!Value {
    if (c.new_target != null) return rt.throwType("BigInt is not a constructor", .{});
    const p = try rt.toPrimitive(c.arg(0), .number);
    if (p != .number) return .{ .bigint = try typed.toBigInt(rt, p) };
    const n = p.number;
    if (!std.math.isFinite(n) or n != @trunc(n))
        return rt.throwRange("The number {f} cannot be converted to a BigInt because it is not an integer", .{rt.fmtValue(p)});
    return .{ .bigint = try bigint.fromFloat(rt, n) };
}

fn wrap(rt: *Runtime, c: *const Call) Error!Value {
    const bits = try rt.toIndex(c.arg(0));
    return .{ .bigint = try bigint.wrap(rt, try typed.toBigInt(rt, c.arg(1)), bits, c.native().magic == 1) };
}

fn thisBig(rt: *Runtime, c: *const Call) Error!*bigint.BigInt {
    if (c.this == .bigint) return c.this.bigint;
    if (c.this == .object and c.this.object.data == .bigint) return c.this.object.data.bigint;
    return rt.throwType("BigInt.prototype method requires that 'this' be a BigInt", .{});
}

fn bigToString(rt: *Runtime, c: *const Call) Error!Value {
    const b = try thisBig(rt, c);
    if (c.native().magic == 1) return intl.toLocaleString(rt, .{ .bigint = b }, c.arg(0), c.arg(1));
    return .{ .string = try bigint.toString(rt, b, try radixArg(rt, c.arg(0))) };
}

fn bigValueOf(rt: *Runtime, c: *const Call) Error!Value {
    return .{ .bigint = try thisBig(rt, c) };
}

pub const bigint_statics = [_]Def{
    .{ .name = "asIntN", .f = wrap, .len = 2, .magic = 1 },
    .{ .name = "asUintN", .f = wrap, .len = 2, .magic = 0 },
};
pub const bigint_methods = [_]Def{
    .{ .name = "toLocaleString", .f = bigToString, .magic = 1 },
    .{ .name = "toString", .f = bigToString },
    .{ .name = "valueOf", .f = bigValueOf },
};

// Math ------------------------------------------------------------------------------------

const Unary = enum(u32) { abs, acos, acosh, asin, asinh, atan, atanh, cbrt, ceil, clz32, cos, cosh, exp, expm1, f16round, floor, fround, log, log10, log1p, log2, round, sign, sin, sinh, sqrt, tan, tanh, trunc };

fn unary(rt: *Runtime, c: *const Call) Error!Value {
    const x = try rt.toNumber(c.arg(0));
    return .{ .number = switch (@as(Unary, @enumFromInt(c.native().magic))) {
        .abs => @abs(x),
        .acos => std.math.acos(x),
        .acosh => std.math.acosh(x),
        .asin => if (x == 0) x else std.math.asin(x),
        .asinh => if (x == 0 or std.math.isInf(x)) x else std.math.asinh(x),
        .atan => if (x == 0) x else std.math.atan(x),
        .atanh => if (x == 0) x else std.math.atanh(x),
        .cbrt => std.math.cbrt(x),
        .ceil => @ceil(x),
        .clz32 => @floatFromInt(@clz(number.toUint32(x))),
        .cos => @cos(x),
        .cosh => std.math.cosh(x),
        .exp => @exp(x),
        .expm1 => if (x == 0) x else std.math.expm1(x),
        .floor => @floor(x),
        .f16round => @as(f16, @floatCast(x)),
        .fround => @as(f32, @floatCast(x)),
        .log => @log(x),
        .log10 => @log10(x),
        .log1p => if (x == 0) x else std.math.log1p(x),
        .log2 => @log2(x),
        .round => if (x != x or std.math.isInf(x) or x == @trunc(x)) x else blk: {
            const f = @floor(x);
            break :blk std.math.copysign(if (x - f >= 0.5) f + 1 else f, x);
        },
        .sign => if (x > 0) 1 else if (x < 0) -1 else x,
        .sin => if (x == 0) x else @sin(x),
        .sinh => if (x == 0) x else std.math.sinh(x),
        .sqrt => @sqrt(x),
        .tan => if (x == 0) x else @tan(x),
        .tanh => if (x == 0) x else std.math.tanh(x),
        .trunc => @trunc(x),
    } };
}

fn atan2(rt: *Runtime, c: *const Call) Error!Value {
    const y = try rt.toNumber(c.arg(0));
    return .{ .number = std.math.atan2(y, try rt.toNumber(c.arg(1))) };
}

fn pow(rt: *Runtime, c: *const Call) Error!Value {
    const x = try rt.toNumber(c.arg(0));
    return .{ .number = vm.power(x, try rt.toNumber(c.arg(1))) };
}

fn imul(rt: *Runtime, c: *const Call) Error!Value {
    const a = try rt.toInt32(c.arg(0));
    return .num(a *% try rt.toInt32(c.arg(1)));
}

fn hypot(rt: *Runtime, c: *const Call) Error!Value {
    var inf = false;
    var nan = false;
    var max: f64 = 0;
    const list = try rt.gpa.alloc(f64, c.args.len);
    defer rt.gpa.free(list);
    for (list, c.args) |*d, x| {
        d.* = @abs(try rt.toNumber(x));
        if (std.math.isInf(d.*)) inf = true;
        if (d.* != d.*) nan = true;
        max = @max(max, d.*);
    }
    if (inf) return .{ .number = std.math.inf(f64) };
    if (nan) return .nan;
    if (max == 0) return .zero;
    // Scaled Kahan summation avoids overflow and keeps the last digits.
    var sum: f64 = 0;
    var comp: f64 = 0;
    for (list) |x| {
        const r = x / max;
        const y = r * r - comp;
        const t = sum + y;
        comp = (t - sum) - y;
        sum = t;
    }
    return .{ .number = @sqrt(sum) * max };
}

fn extreme(rt: *Runtime, c: *const Call) Error!Value {
    const is_max = c.native().magic == 1;
    var best: f64 = if (is_max) -std.math.inf(f64) else std.math.inf(f64);
    for (c.args) |a| {
        const x = try rt.toNumber(a);
        if (best != best) continue;
        if (x != x) best = x else if (x == 0 and best == 0) {
            if (std.math.signbit(x) != is_max) best = x;
        } else if (if (is_max) x > best else x < best) best = x;
    }
    return .{ .number = best };
}

fn random(rt: *Runtime, _: *const Call) Error!Value {
    const bits = if (rt.host.random) |f| f(rt.host.ctx) else blk: {
        // xorshift64*: only a default for hosts that supply no randomness.
        rt.prng ^= rt.prng >> 12;
        rt.prng ^= rt.prng << 25;
        rt.prng ^= rt.prng >> 27;
        break :blk rt.prng *% 0x2545f4914f6cdd1d;
    };
    return .{ .number = @as(f64, @floatFromInt(bits >> 11)) * 0x1p-53 };
}

pub const math = blk: {
    const names = @typeInfo(Unary).@"enum".field_names;
    var t: [names.len + 7]Def = undefined;
    for (names, 0..) |n, i| t[i] = .{ .name = n, .f = unary, .len = 1, .magic = i };
    t[names.len] = .{ .name = "atan2", .f = atan2, .len = 2 };
    t[names.len + 1] = .{ .name = "hypot", .f = hypot, .len = 2 };
    t[names.len + 2] = .{ .name = "imul", .f = imul, .len = 2 };
    t[names.len + 3] = .{ .name = "max", .f = extreme, .len = 2, .magic = 1 };
    t[names.len + 4] = .{ .name = "min", .f = extreme, .len = 2, .magic = 0 };
    t[names.len + 5] = .{ .name = "pow", .f = pow, .len = 2 };
    t[names.len + 6] = .{ .name = "random", .f = random };
    break :blk t;
};
pub const math_constants = .{
    .{ "E", std.math.e },
    .{ "LN10", std.math.ln10 },
    .{ "LN2", std.math.ln2 },
    .{ "LOG10E", std.math.log10e },
    .{ "LOG2E", std.math.log2e },
    .{ "PI", std.math.pi },
    .{ "SQRT1_2", std.math.sqrt1_2 },
    .{ "SQRT2", std.math.sqrt2 },
};
