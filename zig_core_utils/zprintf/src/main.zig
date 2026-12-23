//! zprintf - print arguments under control of a format, as GNU printf does.

const std = @import("std");
const core = @import("core");
const text = core.text;
const float = text.float;

pub const std_options = core.std_options;

const help =
    \\Usage: zprintf FORMAT [ARGUMENT]...
    \\  or:  zprintf OPTION
    \\Print ARGUMENT(s) according to FORMAT, or execute according to OPTION:
    \\
    \\      --help     display this help and exit
    \\      --version  output version information and exit
    \\
    \\FORMAT controls the output as in C printf. Interpreted sequences are:
    \\
    \\  \"      double quote
    \\  \\      backslash
    \\  \a \b \e \f \n \r \t \v    as in C; \e is escape
    \\  \c      produce no further output
    \\  \NNN    byte with octal value NNN (1 to 3 digits)
    \\  \xHH    byte with hexadecimal value HH (1 to 2 digits)
    \\  \uHHHH      Unicode character with hex value HHHH (4 digits)
    \\  \UHHHHHHHH  Unicode character with hex value HHHHHHHH (8 digits)
    \\  %%      a single %
    \\  %b      ARGUMENT as a string with '\' escapes interpreted, except that
    \\            octal escapes should have a leading 0 like \0NNN
    \\  %q      ARGUMENT is printed in a format that can be reused as shell input
    \\
    \\and all C format specifications ending with one of diouxXfeEgGaAcs, with
    \\ARGUMENTs converted to proper type first. Variable widths are handled. The
    \\format is used again as long as there are arguments left.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zprintf", help, run);
}

var status: u8 = 0;
var posix = false;

fn run(all: []const []const u8) u8 {
    var args = all;
    posix = core.getenv("POSIXLY_CORRECT") != null;
    if (args.len == 1) {
        if (std.mem.eql(u8, args[0], "--help")) core.help();
        if (std.mem.eql(u8, args[0], "--version")) core.version();
    }
    if (args.len > 0 and std.mem.eql(u8, args[0], "--")) args = args[1..];
    if (args.len == 0) core.usageErr(1, "missing operand", .{});
    const format = args[0];
    args = args[1..];
    while (true) {
        const used = once(format, args);
        args = args[@min(used, args.len)..];
        if (used == 0 or args.len == 0 or core.out.failed()) break;
    }
    if (args.len > 0 and !core.out.failed()) core.warn("warning: ignoring excess arguments, starting with {f}", .{core.q(args[0])});
    return status;
}

/// The arguments of one pass over the format.
const Args = struct {
    list: []const []const u8,
    next: usize = 0,
    /// The highest number of arguments asked for.
    used: usize = 0,

    /// Argument `at`, counted from 1, or the one after the last taken in turn.
    fn get(a: *Args, at: ?usize) ?[]const u8 {
        const i = if (at) |n| n - 1 else a.next;
        if (at == null) a.next += 1;
        a.used = @max(a.used, i + 1);
        return if (i < a.list.len) a.list[i] else null;
    }
};

fn once(f: []const u8, list: []const []const u8) usize {
    const out = core.out;
    var args: Args = .{ .list = list };
    var i: usize = 0;
    while (i < f.len) {
        if (f[i] == '\\') {
            i += 1 + escape(f[i + 1 ..], false);
        } else if (f[i] != '%') {
            const end = std.mem.indexOfAnyPos(u8, f, i, "\\%") orelse f.len;
            out.write(f[i..end]);
            i = end;
        } else if (i + 1 < f.len and f[i + 1] == '%') {
            out.byte('%');
            i += 2;
        } else i += conversion(f[i..], &args);
    }
    return args.used;
}

/// Print one conversion and return its length.
fn conversion(f: []const u8, args: *Args) usize {
    var s: float.Spec = .{};
    var grouped = false;
    var i: usize = 1;
    const at = index(f, &i);
    while (i < f.len) : (i += 1) switch (f[i]) {
        '-' => s.left = true,
        '+' => s.plus = true,
        ' ' => s.space = true,
        '#' => s.alt = true,
        '0' => s.zeros = true,
        '\'' => grouped = true,
        else => break,
    };
    if (i < f.len and f[i] == '*') {
        i += 1;
        const w = star(args.get(index(f, &i)), "invalid field width");
        s.left = s.left or w < 0;
        s.width = @abs(w);
    } else s.width = digits(f, &i);
    if (i < f.len and f[i] == '.') {
        i += 1;
        if (i < f.len and f[i] == '*') {
            i += 1;
            const p = star(args.get(index(f, &i)), "invalid precision");
            s.precision = if (p < 0) null else @intCast(p);
        } else s.precision = digits(f, &i);
    }
    const flags = s.left or s.plus or s.space or s.alt or s.zeros or grouped;
    const plain = !flags and i == 1 + (if (at) |_| std.mem.indexOfScalar(u8, f, '$').? else 0);
    while (i < f.len and std.mem.indexOfScalar(u8, "hjlLtz", f[i]) != null) i += 1;
    const letter = if (i < f.len) f[i] else 0;
    const ok = switch (letter) {
        'b', 'q' => plain,
        'd', 'i', 'u' => !s.alt,
        'o', 'x', 'X' => !grouped,
        'f', 'F', 'g', 'G' => true,
        'e', 'E', 'a', 'A' => !grouped,
        'c' => !s.alt and !s.zeros and !grouped and s.precision == null,
        's' => !s.alt and !s.zeros and !grouped,
        else => false,
    };
    if (!ok) {
        core.warn("{s}: invalid conversion specification", .{f[0..@min(i + 1, f.len)]});
        core.exit(1);
    }
    const arg = args.get(at);
    switch (letter) {
        'b' => expand(arg orelse ""),
        'q' => core.out.print("{f}", .{core.qf(arg orelse return i + 1)}),
        'c' => {
            // An empty argument gives a NUL.
            const a = arg orelse "";
            pad(s, if (a.len > 0) a[0..1] else "\x00");
        },
        's' => {
            const a = arg orelse "";
            pad(s, a[0..@min(a.len, s.precision orelse a.len)]);
        },
        'd', 'i' => signed(s, integer(i64, arg)),
        'u', 'o', 'x', 'X' => {
            s.letter = letter;
            unsigned(s, integer(u64, arg));
        },
        else => {
            s.letter = letter;
            float.print(core.out, s, real(arg));
        },
    }
    return i + 1;
}

/// "N$" at `i`: the number of the argument to use.
fn index(f: []const u8, i: *usize) ?usize {
    var k = i.*;
    const n = digits(f, &k);
    if (n == 0 or k == f.len or f[k] != '$') return null;
    i.* = k + 1;
    return n;
}

fn digits(s: []const u8, i: *usize) usize {
    var n: usize = 0;
    while (i.* < s.len and std.ascii.isDigit(s[i.*])) : (i.* += 1) n = @min(n * 10 + (s[i.*] - '0'), std.math.maxInt(i32));
    return n;
}

fn star(arg: ?[]const u8, comptime what: []const u8) i32 {
    const v = integer(i64, arg orelse "0");
    return std.math.cast(i32, v) orelse core.die(1, what ++ ": {f}", .{core.q(arg.?)});
}

fn pad(s: float.Spec, a: []const u8) void {
    if (s.left) core.out.left(a, s.width) else core.out.right(a, s.width);
}

fn signed(s: float.Spec, v: i64) void {
    whole(s, if (v < 0) "-" else if (s.plus) "+" else if (s.space) " " else "", "", @abs(v), 10, false);
}

fn unsigned(s: float.Spec, v: u64) void {
    const hex = s.letter | 0x20 == 'x';
    const prefix: []const u8 = if (!s.alt or v == 0 or !hex) "" else if (s.letter == 'X') "0X" else "0x";
    whole(s, "", prefix, v, if (hex) 16 else if (s.letter == 'o') 8 else 10, s.letter == 'X');
}

fn whole(s: float.Spec, sign: []const u8, prefix: []const u8, v: u64, base: u8, upper: bool) void {
    const out = core.out;
    var b: [22]u8 = undefined;
    const n = std.fmt.printInt(&b, v, base, if (upper) .upper else .lower, .{});
    // A zero with precision 0 has no digits.
    const num = if (v == 0 and s.precision == 0) "" else b[0..n];
    var zeros = (s.precision orelse 0) -| num.len;
    if (base == 8 and s.alt and zeros == 0 and (num.len == 0 or num[0] != '0')) zeros = 1;
    var blanks = s.width -| (sign.len + prefix.len + zeros + num.len);
    if (s.zeros and !s.left and s.precision == null) {
        zeros += blanks;
        blanks = 0;
    }
    if (!s.left) out.splat(' ', blanks);
    out.write(sign);
    out.write(prefix);
    out.splat('0', zeros);
    out.write(num);
    if (s.left) out.splat(' ', blanks);
}

// ── Numbers ─────────────────────────────────────────────────────────────────

/// The value of a character after a quote, as in 'a.
fn quoted(a: []const u8) ?u21 {
    if (a.len < 2 or (a[0] != '\'' and a[0] != '"')) return null;
    const n = text.charLen(a[1..]);
    const c: u21 = if (n > 1) text.decode(a[1..]).?.cp else a[1];
    if (a.len > 1 + n and !posix)
        core.warn("warning: {s}: character(s) following character constant have been ignored", .{a[1 + n ..]});
    return c;
}

fn complain(a: []const u8, used: usize, range: bool) void {
    if (range) {
        core.fail(error.ERANGE, "{f}", .{core.q(a)});
    } else if (used == 0) {
        core.warn("{f}: expected a numeric value", .{core.q(a)});
    } else if (used < a.len) {
        core.warn("{f}: value not completely converted", .{core.q(a)});
    } else return;
    status = 1;
}

fn real(arg: ?[]const u8) f80 {
    const a = arg orelse return 0;
    if (quoted(a)) |c| return @floatFromInt(c);
    const v = float.parse(a);
    complain(a, v.len, v.out_of_range);
    return v.value;
}

/// Read a number as strtoimax and strtoumax do with base 0.
fn integer(comptime T: type, arg: ?[]const u8) T {
    const a = arg orelse return 0;
    if (quoted(a)) |c| return c;
    var i: usize = 0;
    while (i < a.len and (a[i] == ' ' or a[i] -% 9 < 5)) i += 1;
    const negative = i < a.len and a[i] == '-';
    if (i < a.len and (a[i] == '-' or a[i] == '+')) i += 1;
    var base: u8 = 10;
    if (i < a.len and a[i] == '0') {
        base = 8;
        if (i + 2 < a.len) {
            const b: u8 = switch (a[i + 1]) {
                'x', 'X' => 16,
                'b', 'B' => 2,
                else => 0,
            };
            if (b != 0) if (std.fmt.charToDigit(a[i + 2], b)) |_| {
                base = b;
                i += 2;
            } else |_| {};
        }
    }
    const from = i;
    var n: u64 = 0;
    var over = false;
    while (i < a.len) : (i += 1) {
        const d = std.fmt.charToDigit(a[i], base) catch break;
        const x = @as(u128, n) * base + d;
        over = over or x > std.math.maxInt(u64);
        n = @truncate(x);
    }
    const used = if (i == from) 0 else i;
    if (T == u64) {
        complain(a, used, over);
        return if (over) std.math.maxInt(u64) else if (negative) 0 -% n else n;
    }
    const limit: u64 = @as(u64, 1) << 63;
    over = over or n > limit or (n == limit and !negative);
    complain(a, used, over);
    if (over) return if (negative) std.math.minInt(i64) else std.math.maxInt(i64);
    return if (negative) @bitCast(0 -% n) else @intCast(n);
}

// ── Escapes ─────────────────────────────────────────────────────────────────

/// Print a string with its escapes, for %b.
fn expand(s: []const u8) void {
    var i: usize = 0;
    while (i < s.len) {
        const end = std.mem.indexOfScalarPos(u8, s, i, '\\') orelse s.len;
        core.out.write(s[i..end]);
        i = end;
        if (i < s.len) i += 1 + escape(s[i + 1 ..], true);
    }
}

/// Print the escape whose text after the backslash is `s`; returns how much of it
/// was used. In %b an octal escape can have a 0 before its three digits.
fn escape(s: []const u8, in_argument: bool) usize {
    const out = core.out;
    if (s.len == 0) {
        out.byte('\\');
        return 0;
    }
    switch (s[0]) {
        'x' => {
            const v = digitsOf(s[1..], 16, 2);
            if (v.len == 0) core.die(1, "missing hexadecimal number in escape", .{});
            out.byte(@truncate(v.value));
            return 1 + v.len;
        },
        '0'...'7' => {
            const zero = @intFromBool(in_argument and s[0] == '0');
            const v = digitsOf(s[zero..], 8, 3);
            out.byte(@truncate(v.value));
            return zero + v.len;
        },
        'u', 'U' => {
            const n: usize = if (s[0] == 'u') 4 else 8;
            const v = digitsOf(s[1..], 16, n);
            if (v.len < n) core.die(1, "missing hexadecimal number in escape", .{});
            if (v.value >= 0xd800 and v.value <= 0xdfff) core.die(1, "invalid universal character name \\{s}", .{s[0 .. 1 + n]});
            character(v.value);
            return 1 + n;
        },
        'c' => core.exit(status),
        else => |c| {
            const b: u8 = switch (c) {
                'a' => 7,
                'b' => 8,
                'e' => 27,
                'f' => 12,
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                'v' => 11,
                '"', '\\' => c,
                else => {
                    out.byte('\\');
                    out.byte(c);
                    return 1;
                },
            };
            out.byte(b);
            return 1;
        },
    }
}

fn digitsOf(s: []const u8, base: u8, most: usize) struct { value: u32, len: usize } {
    var v: u32 = 0;
    var n: usize = 0;
    while (n < s.len and n < most) : (n += 1) v = v *% base +% (std.fmt.charToDigit(s[n], base) catch break);
    return .{ .value = v, .len = n };
}

/// Print a character in the locale's character set, or as an escape if it has none.
fn character(c: u32) void {
    if (c < 0x80) return core.out.byte(@intCast(c));
    var b: [4]u8 = undefined;
    if (core.utf8 and c < 0x110000) {
        const n = std.unicode.utf8Encode(@intCast(c), &b) catch unreachable;
        return core.out.write(b[0..n]);
    }
    if (c < 0x10000) core.out.print("\\u{X:0>4}", .{c}) else core.out.print("\\U{X:0>8}", .{c});
}
