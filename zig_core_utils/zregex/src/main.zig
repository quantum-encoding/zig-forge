//! zregex - print lines that match a pattern, in time that never runs away.
//!
//! The pattern language is that of grep -E with the shorthands of newer languages,
//! \d among them, but without back-references, which are what makes matching slow.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const regex = core.regex;

pub const std_options = core.std_options;

const help =
    \\Usage: zregex [OPTION]... PATTERN [FILE]...
    \\Print the lines of each FILE, or of standard input, that match PATTERN.
    \\
    \\  -c, --count                only the number of selected lines
    \\  -l, --files-with-matches   only the names of FILEs with selected lines
    \\  -L, --files-without-match  only the names of FILEs without selected lines
    \\  -n, --line-number          line numbers
    \\  -o, --only-matching        only the parts of lines that match
    \\  -v, --invert-match         select the lines that do not match
    \\  -q, --quiet, --silent      nothing; stop at the first selected line
    \\  -H, --with-filename        file names, the default for several FILEs
    \\  -h, --no-filename          no file names
    \\      --help                 display this help and exit
    \\      --version              output version information and exit
    \\
    \\PATTERN: . ^ $ * + ? {n,m} [...] [^...] (...) (?:...) | and
    \\  \d \D  digit or not        \b \B  edge of a word or not
    \\  \w \W  word character      \t \n \r \f \v \xHH  as in C
    \\  \s \S  white space         \ before any other sign: the sign itself
    \\The longest of the leftmost matches is found. The time is at most proportional to
    \\pattern times text, whatever they are.
    \\
    \\Exit status: 0 if a line was selected, 1 if none was, 2 if there was an error.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zregex", help, run);
}

const O = enum { count, with, without, number, only, invert, quiet, names, no_names, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .count, .s = 'c', .l = "count" },
    .{ .id = .with, .s = 'l', .l = "files-with-matches" },
    .{ .id = .without, .s = 'L', .l = "files-without-match" },
    .{ .id = .number, .s = 'n', .l = "line-number" },
    .{ .id = .only, .s = 'o', .l = "only-matching" },
    .{ .id = .invert, .s = 'v', .l = "invert-match" },
    .{ .id = .quiet, .s = 'q', .l = "quiet" },
    .{ .id = .quiet, .l = "silent" },
    .{ .id = .names, .s = 'H', .l = "with-filename" },
    .{ .id = .no_names, .s = 'h', .l = "no-filename" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

var count = false;
var list: ?bool = null;
var numbers = false;
var only = false;
var invert = false;
var quiet = false;
var names: ?bool = null;
var re: regex.Regex = undefined;
var lines: core.input.Lines = undefined;

fn run(args: []const []const u8) u8 {
    core.write_error_status = 2;
    var p: P = .init(args, &options);
    p.usage_status = 2;
    while (p.next()) |o| switch (o.id) {
        .count => count = true,
        .with => list = true,
        .without => list = false,
        .number => numbers = true,
        .only => only = true,
        .invert => invert = true,
        .quiet => quiet = true,
        .names => names = true,
        .no_names => names = false,
        .help => core.help(),
        .version => core.version(),
    };
    const operands = p.operands.items;
    if (operands.len == 0) core.usageErr(2, "missing pattern", .{});
    const pattern = translate(operands[0]) orelse core.die(2, "invalid pattern: back-references are not supported", .{});
    re = regex.Regex.compile(core.arena, pattern, .{ .syntax = .extended, .strict = true, .utf8 = core.utf8 }) catch |e|
        core.die(2, "invalid pattern: {s}", .{regex.message(e)});
    const files: []const []const u8 = if (operands.len > 1) operands[1..] else &.{"-"};
    const show = names orelse (files.len > 1);
    lines = .init(-1, '\n');
    var any = false;
    var failed = false;
    for (files) |f| {
        const stdin = std.mem.eql(u8, f, "-");
        const fd = if (stdin) 0 else sys.open(f, .{}) catch |e| {
            core.fail(e, "{s}", .{f});
            failed = true;
            continue;
        };
        defer if (!stdin) sys.close(fd);
        if (search(fd, if (stdin) "(standard input)" else f, show)) |hit| {
            if (hit) any = true;
        } else |e| {
            core.fail(e, "{s}", .{f});
            failed = true;
        }
        if (core.out.failed() or (quiet and any)) break;
    }
    if (failed and !(quiet and any)) return 2;
    return if (any) 0 else 1;
}

fn search(fd: sys.fd_t, name: []const u8, show: bool) sys.Error!bool {
    lines.reopen(fd);
    var n: u64 = 0;
    var selected: u64 = 0;
    while (try lines.next()) |l| {
        n += 1;
        if (re.matches(l.text) == invert) continue;
        selected += 1;
        if (quiet or list != null) break;
        if (count) continue;
        if (!only) {
            head(name, show, n);
            core.out.write(l.text);
            core.out.byte('\n');
        } else if (!invert) {
            var at: usize = 0;
            var caps: [1]?regex.Span = undefined;
            while (at < l.text.len and re.search(l.text, at, &caps)) {
                const m = caps[0].?;
                if (m.end == m.start) {
                    if (m.end >= l.text.len) break;
                    at = m.end + regex.decode(l.text, m.end, core.utf8).len;
                    continue;
                }
                head(name, show, n);
                core.out.write(l.text[m.start..m.end]);
                core.out.byte('\n');
                at = m.end;
            }
        }
        if (core.out.failed()) break;
    }
    if (quiet) return selected > 0;
    if (list) |with| {
        if (with == (selected > 0)) core.out.print("{s}\n", .{name});
    } else if (count) {
        if (show) core.out.print("{s}:", .{name});
        core.out.print("{d}\n", .{selected});
    }
    return selected > 0;
}

fn head(name: []const u8, show: bool, n: u64) void {
    if (show) core.out.print("{s}:", .{name});
    if (numbers) core.out.print("{d}:", .{n});
}

/// Put the shorthands into the words of POSIX. Null if there is a back-reference.
fn translate(s: []const u8) ?[]const u8 {
    var b: std.ArrayListUnmanaged(u8) = .empty;
    const add = struct {
        fn f(l: *std.ArrayListUnmanaged(u8), x: []const u8) void {
            l.appendSlice(core.arena, x) catch core.oom();
        }
    }.f;
    var i: usize = 0;
    var bracket = false;
    while (i < s.len) {
        const c = s[i];
        i += 1;
        if (c == '\\' and i < s.len) {
            const x = s[i];
            i += 1;
            const code: u8 = switch (x) {
                'd' => {
                    add(&b, if (bracket) "0-9" else "[0-9]");
                    continue;
                },
                'w', 's' => {
                    if (bracket) add(&b, if (x == 'w') "[:alnum:]_" else "[:space:]") else add(&b, &.{ '\\', x });
                    continue;
                },
                'D', 'W', 'S', 'b', 'B' => {
                    // Inside brackets these would need a set of their own.
                    if (bracket) core.die(2, "invalid pattern: \\{c} is not supported in brackets", .{x});
                    add(&b, if (x == 'D') "[^0-9]" else &.{ '\\', x });
                    continue;
                },
                '1'...'9' => if (bracket) x else return null,
                't' => '\t',
                'n' => '\n',
                'r' => '\r',
                'f' => 12,
                'v' => 11,
                'x' => if (i + 2 <= s.len) (std.fmt.parseInt(u8, s[i..][0..2], 16) catch 'x') else 'x',
                else => x,
            };
            if (x == 'x' and code != 'x') i += 2;
            if (bracket) {
                if (std.mem.indexOfScalar(u8, "]^[-\\", code) != null) add(&b, &.{ '[', '.', code, '.', ']' }) else add(&b, &.{code});
            } else {
                if (std.mem.indexOfScalar(u8, ".[]()*+?{}|^$\\", code) != null) add(&b, "\\");
                add(&b, &.{code});
            }
            continue;
        }
        if (bracket) {
            if (c == '[' and i < s.len and s[i] == ':') if (std.mem.indexOfPos(u8, s, i + 1, ":]")) |e| {
                add(&b, s[i - 1 .. e + 2]);
                i = e + 2;
                continue;
            };
            if (c == ']') bracket = false;
            add(&b, &.{c});
            continue;
        }
        add(&b, &.{c});
        if (c == '(' and std.mem.startsWith(u8, s[i..], "?:")) i += 2;
        if (c == '[') {
            bracket = true;
            if (i < s.len and s[i] == '^') {
                add(&b, "^");
                i += 1;
            }
            if (i < s.len and s[i] == ']') {
                add(&b, "[.].]");
                i += 1;
            }
        }
    }
    return b.items;
}
