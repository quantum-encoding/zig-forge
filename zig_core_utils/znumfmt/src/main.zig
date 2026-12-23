//! znumfmt - convert numbers to and from short forms like 1.5K, as GNU numfmt does.

const std = @import("std");
const core = @import("core");
const text = core.text;
const float = text.float;

pub const std_options = core.std_options;

const help =
    \\Usage: znumfmt [OPTION]... [NUMBER]...
    \\Reformat NUMBER(s), or the numbers from standard input if none are specified.
    \\
    \\      --debug          print warnings about invalid input
    \\  -d, --delimiter=X    use X instead of whitespace for field delimiter
    \\      --field=FIELDS   replace the numbers in these input fields (default=1);
    \\                         FIELDS is N, N-, N-M, -M or - and lists of them
    \\      --format=FORMAT  use printf style floating-point FORMAT, which has one
    \\                         %f with optional ', 0, width and precision
    \\      --from=UNIT      auto-scale input numbers to UNITs; default is 'none'
    \\      --from-unit=N    specify the input unit size (instead of the default 1)
    \\      --grouping       use locale-defined grouping of digits (has no effect)
    \\      --header[=N]     print (without converting) the first N header lines
    \\      --invalid=MODE   failure mode for invalid numbers: abort (default), fail,
    \\                         warn or ignore
    \\      --padding=N      pad the output to N characters; positive N will
    \\                         right-align, negative N will left-align
    \\      --round=METHOD   use METHOD for rounding when scaling: up, down,
    \\                         from-zero (default), towards-zero or nearest
    \\      --suffix=SUFFIX  add SUFFIX to output numbers, and accept optional
    \\                         SUFFIX in input numbers
    \\      --to=UNIT        auto-scale output numbers to UNITs
    \\      --to-unit=N      the output unit size (instead of the default 1)
    \\  -z, --zero-terminated  lines end with NUL, not newline
    \\      --help           display this help and exit
    \\      --version        output version information and exit
    \\
    \\UNIT is none (no scaling; suffixes are an error), auto (1K = 1000, 1Ki = 1024),
    \\si (1K = 1000), iec (1K = 1024) or iec-i (1Ki = 1024). Letters are K, M, G, T,
    \\P, E, Z, Y, R and Q.
    \\
    \\Exit status is 0 if all numbers were converted, or with --invalid=warn or
    \\ignore. With abort the first bad number ends the program with status 2; with
    \\fail the status is 2 at the end.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "znumfmt", help, run);
}

const O = enum { debug, delimiter, field, format, from, from_unit, grouping, header, invalid, padding, round, suffix, to, to_unit, zero, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .from, .l = "from", .arg = .required },
    .{ .id = .from_unit, .l = "from-unit", .arg = .required },
    .{ .id = .to, .l = "to", .arg = .required },
    .{ .id = .to_unit, .l = "to-unit", .arg = .required },
    .{ .id = .round, .l = "round", .arg = .required },
    .{ .id = .padding, .l = "padding", .arg = .required },
    .{ .id = .suffix, .l = "suffix", .arg = .required },
    .{ .id = .grouping, .l = "grouping" },
    .{ .id = .delimiter, .s = 'd', .l = "delimiter", .arg = .required },
    .{ .id = .field, .l = "field", .arg = .required },
    .{ .id = .debug, .l = "debug" },
    .{ .id = .header, .l = "header", .arg = .optional },
    .{ .id = .format, .l = "format", .arg = .required },
    .{ .id = .invalid, .l = "invalid", .arg = .required },
    .{ .id = .zero, .s = 'z', .l = "zero-terminated" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

const Scale = enum { none, auto, si, iec, iec_i };
const Round = enum { up, down, from_zero, towards_zero, nearest };
const Invalid = enum { abort, fail, warn, ignore };

const letters = "KMGTPEZYRQ";
/// Digits a long double holds exactly, and the most that are accepted.
const exact_digits = 18;
const most_digits = 33;

var from: Scale = .none;
var to: Scale = .none;
var from_unit: f80 = 1;
var to_unit: f80 = 1;
var rounding: Round = .from_zero;
var invalid: Invalid = .abort;
var suffix: ?[]const u8 = null;
var delimiter: ?u8 = null;
var eol: u8 = '\n';
var debug = false;
var width: usize = 0;
var left = false;
/// Without --padding a number keeps the width it had with the blanks before it.
var auto_width = false;
var zero_width: usize = 0;
var precision: ?usize = null;
var before: []const u8 = "";
var after: []const u8 = "";
var ranges: []const text.Range = &.{.{ .lo = 1, .hi = 1 }};

fn run(args: []const []const u8) u8 {
    var grouping = false;
    var format: ?[]const u8 = null;
    var fields: ?[]const u8 = null;
    var header: u64 = 0;
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .from => from = core.opts.choice(Scale, "--from", o.value.?, &.{
            .{ "none", .none }, .{ "auto", .auto }, .{ "si", .si }, .{ "iec", .iec }, .{ "iec-i", .iec_i },
        }, 1),
        .to => to = core.opts.choice(Scale, "--to", o.value.?, &.{
            .{ "none", .none }, .{ "si", .si }, .{ "iec", .iec }, .{ "iec-i", .iec_i },
        }, 1),
        .round => rounding = core.opts.choice(Round, "--round", o.value.?, &.{
            .{ "up", .up }, .{ "down", .down }, .{ "from-zero", .from_zero }, .{ "towards-zero", .towards_zero }, .{ "nearest", .nearest },
        }, 1),
        .invalid => invalid = core.opts.choice(Invalid, "--invalid", o.value.?, &.{
            .{ "abort", .abort }, .{ "fail", .fail }, .{ "warn", .warn }, .{ "ignore", .ignore },
        }, 1),
        .from_unit => from_unit = unitSize(o.value.?),
        .to_unit => to_unit = unitSize(o.value.?),
        .grouping => grouping = true,
        .padding => {
            const v = o.value.?;
            const n = std.fmt.parseInt(i64, v, 10) catch 0;
            if (n == 0 or n == std.math.minInt(i64)) core.die(1, "invalid padding value {f}", .{core.q(v)});
            left = n < 0;
            width = @abs(n);
        },
        .field => {
            if (fields != null) core.die(1, "multiple field specifications", .{});
            fields = o.value.?;
            ranges = if (std.mem.eql(u8, o.value.?, "-")) &.{.{ .lo = 1, .hi = std.math.maxInt(u64) }} else text.parseRanges(o.value.?, true);
        },
        .delimiter => {
            if (o.value.?.len > 1) core.die(1, "the delimiter must be a single character", .{});
            delimiter = if (o.value.?.len > 0) o.value.?[0] else 0;
        },
        .suffix => suffix = o.value.?,
        .debug => debug = true,
        .header => header = if (o.value) |v| switch (text.number(v)) {
            .value => |n| if (n > 0) n else badHeader(v),
            else => badHeader(v),
        } else 1,
        .format => format = o.value.?,
        .zero => eol = 0,
        .help => core.help(),
        .version => core.version(),
    };
    if (format != null and grouping) core.die(1, "--grouping cannot be combined with --format", .{});
    if (debug and from == .none and to == .none and !grouping and width == 0 and format == null)
        core.warn("no conversion option specified", .{});
    if (format) |f| parseFormat(f, &grouping);
    if (grouping) {
        if (to != .none) core.die(1, "grouping cannot be combined with --to", .{});
        if (debug) core.warn("grouping has no effect in this locale", .{});
    }
    auto_width = width == 0 and delimiter == null;

    var ok = true;
    if (p.operands.items.len > 0) {
        if (debug and header > 0) core.warn("--header ignored with command-line input", .{});
        for (p.operands.items) |a| {
            ok = line(a) and ok;
            core.out.byte(eol);
        }
    } else {
        var lines: core.input.Lines = .init(0, eol);
        while (!core.out.failed()) {
            const l = lines.next() catch |e| {
                core.fail(e, "error reading input", .{});
                return 1;
            } orelse break;
            if (header > 0) {
                header -= 1;
                core.out.write(l.text);
            } else ok = line(l.text) and ok;
            if (l.ended) core.out.byte(eol);
        }
    }
    if (debug and !ok) core.warn("failed to convert some of the input numbers", .{});
    return if (!ok and invalid == .fail) 2 else 0;
}

fn badHeader(v: []const u8) noreturn {
    core.die(1, "invalid header value {f}", .{core.q(v)});
}

/// "1000", "1K" (1000) or "1Ki" (1024).
fn unitSize(v: []const u8) f80 {
    const n_digits = v.len - std.mem.trimStart(u8, v, "0123456789").len;
    const n = std.fmt.parseInt(u64, v[0..n_digits], 10) catch badUnit(v);
    const t = v[n_digits..];
    var r: u128 = n;
    if (t.len > 0) {
        const place = std.mem.indexOfScalar(u8, letters, t[0]) orelse badUnit(v);
        const base: u64 = if (t.len == 1) 1000 else if (t.len == 2 and t[1] == 'i') 1024 else badUnit(v);
        for (0..place + 1) |_| r = std.math.mul(u128, r, base) catch badUnit(v);
    }
    if (r == 0 or r > std.math.maxInt(u64)) badUnit(v);
    return @floatFromInt(r);
}

fn badUnit(v: []const u8) noreturn {
    core.die(1, "invalid unit size: {f}", .{core.q(v)});
}

fn parseFormat(f: []const u8, grouping: *bool) void {
    var i: usize = 0;
    while (true) : (i += 1) {
        if (i == f.len) core.die(1, "format {f} has no % directive", .{core.q(f)});
        if (f[i] == '%') {
            if (i + 1 >= f.len or f[i + 1] != '%') break;
            i += 1;
        }
    }
    before = unescape(f[0..i]);
    i += 1;
    var zeros = false;
    while (i < f.len) : (i += 1) switch (f[i]) {
        ' ' => {},
        '\'' => grouping.* = true,
        '0' => zeros = true,
        else => break,
    };
    const negative = i < f.len and f[i] == '-';
    if (negative) i += 1;
    var from_digit = i;
    while (i < f.len and std.ascii.isDigit(f[i])) i += 1;
    const n: usize = if (i == from_digit) 0 else std.fmt.parseInt(u31, f[from_digit..i], 10) catch
        core.die(1, "invalid format {f} (width overflow)", .{core.q(f)});
    if (n != 0) {
        if (debug and width != 0 and (negative or !zeros)) core.warn("--format padding overriding --padding", .{});
        if (negative) {
            left = true;
            width = n;
        } else if (zeros) zero_width = n else width = n;
    }
    if (i == f.len) core.die(1, "format {f} ends in %", .{core.q(f)});
    if (f[i] == '.') {
        i += 1;
        from_digit = i;
        while (i < f.len and std.ascii.isDigit(f[i])) i += 1;
        const wrong = i < f.len and i == from_digit and std.mem.indexOfScalar(u8, "-+ \t", f[i]) != null;
        const v = if (i == from_digit) 0 else std.fmt.parseInt(u31, f[from_digit..i], 10) catch null;
        if (wrong or v == null) core.die(1, "invalid precision in format {f}", .{core.q(f)});
        precision = v.?;
    }
    if (i == f.len or f[i] != 'f') core.die(1, "invalid format {f}, directive must be %[0]['][-][N][.][N]f", .{core.q(f)});
    after = f[i + 1 ..];
    i += 1;
    while (i < f.len) : (i += 1) if (f[i] == '%') {
        if (i + 1 >= f.len or f[i + 1] != '%') core.die(1, "format {f} has too many % directives", .{core.q(f)});
        i += 1;
    };
    after = unescape(after);
}

fn unescape(s: []const u8) []const u8 {
    return std.mem.replaceOwned(u8, core.arena, s, "%%", "%") catch core.oom();
}

// ── Lines and fields ────────────────────────────────────────────────────────

fn isBlank(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n';
}

/// Convert the chosen fields of a line and print it. Says whether all were valid.
fn line(s: []const u8) bool {
    var ok = true;
    var i: usize = 0;
    var n: u64 = 1;
    while (true) : (n += 1) {
        const start = i;
        if (delimiter) |d| {
            i = std.mem.indexOfScalarPos(u8, s, i, d) orelse s.len;
        } else {
            // Blanks before a field belong to it.
            while (i < s.len and isBlank(s[i])) i += 1;
            while (i < s.len and !isBlank(s[i])) i += 1;
        }
        ok = field(s[start..i], n) and ok;
        if (i == s.len) return ok;
        core.out.byte(delimiter orelse ' ');
        i += 1;
    }
}

fn chosen(n: u64) bool {
    for (ranges) |r| if (r.lo <= n and n <= r.hi) return true;
    return false;
}

fn field(s: []const u8, n: u64) bool {
    if (chosen(n)) if (parse(s, n)) |x| if (convert(x)) return true;
    core.out.write(s);
    return !chosen(n);
}

const Input = struct { value: f80, digits: usize };

fn complain(comptime fmt: []const u8, args: anytype) void {
    if (invalid != .ignore) core.warn(fmt, args);
    if (invalid == .abort) core.exit(2);
}

/// Read the number in a field.
fn parse(whole: []const u8, n: u64) ?Input {
    var s = whole;
    if (suffix) |x| if (s.len > x.len and std.mem.endsWith(u8, s, x)) {
        s = s[0 .. s.len - x.len];
    };
    const t = std.mem.trimStart(u8, s, " \t");
    if (auto_width) width = if (t.len < s.len or n > 1) s.len else 0;

    var i: usize = 0;
    const negative = t.len > 0 and t[0] == '-';
    if (negative) i = 1;
    const int = digits(t, &i);
    if (int.found == 0 and !(i < t.len and t[i] == '.')) return bad(t);
    if (int.count > most_digits) return tooLarge(t);
    var v = int.value;
    var after_point: usize = 0;
    if (i < t.len and t[i] == '.') {
        i += 1;
        const part = digits(t, &i);
        if (part.found == 0) return bad(t);
        if (part.count > most_digits) return tooLarge(t);
        v += float.divide(part.value, power(10, part.found));
        after_point = part.found;
    }
    if (negative) v = -v;
    if (i < t.len) {
        while (i < t.len and (t[i] == ' ' or t[i] == '\t')) i += 1;
        // Blanks alone count as a suffix that changes nothing.
        const letter = if (i == t.len) 0 else if (t[i] == 'k') 'K' else t[i];
        const k = if (letter == 0) 0 else 1 + (std.mem.indexOfScalar(u8, letters, letter) orelse {
            complain("invalid suffix in input: {f}", .{core.q(t)});
            return null;
        });
        if (from == .none) {
            complain("rejecting suffix in input: {f} (consider using --from)", .{core.q(t)});
            return null;
        }
        i += @intFromBool(letter != 0);
        var base: f80 = if (from == .iec or from == .iec_i) 1024 else 1000;
        const has_i = i < t.len and t[i] == 'i';
        if (from == .auto and has_i) {
            base = 1024;
            i += 1;
        } else if (from == .iec_i) {
            if (!has_i) {
                complain("missing 'i' suffix in input: {f} (e.g Ki/Mi/Gi)", .{core.q(t)});
                return null;
            }
            i += 1;
        }
        v *= power(base, k);
        after_point = 0;
        if (i < t.len) {
            complain("invalid suffix in input {f}: {f}", .{ core.q(t), core.q(t[i..]) });
            return null;
        }
    }
    if (from_unit != 1 or to_unit != 1) v = float.divide(v * from_unit, to_unit);
    return .{ .value = v, .digits = after_point };
}

fn bad(t: []const u8) ?Input {
    complain("invalid number: {f}", .{core.q(t)});
    return null;
}

fn tooLarge(t: []const u8) ?Input {
    complain("value too large to be converted: {f}", .{core.q(t)});
    return null;
}

/// `found` counts all digits, `count` those after leading zeros.
fn digits(s: []const u8, i: *usize) struct { value: f80, found: usize, count: usize } {
    var v: f80 = 0;
    var found: usize = 0;
    var count: usize = 0;
    while (i.* < s.len and std.ascii.isDigit(s[i.*])) : (i.* += 1) {
        const d = s[i.*] - '0';
        found += 1;
        if (count > 0 or d > 0) count += 1;
        v = v * 10 + @as(f80, @floatFromInt(d));
    }
    return .{ .value = v, .found = found, .count = count };
}

fn power(base: f80, n: usize) f80 {
    var r: f80 = 1;
    for (0..n) |_| r *= base;
    return r;
}

// ── Output ──────────────────────────────────────────────────────────────────

const Scaled = struct { value: f80, power: usize };

/// Divide by `base` until the number is below it.
fn scale(v: f80, base: f80) Scaled {
    var r: Scaled = .{ .value = v, .power = 0 };
    while (@abs(r.value) >= base and std.math.isFinite(r.value)) : (r.power += 1) r.value = float.divide(r.value, base);
    return r;
}

fn roundWhole(v: f80) f80 {
    return switch (rounding) {
        .up => @ceil(v),
        .down => @floor(v),
        .towards_zero => @trunc(v),
        .from_zero => if (v < 0) @floor(v) else @ceil(v),
        .nearest => if (v < 0) @trunc(v - 0.5) else @trunc(v + 0.5),
    };
}

/// Print a number, or say why it cannot be printed.
fn convert(x: Input) bool {
    const n = precision orelse x.digits;
    const size = scale(x.value, 10).power;
    var shown: float.Text = .{};
    if (to == .none and size + n > exact_digits) {
        float.print(&shown, .{ .letter = 'g' }, x.value);
        if (n > 0) {
            complain("value/precision too large to be printed: '{s}/{d}' (consider using --to)", .{ shown.list.items, n });
        } else complain("value too large to be printed: '{s}' (consider using --to)", .{shown.list.items});
        return false;
    }
    if (size > most_digits - 1) {
        float.print(&shown, .{ .letter = 'g' }, x.value);
        complain("value too large to be printed: '{s}' (cannot handle values > 999Q)", .{shown.list.items});
        return false;
    }
    const out = core.out;
    num.list.clearRetainingCapacity();
    var spec: float.Spec = .{ .letter = 'f', .zeros = zero_width > 0, .width = zero_width };
    if (to == .none) {
        const p = power(10, n);
        spec.precision = n;
        float.print(&num, spec, float.divide(roundWhole(x.value * p), p));
    } else {
        const base: f80 = if (to == .si) 1000 else 1024;
        var s = scale(x.value, base);
        // One digit after the point for numbers below ten, unless told otherwise.
        const keep = if (precision) |w| @min(s.power * 3, w) else @as(usize, @intFromBool(@abs(s.value) < 10));
        const p = power(10, keep);
        s.value = float.divide(roundWhole(s.value * p), p);
        if (@abs(s.value) >= base) {
            s.value = float.divide(s.value, base);
            s.power += 1;
        }
        const point = s.value != 0 and @abs(s.value) < 10 and s.power > 0;
        spec.precision = precision orelse @intFromBool(point);
        float.print(&num, spec, s.value);
        if (s.power > 0) {
            num.byte(if (s.power > letters.len) '?' else if (s.power == 1 and to == .si) 'k' else letters[s.power - 1]);
            if (to == .iec_i) num.byte('i');
        }
    }
    if (suffix) |t| num.write(t);
    out.write(before);
    if (left) out.left(num.list.items, width) else out.right(num.list.items, width);
    out.write(after);
    return true;
}

/// The number being printed; its memory is used again.
var num: float.Text = .{};
