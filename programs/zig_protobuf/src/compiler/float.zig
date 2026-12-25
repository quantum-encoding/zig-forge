//! Floating-point defaults as protoc writes them: C's "%.15g", and "%.17g" when that does not
//! read back as the same number (6 and 9 digits for float).

const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn shortDouble(arena: Allocator, v: f64) Allocator.Error![]const u8 {
    if (special(v)) |s| return s;
    const s = try general(arena, v, 15);
    const back = std.fmt.parseFloat(f64, s) catch std.math.nan(f64);
    return if (back == v) s else general(arena, v, 17);
}

pub fn shortFloat(arena: Allocator, v: f32) Allocator.Error![]const u8 {
    if (special(v)) |s| return s;
    const s = try general(arena, v, 6);
    const back = std.fmt.parseFloat(f32, s) catch std.math.nan(f32);
    return if (back == v) s else general(arena, v, 9);
}

fn special(v: f64) ?[]const u8 {
    if (std.math.isNan(v)) return "nan";
    if (std.math.isInf(v)) return if (v < 0) "-inf" else "inf";
    return null;
}

/// C's "%.<digits>g". The digits are the exact ones of the binary value, rounded half to even.
fn general(arena: Allocator, v: f64, digits: usize) Allocator.Error![]const u8 {
    if (v == 0) return if (std.math.signbit(v)) "-0" else "0";
    var d = try exactDigits(arena, @abs(v), digits);
    var out: std.ArrayList(u8) = .empty;
    if (v < 0) try out.append(arena, '-');
    while (d.digits.len > 1 and d.digits[d.digits.len - 1] == '0') d.digits.len -= 1;
    const x = d.exponent;
    if (x < -4 or x >= @as(i32, @intCast(digits))) {
        try out.append(arena, d.digits[0]);
        if (d.digits.len > 1) {
            try out.append(arena, '.');
            try out.appendSlice(arena, d.digits[1..]);
        }
        try out.print(arena, "e{s}{d:0>2}", .{ if (x < 0) "-" else "+", @abs(x) });
    } else if (x < 0) {
        try out.appendSlice(arena, "0.");
        try out.appendNTimes(arena, '0', @intCast(-x - 1));
        try out.appendSlice(arena, d.digits);
    } else {
        const whole: usize = @intCast(x + 1);
        if (d.digits.len <= whole) {
            try out.appendSlice(arena, d.digits);
            try out.appendNTimes(arena, '0', whole - d.digits.len);
        } else {
            try out.appendSlice(arena, d.digits[0..whole]);
            try out.append(arena, '.');
            try out.appendSlice(arena, d.digits[whole..]);
        }
    }
    return out.items;
}

const Digits = struct { digits: []u8, exponent: i32 };

/// The number written out in full, then cut: m * 2^e as decimal digits, one big number of at
/// most 1100 digits.
fn exactDigits(arena: Allocator, v: f64, want: usize) Allocator.Error!Digits {
    const parts = std.math.frexp(v);
    var m: u64 = @intFromFloat(parts.significand * (1 << 53));
    var e: i32 = parts.exponent - 53;
    while (m & 1 == 0) {
        m >>= 1;
        e += 1;
    }
    // Little-endian digits; the value is digits * 10^scale.
    var big: std.ArrayList(u8) = .empty;
    while (m > 0) : (m /= 10) try big.append(arena, @intCast(m % 10));
    var scale: i32 = 0;
    while (e > 0) : (e -= 1) try multiply(arena, &big, 2);
    // x / 2 = x * 5 / 10.
    while (e < 0) : (e += 1) {
        try multiply(arena, &big, 5);
        scale -= 1;
    }
    std.mem.reverse(u8, big.items);
    var exponent: i32 = @as(i32, @intCast(big.items.len)) - 1 + scale;
    const out = try arena.alloc(u8, want);
    for (out, 0..) |*o, i| o.* = if (i < big.items.len) big.items[i] else 0;
    if (big.items.len > want) {
        const rest = big.items[want..];
        const above = rest[0] > 5 or (rest[0] == 5 and std.mem.indexOfNone(u8, rest[1..], &.{0}) != null);
        const half = rest[0] == 5 and !above;
        if (above or (half and out[want - 1] & 1 == 1)) {
            var i = want;
            while (i > 0) {
                i -= 1;
                if (out[i] < 9) {
                    out[i] += 1;
                    break;
                }
                out[i] = 0;
            } else {
                // 999… became 1000…
                out[0] = 1;
                exponent += 1;
            }
        }
    }
    for (out) |*o| o.* += '0';
    return .{ .digits = out, .exponent = exponent };
}

fn multiply(arena: Allocator, big: *std.ArrayList(u8), by: u8) Allocator.Error!void {
    var carry: u8 = 0;
    for (big.items) |*d| {
        const x = d.* * by + carry;
        d.* = x % 10;
        carry = x / 10;
    }
    if (carry > 0) try big.append(arena, carry);
}
