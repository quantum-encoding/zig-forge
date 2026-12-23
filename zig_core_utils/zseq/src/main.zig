//! zseq - print a sequence of numbers, as GNU seq does.

const std = @import("std");
const core = @import("core");
const float = core.text.float;

pub const std_options = core.std_options;

const help =
    \\Usage: zseq [OPTION]... LAST
    \\  or:  zseq [OPTION]... FIRST LAST
    \\  or:  zseq [OPTION]... FIRST INCREMENT LAST
    \\Print numbers from FIRST to LAST, in steps of INCREMENT.
    \\
    \\  -f, --format=FORMAT      use printf style floating-point FORMAT
    \\  -s, --separator=STRING   use STRING to separate numbers (default: \n)
    \\  -w, --equal-width        equalize width by padding with leading zeroes
    \\      --help               display this help and exit
    \\      --version            output version information and exit
    \\
    \\FIRST and INCREMENT default to 1, even when LAST is smaller than FIRST. The
    \\sequence ends when the next number would be past LAST. INCREMENT is usually
    \\negative if FIRST is greater than LAST, and must not be 0. None may be NaN.
    \\FORMAT must be suitable for printing one floating point number; it defaults to
    \\%.PRECf if the arguments are fixed point decimal numbers with at most PREC
    \\digits after the point, and to %g otherwise.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zseq", help, run);
}

const O = enum { format, separator, equal, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .format, .s = 'f', .l = "format", .arg = .required },
    .{ .id = .separator, .s = 's', .l = "separator", .arg = .required },
    .{ .id = .equal, .s = 'w', .l = "equal-width" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

/// How a number is printed, with the text around it.
const Format = struct { before: []const u8 = "", spec: float.Spec, after: []const u8 = "" };

const Number = struct {
    value: f80,
    /// Columns it takes as written.
    width: i64 = 0,
    /// Digits after the point; null when it is not a plain decimal number.
    precision: ?i64 = null,
};

fn run(all: []const []const u8) u8 {
    var format: ?[]const u8 = null;
    var separator: []const u8 = "\n";
    var equal = false;
    // Numbers can look like options, so parsing stops at the first of them.
    var n: usize = 0;
    var takes_next = false;
    while (n < all.len) : (n += 1) {
        const a = all[n];
        if (takes_next) {
            takes_next = false;
            continue;
        }
        if (a.len < 2 or a[0] != '-' or std.mem.eql(u8, a, "--")) break;
        if (a[1] == '.' or std.ascii.isDigit(a[1])) break;
        takes_next = needsValue(a);
    }
    const dashes = n < all.len and std.mem.eql(u8, all[n], "--");
    var p: P = .init(all[0..n], &options);
    while (p.next()) |o| switch (o.id) {
        .format => format = o.value.?,
        .separator => separator = o.value.?,
        .equal => equal = true,
        .help => core.help(),
        .version => core.version(),
    };
    const args = all[n + @intFromBool(dashes) ..];
    if (args.len == 0) core.usageErr(1, "missing operand", .{});
    if (args.len > 3) core.usageErr(1, "extra operand {f}", .{core.q(args[3])});
    const given: ?Format = if (format) |f| parseFormat(f) else null;
    if (given != null and equal) core.usageErr(1, "format string may not be specified when printing equal width strings", .{});

    const plain = given == null and !equal;
    if (plain) {
        const first = if (args.len > 1) args[0] else "1";
        const step = if (args.len > 2) args[1] else "1";
        const last = args[args.len - 1];
        if (isDigits(first) and isDigits(step) and isDigits(last)) if (std.fmt.parseInt(u64, step, 10) catch null) |s| {
            if (s > 0 and s <= 200) return count(first, s, last, separator);
        };
    }
    const first = if (args.len > 1) parseNumber(args[0]) else Number{ .value = 1, .width = 1, .precision = 0 };
    const step = if (args.len > 2) parseNumber(args[1]) else Number{ .value = 1, .width = 1, .precision = 0 };
    if (args.len > 2 and step.value == 0) core.usageErr(1, "invalid Zero increment value: {f}", .{core.q(args[1])});
    const last = parseNumber(args[args.len - 1]);

    if (plain and first.precision == 0 and step.precision == 0 and last.precision == 0 and
        first.value >= 0 and step.value > 0 and step.value <= 200 and std.math.isFinite(first.value) and last.value >= 0)
    {
        const a = digitsOf(first.value);
        const b = if (std.math.isInf(last.value)) "" else digitsOf(last.value);
        return count(a, @intFromFloat(step.value), b, separator);
    }
    steps(given orelse defaultFormat(first, step, last, equal), first.value, step.value, last.value, separator);
    return 0;
}

/// Whether this argument is an option that takes the next one as its value.
fn needsValue(a: []const u8) bool {
    if (a[1] == '-') {
        const name = a[2..];
        return std.mem.indexOfScalar(u8, name, '=') == null and name.len > 0 and
            (std.mem.startsWith(u8, "format", name) or std.mem.startsWith(u8, "separator", name));
    }
    for (a[1..], 1..) |c, i| if (c == 'f' or c == 's') return i + 1 == a.len;
    return false;
}

fn isDigits(s: []const u8) bool {
    return s.len > 0 and std.mem.indexOfNone(u8, s, "0123456789") == null;
}

fn digitsOf(v: f80) []const u8 {
    var t: float.Text = .{};
    float.print(&t, .{ .letter = 'f', .precision = 0 }, v);
    return t.list.items;
}

fn parseNumber(arg: []const u8) Number {
    const v = float.parse(arg);
    if (v.len == 0 or v.len != arg.len or (v.out_of_range and std.math.isInf(v.value))) core.usageErr(1, "invalid floating point argument: {f}", .{core.q(arg)});
    if (std.math.isNan(v.value)) core.usageErr(1, "invalid {f} argument: {f}", .{ core.q("not-a-number"), core.q(arg) });
    // Blanks and '+' are not printed, so they do not count.
    const s = std.mem.trimStart(u8, arg, " \t\n\r\x0b\x0c+");
    var x: Number = .{ .value = v.value };
    const dot = std.mem.indexOfScalar(u8, s, '.');
    if (dot == null and std.mem.indexOfScalar(u8, s, 'p') == null) x.precision = 0;
    if (std.mem.indexOfAny(u8, s, "xX") != null or !std.math.isFinite(v.value)) return x;
    x.width = @intCast(s.len);
    const e = std.mem.indexOfAny(u8, s, "eE");
    var precision: i64 = 0;
    var fraction: i64 = 0;
    if (dot) |d| {
        fraction = @intCast((e orelse s.len) - d - 1);
        precision = fraction;
        // "5." is printed as "5" and ".5" as "0.5".
        if (fraction == 0) x.width -= 1 else x.width += @intFromBool(d == 0 or !std.ascii.isDigit(s[d - 1]));
    }
    if (e) |at| {
        const max = 1 << 40;
        var exponent = std.math.clamp(std.fmt.parseInt(i64, s[at + 1 ..], 10) catch @as(i64, if (s[at + 1] == '-') -max else max), -max, max);
        precision += if (exponent < 0) -exponent else -@min(precision, exponent);
        x.width -= @intCast(s.len - at);
        if (exponent < 0) {
            if (dot) |d| x.width += @intFromBool(at == d + 1) else x.width += 1;
            exponent = -exponent;
        } else {
            if (dot != null and precision == 0 and fraction > 0) x.width -= 1;
            exponent -= @min(fraction, exponent);
        }
        x.width += exponent;
    }
    x.precision = precision;
    return x;
}

fn defaultFormat(first: Number, step: Number, last: Number, equal: bool) Format {
    if (first.precision == null or step.precision == null) return .{ .spec = .{ .letter = 'g' } };
    const precision = @max(first.precision.?, step.precision.?);
    var spec: float.Spec = .{ .letter = 'f', .precision = @intCast(precision) };
    const last_precision = last.precision orelse return .{ .spec = .{ .letter = 'g' } };
    if (equal) {
        var a = first.width + precision - first.precision.?;
        var b = last.width + precision - last_precision;
        // The point takes a column too, where there is one.
        if (last_precision > 0 and precision == 0) b -= 1;
        if (last_precision == 0 and precision > 0) b += 1;
        if (first.precision.? == 0 and precision > 0) a += 1;
        spec.zeros = true;
        spec.width = @intCast(@max(0, a, b));
    }
    return .{ .spec = spec };
}

/// Read a format with a single conversion for a floating point number.
fn parseFormat(f: []const u8) Format {
    var before: std.ArrayListUnmanaged(u8) = .empty;
    var i: usize = 0;
    while (true) : (i += 1) {
        if (i == f.len) core.die(1, "format {f} has no % directive", .{core.q(f)});
        if (f[i] == '%') {
            if (i + 1 >= f.len or f[i + 1] != '%') break;
            i += 1;
        }
        before.append(core.arena, f[i]) catch core.oom();
    }
    var s: float.Spec = .{};
    i += 1;
    while (i < f.len) : (i += 1) switch (f[i]) {
        '-' => s.left = true,
        '+' => s.plus = true,
        '#' => s.alt = true,
        '0' => s.zeros = true,
        ' ' => s.space = true,
        '\'' => {},
        else => break,
    };
    s.width = number(f, &i);
    if (i < f.len and f[i] == '.') {
        i += 1;
        s.precision = number(f, &i);
    }
    if (i < f.len and f[i] == 'L') i += 1;
    if (i == f.len) core.die(1, "format {f} ends in %", .{core.q(f)});
    if (std.mem.indexOfScalar(u8, "efgaEFGA", f[i]) == null) core.die(1, "format {f} has unknown %{c} directive", .{ core.q(f), f[i] });
    s.letter = f[i];
    var after: std.ArrayListUnmanaged(u8) = .empty;
    i += 1;
    while (i < f.len) : (i += 1) {
        if (f[i] == '%') {
            if (i + 1 >= f.len or f[i + 1] != '%') core.die(1, "format {f} has too many % directives", .{core.q(f)});
            i += 1;
        }
        after.append(core.arena, f[i]) catch core.oom();
    }
    return .{ .before = before.items, .spec = s, .after = after.items };
}

fn number(s: []const u8, i: *usize) usize {
    var n: usize = 0;
    while (i.* < s.len and std.ascii.isDigit(s[i.*])) : (i.* += 1) n = @min(n * 10 + (s[i.*] - '0'), std.math.maxInt(i32));
    return n;
}

/// Whole numbers of any length, counted up as text. An empty `last` is infinity.
fn count(first: []const u8, step: u64, last_arg: []const u8, separator: []const u8) u8 {
    const out = core.out;
    const last = std.mem.trimStart(u8, last_arg, "0");
    const end: ?[]const u8 = if (last_arg.len == 0) null else if (last.len == 0) "0" else last;
    var size: usize = @max(first.len, last_arg.len) + 32;
    var buf = core.alloc(u8, size);
    const start = std.mem.trimStart(u8, first, "0");
    var from = size - @max(1, start.len);
    buf[size - 1] = '0';
    @memcpy(buf[size - start.len ..], start);
    if (beyond(buf[from..], end)) return 0;
    while (true) {
        // Runs in which only the last digit changes make up most of the output.
        if (step < 10 and separator.len == 1 and size - from <= 32 and (end == null or size - from < end.?.len)) {
            const n = size - from + 1;
            if (out.w.buffer.len - out.w.end < 10 * n) out.flush();
            const room = out.w.buffer[out.w.end..];
            var used: usize = 0;
            while (buf[size - 1] + step <= '9') : (buf[size - 1] += @intCast(step)) {
                @memcpy(room[used..][0 .. n - 1], buf[from..]);
                room[used + n - 1] = separator[0];
                used += n;
            }
            out.w.end += used;
        }
        out.write(buf[from..]);
        // Add the step to the digits, from the right.
        var carry = step;
        var i = size;
        while (carry > 0) {
            if (i == 0) {
                const bigger = core.alloc(u8, size * 2);
                @memcpy(bigger[size..], buf);
                buf = bigger;
                from += size;
                i = size;
                size *= 2;
            }
            i -= 1;
            const d = carry + if (i >= from) buf[i] - '0' else 0;
            buf[i] = '0' + @as(u8, @intCast(d % 10));
            carry = d / 10;
        }
        from = @min(from, i);
        if (beyond(buf[from..], end)) break;
        out.write(separator);
        if (out.failed()) return 0;
    }
    out.byte('\n');
    return 0;
}

/// Whether the number `a` is past `end`.
fn beyond(a: []const u8, end: ?[]const u8) bool {
    const b = end orelse return false;
    if (a.len != b.len) return a.len > b.len;
    return std.mem.order(u8, a, b) == .gt;
}

fn write(f: Format, v: f80) void {
    core.out.write(f.before);
    float.print(core.out, f.spec, v);
    core.out.write(f.after);
}

fn steps(f: Format, first: f80, step: f80, last: f80, separator: []const u8) void {
    const past = struct {
        fn past(x: f80, s: f80, l: f80) bool {
            return if (s < 0) x < l else l < x;
        }
    }.past;
    if (past(first, step, last)) return;
    var x = first;
    var i: f80 = 1;
    while (!core.out.failed()) : (i += 1) {
        write(f, x);
        const before = x;
        x = first + i * step;
        if (past(x, step, last)) {
            // Rounding can put the number just past the last one although it prints
            // as the last one. Then it belongs to the sequence.
            var a: float.Text = .{};
            var b: float.Text = .{};
            float.print(&a, f.spec, x);
            float.print(&b, f.spec, before);
            const same = float.parse(a.list.items);
            if (same.value == last and !std.mem.eql(u8, a.list.items, b.list.items)) {
                core.out.write(separator);
                write(f, x);
            }
            break;
        }
        core.out.write(separator);
    }
    core.out.byte('\n');
}
