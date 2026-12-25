//! BigInt cells over std.math.big.int. Values are capped at `max_bits`, so no single
//! operation can run for long or allocate without bound.
const std = @import("std");
const heap = @import("heap.zig");
const string = @import("string.zig");
const number = @import("number.zig");
const View = string.View;
const Runtime = @import("runtime.zig").Runtime;
const Error = @import("value.zig").Error;
const big = std.math.big;
const Managed = big.int.Managed;
const Const = big.int.Const;
const Limb = big.Limb;

pub const max_bits = 1 << 20;

pub const BigInt = struct {
    cell: heap.Cell,
    positive: bool,
    /// Normalized: no leading zero limbs, except that zero is a single zero limb.
    limbs: []Limb,

    pub fn toConst(b: *const BigInt) Const {
        return .{ .limbs = b.limbs, .positive = b.positive };
    }
    pub fn isZero(b: *const BigInt) bool {
        return b.toConst().eqlZero();
    }
    pub fn eql(a: *const BigInt, b: *const BigInt) bool {
        return a.toConst().eql(b.toConst());
    }
    pub fn hash(b: *const BigInt) u64 {
        var h: u64 = @intFromBool(b.positive);
        for (b.limbs) |l| h = std.hash.int(h ^ l);
        return h;
    }
};

fn fromConst(rt: *Runtime, c: Const) Error!*BigInt {
    if (c.bitCountAbs() > max_bits) return rt.throwRange("Maximum BigInt size exceeded", .{});
    var n = c.limbs.len;
    while (n > 1 and c.limbs[n - 1] == 0) n -= 1;
    const limbs = try rt.gpa.dupe(Limb, if (n == 0) &.{0} else c.limbs[0..n]);
    errdefer rt.gpa.free(limbs);
    const zero = limbs.len == 1 and limbs[0] == 0;
    return rt.heap.create(BigInt, .bigint, .{ .cell = undefined, .positive = c.positive or zero, .limbs = limbs });
}

pub fn fromInt(rt: *Runtime, x: anytype) Error!*BigInt {
    var m = try Managed.initSet(rt.gpa, x);
    defer m.deinit();
    return fromConst(rt, m.toConst());
}

/// The exact value of an integral double.
pub fn fromFloat(rt: *Runtime, x: f64) Error!*BigInt {
    var m = try managedFloat(rt, x);
    defer m.deinit();
    return fromConst(rt, m.toConst());
}

fn managedFloat(rt: *Runtime, x: f64) Error!Managed {
    const bits: u64 = @bitCast(@abs(x));
    var m = try Managed.init(rt.gpa);
    errdefer m.deinit();
    if (@abs(x) < 1) {
        try m.set(0);
        return m;
    }
    const e = @as(i32, @intCast(bits >> 52)) - 1075;
    const mant = bits & ((1 << 52) - 1) | 1 << 52;
    if (e <= 0) {
        try m.set(mant >> @intCast(-e));
    } else {
        var src = try Managed.initSet(rt.gpa, mant);
        defer src.deinit();
        try m.shiftLeft(&src, @intCast(e));
    }
    m.setSign(x > 0);
    return m;
}

/// Digits in `radix`; null when empty or a digit does not belong.
pub fn parse(rt: *Runtime, v: View, radix: u8) Error!?*BigInt {
    if (v.len() == 0) return null;
    try rt.tick(v.len());
    var zeros: usize = 0;
    for (0..v.len()) |i| {
        if ((number.digit(v.at(i)) orelse return null) >= radix) return null;
        if (zeros == i and v.at(i) == '0') zeros = i + 1;
    }
    const n = v.len() - zeros;
    if (n == 0) return try fromInt(rt, @as(i32, 0));
    // The value is at least radix^(n - 1).
    if (@as(f64, @floatFromInt(n - 1)) * @log2(@as(f64, @floatFromInt(radix))) > max_bits) return rt.throwRange("Maximum BigInt size exceeded", .{});
    const buf = try rt.gpa.alloc(u8, n);
    defer rt.gpa.free(buf);
    for (buf, zeros..) |*o, i| o.* = @intCast(v.at(i));
    // std's conversion is quadratic; charge for it before starting.
    try rt.tick(n / 16 * (n / 16) / 8);
    var m = try Managed.init(rt.gpa);
    defer m.deinit();
    m.setString(radix, buf) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return try fromConst(rt, m.toConst());
}

/// StringToBigInt: null when the text is not a StringIntegerLiteral.
pub fn fromString(rt: *Runtime, str: View) Error!?*BigInt {
    const v = number.trim(str);
    const n = v.len();
    if (n == 0) return try fromInt(rt, @as(i32, 0));
    if (n > 2 and v.at(0) == '0') {
        const radix: u8 = switch (v.at(1)) {
            'x', 'X' => 16,
            'o', 'O' => 8,
            'b', 'B' => 2,
            else => 0,
        };
        if (radix != 0) return parse(rt, v.slice(2, n), radix);
    }
    const signed = v.at(0) == '+' or v.at(0) == '-';
    const r = (try parse(rt, v.slice(@intFromBool(signed), n), 10)) orelse return null;
    if (v.at(0) == '-' and !r.isZero()) r.positive = false;
    return r;
}

pub fn toString(rt: *Runtime, b: *const BigInt, radix: u8) Error!*string.String {
    try rt.tick(b.limbs.len * b.limbs.len / 8);
    const s = try b.toConst().toStringAlloc(rt.gpa, radix, .lower);
    defer rt.gpa.free(s);
    return string.fromLatin1(rt, s);
}

pub fn toFloat(b: *const BigInt) f64 {
    const r = b.toConst().toFloat(f64, .nearest_even);
    return r[0];
}

pub const Op = enum { add, sub, mul, div, mod, exp, bit_and, bit_or, bit_xor, shl, sar };

pub fn binary(rt: *Runtime, op: Op, a: *BigInt, b: *BigInt) Error!*BigInt {
    const gpa = rt.gpa;
    try rt.heap.root(&a.cell);
    try rt.heap.root(&b.cell);
    try rt.tick((a.limbs.len + b.limbs.len) / 2);
    // Views over the cells' limbs; std only reads through them.
    const x: Managed = .{ .allocator = gpa, .limbs = a.limbs, .metadata = meta(a) };
    const y: Managed = .{ .allocator = gpa, .limbs = b.limbs, .metadata = meta(b) };
    var r = try Managed.init(gpa);
    defer r.deinit();
    switch (op) {
        .add => try r.add(&x, &y),
        .sub => try r.sub(&x, &y),
        .mul => {
            if (a.toConst().bitCountAbs() + b.toConst().bitCountAbs() > max_bits + 1) return rt.throwRange("Maximum BigInt size exceeded", .{});
            try rt.tick(a.limbs.len * b.limbs.len / 8);
            try r.mul(&x, &y);
        },
        .div, .mod => {
            if (b.isZero()) return rt.throwRange("Division by zero", .{});
            try rt.tick(a.limbs.len * b.limbs.len / 8);
            var q = try Managed.init(gpa);
            defer q.deinit();
            try q.divTrunc(&r, &x, &y);
            if (op == .div) return fromConst(rt, q.toConst());
        },
        .exp => {
            if (!b.positive) return rt.throwRange("Exponent must be non-negative", .{});
            const base_bits = a.toConst().bitCountAbs();
            const e = b.toConst().toInt(u32) catch null;
            if (base_bits <= 1 and !b.isZero()) {
                // 0, 1 and -1 to any power.
                if (a.isZero() or a.positive or b.limbs[0] & 1 == 1) return a;
                return fromInt(rt, @as(i32, 1));
            }
            const n = e orelse return rt.throwRange("Maximum BigInt size exceeded", .{});
            if (@as(u64, n) * (base_bits -| 1) > max_bits) return rt.throwRange("Maximum BigInt size exceeded", .{});
            const limbs = @as(u64, n) * base_bits / 64;
            try rt.tick(limbs * limbs / 8);
            try r.pow(&x, n);
        },
        .bit_and => try r.bitAnd(&x, &y),
        .bit_or => try r.bitOr(&x, &y),
        .bit_xor => try r.bitXor(&x, &y),
        .shl, .sar => {
            const left = (op == .shl) == b.positive;
            const n = b.toConst().abs().toInt(u32) catch null;
            if (left) {
                if (a.isZero()) return a;
                if (n == null or n.? > max_bits) return rt.throwRange("Maximum BigInt size exceeded", .{});
                try r.shiftLeft(&x, n.?);
            } else {
                // Shifting right rounds toward negative infinity.
                if (n == null or n.? >= a.toConst().bitCountAbs()) return fromInt(rt, @as(i32, if (a.positive) 0 else -1));
                try r.shiftRight(&x, n.?);
            }
        },
    }
    return fromConst(rt, r.toConst());
}

fn meta(b: *const BigInt) usize {
    return b.limbs.len | if (b.positive) 0 else Managed.sign_bit;
}

pub fn negate(rt: *Runtime, a: *BigInt) Error!*BigInt {
    try rt.tick(a.limbs.len / 4);
    try rt.heap.root(&a.cell);
    return fromConst(rt, a.toConst().negate());
}

/// a + n for small n; `~a` is `-(a) - 1`.
pub fn addSmall(rt: *Runtime, a: *BigInt, n: i32) Error!*BigInt {
    return binary(rt, .add, a, try fromInt(rt, n));
}

/// BigInt.asIntN / asUintN.
pub fn wrap(rt: *Runtime, a: *BigInt, bits: u64, signed: bool) Error!*BigInt {
    if (bits == 0) return fromInt(rt, @as(i32, 0));
    if (bits > max_bits) {
        if (a.positive or signed) return a;
        return rt.throwRange("Maximum BigInt size exceeded", .{});
    }
    try rt.heap.root(&a.cell);
    try rt.tick(a.limbs.len);
    const x: Managed = .{ .allocator = rt.gpa, .limbs = a.limbs, .metadata = meta(a) };
    var r = try Managed.init(rt.gpa);
    defer r.deinit();
    try r.truncate(&x, if (signed) .signed else .unsigned, @intCast(bits));
    return fromConst(rt, r.toConst());
}

/// Low 64 bits in two's complement.
pub fn low64(a: *const BigInt) u64 {
    const l: u64 = a.limbs[0];
    return if (a.positive) l else 0 -% l;
}

/// Compare with a double; null when it is NaN.
pub fn orderFloat(rt: *Runtime, a: *const BigInt, x: f64) Error!?std.math.Order {
    if (x != x) return null;
    if (std.math.isInf(x)) return if (x > 0) .lt else .gt;
    var m = try managedFloat(rt, x);
    defer m.deinit();
    const o = a.toConst().order(m.toConst());
    if (o != .eq) return o;
    const frac = x - @trunc(x);
    return if (frac == 0) .eq else if (frac > 0) .lt else .gt;
}
