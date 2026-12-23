//! zfactor - print prime factors, as GNU factor does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;

pub const std_options = core.std_options;

const help =
    \\Usage: zfactor [OPTION] [NUMBER]...
    \\Print the prime factors of each specified integer NUMBER. If none are specified
    \\on the command line, read them from standard input.
    \\
    \\  -h, --exponents  print repeated factors in form p^e unless e is 1
    \\      --help       display this help and exit
    \\      --version    output version information and exit
    \\
    \\Numbers may have up to 4096 bits, but a number with two large prime factors takes
    \\very long. Factors above 64 bits are tested for being prime with 40 rounds of
    \\Miller and Rabin's test, which could in theory be wrong.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zfactor", help, run);
}

const O = enum { exponents, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .exponents, .s = 'h', .l = "exponents" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

var exponents = false;

fn run(args: []const []const u8) u8 {
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .exponents => exponents = true,
        .help => core.help(),
        .version => core.version(),
    };
    var ok = true;
    if (p.operands.items.len > 0) {
        for (p.operands.items) |a| ok = one(a) and ok;
        return @intFromBool(!ok);
    }
    const buf = core.alloc(u8, 65536);
    var word: std.ArrayListUnmanaged(u8) = .empty;
    while (!core.out.failed()) {
        const n = core.text.read(0, buf) catch |e| {
            core.fail(e, "error reading input", .{});
            return 1;
        };
        // The end of the input ends the last word.
        for (if (n == 0) "\n" else buf[0..n]) |c| {
            if (c != ' ' and c != '\t' and c != '\n') {
                word.append(core.arena, c) catch core.oom();
            } else if (word.items.len > 0) {
                // As in GNU, a NUL ends the number.
                ok = one(std.mem.sliceTo(word.items, 0)) and ok;
                word.clearRetainingCapacity();
            }
        }
        if (n == 0) break;
    }
    return @intFromBool(!ok);
}

const max_limbs = 64;
/// A number of any size that is supported, lowest part first.
const Big = [max_limbs]u64;

/// The factors found so far.
var small: [4096]u64 = undefined;
var small_n: usize = 0;
var large: [64]Big = undefined;
var large_n: usize = 0;

fn one(arg: []const u8) bool {
    var s = std.mem.trimStart(u8, arg, " ");
    if (s.len > 0 and s[0] == '+') s = s[1..];
    if (s.len == 0 or std.mem.indexOfNone(u8, s, "0123456789") != null) {
        core.warn("{f} is not a valid positive integer", .{core.q(arg)});
        return false;
    }
    s = std.mem.trimStart(u8, s, "0");
    if (s.len == 0) s = "0";
    small_n = 0;
    large_n = 0;
    if (s.len <= 19) {
        const n = std.fmt.parseInt(u64, s, 10) catch unreachable;
        if (n > 1) factor64(n);
    } else {
        var n: Big = @splat(0);
        for (s) |c| if (!mulAdd(&n, 10, c - '0')) {
            core.warn("{f} is too large", .{core.q(arg)});
            return false;
        };
        factorBig(n);
    }
    print(s);
    return true;
}

fn print(s: []const u8) void {
    const out = core.out;
    std.sort.insertion(u64, small[0..small_n], {}, std.sort.asc(u64));
    std.sort.insertion(Big, large[0..large_n], {}, struct {
        fn less(_: void, a: Big, b: Big) bool {
            return order(&a, &b) == .lt;
        }
    }.less);
    out.write(s);
    out.byte(':');
    var i: usize = 0;
    while (i < small_n) {
        var k: usize = 1;
        if (exponents) while (i + k < small_n and small[i + k] == small[i]) : (k += 1) {};
        out.print(" {d}", .{small[i]});
        if (k > 1) out.print("^{d}", .{k});
        i += k;
    }
    i = 0;
    while (i < large_n) {
        var k: usize = 1;
        if (exponents) while (i + k < large_n and order(&large[i + k], &large[i]) == .eq) : (k += 1) {};
        out.byte(' ');
        printBig(large[i]);
        if (k > 1) out.print("^{d}", .{k});
        i += k;
    }
    out.byte('\n');
}

noinline fn printBig(v: Big) void {
    var n = v;
    var parts: [max_limbs * 2]u64 = undefined;
    var k: usize = 0;
    while (true) : (k += 1) {
        parts[k] = divSmall(&n, 1000000000000000000);
        if (isZero(&n)) break;
    }
    core.out.print("{d}", .{parts[k]});
    while (k > 0) {
        k -= 1;
        core.out.print("{d:0>18}", .{parts[k]});
    }
}

// ── Numbers of several parts ────────────────────────────────────────────────

fn mulAdd(n: *Big, m: u64, a: u64) bool {
    var carry: u64 = a;
    for (n) |*l| {
        const x = @as(u128, l.*) * m + carry;
        l.* = @truncate(x);
        carry = @intCast(x >> 64);
    }
    return carry == 0;
}

/// Divide by a single part and return the remainder.
fn divSmall(n: *Big, d: u64) u64 {
    var r: u64 = 0;
    var i: usize = n.len;
    while (i > 0) {
        i -= 1;
        const x = @as(u128, r) << 64 | n[i];
        if (x == 0) continue;
        n[i] = @intCast(x / d);
        r = @intCast(x % d);
    }
    return r;
}

fn isZero(n: []const u64) bool {
    return std.mem.allEqual(u64, n, 0);
}

fn order(a: []const u64, b: []const u64) std.math.Order {
    var i = a.len;
    while (i > 0) {
        i -= 1;
        if (a[i] != b[i]) return std.math.order(a[i], b[i]);
    }
    return .eq;
}

/// a -= b, and whether that went below zero.
fn sub(a: []u64, b: []const u64) bool {
    var borrow: u1 = 0;
    for (a, b) |*x, y| {
        const d = @subWithOverflow(x.*, y);
        const e = @subWithOverflow(d[0], borrow);
        x.* = e[0];
        borrow = d[1] | e[1];
    }
    return borrow == 1;
}

fn shiftRight(a: []u64) void {
    for (0..a.len) |i| a[i] = a[i] >> 1 | if (i + 1 < a.len) a[i + 1] << 63 else 0;
}

// ── Small primes ────────────────────────────────────────────────────────────

const limit = 5000;
/// Odd primes below `limit`, with what makes a test for divisibility cheap: `n` is
/// a multiple of `p` when n * inverse, taken modulo 2^64, is at most `most`.
const Small = struct { p: u64, inverse: u64, most: u64 };
const primes = blk: {
    @setEvalBranchQuota(200000);
    var composite: [limit]bool = @splat(false);
    var list: [668]Small = undefined;
    var n: usize = 0;
    var i: usize = 3;
    while (i < limit) : (i += 2) {
        if (composite[i]) continue;
        list[n] = .{ .p = i, .inverse = inverse64(i), .most = std.math.maxInt(u64) / i };
        n += 1;
        var k = i * i;
        while (k < limit) : (k += 2 * i) composite[k] = true;
    }
    if (n != list.len) @compileError("the number of primes is wrong");
    break :blk list;
};

/// The inverse of an odd number modulo 2^64.
fn inverse64(n: u64) u64 {
    var x: u64 = n *% 3 ^ 2;
    for (0..4) |_| x *%= 2 -% n *% x;
    return x;
}

fn add(p: u64) void {
    small[small_n] = p;
    small_n += 1;
}

fn factor64(v: u64) void {
    var n = v;
    while (n & 1 == 0) : (n >>= 1) add(2);
    for (&primes) |q| {
        if (q.p * q.p > n) break;
        while (true) {
            const x = n *% q.inverse;
            if (x > q.most) break;
            add(q.p);
            n = x;
        }
    } else return split(1, .{n});
    if (n > 1) add(n);
}

/// Kept out of the way of small numbers, which need none of this stack.
noinline fn factorBig(v: Big) void {
    var n = v;
    while (n[0] & 1 == 0) {
        add(2);
        shiftRight(&n);
    }
    for (&primes) |q| {
        while (true) {
            if (isZero(n[1..])) return if (n[0] > 1) factor64(n[0]);
            var x = n;
            if (divSmall(&x, q.p) != 0) break;
            add(q.p);
            n = x;
        }
    }
    dispatch(n);
}

/// Go on with the least number of parts that `n` fits in.
fn dispatch(n: Big) void {
    inline for ([_]usize{ 1, 2, 4, 8, 16, 32, 64 }) |k| {
        if (isZero(n[k..])) return split(k, n[0..k].*);
    }
}

/// Split a number without small factors.
noinline fn split(comptime k: usize, n: [k]u64) void {
    if (isZero(n[1..]) and n[0] == 1) return;
    const M = Mod(k);
    const m: M = .init(n);
    if (m.isPrime()) {
        if (k == 1) return add(n[0]);
        large[large_n] = @splat(0);
        large[large_n][0..k].* = n;
        large_n += 1;
        return;
    }
    const f = m.findFactor();
    for ([_][k]u64{ f, quotient(k, n, f) }) |x| {
        var b: Big = @splat(0);
        b[0..k].* = x;
        dispatch(b);
    }
}

/// n / d for a `d` that divides `n`.
fn quotient(comptime k: usize, n: [k]u64, d: [k]u64) [k]u64 {
    if (k == 1) return .{n[0] / d[0]};
    var q: [k]u64 = @splat(0);
    var r: [k + 1]u64 = @splat(0);
    var wide: [k + 1]u64 = @splat(0);
    wide[0..k].* = d;
    var i: usize = k * 64;
    while (i > 0) {
        i -= 1;
        var j: usize = k;
        while (j > 0) : (j -= 1) r[j] = r[j] << 1 | r[j - 1] >> 63;
        r[0] = r[0] << 1 | (n[i / 64] >> @intCast(i % 64) & 1);
        if (order(&r, &wide) != .lt) {
            _ = sub(&r, &wide);
            q[i / 64] |= @as(u64, 1) << @intCast(i % 64);
        }
    }
    return q;
}

/// Arithmetic modulo an odd number, on numbers in Montgomery's form.
fn Mod(comptime k: usize) type {
    return struct {
        const Self = @This();
        const Num = [k]u64;

        n: Num,
        inverse: u64,
        one: Num,

        fn init(n: Num) Self {
            var m: Self = .{ .n = n, .inverse = 0 -% inverse64(n[0]), .one = undefined };
            // 2^(64k) mod n, by doubling 1.
            var x: Num = @splat(0);
            x[0] = 1;
            for (0..64 * k) |_| x = m.sum(x, x);
            m.one = x;
            return m;
        }

        inline fn sum(m: *const Self, a: Num, b: Num) Num {
            var r: Num = undefined;
            var carry: u1 = 0;
            for (&r, a, b) |*x, y, z| {
                const s = @addWithOverflow(y, z);
                const t = @addWithOverflow(s[0], carry);
                x.* = t[0];
                carry = s[1] | t[1];
            }
            if (carry == 1 or order(&r, &m.n) != .lt) _ = sub(&r, &m.n);
            return r;
        }

        inline fn difference(m: *const Self, a: Num, b: Num) Num {
            return if (order(&a, &b) == .lt) blk: {
                var r = b;
                _ = sub(&r, &a);
                var s = m.n;
                _ = sub(&s, &r);
                break :blk s;
            } else blk: {
                var r = a;
                _ = sub(&r, &b);
                break :blk r;
            };
        }

        inline fn product(m: *const Self, a: Num, b: Num) Num {
            if (k == 1) {
                const x = @as(u128, a[0]) * b[0];
                const q = @as(u64, @truncate(x)) *% m.inverse;
                const y = @as(u128, q) * m.n[0];
                // The low halves add up to 0 or 2^64.
                const carry: u64 = @intFromBool(@as(u64, @truncate(x)) != 0);
                const hi = @as(u128, @as(u64, @intCast(x >> 64))) + @as(u64, @intCast(y >> 64)) + carry;
                return .{@intCast(if (hi >= m.n[0]) hi - m.n[0] else hi)};
            }
            var t: [k + 2]u64 = @splat(0);
            for (0..k) |i| {
                var c: u64 = 0;
                for (0..k) |j| {
                    const x = @as(u128, a[j]) * b[i] + t[j] + c;
                    t[j] = @truncate(x);
                    c = @intCast(x >> 64);
                }
                var top = @as(u128, t[k]) + c;
                t[k] = @truncate(top);
                t[k + 1] = @intCast(top >> 64);
                const q = t[0] *% m.inverse;
                c = @intCast((@as(u128, q) * m.n[0] + t[0]) >> 64);
                for (1..k) |j| {
                    const x = @as(u128, q) * m.n[j] + t[j] + c;
                    t[j - 1] = @truncate(x);
                    c = @intCast(x >> 64);
                }
                top = @as(u128, t[k]) + c;
                t[k - 1] = @truncate(top);
                t[k] = t[k + 1] + @as(u64, @intCast(top >> 64));
            }
            var r = t[0..k].*;
            if (t[k] != 0 or order(&r, &m.n) != .lt) _ = sub(&r, &m.n);
            return r;
        }

        fn number(m: *const Self, v: u64) Num {
            var r: Num = @splat(0);
            var i: u7 = 64;
            while (i > 0) {
                i -= 1;
                r = m.sum(r, r);
                if (v >> @intCast(i) & 1 == 1) r = m.sum(r, m.one);
            }
            return r;
        }

        /// Miller and Rabin's test. For 64 bits these bases leave no doubt; see
        /// "Strong pseudoprimes to the first 12 prime bases" (OEIS A014233).
        fn isPrime(m: *const Self) bool {
            var d = m.n;
            d[0] -= 1;
            var minus_one = m.n;
            _ = sub(&minus_one, &m.one);
            var twos: usize = 0;
            while (d[0] & 1 == 0) : (twos += 1) shiftRight(&d);
            var bases: usize = 1;
            if (!m.passes(2, d, twos, minus_one)) return false;
            for (&primes) |q| {
                if (bases == if (k == 1) 12 else 40) break;
                bases += 1;
                if (!m.passes(q.p, d, twos, minus_one)) return false;
            }
            return true;
        }

        fn passes(m: *const Self, base: u64, d: Num, twos: usize, minus_one: Num) bool {
            const b = m.number(base);
            var x = m.one;
            var i: usize = 64 * k;
            while (i > 0) {
                i -= 1;
                x = m.product(x, x);
                if (d[i / 64] >> @intCast(i % 64) & 1 == 1) x = m.product(x, b);
            }
            if (std.mem.eql(u64, &x, &m.one) or std.mem.eql(u64, &x, &minus_one)) return true;
            for (1..twos) |_| {
                x = m.product(x, x);
                if (std.mem.eql(u64, &x, &minus_one)) return true;
            }
            return false;
        }

        /// Pollard's rho method with Brent's way of finding the cycle.
        fn findFactor(m: *const Self) Num {
            var c: u64 = 1;
            while (true) : (c += 1) {
                const add_c = m.number(c);
                var y = m.number(2);
                var x = y;
                var saved = y;
                var q = m.one;
                var g: Num = @splat(0);
                g[0] = 1;
                var r: usize = 1;
                while (isOne(g)) : (r *= 2) {
                    x = y;
                    for (0..r) |_| y = m.sum(m.product(y, y), add_c);
                    var done: usize = 0;
                    while (done < r and isOne(g)) {
                        saved = y;
                        const batch = @min(@as(usize, 128), r - done);
                        for (0..batch) |_| {
                            y = m.sum(m.product(y, y), add_c);
                            q = m.product(q, m.difference(x, y));
                        }
                        g = gcd(q, m.n);
                        done += batch;
                    }
                }
                if (std.mem.eql(u64, &g, &m.n)) {
                    // Several factors were met in one batch; go through it singly.
                    while (true) {
                        saved = m.sum(m.product(saved, saved), add_c);
                        g = gcd(m.difference(x, saved), m.n);
                        if (!isOne(g)) break;
                    }
                }
                if (!std.mem.eql(u64, &g, &m.n)) return g;
            }
        }

        fn isOne(a: Num) bool {
            return a[0] == 1 and isZero(a[1..]);
        }

        /// The greatest common divisor with an odd number.
        fn gcd(a0: Num, odd: Num) Num {
            var a = a0;
            var b = odd;
            if (isZero(&a)) return b;
            while (true) {
                while (a[0] & 1 == 0) shiftRight(&a);
                switch (order(&a, &b)) {
                    .eq => return a,
                    .lt => std.mem.swap(Num, &a, &b),
                    .gt => {},
                }
                _ = sub(&a, &b);
            }
        }
    };
}
