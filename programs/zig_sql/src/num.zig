//! Decimal text <-> IEEE 754 double, digit for digit as SQLite 3.55 does it.
//!
//! The conversion is a port of the public-domain routines in SQLite's src/util.c
//! (sqlite3Fp2Convert10, sqlite3Fp10Convert2, sqlite3FpDecode, sqlite3AtoF): a real is shown
//! with up to 17 significant digits, fewer when fewer give the same double back. Using the
//! same algorithm, not merely a correct one, is what lets query output be compared with the
//! sqlite3 program byte for byte.

const std = @import("std");

const base_hi = [_]u64{
    0x8000000000000000, 0xa000000000000000, 0xc800000000000000, 0xfa00000000000000,
    0x9c40000000000000, 0xc350000000000000, 0xf424000000000000, 0x9896800000000000,
    0xbebc200000000000, 0xee6b280000000000, 0x9502f90000000000, 0xba43b74000000000,
    0xe8d4a51000000000, 0x9184e72a00000000, 0xb5e620f480000000, 0xe35fa931a0000000,
    0x8e1bc9bf04000000, 0xb1a2bc2ec5000000, 0xde0b6b3a76400000, 0x8ac7230489e80000,
    0xad78ebc5ac620000, 0xd8d726b7177a8000, 0x878678326eac9000, 0xa968163f0a57b400,
    0xd3c21bcecceda100, 0x84595161401484a0, 0xa56fa5b99019a5c8,
};
const scale_hi = [_]u64{
    0x8049a4ac0c5811ae, 0xcf42894a5dce35ea, 0xa76c582338ed2621, 0x873e4f75e2224e68,
    0xda7f5bf590966848, 0xb080392cc4349dec, 0x8e938662882af53e, 0xe65829b3046b0afa,
    0xba121a4650e4ddeb, 0x964e858c91ba2655, 0xf2d56790ab41c2a2, 0xc428d05aa4751e4c,
    0x9e74d1b791e07e48, 0xcccccccccccccccc, 0xcecb8f27f4200f3a, 0xa70c3c40a64e6c51,
    0x86f0ac99b4e8dafd, 0xda01ee641a708de9, 0xb01ae745b101e9e4, 0x8e41ade9fbebc27d,
    0xe5d3ef282a242e81, 0xb9a74a0637ce2ee1, 0x95f83d0a1fb69cd9, 0xf24a01a73cf2dccf,
    0xc3b8358109e84f07, 0x9e19db92b4e31ba9,
};
const scale_lo = [_]u32{
    0x205b896d, 0x52064cad, 0xaf2af2b8, 0x5a7744a7, 0xaf39a475, 0xbd8d794e, 0x547eb47b, 0x0cb4a5a3,
    0x92f34d62, 0x3a6a07f9, 0xfae27299, 0xaa97e14c, 0x775ea265, 0xcccccccc, 0x00000000, 0x999090b6,
    0x69a028bb, 0xe80e6f48, 0x5ec05dd0, 0x14588f14, 0x8f1668c9, 0x6d953e2c, 0x4abdaf10, 0xbc633b39,
    0x0a862f81, 0x6c07a2c2,
};

const pow_first = -348;
const pow_last = 347;

const Pow = struct { hi: u64, lo: u32 };

/// The top 64 bits of 10^p, and the 32 below them.
fn powerOfTen(p: i32) Pow {
    std.debug.assert(p >= pow_first and p <= pow_last);
    if (p == -1) return .{ .hi = scale_hi[13], .lo = scale_lo[13] };
    if (p >= 0 and p < 27) return .{ .hi = base_hi[@intCast(p)], .lo = 0 };
    const g: usize = @intCast(@divFloor(p, 27) + 13);
    const n: usize = @intCast(@mod(p, 27));
    if (n == 0) return .{ .hi = scale_hi[g], .lo = scale_lo[g] };
    const wide = ((@as(u160, scale_hi[g]) << 32) | scale_lo[g]) * @as(u160, base_hi[n]);
    var hi: u64 = @truncate(wide >> 96);
    var lo: u32 = @truncate(wide >> 64);
    if (hi >> 63 == 0) {
        hi = hi << 1 | (lo >> 31);
        lo = (lo << 1) | 1;
    }
    return .{ .hi = hi, .lo = lo };
}

/// floor(log2(10^p)) and floor(log10(2^p)).
fn pow10to2(p: i32) i32 {
    return (p * 108853) >> 15;
}
fn pow2to10(p: i32) i32 {
    return (p * 78913) >> 18;
}

/// d * 10^p as the nearest double (about the first 19 digits of `d` count).
fn fromDecimal(d: u64, p: i64) f64 {
    if (d == 0 or p < pow_first) return 0;
    if (p > pow_last) return std.math.inf(f64);
    const pw: i32 = @intCast(p);
    const lz: i32 = @clz(d);
    const lp = pow10to2(pw);
    var e: i32 = 53 - (64 - lz) - lp;
    if (e > 1074) {
        if (e >= 1130) return 0;
        e = 1074;
    }
    const s: u6 = @intCast(-(e - lz + lp + 3));
    var ten = powerOfTen(pw);
    if (ten.lo != 0) {
        ten.hi += 1;
        ten.lo = ~ten.lo;
    }
    const x = d << @intCast(lz);
    const prod = @as(u128, x) * ten.hi;
    var hi: u64 = @truncate(prod >> 64);
    const mid1: u32 = @truncate(prod >> 32);
    var sticky: u64 = 1;
    if (hi & ((@as(u64, 1) << s) - 1) == 0) {
        const mid2: u32 = @truncate((@as(u128, x) * (@as(u64, ten.lo) << 32)) >> 96);
        sticky = @intFromBool(mid1 -% mid2 > 1);
        hi -= @intFromBool(mid1 < mid2);
    }
    var u = (hi >> s) | sticky;
    if (u >= (@as(u64, 1) << 55) - 2) {
        u = (u >> 1) | (u & 1);
        e -= 1;
    }
    var m = (u + 1 + ((u >> 2) & 1)) >> 2;
    if (e <= -972) return std.math.inf(f64);
    if (m & (1 << 52) != 0) m = (m & ~@as(u64, 1 << 52)) | (@as(u64, @intCast(1075 - e)) << 52);
    return @bitCast(m);
}

pub const Decoded = struct {
    negative: bool = false,
    special: enum { none, inf, nan } = .none,
    /// Significant digits, no trailing zeros (at least one digit).
    digits: [24]u8 = undefined,
    start: usize = 0,
    n: usize = 1,
    /// Position of the decimal point relative to the first digit.
    dp: i32 = 1,

    pub fn slice(d: *const Decoded) []const u8 {
        return d.digits[d.start..][0..d.n];
    }
};

/// Significant decimal digits of `value`. `round > 0`: that many digits in total;
/// `round <= 0`: -round digits after the point. Never more than `max` digits.
pub fn decode(value: f64, round_to: i32, max: i32) Decoded {
    var out: Decoded = .{};
    var r = value;
    if (r < 0) {
        out.negative = true;
        r = -r;
    } else if (r == 0) {
        out.digits[0] = '0';
        return out;
    }
    if (std.math.isNan(r)) {
        out.special = .nan;
        return out;
    }
    if (std.math.isInf(r)) {
        out.special = .inf;
        return out;
    }
    var v: u64 = @bitCast(r);
    var e: i32 = @intCast(v >> 52);
    v &= 0x000f_ffff_ffff_ffff;
    if (e == 0) {
        const nn = @clz(v);
        v <<= @intCast(nn);
        e = -1074 - @as(i32, nn);
    } else {
        v = (v << 11) | (1 << 63);
        e -= 1086;
    }
    var n: i32 = @min(round_to, max);
    if (n <= 0) {
        n = if (max > 16) 18 else 17;
    } else if (n > 16) {
        n = 18;
    } else if (n >= 14) {
        n = 17;
    } else n += 3;

    // v * 2^e as dec * 10^exp.
    const p = n - 1 - pow2to10(e + 63);
    var h: u64 = @truncate((@as(u128, v) * powerOfTen(p).hi) >> 64);
    const shift = -(e + pow10to2(p) + 1);
    if (n == 18) {
        h >>= @intCast(shift - 1);
        h = (h + ((h << 1) & 2)) >> 1;
    } else h >>= @intCast(shift);
    const exp = -p;

    // Digits, right-aligned with one spare slot on the left for a carry.
    var i: usize = out.digits.len;
    while (h > 0) {
        i -= 1;
        out.digits[i] = '0' + @as(u8, @intCast(h % 10));
        h /= 10;
    }
    n = @intCast(out.digits.len - i);
    out.dp = n + exp;
    var round = round_to;
    if (round <= 0) {
        round = out.dp - round;
        if (round == 0 and out.digits[i] >= '5') {
            round = 1;
            i -= 1;
            out.digits[i] = '0';
            n += 1;
            out.dp += 1;
        }
    }
    if (round > 0 and (round < n or n > max)) {
        round = @min(round, max);
        const z = out.digits[i..];
        if (round == 17) round = shorten(z, r, n + exp, n, exp, round);
        n = round;
        if (z[@intCast(round)] >= '5') {
            var j: usize = @intCast(round - 1);
            while (true) {
                z[j] += 1;
                if (z[j] <= '9') break;
                z[j] = '0';
                if (j == 0) {
                    i -= 1;
                    out.digits[i] = '1';
                    n += 1;
                    out.dp += 1;
                    break;
                }
                j -= 1;
            }
        }
    } else if (round <= 0) {
        // Every digit lies below the rounding position.
        out.digits[0] = '0';
        out.start = 0;
        out.n = 1;
        out.dp = 1;
        return out;
    }
    while (n > 1 and out.digits[i + @as(usize, @intCast(n)) - 1] == '0') n -= 1;
    out.start = i;
    out.n = @intCast(n);
    return out;
}

/// Seventeen digits always identify a double; show fewer when the shorter form (a run of 9s
/// rounded up, or a run of 0s dropped) still converts back to `r`.
fn shorten(z: []const u8, r: f64, dp: i32, n: i32, exp: i32, round: i32) i32 {
    if (z[15] == '9' and z[14] == '9') {
        var jj: usize = 14;
        while (jj > 0 and z[jj - 1] == '9') jj -= 1;
        var v: u64 = 1;
        if (jj > 0) v = digitsValue(z[0..jj]) + 1;
        if (r == fromDecimal(v, exp + n - @as(i32, @intCast(jj)))) return @intCast(jj + 1);
    } else if (dp >= n or (z[15] == '0' and z[14] == '0' and z[13] == '0')) {
        var jj: usize = 13;
        while (jj > 1 and z[jj - 1] == '0') jj -= 1;
        if (r == fromDecimal(digitsValue(z[0..jj]), exp + n - @as(i32, @intCast(jj)))) return @intCast(jj + 1);
    }
    return round;
}

fn digitsValue(z: []const u8) u64 {
    var v: u64 = 0;
    for (z) |c| v = v * 10 + (c - '0');
    return v;
}

/// Longest output of `formatReal`.
pub const real_buf_len = 32;

/// How SQL shows a real: "%!.17g" ("1.0", "0.1", "1.0e+100", "Inf").
pub fn formatReal(buf: *[real_buf_len]u8, v: f64) []const u8 {
    return formatGeneral(buf, v, "Inf", "-Inf");
}

/// As `quote()` shows it: infinities become the literal 9.0e+999, which reads back as one.
pub fn formatRealLiteral(buf: *[real_buf_len]u8, v: f64) []const u8 {
    return formatGeneral(buf, v, "9.0e+999", "-9.0e+999");
}

fn formatGeneral(buf: *[real_buf_len]u8, v: f64, inf: []const u8, neg_inf: []const u8) []const u8 {
    const d = decode(v, 17, 20);
    switch (d.special) {
        .nan => return "NaN",
        .inf => return if (d.negative) neg_inf else inf,
        .none => {},
    }
    const z = d.slice();
    var w: usize = 0;
    if (d.negative) {
        buf[w] = '-';
        w += 1;
    }
    const exp = d.dp - 1;
    if (exp < -4 or exp > 16) {
        buf[w] = z[0];
        buf[w + 1] = '.';
        w += 2;
        if (z.len == 1) {
            buf[w] = '0';
            w += 1;
        } else {
            @memcpy(buf[w..][0 .. z.len - 1], z[1..]);
            w += z.len - 1;
        }
        buf[w] = 'e';
        buf[w + 1] = if (exp < 0) '-' else '+';
        w += 2;
        const mag: u32 = @abs(exp);
        if (mag >= 100) {
            buf[w] = '0' + @as(u8, @intCast(mag / 100));
            w += 1;
        }
        buf[w] = '0' + @as(u8, @intCast(mag / 10 % 10));
        buf[w + 1] = '0' + @as(u8, @intCast(mag % 10));
        return buf[0 .. w + 2];
    }
    w += fixed(buf[w..], &d, null);
    return buf[0..w];
}

/// Digits in positional notation. `places` null: as many as there are, at least one.
fn fixed(out: []u8, d: *const Decoded, places: ?usize) usize {
    const z = d.slice();
    var w: usize = 0;
    var j: usize = 0;
    if (d.dp <= 0) {
        out[0] = '0';
        w = 1;
    } else {
        const whole: usize = @intCast(d.dp);
        while (w < whole) : (w += 1) {
            out[w] = if (j < z.len) z[j] else '0';
            if (j < z.len) j += 1;
        }
    }
    if (places) |p| if (p == 0) return w;
    out[w] = '.';
    w += 1;
    const from = w;
    var gap: i32 = -d.dp;
    while (gap > 0 and (places == null or w - from < places.?)) : (gap -= 1) {
        out[w] = '0';
        w += 1;
    }
    while (j < z.len and (places == null or w - from < places.?)) : (j += 1) {
        out[w] = z[j];
        w += 1;
    }
    const want = places orelse 1;
    while (w - from < want) : (w += 1) out[w] = '0';
    return w;
}

/// Longest output of `formatFixed`: sign, 309 digits, point, places.
pub const fixed_buf_len = 384;

/// "%.*f" with up to 30 places; `max_digits` significant digits (16, or 20 for round()).
pub fn formatFixed(buf: *[fixed_buf_len]u8, v: f64, places: u8, max_digits: i32) []const u8 {
    const p = @min(places, 30);
    const d = decode(v, -@as(i32, p), max_digits);
    switch (d.special) {
        .nan => return "NaN",
        .inf => return if (d.negative) "-Inf" else "Inf",
        .none => {},
    }
    var w: usize = 0;
    if (d.negative) {
        buf[0] = '-';
        w = 1;
    }
    w += fixed(buf[w..], &d, p);
    return buf[0..w];
}

/// SQL round(): half away from zero on the decimal digits, like SQLite.
pub fn roundTo(r: f64, places: u8) f64 {
    if (!(r >= -4503599627370496.0 and r <= 4503599627370496.0)) return r;
    if (places == 0) {
        var i: i64 = @intFromFloat(r);
        const f = r - @as(f64, @floatFromInt(i));
        if (f >= 0.5) i += 1 else if (f <= -0.5) i -= 1;
        return @floatFromInt(i);
    }
    var buf: [fixed_buf_len]u8 = undefined;
    return parse(formatFixed(&buf, r, places, 20)).value;
}

pub fn isSpace(c: u8) bool {
    return c == ' ' or (c >= 9 and c <= 13);
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

pub const Parsed = struct {
    value: f64 = 0,
    /// Some prefix of the text is a number.
    prefix: bool = false,
    /// The whole text (white space aside) is a number.
    whole: bool = false,
    /// A decimal point or an exponent was seen.
    real: bool = false,
    /// The word "Inf".
    special: bool = false,
};

/// Read a real from the start of `text`, ignoring white space around it.
pub fn parse(text: []const u8) Parsed {
    var out: Parsed = .{};
    var i: usize = 0;
    while (i < text.len and isSpace(text[i])) i += 1;
    var neg = false;
    if (i < text.len and (text[i] == '-' or text[i] == '+')) {
        neg = text[i] == '-';
        i += 1;
    }
    const limit = (std.math.maxInt(u64) - 9) / 10;
    var s: u64 = 0;
    var d: i64 = 0;
    while (i < text.len and isDigit(text[i])) : (i += 1) {
        out.prefix = true;
        if (s >= limit) d += 1 else s = s * 10 + (text[i] - '0');
    }
    if (i < text.len and text[i] == '.') {
        const digits = i + 1 < text.len and isDigit(text[i + 1]);
        if (!digits and !out.prefix) return out;
        i += 1;
        out.real = true;
        out.prefix = true;
        while (i < text.len and isDigit(text[i])) : (i += 1) if (s < limit) {
            s = s * 10 + (text[i] - '0');
            d -= 1;
        };
    } else if (!out.prefix) {
        if (std.ascii.eqlIgnoreCase(text[i..], "inf")) {
            const inf = std.math.inf(f64);
            return .{ .value = if (neg) -inf else inf, .prefix = true, .whole = true, .real = true, .special = true };
        }
        return out;
    }
    if (i < text.len and (text[i] == 'e' or text[i] == 'E')) {
        var k = i + 1;
        var eneg = false;
        if (k < text.len and (text[k] == '-' or text[k] == '+')) {
            eneg = text[k] == '-';
            k += 1;
        }
        if (k < text.len and isDigit(text[k])) {
            var exp: i64 = 0;
            while (k < text.len and isDigit(text[k])) : (k += 1) exp = @min(exp * 10 + (text[k] - '0'), 1 << 40);
            d += if (eneg) -exp else exp;
            out.real = true;
            i = k;
        }
    }
    out.value = fromDecimal(s, d);
    if (neg) out.value = -out.value;
    while (i < text.len and isSpace(text[i])) i += 1;
    out.whole = i == text.len;
    return out;
}

pub const IntPrefix = struct {
    /// Clamped to the i64 range.
    value: i64 = 0,
    digits: bool = false,
    overflow: bool = false,
    /// Nothing but white space follows the digits.
    whole: bool = false,
};

/// Read a decimal integer from the start of `text`.
pub fn parseInt(text: []const u8) IntPrefix {
    var out: IntPrefix = .{};
    var i: usize = 0;
    while (i < text.len and isSpace(text[i])) i += 1;
    var neg = false;
    if (i < text.len and (text[i] == '-' or text[i] == '+')) {
        neg = text[i] == '-';
        i += 1;
    }
    var v: i128 = 0;
    while (i < text.len and isDigit(text[i])) : (i += 1) {
        out.digits = true;
        if (v < 1 << 70) v = v * 10 + (text[i] - '0');
    }
    if (neg) v = -v;
    const clamped = std.math.clamp(v, std.math.minInt(i64), std.math.maxInt(i64));
    out.overflow = clamped != v;
    out.value = @intCast(clamped);
    while (i < text.len and isSpace(text[i])) i += 1;
    out.whole = out.digits and i == text.len;
    return out;
}

/// Truncate towards zero, clamping to the i64 range (NaN is 0).
pub fn realToInt(r: f64) i64 {
    if (std.math.isNan(r)) return 0;
    if (r < -9223372036854774784.0) return std.math.minInt(i64);
    if (r > 9223372036854774784.0) return std.math.maxInt(i64);
    return @intFromFloat(r);
}

test "reals print as sqlite3 3.55 prints them" {
    // Expected text: `sqlite3 :memory: "select ..."`, SQLite 3.55.0.
    const cases = [_]struct { f64, []const u8 }{
        .{ 0.30000000000000004, "0.30000000000000004" }, .{ 1e100, "1.0e+100" },
        .{ 1.0, "1.0" },                                 .{ 1e15, "1000000000000000.0" },
        .{ 1e16, "10000000000000000.0" },                .{ 123456789012345678.0, "1.2345678901234568e+17" },
        .{ 1.0 / 3.0, "0.33333333333333332" },           .{ 2.5e-5, "2.5e-05" },
        .{ 0.0001, "0.0001" },                           .{ 1e17, "1.0e+17" },
        .{ 9007199254740993.0, "9007199254740992.0" },   .{ 5e-324, "4.9406564584124654e-324" },
        .{ 3.14, "3.14" },                               .{ -std.math.inf(f64), "-Inf" },
        .{ -0.0, "0.0" },                                .{ 9223372036854775808.0, "9.2233720368547758e+18" },
    };
    for (cases) |c| {
        var buf: [real_buf_len]u8 = undefined;
        try std.testing.expectEqualStrings(c[1], formatReal(&buf, c[0]));
    }
}

test "every double the parser reads is the nearest one" {
    // std.fmt.parseFloat is an independent, correctly rounding parser.
    var prng = std.Random.DefaultPrng.init(7);
    const rnd = prng.random();
    for (0..20000) |_| {
        const x: f64 = @bitCast(rnd.int(u64));
        if (!std.math.isFinite(x)) continue;
        var buf: [real_buf_len]u8 = undefined;
        const s = formatReal(&buf, x);
        const want = try std.fmt.parseFloat(f64, s);
        try std.testing.expectEqual(x, want);
        try std.testing.expectEqual(want, parse(s).value);
    }
}
