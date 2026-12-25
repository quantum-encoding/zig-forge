//! Number <-> text exactly as ECMA-262 specifies: shortest round-trip decimal output, exact
//! decimal arithmetic for toFixed/toExponential/toPrecision, and the string numeric grammar.
const std = @import("std");
const unicode = @import("unicode.zig");
const View = @import("string.zig").View;

/// Decimal literal text (digits, optional point and exponent) to the nearest double.
pub fn parseDecimal(s: []const u8) f64 {
    // std refuses a trailing point ("1.") and a bare exponent base; normalize those.
    return std.fmt.parseFloat(f64, s) catch blk: {
        var buf: [64]u8 = undefined;
        const dot = std.mem.indexOfScalar(u8, s, '.') orelse break :blk std.math.nan(f64);
        // "123." or "123.e5": drop the point.
        if (dot + 1 < s.len and s[dot + 1] >= '0' and s[dot + 1] <= '9') break :blk std.math.nan(f64);
        if (s.len <= buf.len) {
            @memcpy(buf[0..dot], s[0..dot]);
            @memcpy(buf[dot .. s.len - 1], s[dot + 1 ..]);
            break :blk std.fmt.parseFloat(f64, buf[0 .. s.len - 1]) catch std.math.nan(f64);
        }
        const mant = std.fmt.parseFloat(f64, s[0..dot]) catch break :blk std.math.nan(f64);
        break :blk mant;
    };
}

/// Digits in `radix` (all valid) to the nearest double. Power-of-two radixes round exactly;
/// the others accumulate, which ECMA-262 allows past 20 significant digits.
pub fn parseRadix(s: View, radix: u8) f64 {
    var x: f64 = 0;
    const n = s.len();
    var i: usize = 0;
    while (i < n and s.at(i) == '0') i += 1;
    if (!std.math.isPowerOfTwo(radix)) {
        if (radix == 10) {
            var buf: [400]u8 = undefined;
            if (n - i <= buf.len) {
                for (i..n) |k| buf[k - i] = @intCast(s.at(k));
                return if (n == i) 0 else parseDecimal(buf[0 .. n - i]);
            }
        }
        while (i < n) : (i += 1) x = x * @as(f64, @floatFromInt(radix)) + @as(f64, @floatFromInt(digit(s.at(i)).?));
        return x;
    }
    const bits: u6 = std.math.log2_int(u8, radix);
    var mant: u64 = 0;
    var sticky = false;
    var exp: i32 = 0;
    while (i < n) : (i += 1) {
        const d = digit(s.at(i)).?;
        var b: u6 = bits;
        while (b > 0) {
            b -= 1;
            const bit: u64 = (d >> @intCast(b)) & 1;
            if (mant >> 62 == 0) {
                mant = mant << 1 | bit;
            } else {
                exp +|= 1;
                if (bit != 0) sticky = true;
            }
        }
    }
    // 63 significant bits plus a sticky bit convert with one correct rounding.
    mant = mant << 1 | @intFromBool(sticky);
    return std.math.ldexp(@as(f64, @floatFromInt(mant)), exp - 1);
}

pub fn digit(c: u16) ?u8 {
    return switch (c) {
        '0'...'9' => @intCast(c - '0'),
        'a'...'z' => @intCast(c - 'a' + 10),
        'A'...'Z' => @intCast(c - 'A' + 10),
        else => null,
    };
}

pub fn trim(v: View) View {
    var a: usize = 0;
    var b = v.len();
    while (a < b and unicode.isSpace(v.at(a))) a += 1;
    while (b > a and unicode.isSpace(v.at(b - 1))) b -= 1;
    return v.slice(a, b);
}

/// Length of the longest prefix of `v` that is a StrDecimalLiteral without `Infinity`,
/// copied to `buf` when it fits.
fn decimalPrefix(v: View) usize {
    const n = v.len();
    var i: usize = 0;
    if (i < n and (v.at(i) == '+' or v.at(i) == '-')) i += 1;
    var digits: usize = 0;
    while (i < n and isDigit(v.at(i))) : (i += 1) digits += 1;
    if (i < n and v.at(i) == '.') {
        const dot = i;
        i += 1;
        while (i < n and isDigit(v.at(i))) : (i += 1) digits += 1;
        if (digits == 0) return 0;
        _ = dot;
    }
    if (digits == 0) return 0;
    if (i < n and (v.at(i) == 'e' or v.at(i) == 'E')) {
        var j = i + 1;
        if (j < n and (v.at(j) == '+' or v.at(j) == '-')) j += 1;
        if (j < n and isDigit(v.at(j))) {
            while (j < n and isDigit(v.at(j))) j += 1;
            i = j;
        }
    }
    return i;
}

fn isDigit(c: u16) bool {
    return c >= '0' and c <= '9';
}

fn decimalValue(gpa: std.mem.Allocator, v: View) error{OutOfMemory}!f64 {
    var sign: f64 = 1;
    var s = v;
    if (s.at(0) == '+' or s.at(0) == '-') {
        if (s.at(0) == '-') sign = -1;
        s = s.slice(1, s.len());
    }
    var small: [128]u8 = undefined;
    const buf = if (s.len() <= small.len) small[0..s.len()] else try gpa.alloc(u8, s.len());
    defer if (s.len() > small.len) gpa.free(buf);
    for (buf, 0..) |*o, i| o.* = @intCast(s.at(i));
    return sign * parseDecimal(buf);
}

/// StringToNumber.
pub fn fromString(gpa: std.mem.Allocator, str: View) error{OutOfMemory}!f64 {
    const v = trim(str);
    const n = v.len();
    if (n == 0) return 0;
    if (n > 2 and v.at(0) == '0') {
        const radix: u8 = switch (v.at(1)) {
            'x', 'X' => 16,
            'o', 'O' => 8,
            'b', 'B' => 2,
            else => 0,
        };
        if (radix != 0) {
            for (2..n) |i| if ((digit(v.at(i)) orelse 99) >= radix) return std.math.nan(f64);
            return parseRadix(v.slice(2, n), radix);
        }
    }
    const signed = v.at(0) == '+' or v.at(0) == '-';
    if (v.slice(@intFromBool(signed), n).eqlAscii("Infinity"))
        return if (v.at(0) == '-') -std.math.inf(f64) else std.math.inf(f64);
    if (decimalPrefix(v) != n) return std.math.nan(f64);
    return decimalValue(gpa, v);
}

/// The global `parseFloat`.
pub fn parseFloatPrefix(gpa: std.mem.Allocator, str: View) error{OutOfMemory}!f64 {
    const v = trim(str);
    if (v.len() == 0) return std.math.nan(f64);
    const signed: usize = @intFromBool(v.at(0) == '+' or v.at(0) == '-');
    if (v.len() - signed >= 8 and v.slice(signed, signed + 8).eqlAscii("Infinity"))
        return if (v.at(0) == '-') -std.math.inf(f64) else std.math.inf(f64);
    const n = decimalPrefix(v);
    if (n == 0) return std.math.nan(f64);
    return decimalValue(gpa, v.slice(0, n));
}

/// Shortest decimal digits: value = 0.d1d2d3... * 10^point.
const Digits = struct { buf: [32]u8, len: usize, point: i32 };

fn shortest(x: f64) Digits {
    var tmp: [64]u8 = undefined;
    const s = std.fmt.float.render(&tmp, x, .{ .mode = .scientific }) catch "0e0"; // 64 bytes always suffice
    var d: Digits = .{ .buf = undefined, .len = 0, .point = 0 };
    const e = std.mem.indexOfScalar(u8, s, 'e').?;
    for (s[0..e]) |c| if (c != '.') {
        d.buf[d.len] = c;
        d.len += 1;
    };
    d.point = (std.fmt.parseInt(i32, s[e + 1 ..], 10) catch 0) + 1;
    return d;
}

pub const max_string = 32;

/// Writes into a buffer the caller sized for the longest result. Bytes past the end are
/// dropped, so a sizing mistake gives short text, never a crash.
const Out = struct {
    buf: []u8,
    len: usize = 0,

    fn byte(w: *Out, c: u8) void {
        if (w.len == w.buf.len) return;
        w.buf[w.len] = c;
        w.len += 1;
    }
    fn bytes(w: *Out, s: []const u8) void {
        for (s) |c| w.byte(c);
    }
    fn splat(w: *Out, c: u8, n: usize) void {
        for (0..n) |_| w.byte(c);
    }
    fn int(w: *Out, x: u64) void {
        var tmp: [20]u8 = undefined;
        var i: usize = tmp.len;
        var n = x;
        while (true) {
            i -= 1;
            tmp[i] = @intCast('0' + n % 10);
            n /= 10;
            if (n == 0) break;
        }
        w.bytes(tmp[i..]);
    }
    fn exponent(w: *Out, e: i32) void {
        w.byte('e');
        w.byte(if (e < 0) '-' else '+');
        w.int(@abs(e));
    }
    fn done(w: *const Out) []const u8 {
        return w.buf[0..w.len];
    }
};

/// Number::toString in base 10. `out` needs `max_string` bytes.
pub fn toString(out: *[max_string]u8, x: f64) []const u8 {
    if (x != x) return "NaN";
    if (x == 0) return "0";
    if (std.math.isInf(x)) return if (x < 0) "-Infinity" else "Infinity";
    var w: Out = .{ .buf = out };
    if (@abs(x) < 1e15 and x == @trunc(x)) {
        if (x < 0) w.byte('-');
        w.int(@intFromFloat(@abs(x)));
        return w.done();
    }
    if (x < 0) w.byte('-');
    const d = shortest(@abs(x));
    const digits = d.buf[0..d.len];
    const k: i32 = @intCast(d.len);
    const n = d.point;
    if (k <= n and n <= 21) {
        w.bytes(digits);
        w.splat('0', @intCast(n - k));
    } else if (0 < n and n <= 21) {
        w.bytes(digits[0..@intCast(n)]);
        w.byte('.');
        w.bytes(digits[@intCast(n)..]);
    } else if (-6 < n and n <= 0) {
        w.bytes("0.");
        w.splat('0', @intCast(-n));
        w.bytes(digits);
    } else {
        w.byte(digits[0]);
        if (k > 1) {
            w.byte('.');
            w.bytes(digits[1..]);
        }
        const e = n - 1;
        w.exponent(e);
    }
    return w.done();
}

/// Number::toString in another radix; 1100 integer and 1100 fraction characters suffice.
/// The algorithm (and so the last fraction digit) is V8's, which the specification leaves
/// implementation-approximated.
pub fn toRadix(out: *[2300]u8, value: f64, radix: u8) []const u8 {
    if (value != value) return "NaN";
    if (value == 0) return "0";
    if (std.math.isInf(value)) return if (value < 0) "-Infinity" else "Infinity";
    const chars = "0123456789abcdefghijklmnopqrstuvwxyz";
    const r: f64 = @floatFromInt(radix);
    const mid = 1150;
    var ic: usize = mid;
    var fc: usize = mid;
    const x = @abs(value);
    var integer = @floor(x);
    var fraction = x - integer;
    const next_up: f64 = @bitCast(@as(u64, @bitCast(x)) + 1);
    var delta = @max(0.5 * (next_up - x), std.math.floatTrueMin(f64));
    if (fraction >= delta) {
        out[fc] = '.';
        fc += 1;
        while (true) {
            fraction *= r;
            delta *= r;
            const dg: u8 = @intFromFloat(fraction);
            out[fc] = chars[dg];
            fc += 1;
            fraction -= @floatFromInt(dg);
            if (fraction > 0.5 or (fraction == 0.5 and dg & 1 == 1)) {
                if (fraction + delta > 1) {
                    while (true) {
                        fc -= 1;
                        if (fc == mid) {
                            integer += 1;
                            break;
                        }
                        const d = digit(out[fc]).?;
                        if (d + 1 < radix) {
                            out[fc] = chars[d + 1];
                            fc += 1;
                            break;
                        }
                    }
                    break;
                }
            }
            if (fraction < delta) break;
        }
    }
    // Stop one division before the integer fits in 53 bits, as V8 does.
    while (exponent(integer / r) > 0) {
        integer /= r;
        ic -= 1;
        out[ic] = '0';
    }
    while (true) {
        const rem = @mod(integer, r);
        ic -= 1;
        out[ic] = chars[@intFromFloat(rem)];
        integer = (integer - rem) / r;
        if (integer <= 0) break;
    }
    if (value < 0) {
        ic -= 1;
        out[ic] = '-';
    }
    return out[ic..fc];
}

/// Exponent of the 53-bit integer significand.
fn exponent(x: f64) i32 {
    return @as(i32, @intCast((@as(u64, @bitCast(x)) >> 52) & 0x7ff)) - 1075;
}

/// The exact decimal expansion of a finite positive double.
const Exact = struct {
    /// Most significant first, no leading zeros.
    digits: [800]u8 = undefined,
    len: usize = 0,
    /// value = 0.d1d2d3... * 10^point.
    point: i32 = 0,

    fn init(x: f64) Exact {
        const bits: u64 = @bitCast(x);
        const be: i32 = @intCast(bits >> 52 & 0x7ff);
        var m: u64 = bits & ((1 << 52) - 1);
        var e: i32 = be - 1075;
        if (be == 0) e = -1074 else m |= 1 << 52;
        while (m & 1 == 0 and e < 0) {
            m >>= 1;
            e += 1;
        }
        // Little-endian base 10^9.
        var limbs: [90]u32 = @splat(0);
        var n: usize = 0;
        while (m != 0) : (n += 1) {
            limbs[n] = @intCast(m % 1_000_000_000);
            m /= 1_000_000_000;
        }
        // m * 2^e, or m * 5^-e with -e decimal places.
        const base: u32 = if (e >= 0) 2 else 5;
        const step: u32 = if (e >= 0) 29 else 13;
        var left: u32 = @abs(e);
        while (left > 0) {
            const k = @min(left, step);
            left -= k;
            var f: u32 = 1; // base^k < 2^31 for these steps
            for (0..k) |_| f *= base;
            var carry: u64 = 0;
            for (limbs[0..n]) |*l| {
                carry += @as(u64, l.*) * f;
                l.* = @intCast(carry % 1_000_000_000);
                carry /= 1_000_000_000;
            }
            while (carry != 0) : (n += 1) {
                limbs[n] = @intCast(carry % 1_000_000_000);
                carry /= 1_000_000_000;
            }
        }
        var out: Exact = .{};
        var i = n;
        while (i > 0) {
            i -= 1;
            var chunk: [9]u8 = undefined;
            var l = limbs[i];
            var j: usize = 9;
            while (j > 0) {
                j -= 1;
                chunk[j] = @intCast('0' + l % 10);
                l /= 10;
            }
            var s: []const u8 = &chunk;
            if (out.len == 0) while (s.len > 0 and s[0] == '0') {
                s = s[1..];
            };
            @memcpy(out.digits[out.len..][0..s.len], s);
            out.len += s.len;
        }
        out.point = @as(i32, @intCast(out.len)) - (if (e < 0) -e else 0);
        return out;
    }

    /// Keep `n` digits after position 0 (may be <= 0), rounding half up.
    fn round(d: *Exact, n: i32) void {
        if (n < 0) {
            d.len = 0;
            return;
        }
        const k: usize = @intCast(n);
        if (k >= d.len) return;
        const up = d.digits[k] >= '5';
        d.len = k;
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
        // All nines: 0.999 -> 1.000
        std.mem.copyBackwards(u8, d.digits[1 .. k + 1], d.digits[0..k]);
        d.digits[0] = '1';
        d.len = k + 1;
        d.point += 1;
    }

    fn at(d: *const Exact, i: i32) u8 {
        return if (i >= 0 and i < d.len) d.digits[@intCast(i)] else '0';
    }
};

/// Number.prototype.toFixed for |x| < 1e21 and 0 <= f <= 100. `out` needs 130 bytes.
pub fn toFixed(out: []u8, value: f64, f: i32) []const u8 {
    var w: Out = .{ .buf = out };
    const x = @abs(value);
    var d: Exact = if (x == 0) .{} else .init(x);
    d.round(d.point + f);
    if (d.len == 0) d.point = 0;
    if (value < 0) w.byte('-');
    if (d.point <= 0) w.byte('0');
    var i: i32 = @min(d.point, 0);
    while (i < d.point + f) : (i += 1) {
        if (i == d.point) w.byte('.');
        w.byte(if (d.len == 0) '0' else d.at(i));
    }
    return w.done();
}

/// Number.prototype.toExponential; `f` null asks for as many digits as needed.
pub fn toExponential(out: []u8, value: f64, f: ?i32) []const u8 {
    var w: Out = .{ .buf = out };
    const x = @abs(value);
    if (value < 0) w.byte('-');
    var d: Exact = .{};
    var places: i32 = f orelse 0;
    if (x == 0) {
        d.point = 1;
    } else if (f) |n| {
        d = .init(x);
        const p = d.point;
        d.round(n + 1);
        // A carry can add a digit; only n + 1 are printed.
        _ = p;
    } else {
        const s = shortest(x);
        @memcpy(d.digits[0..s.len], s.buf[0..s.len]);
        d.len = s.len;
        d.point = s.point;
        places = @as(i32, @intCast(s.len)) - 1;
    }
    w.byte(d.at(0));
    if (places > 0) {
        w.byte('.');
        var i: i32 = 1;
        while (i <= places) : (i += 1) w.byte(d.at(i));
    }
    const e = d.point - 1;
    w.exponent(e);
    return w.done();
}

/// Number.prototype.toPrecision for 1 <= p <= 100.
pub fn toPrecision(out: []u8, value: f64, p: i32) []const u8 {
    const x = @abs(value);
    var d: Exact = .{ .point = 1 };
    if (x != 0) {
        d = .init(x);
        d.round(p);
    }
    const e = d.point - 1;
    if (e < -6 or e >= p) return toExponential(out, value, p - 1);
    var w: Out = .{ .buf = out };
    if (value < 0) w.byte('-');
    if (e < 0) {
        w.bytes("0.");
        w.splat('0', @intCast(-d.point));
        var i: i32 = 0;
        while (i < p) : (i += 1) w.byte(d.at(i));
        return w.done();
    }
    var i: i32 = 0;
    while (i < p) : (i += 1) {
        if (i == d.point) w.byte('.');
        w.byte(d.at(i));
    }
    return w.done();
}

/// x ** y for finite x and y, x not 0 and y not 0. Computed with 113-bit significands and
/// rounded once: std.math.pow is off by several units in the last place, enough to make
/// 10 ** -5 differ from 1e-5.
pub fn pow(x: f64, y: f64) f64 {
    const is_int = y == @trunc(y);
    if (x < 0 and !is_int) return std.math.nan(f64);
    // Beyond 2^53 every double is even.
    const odd = is_int and @abs(y) < 9007199254740992.0 and @as(i64, @intFromFloat(y)) & 1 == 1;
    const sign: f64 = if (x < 0 and odd) -1 else 1;
    const a: f128 = @abs(x);
    if (a == 1) return sign;
    if (is_int and @abs(y) <= 1 << 20) {
        // Exact squaring steps keep the error near 2^-90 here. Reciprocals come last.
        var n: u32 = @intFromFloat(@abs(y));
        var base = a;
        var r: f128 = 1;
        while (true) {
            if (n & 1 == 1) r *= base;
            n >>= 1;
            if (n == 0) break;
            base *= base;
        }
        return sign * @as(f64, @floatCast(if (y < 0) 1 / r else r));
    }
    // Certain overflow or underflow; also keeps the exponent below in range.
    const e = @as(f128, y) * log128(a);
    if (e > 800) return sign * std.math.inf(f64);
    if (e < -800) return sign * 0.0;
    return sign * @as(f64, @floatCast(exp128(e)));
}

const ln2: f128 = 0.693147180559945309417232121458176568075500134360255;

/// Natural logarithm of a positive normal f128.
fn log128(x: f128) f128 {
    const f = std.math.frexp(x);
    var m = f.significand;
    var k: f128 = @floatFromInt(f.exponent);
    if (m < std.math.sqrt1_2) {
        m *= 2;
        k -= 1;
    }
    // 2 atanh(z), |z| <= 0.172: each term gains five bits.
    const z = (m - 1) / (m + 1);
    const zz = z * z;
    var term = z;
    var sum = z;
    var i: f128 = 3;
    while (i < 60) : (i += 2) {
        term *= zz;
        sum += term / i;
    }
    return k * ln2 + 2 * sum;
}

fn exp128(x: f128) f128 {
    const k = @round(x / ln2);
    const r = x - k * ln2;
    var term: f128 = 1;
    var sum: f128 = 1;
    var i: f128 = 1;
    while (i < 32) : (i += 1) {
        term *= r / i;
        sum += term;
    }
    return std.math.ldexp(sum, @intFromFloat(k));
}

/// ToInt32's modular reduction, as unsigned.
pub fn toUint32(x: f64) u32 {
    if (x >= 0 and x < 4294967296.0) return @intFromFloat(x);
    if (x > -2147483649.0 and x < 0) return @bitCast(@as(i32, @intFromFloat(x)));
    if (x != x or std.math.isInf(x)) return 0;
    const m = @mod(@trunc(x), 4294967296.0);
    return @intFromFloat(m);
}

pub fn toInt32(x: f64) i32 {
    return @bitCast(toUint32(x));
}
