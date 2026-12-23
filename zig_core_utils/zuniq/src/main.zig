//! zuniq - report or leave out repeated lines, as GNU uniq does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const text = core.text;

pub const std_options = core.std_options;

const help =
    \\Usage: zuniq [OPTION]... [INPUT [OUTPUT]]
    \\Filter adjacent matching lines from INPUT (or standard input), writing to
    \\OUTPUT (or standard output).
    \\
    \\With no options, matching lines are merged to the first occurrence.
    \\
    \\  -c, --count              prefix lines by the number of occurrences
    \\  -d, --repeated           only print duplicate lines, one for each group
    \\  -D                       print all duplicate lines
    \\      --all-repeated[=METHOD]  like -D, but allow separating groups with an
    \\                             empty line; METHOD is none (default), prepend
    \\                             or separate
    \\  -f, --skip-fields=N      avoid comparing the first N fields
    \\      --group[=METHOD]     show all lines, separating groups with an empty
    \\                             line; METHOD is separate (default), prepend,
    \\                             append or both
    \\  -i, --ignore-case        ignore differences in case when comparing
    \\  -s, --skip-chars=N       avoid comparing the first N characters
    \\  -u, --unique             only print unique lines
    \\  -z, --zero-terminated    lines end with NUL, not newline
    \\  -w, --check-chars=N      compare no more than N characters in lines
    \\      --help               display this help and exit
    \\      --version            output version information and exit
    \\
    \\A field is a run of blanks, then non-blank characters. Fields are skipped
    \\before characters. Repeated lines are found only when they are
    \\adjacent, so sort the input first if they are not.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zuniq", help, run);
}

const O = enum { count, repeated, all, all_repeated, skip_fields, group, ignore_case, skip_chars, unique, zero, check_chars, digit0, digit1, digit2, digit3, digit4, digit5, digit6, digit7, digit8, digit9, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .count, .s = 'c', .l = "count" },
    .{ .id = .repeated, .s = 'd', .l = "repeated" },
    .{ .id = .all, .s = 'D' },
    .{ .id = .all_repeated, .l = "all-repeated", .arg = .optional },
    .{ .id = .skip_fields, .s = 'f', .l = "skip-fields", .arg = .required },
    .{ .id = .group, .l = "group", .arg = .optional },
    .{ .id = .ignore_case, .s = 'i', .l = "ignore-case" },
    .{ .id = .skip_chars, .s = 's', .l = "skip-chars", .arg = .required },
    .{ .id = .unique, .s = 'u', .l = "unique" },
    .{ .id = .zero, .s = 'z', .l = "zero-terminated" },
    .{ .id = .check_chars, .s = 'w', .l = "check-chars", .arg = .required },
    .{ .id = .digit0, .s = '0' },
    .{ .id = .digit1, .s = '1' },
    .{ .id = .digit2, .s = '2' },
    .{ .id = .digit3, .s = '3' },
    .{ .id = .digit4, .s = '4' },
    .{ .id = .digit5, .s = '5' },
    .{ .id = .digit6, .s = '6' },
    .{ .id = .digit7, .s = '7' },
    .{ .id = .digit8, .s = '8' },
    .{ .id = .digit9, .s = '9' },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

/// Where empty lines go between groups.
const Gap = enum { none, prepend, append, separate, both };

/// What part of a line is compared.
const Key = struct {
    fields: u64 = 0,
    chars: u64 = 0,
    most: u64 = std.math.maxInt(u64),
    fold: bool = false,

    fn of(k: Key, line: []const u8) []const u8 {
        var i: usize = 0;
        var n: u64 = 0;
        while (n < k.fields and i < line.len) : (n += 1) {
            while (i < line.len) i += nonzero(separator(line[i..])) orelse break;
            while (i < line.len and separator(line[i..]) == 0) i += text.charLen(line[i..]);
        }
        i += width(line[i..], k.chars);
        return line[i..][0..width(line[i..], k.most)];
    }

    fn same(k: Key, a: []const u8, b: []const u8) bool {
        return if (k.fold) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
    }
};

/// Bytes of the blank or newline at the start of `s`, or 0.
inline fn separator(s: []const u8) usize {
    return if (s[0] == '\n') 1 else text.blankLen(s);
}

inline fn nonzero(n: usize) ?usize {
    return if (n == 0) null else n;
}

/// Bytes of the first `n` characters of `s`, or of all of it.
fn width(s: []const u8, n: u64) usize {
    if (s.len <= n) return s.len;
    if (!core.utf8) return @intCast(n);
    var i: usize = 0;
    for (0..@intCast(n)) |_| {
        if (i == s.len) break;
        i += text.charLen(s[i..]);
    }
    return i;
}

fn size(v: []const u8, comptime what: []const u8) u64 {
    return switch (text.number(v)) {
        .value => |n| n,
        .huge => std.math.maxInt(u64),
        .invalid => core.die(1, "{s}: invalid number of " ++ what, .{v}),
    };
}

var key: Key = .{};
var delim: u8 = '\n';
var show_count = false;
/// Which lines to print: those without a repeat, the first of a repeated group,
/// and the others of a repeated group.
var singles = true;
var firsts = true;
var others = false;

fn run(args: []const []const u8) u8 {
    core.text.guardStandard();
    var group: Gap = .none;
    var gap: Gap = .none;
    var chosen = false;
    var by_digits = false;
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .count => {
            show_count = true;
            chosen = true;
        },
        .repeated => {
            singles = false;
            chosen = true;
        },
        .all, .all_repeated => {
            singles = false;
            others = true;
            chosen = true;
            gap = if (o.value) |v| core.opts.choice(Gap, "--all-repeated", v, &.{
                .{ "none", .none }, .{ "prepend", .prepend }, .{ "separate", .separate },
            }, 1) else .none;
        },
        .skip_fields => {
            key.fields = size(o.value.?, "fields to skip");
            by_digits = false;
        },
        .group => group = if (o.value) |v| core.opts.choice(Gap, "--group", v, &.{
            .{ "prepend", .prepend }, .{ "append", .append }, .{ "separate", .separate }, .{ "both", .both },
        }, 1) else .separate,
        .ignore_case => key.fold = true,
        .skip_chars => key.chars = size(o.value.?, "bytes to skip"),
        .unique => {
            firsts = false;
            chosen = true;
        },
        .zero => delim = 0,
        .check_chars => key.most = size(o.value.?, "bytes to compare"),
        // -N is an old spelling of -f N.
        .digit0, .digit1, .digit2, .digit3, .digit4, .digit5, .digit6, .digit7, .digit8, .digit9 => {
            if (!by_digits) key.fields = 0;
            by_digits = true;
            key.fields = key.fields *| 10 +| (@intFromEnum(o.id) - @intFromEnum(O.digit0));
        },
        .help => core.help(),
        .version => core.version(),
    };
    const names = withoutOldSkips(args, p.operands.items);
    if (names.len > 2) core.usageErr(1, "extra operand {f}", .{core.q(names[2])});
    if (group != .none and chosen) core.usageErr(1, "--group is mutually exclusive with -c/-d/-D/-u", .{});
    if (show_count and others) core.usageErr(1, "printing all duplicated lines and repeat counts is meaningless", .{});

    const in = if (names.len > 0) names[0] else "-";
    const fd = text.open(in) orelse return 1;
    if (names.len > 1 and !std.mem.eql(u8, names[1], "-")) {
        const out = sys.open(names[1], .{ .mode = .w, .create = true, .trunc = true }) catch |e|
            core.dieErr(1, e, "{f}", .{core.qf(names[1])});
        sys.dup2(out, 1) catch |e| core.dieErr(1, e, "{f}", .{core.qf(names[1])});
        sys.close(out);
    }
    (if (singles and firsts and !show_count) merge(fd, group) else select(fd, gap)) catch |e| {
        core.fail(e, "error reading {f}", .{core.qa(in)});
        return 1;
    };
    return 0;
}

/// Take out operands of the old form +N, which mean -s N. After "--" they are names.
fn withoutOldSkips(args: []const []const u8, operands: []const []const u8) []const []const u8 {
    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    const end = for (args, 0..) |a, i| {
        if (std.mem.eql(u8, a, "--")) break i;
    } else args.len;
    for (operands) |o| {
        const early = for (args[0..end]) |a| {
            if (a.ptr == o.ptr) break true;
        } else false;
        if (early and o.len > 1 and o[0] == '+') switch (text.number(o)) {
            .value => |n| {
                key.chars = n;
                continue;
            },
            else => {},
        };
        names.append(core.arena, o) catch core.oom();
    }
    return names.items;
}

/// A copy of the last distinct line, in memory that is used again.
const Kept = struct {
    buf: []u8 = &.{},
    line: []const u8 = "",

    fn set(k: *Kept, line: []const u8) void {
        if (line.len > k.buf.len) k.buf = core.alloc(u8, @max(256, line.len * 2));
        @memcpy(k.buf[0..line.len], line);
        k.line = k.buf[0..line.len];
    }
};

/// Print the first line of each group, or all lines with the groups set apart.
fn merge(fd: sys.fd_t, group: Gap) sys.Error!void {
    const out = core.out;
    var lines: core.input.Lines = .init(fd, delim);
    var prev: Kept = .{};
    var any = false;
    while (try lines.next()) |l| {
        const k = key.of(l.text);
        const new = !any or !key.same(k, prev.line);
        if (new and (group == .prepend or group == .both or (any and (group == .append or group == .separate)))) out.byte(delim);
        if (new or group != .none) {
            out.write(l.text);
            out.byte(delim);
        }
        if (new) prev.set(k);
        any = true;
        if (out.failed()) return;
    }
    if (any and (group == .append or group == .both)) out.byte(delim);
}

/// Print the chosen kinds of line, with counts or gaps.
fn select(fd: sys.fd_t, gap: Gap) sys.Error!void {
    const out = core.out;
    var lines: core.input.Lines = .init(fd, delim);
    var prev: Kept = .{};
    const first = try lines.next() orelse return;
    prev.set(first.text);
    var repeats: u64 = 0;
    var any = false;
    while (try lines.next()) |l| {
        const match = key.same(key.of(l.text), key.of(prev.line));
        if (match) {
            repeats += 1;
            if (repeats == 1 and (gap == .prepend or (gap == .separate and any))) out.byte(delim);
        } else if (repeats > 0) any = true;
        if (match and !others) continue;
        show(prev.line, match, repeats);
        prev.set(l.text);
        if (!match) repeats = 0;
        if (out.failed()) return;
    }
    show(prev.line, false, repeats);
}

fn show(line: []const u8, match: bool, repeats: u64) void {
    if (!(if (repeats == 0) singles else if (match) others else firsts)) return;
    const out = core.out;
    if (show_count) out.print("{d: >7} ", .{repeats + 1});
    out.write(line);
    out.byte(delim);
}
