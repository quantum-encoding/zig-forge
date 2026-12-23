//! Reading and printing extended precision numbers (64-bit mantissa) as strtold and
//! printf do on x86_64, with every digit exact. Used on all systems, so that seq,
//! printf, numfmt and od give the same results everywhere.

const std = @import("std");
const core = @import("core.zig");

pub const Parsed = struct {
    value: f80,
    /// Bytes used; 0 when `s` does not start with a number.
    len: usize,
    /// Too large, or so small that digits were lost.
    out_of_range: bool = false,
};

/// Read the longest number at the start of `s`: blanks, a sign, then decimal or
/// hexadecimal digits, "inf", "infinity", "nan" or "nan(...)".
pub fn parse(s: []const u8) Parsed {
    var i: usize = 0;
    while (i < s.len and (s[i] == ' ' or s[i] -% 9 < 5)) i += 1;
    const negative = i < s.len and s[i] == '-';
    if (i < s.len and (s[i] == '-' or s[i] == '+')) i += 1;
    const t = s[i..];
    if (std.ascii.startsWithIgnoreCase(t, "inf")) {
        const n: usize = if (std.ascii.startsWithIgnoreCase(t, "infinity")) 8 else 3;
        return .{ .value = if (negative) -std.math.inf(f80) else std.math.inf(f80), .len = i + n };
    }
    if (std.ascii.startsWithIgnoreCase(t, "nan")) {
        var n: usize = 3;
        if (t.len > 3 and t[3] == '(') {
            var k: usize = 4;
            while (k < t.len and (std.ascii.isAlphanumeric(t[k]) or t[k] == '_')) k += 1;
            if (k < t.len and t[k] == ')') n = k + 1;
        }
        return .{ .value = if (negative) -std.math.nan(f80) else std.math.nan(f80), .len = i + n };
    }
    const hex = t.len > 2 and t[0] == '0' and (t[1] | 0x20) == 'x' and hexStarts(t[2..]);
    var n: usize = if (hex) 2 else 0;
    var digits: usize = 0;
    var nonzero = false;
    var point = false;
    while (n < t.len) : (n += 1) {
        const c = t[n];
        if (c == '.' and !point) {
            point = true;
        } else if (if (hex) std.ascii.isHex(c) else std.ascii.isDigit(c)) {
            digits += 1;
            nonzero = nonzero or c != '0';
        } else break;
    }
    if (digits == 0) return .{ .value = 0, .len = 0 };
    const mantissa = n;
    const letter: u8 = if (hex) 'p' else 'e';
    if (n < t.len and t[n] | 0x20 == letter) {
        var k = n + 1;
        if (k < t.len and (t[k] == '-' or t[k] == '+')) k += 1;
        if (k < t.len and std.ascii.isDigit(t[k])) {
            while (k < t.len and std.ascii.isDigit(t[k])) k += 1;
            n = k;
        }
    }
    const v = std.fmt.parseFloat(f80, t[0..n]) catch std.fmt.parseFloat(f80, t[0..mantissa]) catch 0;
    return .{
        .value = if (negative) -v else v,
        .len = i + n,
        .out_of_range = std.math.isInf(v) or (nonzero and v < std.math.floatMin(f80)),
    };
}

fn hexStarts(s: []const u8) bool {
    return std.ascii.isHex(s[0]) or (s[0] == '.' and s.len > 1 and std.ascii.isHex(s[1]));
}

/// The mantissa as an integer and the power of two it is multiplied by.
const Parts = struct { mantissa: u64, exponent: i32 };

fn parts(v: f80) Parts {
    const bits: u80 = @bitCast(v);
    const e: i32 = @intCast(bits >> 64 & 0x7fff);
    return .{ .mantissa = @truncate(bits), .exponent = @as(i32, @max(e, 1)) - 16383 - 63 };
}

/// a / b, rounded to the nearest number, half to even. The compiler's own division
/// of f80 is off by one in the last place for about one pair in five on arm64, where it
/// is done in software (Zig 0.16 and 0.17.0).
pub fn divide(a: f80, b: f80) f80 {
    // x86_64 divides in hardware, which is exact.
    if (@import("builtin").cpu.arch == .x86_64 or !std.math.isNormal(a) or !std.math.isNormal(b)) return a / b;
    const x = parts(a);
    const y = parts(b);
    // The quotient of the mantissas has 64 bits either way.
    const shift: u7 = if (x.mantissa >= y.mantissa) 63 else 64;
    const n = @as(u128, x.mantissa) << shift;
    var q: u128 = n / y.mantissa;
    const twice = (n % y.mantissa) * 2;
    if (twice > y.mantissa or (twice == y.mantissa and q & 1 == 1)) q += 1;
    const r = std.math.ldexp(@as(f80, @floatFromInt(q)), x.exponent - y.exponent - shift);
    return if (std.math.signbit(a) != std.math.signbit(b)) -r else r;
}

test "division is exact to the last place" {
    var random = std.Random.DefaultPrng.init(5);
    const r = random.random();
    for (0..20000) |_| {
        const a = r.int(u64) | 1 << 63;
        const b = r.int(u64) | 1 << 63;
        // Half a step around the quotient encloses the true value: |a - q b| <= b ulp / 2,
        // checked in whole numbers.
        const p = parts(divide(@floatFromInt(a), @floatFromInt(b)));
        const scale: u7 = @intCast(-p.exponent);
        const left = @as(i256, a) << scale;
        const right = @as(i256, p.mantissa) * b;
        try std.testing.expect(@abs(left - right) * 2 <= b);
    }
    try std.testing.expectEqual(0.5, divide(1, 2));
    try std.testing.expectEqual(-0.1, divide(-1, 10));
}

/// Decimal digits of a finite number: 0.D1D2D3... times ten to the `point`. Every
/// digit is there, so rounding them is exact.
pub const Decimal = struct {
    digits: []u8,
    point: i32,

    /// Keep `n` digits, rounding half to even.
    fn round(d: *Decimal, n: i64) void {
        if (n >= d.digits.len) return;
        if (n < 0) {
            d.digits.len = 0;
            return;
        }
        const k: usize = @intCast(n);
        const next = d.digits[k];
        const more = std.mem.indexOfNone(u8, d.digits[k + 1 ..], "0") != null;
        const odd = k > 0 and d.digits[k - 1] & 1 == 1;
        const up = next > '5' or (next == '5' and (more or odd));
        d.digits.len = k;
        if (!up) return;
        var i = k;
        while (i > 0) {
            i -= 1;
            if (d.digits[i] != '9') {
                d.digits[i] += 1;
                return;
            }
            d.digits[i] = '0';
        }
        // 99.9 became 100: one more digit in front.
        d.digits = d.digits.ptr[0 .. k + 1];
        if (k > 0) std.mem.copyBackwards(u8, d.digits[1..], d.digits[0..k]);
        d.digits[0] = '1';
        d.point += 1;
    }
};

// The longest numbers have 4933 digits before the point, or 16445 after it.
const max_limbs = 1840;
var limbs: [max_limbs]u32 = undefined;
var digit_buf: [max_limbs * 9 + 1]u8 = undefined;
const billion = 1000000000;

/// The digits of |v|, valid until the next call. Zero has none.
pub fn decimal(v: f80) Decimal {
    var p = parts(v);
    if (p.mantissa == 0) return .{ .digits = digit_buf[0..0], .point = 0 };
    const zeros: u6 = @intCast(@ctz(p.mantissa));
    p.mantissa >>= zeros;
    p.exponent += zeros;
    var n: usize = 0;
    var m = p.mantissa;
    while (m > 0) : (m /= billion) {
        limbs[n] = @intCast(m % billion);
        n += 1;
    }
    // Multiply by two for each power of two, or by five for each negative one; the
    // latter leaves the digits of the number times ten to the same power.
    var left: u32 = @abs(p.exponent);
    const up = p.exponent >= 0;
    while (left > 0) {
        const step: u32 = @min(left, @as(u32, if (up) 29 else 12));
        const factor: u64 = if (up) @as(u64, 1) << @intCast(step) else std.math.pow(u64, 5, step);
        var carry: u64 = 0;
        for (limbs[0..n]) |*l| {
            const x = l.* * factor + carry;
            l.* = @intCast(x % billion);
            carry = x / billion;
        }
        if (carry > 0) {
            limbs[n] = @intCast(carry);
            n += 1;
        }
        left -= step;
    }
    var len: usize = 0;
    var i = n;
    while (i > 0) {
        i -= 1;
        var x = limbs[i];
        var k: usize = 9;
        while (k > 0) {
            k -= 1;
            digit_buf[len + k] = '0' + @as(u8, @intCast(x % 10));
            x /= 10;
        }
        len += 9;
    }
    const lead = std.mem.indexOfNone(u8, digit_buf[0..len], "0").?;
    return .{
        .digits = digit_buf[lead..len],
        .point = @as(i32, @intCast(len - lead)) + if (up) 0 else p.exponent,
    };
}

/// A printf conversion without its '%'.
pub const Spec = struct {
    left: bool = false,
    plus: bool = false,
    space: bool = false,
    alt: bool = false,
    zeros: bool = false,
    width: usize = 0,
    precision: ?usize = null,
    /// One of e f g a E F G A.
    letter: u8 = 'g',
};

/// Print `v` to `o`, which needs `byte`, `write` and `splat`.
pub fn print(o: anytype, s: Spec, v: f80) void {
    const upper = std.ascii.isUpper(s.letter);
    const sign: []const u8 = if (std.math.signbit(v)) "-" else if (s.plus) "+" else if (s.space) " " else "";
    if (std.math.isNan(v) or std.math.isInf(v)) {
        const word: []const u8 = if (std.math.isNan(v)) (if (upper) "NAN" else "nan") else if (upper) "INF" else "inf";
        const pad = s.width -| (sign.len + 3);
        if (!s.left) o.splat(' ', pad);
        o.write(sign);
        o.write(word);
        if (s.left) o.splat(' ', pad);
        return;
    }
    var b: Body = undefined;
    var tail: [12]u8 = undefined;
    var prefix: []const u8 = "";
    switch (s.letter | 0x20) {
        'f' => b = .fixed(v, s.precision orelse 6, s.alt),
        'e' => b = .scientific(v, s.precision orelse 6, s.alt, upper, &tail),
        'g' => b = .general(v, s, upper, &tail),
        else => {
            prefix = if (upper) "0X" else "0x";
            b = .hex(v, s.precision, s.alt, upper, &tail);
        },
    }
    const pad = s.width -| (sign.len + prefix.len + b.len());
    if (!s.left and !s.zeros) o.splat(' ', pad);
    o.write(sign);
    o.write(prefix);
    if (!s.left and s.zeros) o.splat('0', pad);
    b.write(o);
    if (s.left) o.splat(' ', pad);
}

/// The parts of a printed number between its sign and its padding.
const Body = struct {
    /// Digits before the point, then zeros.
    whole: []const u8,
    whole_zeros: usize = 0,
    point: bool,
    /// Zeros after the point, digits, zeros.
    lead: usize = 0,
    fraction: []const u8,
    trail: usize = 0,
    exponent: []const u8 = "",

    fn len(b: Body) usize {
        return b.whole.len + b.whole_zeros + @intFromBool(b.point) + b.lead + b.fraction.len + b.trail + b.exponent.len;
    }

    fn write(b: Body, o: anytype) void {
        o.write(b.whole);
        o.splat('0', b.whole_zeros);
        if (b.point) o.byte('.');
        o.splat('0', b.lead);
        o.write(b.fraction);
        o.splat('0', b.trail);
        o.write(b.exponent);
    }

    fn fixed(v: f80, precision: usize, alt: bool) Body {
        var d = decimal(v);
        d.round(@as(i64, d.point) + @as(i64, @intCast(@min(precision, 1 << 40))));
        return place(d, precision, alt);
    }

    fn place(d: Decimal, precision: usize, alt: bool) Body {
        var b: Body = .{ .whole = "0", .point = precision > 0 or alt, .fraction = "" };
        if (d.digits.len == 0) {
            b.trail = precision;
            return b;
        }
        if (d.point <= 0) {
            b.lead = @min(precision, @as(usize, @intCast(-d.point)));
            b.fraction = d.digits;
        } else {
            const n: usize = @intCast(d.point);
            b.whole = d.digits[0..@min(n, d.digits.len)];
            b.whole_zeros = n - b.whole.len;
            b.fraction = d.digits[b.whole.len..];
        }
        b.trail = precision - b.lead - b.fraction.len;
        return b;
    }

    fn scientific(v: f80, precision: usize, alt: bool, upper: bool, tail: *[12]u8) Body {
        var d = decimal(v);
        d.round(@as(i64, @intCast(@min(precision, 1 << 40))) + 1);
        return exponential(d, precision, alt, upper, tail);
    }

    fn exponential(d: Decimal, precision: usize, alt: bool, upper: bool, tail: *[12]u8) Body {
        const zero = d.digits.len == 0;
        const x = if (zero) 0 else d.point - 1;
        const exponent = std.fmt.bufPrint(tail, "{c}{c}{d:0>2}", .{ @as(u8, if (upper) 'E' else 'e'), @as(u8, if (x < 0) '-' else '+'), @abs(x) }) catch unreachable;
        const fraction = if (zero) "" else d.digits[1..];
        return .{
            .whole = if (zero) "0" else d.digits[0..1],
            .point = precision > 0 or alt,
            .fraction = fraction,
            .trail = precision - fraction.len,
            .exponent = exponent,
        };
    }

    fn general(v: f80, s: Spec, upper: bool, tail: *[12]u8) Body {
        const p = @max(1, s.precision orelse 6);
        var d = decimal(v);
        d.round(@intCast(@min(p, 1 << 40)));
        const x: i64 = if (d.digits.len == 0) 0 else d.point - 1;
        // Without '#' zeros at the end of the fraction are left out.
        if (!s.alt) d.digits = @constCast(std.mem.trimEnd(u8, d.digits, "0"));
        if (x >= -4 and x < p) {
            const shown: i64 = @max(0, @as(i64, @intCast(d.digits.len)) - 1 - x);
            const wanted: usize = if (s.alt) @intCast(@as(i64, @intCast(p)) - 1 - x) else if (d.digits.len == 0) 0 else @intCast(shown);
            return place(d, wanted, s.alt);
        }
        return exponential(d, if (s.alt) p - 1 else d.digits.len -| 1, s.alt, upper, tail);
    }

    var hex_buf: [16]u8 = undefined;

    /// The first digit holds the top four bits of the mantissa.
    fn hex(v: f80, precision: ?usize, alt: bool, upper: bool, tail: *[12]u8) Body {
        const p = parts(v);
        var m: u128 = p.mantissa;
        var x: i32 = if (m == 0) 0 else p.exponent + 60;
        if (precision) |n| if (n < 15) {
            const drop: u7 = @intCast((15 - n) * 4);
            const half = @as(u128, 1) << (drop - 1);
            const rest = m & (half * 2 - 1);
            m >>= drop;
            if (rest > half or (rest == half and m & 1 == 1)) m += 1;
            m <<= drop;
            if (m >> 64 != 0) {
                // f.ff became 10.00, which starts with 1 one digit further up.
                m >>= 4;
                x += 4;
            }
        };
        const table = if (upper) "0123456789ABCDEF" else "0123456789abcdef";
        for (&hex_buf, 0..) |*c, i| c.* = table[@intCast(m >> @intCast(60 - 4 * i) & 15)];
        const n = precision orelse std.mem.trimEnd(u8, hex_buf[1..], "0").len;
        const digits = @min(n, 15);
        return .{
            .whole = hex_buf[0..1],
            .point = n > 0 or alt,
            .fraction = hex_buf[1..][0..digits],
            .trail = n - digits,
            .exponent = std.fmt.bufPrint(tail, "{c}{c}{d}", .{ @as(u8, if (upper) 'P' else 'p'), @as(u8, if (x < 0) '-' else '+'), @abs(x) }) catch unreachable,
        };
    }
};

/// Collects what `print` writes.
pub const Text = struct {
    list: std.ArrayListUnmanaged(u8) = .empty,

    pub fn byte(t: *Text, c: u8) void {
        t.list.append(core.arena, c) catch core.oom();
    }
    pub fn write(t: *Text, s: []const u8) void {
        t.list.appendSlice(core.arena, s) catch core.oom();
    }
    pub fn splat(t: *Text, c: u8, n: usize) void {
        t.list.appendNTimes(core.arena, c, n) catch core.oom();
    }
};

fn expectPrint(want: []const u8, s: Spec, v: f80) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    core.arena = arena.allocator();
    var t: Text = .{};
    print(&t, s, v);
    try std.testing.expectEqualStrings(want, t.list.items);
}

test "printing agrees with glibc 2.41 on x86_64" {
    // Each result was printed by /usr/bin/printf of GNU coreutils 9.7.
    try expectPrint("0.1000000000000000000013553", .{ .letter = 'f', .precision = 25 }, 0.1);
    try expectPrint("0xc.ccccccccccccccdp-7", .{ .letter = 'a' }, 0.1);
    try expectPrint("0xc.8fp-2", .{ .letter = 'a', .precision = 2 }, 3.14);
    try expectPrint("0x8p-3", .{ .letter = 'a' }, 1);
    try expectPrint("1.234568e+04", .{ .letter = 'e' }, 12345.678);
    try expectPrint("2e+04", .{ .letter = 'e', .precision = 0 }, 25000);
    try expectPrint("100000.", .{ .letter = 'g', .alt = true }, 100000);
    try expectPrint("1e+06", .{ .letter = 'g' }, 1000000);
    try expectPrint("1E-10", .{ .letter = 'G' }, 1e-10);
    try expectPrint("2", .{ .letter = 'f', .precision = 0 }, 1.5);
    try expectPrint("0", .{ .letter = 'f', .precision = 0 }, 0.5);
    try expectPrint("-0.000000", .{ .letter = 'f' }, -0.0);
    try expectPrint("  -nan", .{ .letter = 'f', .width = 6, .zeros = true }, -std.math.nan(f80));
    try expectPrint("1000.0", .{ .letter = 'f', .precision = 1 }, 999.96);
    try expectPrint("00001.50", .{ .letter = 'f', .precision = 2, .width = 8, .zeros = true }, 1.5);
}

test "reading" {
    try std.testing.expectEqual(Parsed{ .value = 1.5, .len = 5 }, parse(" +1.5ex"));
    try std.testing.expectEqual(Parsed{ .value = 255.5, .len = 6 }, parse("0xff.8"));
    try std.testing.expectEqual(Parsed{ .value = 0, .len = 1 }, parse("0x"));
    try std.testing.expectEqual(Parsed{ .value = 8, .len = 5 }, parse("0x1p3"));
    try std.testing.expectEqual(0, parse("-").len);
    try std.testing.expectEqual(0, parse(".").len);
    try std.testing.expect(parse("1e99999").out_of_range);
    try std.testing.expect(parse("1e-99999").out_of_range);
    try std.testing.expectEqual(8, parse("infinity5").len);
    try std.testing.expectEqual(6, parse("nan(1)").len);
}
