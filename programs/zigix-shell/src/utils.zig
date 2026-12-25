//! Built-ins that could be programs of their own: echo, printf, test, read, kill.
const std = @import("std");
const ast = @import("ast.zig");
const sysm = @import("sys.zig");
const pattern = @import("pattern.zig");
const jobs = @import("jobs.zig");
const builtins = @import("builtins.zig");
const Shell = @import("shell.zig").Shell;
const Error = builtins.Error;
const Args = builtins.Args;
const Allocator = std.mem.Allocator;

/// One backslash escape. Returns how much of `s` it was; `stop` is set by \c.
fn escape(sh: *Shell, out: *std.ArrayList(u8), s: []const u8, stop: *bool, octal_zero: bool) Error!usize {
    const a = sh.stk.allocator();
    if (s.len < 2) {
        try out.append(a, '\\');
        return s.len;
    }
    const c: u8 = switch (s[1]) {
        'a' => 7,
        'b' => 8,
        'f' => 12,
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        'v' => 11,
        '\\' => '\\',
        'c' => if (octal_zero) {
            stop.* = true;
            return s.len;
        } else {
            try out.appendSlice(a, "\\c");
            return 2;
        },
        '0'...'7' => {
            // \0ooo in echo and %b, \ooo in printf's format; %b takes both.
            var i: usize = if (octal_zero and s[1] == '0') 2 else 1;
            const end = i + 3;
            var v: u32 = 0;
            while (i < end and i < s.len and s[i] >= '0' and s[i] <= '7') : (i += 1) v = v * 8 + (s[i] - '0');
            try out.append(a, @truncate(v));
            return i;
        },
        else => {
            try out.appendSlice(a, s[0..2]);
            return 2;
        },
    };
    try out.append(a, c);
    return 2;
}

pub fn echo(sh: *Shell, args: Args) Error!u8 {
    var rest = args[1..];
    var newline = true;
    if (rest.len > 0 and std.mem.eql(u8, rest[0], "-n")) {
        newline = false;
        rest = rest[1..];
    }
    for (rest, 0..) |s, i| {
        if (i > 0) try sh.put(" ");
        if (std.mem.indexOfScalar(u8, s, '\\') == null) {
            try sh.put(s);
            continue;
        }
        const m = sh.stk.mark();
        defer sh.stk.release(m);
        var out: std.ArrayList(u8) = .empty;
        var stop = false;
        var k: usize = 0;
        while (k < s.len and !stop) {
            // Only \0 begins an octal number here.
            if (s[k] == '\\' and !(k + 1 < s.len and s[k + 1] >= '1' and s[k + 1] <= '7')) {
                k += try escape(sh, &out, s[k..], &stop, true);
            } else {
                try out.append(sh.stk.allocator(), s[k]);
                k += 1;
            }
        }
        try sh.put(out.items);
        if (stop) return 0;
    }
    if (newline) try sh.put("\n");
    return 0;
}

// ---- printf ----

const Printf = struct {
    sh: *Shell,
    args: Args,
    next: usize = 0,
    status: u8 = 0,

    fn take(p: *Printf) ?[]const u8 {
        if (p.next >= p.args.len) return null;
        p.next += 1;
        return p.args[p.next - 1];
    }

    fn bad(p: *Printf, s: []const u8, why: []const u8) void {
        p.sh.warn("printf: {s}: {s}", .{ s, why });
        p.status = 1;
    }

    /// 'c and "c are the character's number.
    fn character(p: *Printf, s: []const u8) ?u21 {
        if (s.len == 0 or (s[0] != '\'' and s[0] != '"')) return null;
        if (s.len == 1) return 0;
        const d = pattern.decode(s[1..], p.sh.utf8);
        return if (d.cp >= 0x110000) d.cp - 0x110000 else d.cp;
    }

    fn integer(p: *Printf, signed: bool) i128 {
        const s = p.take() orelse return 0;
        if (p.character(s)) |c| return c;
        var t = std.mem.trimStart(u8, s, " \t\n");
        const minus = t.len > 0 and t[0] == '-';
        if (minus or (t.len > 0 and t[0] == '+')) t = t[1..];
        var base: u8 = 10;
        if (t.len > 1 and t[0] == '0') {
            if (t[1] == 'x' or t[1] == 'X') {
                base = 16;
                t = t[2..];
            } else base = 8;
        }
        var v: i128 = 0;
        var n: usize = 0;
        while (n < t.len) : (n += 1) {
            const d = std.fmt.charToDigit(t[n], base) catch break;
            v = @min(v * base + d, 1 << 100);
        }
        if (n == 0) p.bad(s, "expected numeric value") else if (n < t.len) p.bad(s, "not completely converted");
        if (minus) v = -v;
        const lo: i128 = std.math.minInt(i64);
        const hi: i128 = if (signed) std.math.maxInt(i64) else std.math.maxInt(u64);
        if (v < lo or v > hi) {
            p.bad(s, "Result out of range");
            return std.math.clamp(v, lo, hi);
        }
        return v;
    }

    fn float(p: *Printf) f64 {
        const s = p.take() orelse return 0;
        if (p.character(s)) |c| return @floatFromInt(c);
        const t = std.mem.trim(u8, s, " \t\n");
        if (std.mem.indexOfScalar(u8, t, '_') == null) if (std.fmt.parseFloat(f64, t)) |v| return v else |_| {};
        var n = t.len;
        while (n > 0) : (n -= 1) if (std.fmt.parseFloat(f64, t[0..n])) |v| {
            p.bad(s, "not completely converted");
            return v;
        } else |_| {};
        p.bad(s, "expected numeric value");
        return 0;
    }
};

const max_width = 1 << 20;

const Spec = struct {
    left: bool = false,
    plus: bool = false,
    space: bool = false,
    alt: bool = false,
    zero: bool = false,
    width: usize = 0,
    precision: ?usize = null,

    fn pad(f: Spec, sh: *Shell, sign: []const u8, body: []const u8, zero: bool) Error!void {
        const n = sign.len + body.len;
        const fill = if (f.width > n) f.width - n else 0;
        if (!f.left and !zero) try spread(sh, ' ', fill);
        try sh.put(sign);
        if (!f.left and zero) try spread(sh, '0', fill);
        try sh.put(body);
        if (f.left) try spread(sh, ' ', fill);
    }

    fn spread(sh: *Shell, c: u8, n: usize) Error!void {
        try sh.out.appendNTimes(sh.gpa, c, n);
    }
};

pub fn printf(sh: *Shell, args: Args) Error!u8 {
    var rest = args[1..];
    if (rest.len > 0 and std.mem.eql(u8, rest[0], "--")) rest = rest[1..];
    if (rest.len == 0) return builtins.usage(sh, "printf: usage: printf format [argument...]", .{});
    const format = rest[0];
    const m = sh.stk.mark();
    defer sh.stk.release(m);
    var p: Printf = .{ .sh = sh, .args = rest[1..] };
    while (true) {
        const before = p.next;
        if (!try once(&p, format)) break;
        // The format is used again for as long as it takes arguments.
        if (p.next >= p.args.len or p.next == before) break;
    }
    return p.status;
}

/// Go through the format once. False when \c in a %b argument ended it all.
fn once(p: *Printf, format: []const u8) Error!bool {
    const sh = p.sh;
    const a = sh.stk.allocator();
    var i: usize = 0;
    while (i < format.len) {
        if (format[i] == '\\') {
            var out: std.ArrayList(u8) = .empty;
            var stop = false;
            i += try escape(sh, &out, format[i..], &stop, false);
            try sh.put(out.items);
            continue;
        }
        if (format[i] != '%') {
            const end = std.mem.indexOfAnyPos(u8, format, i, "\\%") orelse format.len;
            try sh.put(format[i..end]);
            i = end;
            continue;
        }
        i += 1;
        if (i < format.len and format[i] == '%') {
            try sh.put("%");
            i += 1;
            continue;
        }
        var f: Spec = .{};
        while (i < format.len) : (i += 1) switch (format[i]) {
            '-' => f.left = true,
            '+' => f.plus = true,
            ' ' => f.space = true,
            '#' => f.alt = true,
            '0' => f.zero = true,
            else => break,
        };
        if (i < format.len and format[i] == '*') {
            i += 1;
            const w = p.integer(true);
            if (w < 0) f.left = true;
            f.width = @intCast(@min(@abs(w), max_width));
        } else f.width = digits(format, &i);
        if (i < format.len and format[i] == '.') {
            i += 1;
            if (i < format.len and format[i] == '*') {
                i += 1;
                const w = p.integer(true);
                f.precision = if (w < 0) null else @intCast(@min(w, max_width));
            } else f.precision = digits(format, &i);
        }
        if (i >= format.len) {
            p.bad(format, "missing conversion");
            return false;
        }
        const c = format[i];
        i += 1;
        switch (c) {
            's' => try f.pad(sh, "", cut(sh, p.take() orelse "", f.precision), false),
            'c' => {
                const s = p.take() orelse "";
                try f.pad(sh, "", s[0..@min(1, s.len)], false);
            },
            'b' => {
                const s = p.take() orelse "";
                var out: std.ArrayList(u8) = .empty;
                var stop = false;
                var k: usize = 0;
                while (k < s.len and !stop) {
                    if (s[k] == '\\') {
                        k += try escape(sh, &out, s[k..], &stop, true);
                    } else {
                        try out.append(a, s[k]);
                        k += 1;
                    }
                }
                try f.pad(sh, "", cut(sh, out.items, f.precision), false);
                if (stop) return false;
            },
            'd', 'i' => {
                const v = p.integer(true);
                const sign: []const u8 = if (v < 0) "-" else if (f.plus) "+" else if (f.space) " " else "";
                try number(f, sh, sign, try std.fmt.allocPrint(a, "{d}", .{@abs(v)}));
            },
            'u', 'o', 'x', 'X' => {
                const v: u64 = @truncate(@as(u128, @bitCast(p.integer(false))));
                var s = switch (c) {
                    'u' => try std.fmt.allocPrint(a, "{d}", .{v}),
                    'o' => try std.fmt.allocPrint(a, "{o}", .{v}),
                    'x' => try std.fmt.allocPrint(a, "{x}", .{v}),
                    else => try std.fmt.allocPrint(a, "{X}", .{v}),
                };
                if (c == 'o' and f.alt and v != 0 and (f.precision orelse 0) <= s.len) s = try std.fmt.allocPrint(a, "0{s}", .{s});
                try number(f, sh, if (f.alt and v != 0) switch (c) {
                    'x' => "0x",
                    'X' => "0X",
                    else => "",
                } else "", s);
            },
            'e', 'E', 'f', 'F', 'g', 'G' => {
                const v = p.float();
                const sign: []const u8 = if (std.math.signbit(v)) "-" else if (f.plus) "+" else if (f.space) " " else "";
                const s = try floating(a, @abs(v), std.ascii.toLower(c), f.precision orelse 6, f.alt);
                if (std.ascii.isUpper(c)) for (s) |*x| {
                    x.* = std.ascii.toUpper(x.*);
                };
                try f.pad(sh, sign, s, f.zero and std.math.isFinite(v));
            },
            else => {
                p.bad(format[i - 1 ..][0..1], "invalid directive");
                return false;
            },
        }
    }
    return true;
}

fn digits(s: []const u8, i: *usize) usize {
    var v: usize = 0;
    while (i.* < s.len and std.ascii.isDigit(s[i.*])) : (i.* += 1) v = @min(v * 10 + (s[i.*] - '0'), max_width);
    return v;
}

fn cut(_: *Shell, s: []const u8, precision: ?usize) []const u8 {
    return s[0..@min(s.len, precision orelse s.len)];
}

fn number(f: Spec, sh: *Shell, sign: []const u8, s: []const u8) Error!void {
    var body = s;
    if (f.precision) |n| {
        if (n == 0 and std.mem.eql(u8, s, "0")) body = "";
        if (n > body.len) {
            const long = try sh.stk.allocator().alloc(u8, n);
            @memset(long[0 .. n - body.len], '0');
            @memcpy(long[n - body.len ..], body);
            body = long;
        }
    }
    try f.pad(sh, sign, body, f.zero and f.precision == null);
}

/// The exact decimal digits of a number that is not negative: `digits` with a point before
/// the last `scale` of them.
const Decimal = struct {
    digits: []u8,
    scale: usize,

    fn of(a: Allocator, v: f64) Error!Decimal {
        const bits: u64 = @bitCast(v);
        const e: i32 = @intCast(bits >> 52 & 0x7FF);
        const f = bits & ((1 << 52) - 1);
        var mantissa = if (e == 0) f else f | 1 << 52;
        var exp = @as(i32, @max(e, 1)) - 1075;
        while (exp < 0 and mantissa != 0 and mantissa & 1 == 0) : (exp += 1) mantissa >>= 1;
        // m / 2^k is m * 5^k / 10^k.
        var limbs: std.ArrayList(u32) = .empty;
        while (mantissa > 0) : (mantissa /= base) try limbs.append(a, @intCast(mantissa % base));
        var left = @abs(exp);
        while (left > 0) {
            const n = @min(left, if (exp < 0) @as(u32, 13) else 29);
            try times(a, &limbs, if (exp < 0) std.math.pow(u64, 5, n) else @as(u64, 1) << @intCast(n));
            left -= n;
        }
        var out: std.ArrayList(u8) = .empty;
        var i = limbs.items.len;
        while (i > 0) {
            i -= 1;
            if (out.items.len == 0) try out.print(a, "{d}", .{limbs.items[i]}) else try out.print(a, "{d:0>9}", .{limbs.items[i]});
        }
        return .{ .digits = out.items, .scale = if (exp < 0 and out.items.len > 0) @abs(exp) else 0 };
    }

    const base = 1_000_000_000;

    fn times(a: Allocator, limbs: *std.ArrayList(u32), by: u64) Error!void {
        var carry: u64 = 0;
        for (limbs.items) |*l| {
            const x = l.* * by + carry;
            l.* = @intCast(x % base);
            carry = x / base;
        }
        while (carry > 0) : (carry /= base) try limbs.append(a, @intCast(carry % base));
    }

    /// Keep the first `n` digits, rounded to the nearest, a tie to the even one. True if a
    /// digit was gained at the front.
    fn round(d: *Decimal, a: Allocator, n: i64) Error!bool {
        if (n >= d.digits.len) return false;
        const cut_at: usize = @intCast(@max(n, 0));
        const rest = d.digits[cut_at..];
        const half = n >= 0 and rest[0] == '5' and std.mem.allEqual(u8, rest[1..], '0');
        const odd = cut_at > 0 and d.digits[cut_at - 1] % 2 == 1;
        const up = n >= 0 and (if (half) odd else rest[0] >= '5');
        d.scale -|= rest.len;
        d.digits = d.digits[0..cut_at];
        if (!up) return false;
        var i = cut_at;
        while (i > 0) {
            i -= 1;
            if (d.digits[i] != '9') {
                d.digits[i] += 1;
                return false;
            }
            d.digits[i] = '0';
        }
        d.digits = try std.mem.concat(a, u8, &.{ "1", d.digits });
        return true;
    }
};

/// C's %e, %f and %g of a number that is not negative.
fn floating(a: Allocator, v: f64, c: u8, precision: usize, alt: bool) Error![]u8 {
    if (std.math.isNan(v)) return a.dupe(u8, "nan");
    if (std.math.isInf(v)) return a.dupe(u8, "inf");
    var out: std.ArrayList(u8) = .empty;
    var d = try Decimal.of(a, v);
    switch (c) {
        'f' => {
            const len: i64 = @intCast(d.digits.len);
            const scale: i64 = @intCast(d.scale);
            const p: i64 = @intCast(precision);
            if (scale > p) {
                _ = try d.round(a, len - scale + p);
                d.scale = precision;
            }
            const whole = d.digits.len -| d.scale;
            try out.appendSlice(a, if (whole == 0) "0" else d.digits[0..whole]);
            if (precision > 0 or alt) try out.append(a, '.');
            if (d.digits.len < d.scale) try out.appendNTimes(a, '0', d.scale - d.digits.len);
            try out.appendSlice(a, d.digits[whole..]);
            try out.appendNTimes(a, '0', precision - d.scale);
        },
        'e' => {
            var x = @as(i64, @intCast(d.digits.len)) - @as(i64, @intCast(d.scale)) - 1;
            if (d.digits.len == 0) x = 0;
            if (try d.round(a, @intCast(precision + 1))) x += 1;
            try out.append(a, if (d.digits.len > 0) d.digits[0] else '0');
            if (precision > 0 or alt) try out.append(a, '.');
            const rest = if (d.digits.len > 0) d.digits[1..@min(d.digits.len, precision + 1)] else "";
            try out.appendSlice(a, rest);
            try out.appendNTimes(a, '0', precision - rest.len);
            try out.print(a, "e{c}{d:0>2}", .{ @as(u8, if (x < 0) '-' else '+'), @abs(x) });
        },
        else => {
            const p = @max(precision, 1);
            const e = try floating(a, v, 'e', p - 1, false);
            const at = std.mem.indexOfScalar(u8, e, 'e').?;
            const x = std.fmt.parseInt(i64, e[at + 1 ..], 10) catch 0;
            const fixed = x >= -4 and x < @as(i64, @intCast(p));
            const s = if (fixed) try floating(a, v, 'f', @intCast(@as(i64, @intCast(p)) - 1 - x), alt) else e[0..at];
            const trimmed = if (alt or std.mem.indexOfScalar(u8, s, '.') == null) s else std.mem.trimEnd(u8, std.mem.trimEnd(u8, s, "0"), ".");
            try out.appendSlice(a, trimmed);
            if (!fixed) try out.appendSlice(a, e[at..]);
        },
    }
    return out.items;
}

// ---- test ----

const Test = struct {
    sh: *Shell,
    args: Args,
    i: usize = 0,

    const Result = error{ Bad, TooDeep };

    fn complain(t: *Test, comptime fmt: []const u8, args: anytype) Result {
        t.sh.warn("test: " ++ fmt, args);
        return error.Bad;
    }

    fn at(t: *Test, k: usize) ?[]const u8 {
        return if (t.i + k < t.args.len) t.args[t.i + k] else null;
    }

    fn is(t: *Test, k: usize, s: []const u8) bool {
        return std.mem.eql(u8, t.at(k) orelse return false, s);
    }

    /// The rules of POSIX by the number of arguments, then a grammar for longer ones.
    fn run(t: *Test) Result!bool {
        const n = t.args.len;
        switch (n) {
            0 => return false,
            1 => return t.args[0].len > 0,
            2 => {
                if (t.is(0, "!")) return t.args[1].len == 0;
                if (unaryOp(t.args[0])) |op| return t.unary(op, t.args[1]);
                return t.complain("{s}: unexpected operator", .{t.args[0]});
            },
            3 => {
                if (binaryOp(t.args[1])) |op| return t.binary(op, t.args[0], t.args[2]);
                if (std.mem.eql(u8, t.args[1], "-a")) return t.args[0].len > 0 and t.args[2].len > 0;
                if (std.mem.eql(u8, t.args[1], "-o")) return t.args[0].len > 0 or t.args[2].len > 0;
                if (t.is(0, "!")) return t.rest(1, 3);
                if (t.is(0, "(") and t.is(2, ")")) return t.args[1].len > 0;
            },
            4 => {
                if (t.is(0, "!")) return t.rest(1, 4);
                if (t.is(0, "(") and t.is(3, ")")) return t.rest(1, 3);
            },
            else => {},
        }
        const r = try t.either();
        if (t.i < n) return t.complain("{s}: unexpected operator", .{t.args[t.i]});
        return r;
    }

    fn rest(t: *Test, from: usize, to: usize) Result!bool {
        var u: Test = .{ .sh = t.sh, .args = t.args[from..to] };
        const r = try u.run();
        return if (from == 1 and t.is(0, "!")) !r else r;
    }

    fn either(t: *Test) Result!bool {
        try t.sh.guard.check();
        var r = try t.both();
        while (t.is(0, "-o")) {
            t.i += 1;
            const x = try t.both();
            r = r or x;
        }
        return r;
    }

    fn both(t: *Test) Result!bool {
        var r = try t.not();
        while (t.is(0, "-a")) {
            t.i += 1;
            const x = try t.not();
            r = r and x;
        }
        return r;
    }

    fn not(t: *Test) Result!bool {
        var negate = false;
        while (t.is(0, "!") and t.at(1) != null and binaryOp(t.at(1).?) == null) {
            negate = !negate;
            t.i += 1;
        }
        return try t.primary() != negate;
    }

    fn primary(t: *Test) Result!bool {
        const s = t.at(0) orelse return t.complain("argument expected", .{});
        if (t.at(1)) |o| if (binaryOp(o)) |op| if (t.at(2)) |r| {
            t.i += 3;
            return t.binary(op, s, r);
        };
        if (std.mem.eql(u8, s, "(")) {
            t.i += 1;
            const r = try t.either();
            if (!t.is(0, ")")) return t.complain("closing paren expected", .{});
            t.i += 1;
            return r;
        }
        if (unaryOp(s)) |op| if (t.at(1)) |x| {
            t.i += 2;
            return t.unary(op, x);
        };
        t.i += 1;
        return s.len > 0;
    }

    fn unaryOp(s: []const u8) ?u8 {
        if (s.len != 2 or s[0] != '-') return null;
        return if (std.mem.indexOfScalar(u8, "bcdefghkLnprsStuwxzOGN", s[1]) != null) s[1] else null;
    }

    const Binary = enum { @"=", @"==", @"!=", @"<", @">", @"-eq", @"-ne", @"-lt", @"-le", @"-gt", @"-ge", @"-nt", @"-ot", @"-ef" };

    fn binaryOp(s: []const u8) ?Binary {
        return std.meta.stringToEnum(Binary, s);
    }

    fn unary(t: *Test, op: u8, s: []const u8) Result!bool {
        const sys = t.sh.sys;
        switch (op) {
            'n' => return s.len > 0,
            'z' => return s.len == 0,
            't' => {
                const n = std.fmt.parseInt(sysm.Fd, std.mem.trim(u8, s, " \t\n"), 10) catch return t.complain("{s}: bad number", .{s});
                return sys.isatty(n);
            },
            else => {},
        }
        var buf: [4096:0]u8 = undefined;
        if (s.len >= buf.len or s.len == 0) return false;
        @memcpy(buf[0..s.len], s);
        buf[s.len] = 0;
        const path = buf[0..s.len :0];
        const st = sys.stat(path, op != 'h' and op != 'L') catch return false;
        return switch (op) {
            'b' => st.kind == .block,
            'c' => st.kind == .char,
            'd' => st.kind == .dir,
            'e' => true,
            'f' => st.kind == .file,
            'g' => st.mode & 0o2000 != 0,
            'u' => st.mode & 0o4000 != 0,
            'k' => st.mode & 0o1000 != 0,
            'h', 'L' => st.kind == .link,
            'p' => st.kind == .fifo,
            'S' => st.kind == .socket,
            's' => st.size > 0,
            'r' => sys.access(path, 4),
            'w' => sys.access(path, 2),
            'x' => sys.access(path, 1),
            'O' => st.uid == sys.getuid(true),
            'G' => st.gid == sys.getgid(true),
            else => false,
        };
    }

    fn integer(t: *Test, s: []const u8) Result!i64 {
        const x = std.mem.trim(u8, s, " \t\n");
        const d = if (x.len > 0 and (x[0] == '-' or x[0] == '+')) x[1..] else x;
        const ok = d.len > 0 and for (d) |c| {
            if (!std.ascii.isDigit(c)) break false;
        } else true;
        if (!ok) return t.complain("{s}: bad number", .{s});
        return std.fmt.parseInt(i64, x, 10) catch t.complain("{s}: out of range", .{s});
    }

    fn file(t: *Test, s: []const u8) ?sysm.Stat {
        var buf: [4096:0]u8 = undefined;
        if (s.len >= buf.len) return null;
        @memcpy(buf[0..s.len], s);
        buf[s.len] = 0;
        return t.sh.sys.stat(buf[0..s.len :0], true) catch null;
    }

    fn binary(t: *Test, op: Binary, l: []const u8, r: []const u8) Result!bool {
        switch (op) {
            .@"=", .@"==" => return std.mem.eql(u8, l, r),
            .@"!=" => return !std.mem.eql(u8, l, r),
            .@"<" => return std.mem.lessThan(u8, l, r),
            .@">" => return std.mem.lessThan(u8, r, l),
            .@"-nt", .@"-ot", .@"-ef" => {
                const a = t.file(l);
                const b = t.file(r);
                if (op == .@"-ef") return a != null and b != null and a.?.dev == b.?.dev and a.?.ino == b.?.ino;
                const x = if (op == .@"-nt") a else b;
                const y = if (op == .@"-nt") b else a;
                if (x == null) return false;
                if (y == null) return true;
                return x.?.mtime_s > y.?.mtime_s or (x.?.mtime_s == y.?.mtime_s and x.?.mtime_ns > y.?.mtime_ns);
            },
            else => {},
        }
        const a = try t.integer(l);
        const b = try t.integer(r);
        return switch (op) {
            .@"-eq" => a == b,
            .@"-ne" => a != b,
            .@"-lt" => a < b,
            .@"-le" => a <= b,
            .@"-gt" => a > b,
            else => a >= b,
        };
    }
};

pub fn testCmd(sh: *Shell, args: Args) Error!u8 {
    var t: Test = .{ .sh = sh, .args = args[1..] };
    if (args[0][0] == '[') {
        if (args.len < 2 or !std.mem.eql(u8, args[args.len - 1], "]")) {
            sh.warn("[: missing ]", .{});
            return 2;
        }
        t.args = args[1 .. args.len - 1];
    }
    const r = t.run() catch |e| switch (e) {
        error.Bad => return 2,
        error.TooDeep => return error.TooDeep,
    };
    return @intFromBool(!r);
}

// ---- read ----

pub fn read(sh: *Shell, args: Args) Error!u8 {
    var raw = false;
    var delim: u8 = '\n';
    var i: usize = 1;
    options: while (i < args.len) : (i += 1) {
        const s = args[i];
        if (s.len < 2 or s[0] != '-') break;
        if (std.mem.eql(u8, s, "--")) {
            i += 1;
            break;
        }
        for (s[1..], 1..) |c, k| switch (c) {
            'r' => raw = true,
            'd', 'p' => {
                const v = if (k + 1 < s.len) s[k + 1 ..] else blk: {
                    i += 1;
                    break :blk if (i < args.len) args[i] else return builtins.usage(sh, "read: -{c} needs an argument", .{c});
                };
                if (c == 'd') delim = if (v.len > 0) v[0] else 0 else if (sh.sys.isatty(0)) sh.writeAll(2, v) catch {};
                continue :options;
            },
            else => return builtins.usage(sh, "read: bad option -{c}", .{c}),
        };
    }
    const names = args[i..];
    if (names.len == 0) return builtins.usage(sh, "read: variable name required", .{});
    for (names) |n| if (!ast.isName(n)) return builtins.usage(sh, "read: {s}: bad variable name", .{n});

    const m = sh.stk.mark();
    defer sh.stk.release(m);
    const a = sh.stk.allocator();
    var line: std.ArrayList(u8) = .empty;
    // Characters a backslash protected are no separators.
    var kept: std.ArrayList(bool) = .empty;
    var status: u8 = 0;
    const seekable = if (sh.sys.seekBy(0, 0)) true else |_| false;
    var buf: [1024]u8 = undefined;
    var len: usize = 0;
    var pos: usize = 0;
    var escaped = false;
    while (true) {
        if (pos == len) {
            pos = 0;
            len = sh.sys.read(0, if (seekable) &buf else buf[0..1]) catch |e| switch (e) {
                error.Intr => {
                    len = 0;
                    try sh.poll();
                    continue;
                },
                else => {
                    sh.warn("read: {s}", .{sysm.message(e)});
                    len = 0;
                    status = 2;
                    break;
                },
            };
            if (len == 0) {
                status = 1;
                break;
            }
        }
        const c = buf[pos];
        pos += 1;
        if (escaped) {
            escaped = false;
            if (c == '\n') {
                if (sh.opts.interactive and sh.sys.isatty(0)) sh.writeAll(2, sh.prompt("PS2", "> ")) catch {};
                continue;
            }
            if (c != 0) {
                try line.append(a, c);
                try kept.append(a, true);
            }
            continue;
        }
        if (c == delim) break;
        if (c == 0) continue;
        if (c == '\\' and !raw) {
            escaped = true;
            continue;
        }
        try line.append(a, c);
        try kept.append(a, false);
    }
    // What was read too far is for the next command.
    if (seekable and pos < len) sh.sys.seekBy(0, -@as(i64, @intCast(len - pos))) catch {};

    const ifs = try a.dupe(u8, sh.ifs());
    var f: Fields = .{ .s = line.items, .kept = kept.items, .ifs = ifs, .utf8 = sh.utf8 };
    f.skipSpace();
    for (names, 0..) |n, k| {
        if (k + 1 < names.len) {
            try sh.assign(n, f.next());
            continue;
        }
        const from = f.i;
        const one = f.next();
        if (f.i == f.s.len) {
            try sh.assign(n, one);
        } else {
            var end = f.s.len;
            while (end > from and f.space(end - 1)) end -= 1;
            try sh.assign(n, f.s[from..end]);
        }
    }
    return status;
}

const Fields = struct {
    s: []const u8,
    kept: []const bool,
    ifs: []const u8,
    utf8: bool,
    i: usize = 0,

    fn space(f: *Fields, i: usize) bool {
        const c = f.s[i];
        return !f.kept[i] and (c == ' ' or c == '\t' or c == '\n') and std.mem.indexOfScalar(u8, f.ifs, c) != null;
    }
    fn skipSpace(f: *Fields) void {
        while (f.i < f.s.len and f.space(f.i)) f.i += 1;
    }
    /// Length of the separator at `i`, or 0.
    fn separator(f: *Fields, i: usize) usize {
        if (f.kept[i]) return 0;
        const n = pattern.decode(f.s[i..], f.utf8).len;
        return if (std.mem.indexOf(u8, f.ifs, f.s[i..][0..n]) != null) n else 0;
    }
    fn next(f: *Fields) []const u8 {
        const from = f.i;
        while (f.i < f.s.len and f.separator(f.i) == 0) f.i += 1;
        const field = f.s[from..f.i];
        f.skipSpace();
        if (f.i < f.s.len) {
            const n = f.separator(f.i);
            if (n > 0) {
                f.i += n;
                f.skipSpace();
            }
        }
        return field;
    }
};

// ---- kill ----

pub fn kill(sh: *Shell, args: Args) Error!u8 {
    var rest = args[1..];
    var sig: u8 = sh.sys.n.term;
    if (rest.len > 0 and rest[0].len > 1 and rest[0][0] == '-') option: {
        const o = rest[0];
        rest = rest[1..];
        if (std.mem.eql(u8, o, "--")) break :option;
        if (o[1] == 'l' and o.len == 2) return signalNames(sh, rest);
        var name = o[1..];
        if (o[1] == 's' or o[1] == 'n') {
            if (o.len > 2 and o[1] == 's' and builtins.signalNumber(sh, name) == null) {
                name = o[2..];
            } else if (o.len == 2) {
                if (rest.len == 0) return builtins.usage(sh, "kill: -{c} needs an argument", .{o[1]});
                name = rest[0];
                rest = rest[1..];
            }
        }
        sig = signal(sh, name) orelse return builtins.usage(sh, "kill: {s}: bad signal", .{name});
        if (rest.len > 0 and std.mem.eql(u8, rest[0], "--")) rest = rest[1..];
    }
    if (rest.len == 0) return builtins.usage(sh, "kill: usage: kill [-s signal] pid|job...", .{});
    var status: u8 = 0;
    for (rest) |s| {
        if (s.len > 0 and s[0] == '%') {
            const j = builtins.jobNamed(sh, "kill", s) orelse {
                status = 1;
                continue;
            };
            const r = if (j.group > 0) sh.sys.kill(-j.group, sig) else for (j.procs) |p| {
                if (p.status == null) sh.sys.kill(p.pid, sig) catch |e| break e;
            };
            // A stopped job must go on to see it.
            if (j.group > 0 and j.state() == .stopped and (sig == sh.sys.n.term or sig == sh.sys.n.hup)) sh.sys.kill(-j.group, sh.sys.n.cont) catch {};
            r catch |e| {
                sh.warn("kill: {s}: {s}", .{ s, sysm.message(e) });
                status = 1;
            };
            continue;
        }
        const pid = std.fmt.parseInt(sysm.Pid, s, 10) catch {
            sh.warn("kill: {s}: not a process or job", .{s});
            status = 2;
            continue;
        };
        sh.sys.kill(pid, sig) catch |e| {
            sh.warn("kill: {s}: {s}", .{ s, sysm.message(e) });
            status = 1;
        };
    }
    return status;
}

fn signal(sh: *Shell, s: []const u8) ?u8 {
    if (std.mem.eql(u8, s, "0")) return 0;
    const n = builtins.signalNumber(sh, s) orelse return null;
    return if (n == 0) null else n;
}

/// kill -l: every name, or the name for a number or an exit status.
fn signalNames(sh: *Shell, args: Args) Error!u8 {
    if (args.len == 0) {
        for (sh.sys.signals) |s| try sh.print("{s}\n", .{s.name});
        return 0;
    }
    var status: u8 = 0;
    for (args) |s| {
        if (std.fmt.parseInt(u16, s, 10)) |v| {
            const n = if (v > 128) v - 128 else v;
            if (n == 0) {
                try sh.put("EXIT\n");
                continue;
            }
            const x = for (sh.sys.signals) |x| {
                if (x.num == n) break x.name;
            } else null;
            if (x) |name| {
                try sh.print("{s}\n", .{name});
                continue;
            }
        } else |_| if (builtins.signalNumber(sh, s)) |n| {
            try sh.print("{d}\n", .{n});
            continue;
        }
        sh.warn("kill: {s}: bad signal", .{s});
        status = 1;
    }
    return status;
}
