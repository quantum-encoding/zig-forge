//! znl - number lines, as GNU nl does.

const std = @import("std");
const core = @import("core");
const text = core.text;

pub const std_options = core.std_options;

const help =
    \\Usage: znl [OPTION]... [FILE]...
    \\Write each FILE to standard output, with line numbers added.
    \\
    \\With no FILE, or when FILE is -, read standard input.
    \\
    \\  -b, --body-numbering=STYLE     use STYLE for numbering body lines
    \\  -d, --section-delimiter=CC     use CC for logical page delimiters
    \\  -f, --footer-numbering=STYLE   use STYLE for numbering footer lines
    \\  -h, --header-numbering=STYLE   use STYLE for numbering header lines
    \\  -i, --line-increment=NUMBER    line number increment at each line
    \\  -l, --join-blank-lines=NUMBER  group of NUMBER empty lines counted as one
    \\  -n, --number-format=FORMAT     insert line numbers according to FORMAT
    \\  -p, --no-renumber              do not reset line numbers for each section
    \\  -s, --number-separator=STRING  add STRING after (possible) line number
    \\  -v, --starting-line-number=NUMBER  first line number for each section
    \\  -w, --number-width=NUMBER      use NUMBER columns for line numbers
    \\      --help                     display this help and exit
    \\      --version                  output version information and exit
    \\
    \\Default options are: -bt -d'\:' -fn -hn -i1 -l1 -n'rn' -s<TAB> -v1 -w6
    \\
    \\STYLE is one of: a (number all lines), t (number only nonempty lines),
    \\n (number no lines), pBRE (number only lines that match the basic regular
    \\expression BRE). FORMAT is one of: ln (left justified, no leading zeros),
    \\rn (right justified, no leading zeros), rz (right justified, leading zeros).
    \\A line of CC three times starts a header, twice a body and once a footer.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "znl", help, run);
}

const O = enum { body, delimiter, footer, header, increment, join, format, keep, separator, start, width, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .body, .s = 'b', .l = "body-numbering", .arg = .required },
    .{ .id = .delimiter, .s = 'd', .l = "section-delimiter", .arg = .required },
    .{ .id = .footer, .s = 'f', .l = "footer-numbering", .arg = .required },
    .{ .id = .header, .s = 'h', .l = "header-numbering", .arg = .required },
    .{ .id = .increment, .s = 'i', .l = "line-increment", .arg = .required },
    .{ .id = .join, .s = 'l', .l = "join-blank-lines", .arg = .required },
    .{ .id = .format, .s = 'n', .l = "number-format", .arg = .required },
    .{ .id = .keep, .s = 'p', .l = "no-renumber" },
    .{ .id = .separator, .s = 's', .l = "number-separator", .arg = .required },
    .{ .id = .start, .s = 'v', .l = "starting-line-number", .arg = .required },
    .{ .id = .width, .s = 'w', .l = "number-width", .arg = .required },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

const Style = union(enum) { all, nonempty, none, matching: *core.regex.Regex };
const Format = enum { left, right, zeros };

fn run(args: []const []const u8) u8 {
    var header: Style = .none;
    var body: Style = .nonempty;
    var footer: Style = .none;
    var marker: []const u8 = "\\:";
    var step: i64 = 1;
    var join: i64 = 1;
    var format: Format = .right;
    var renumber = true;
    var separator: []const u8 = "\t";
    var start: i64 = 1;
    var width: usize = 6;
    var ok = true;
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .body => body = parseStyle(o.value.?, "body", &ok),
        .footer => footer = parseStyle(o.value.?, "footer", &ok),
        .header => header = parseStyle(o.value.?, "header", &ok),
        .delimiter => {
            const v = o.value.?;
            marker = if (v.len == 1) std.mem.concat(core.arena, u8, &.{ v, ":" }) catch core.oom() else v;
        },
        .increment => step = integer(o.value.?, std.math.minInt(i64), std.math.maxInt(i64), "line number increment"),
        .join => join = integer(o.value.?, 0, std.math.maxInt(i64), "line number of blank lines"),
        .format => if (std.meta.stringToEnum(enum { ln, rn, rz }, o.value.?)) |f| {
            format = switch (f) {
                .ln => .left,
                .rn => .right,
                .rz => .zeros,
            };
        } else {
            core.warn("invalid line numbering format: {f}", .{core.q(o.value.?)});
            ok = false;
        },
        .keep => renumber = false,
        .separator => separator = o.value.?,
        .start => start = integer(o.value.?, std.math.minInt(i64), std.math.maxInt(i64), "starting line number"),
        .width => width = @intCast(integer(o.value.?, 1, std.math.maxInt(i32), "line number field width")),
        .help => core.help(),
        .version => core.version(),
    };
    if (!ok) core.usage(1);

    const out = core.out;
    var status: u8 = 0;
    var style = body;
    var number: ?i64 = start;
    var blanks: i64 = 1;
    for (text.files(p.operands.items)) |name| {
        const fd = text.open(name) orelse {
            status = 1;
            continue;
        };
        defer text.close(fd);
        var lines: core.input.Lines = .init(fd, '\n');
        while (true) {
            const l = lines.next() catch |e| {
                core.fail(e, "{f}", .{core.qf(name)});
                status = 1;
                break;
            } orelse break;
            if (out.failed()) return status;
            const s = l.text;
            const section = repeats(s, marker);
            if (section > 0) {
                style = switch (section) {
                    1 => footer,
                    2 => body,
                    else => header,
                };
                if (renumber) number = start;
                out.byte('\n');
                continue;
            }
            const counted = switch (style) {
                .all => blk: {
                    // Only the last of a group of empty lines is numbered.
                    const it = join <= 1 or s.len > 0 or blanks == join;
                    if (join > 1) blanks = if (it) 1 else blanks + 1;
                    break :blk it;
                },
                .nonempty => s.len > 0,
                .none => false,
                .matching => |r| r.matches(s),
            };
            if (counted) {
                const n = number orelse core.die(1, "line number overflow", .{});
                writeNumber(n, width, format);
                out.write(separator);
                number = std.math.add(i64, n, step) catch null;
            } else out.splat(' ', width + separator.len);
            out.write(s);
            out.byte('\n');
        }
    }
    return status;
}

/// How often `marker` makes up the line: 1 to 3, or 0 if it is something else.
fn repeats(line: []const u8, marker: []const u8) usize {
    if (marker.len == 0 or line.len < marker.len or line[0] != marker[0]) return 0;
    const n = line.len / marker.len;
    if (n > 3 or n * marker.len != line.len) return 0;
    for (0..n) |i| if (!std.mem.eql(u8, line[i * marker.len ..][0..marker.len], marker)) return 0;
    return n;
}

fn writeNumber(n: i64, width: usize, format: Format) void {
    const out = core.out;
    var b: [24]u8 = undefined;
    const s = std.fmt.bufPrint(&b, "{d}", .{n}) catch unreachable;
    switch (format) {
        .left => out.left(s, width),
        .right => out.right(s, width),
        .zeros => {
            const digits = if (n < 0) s[1..] else s;
            if (n < 0) out.byte('-');
            out.splat('0', width -| s.len);
            out.write(digits);
        },
    }
}

fn parseStyle(v: []const u8, comptime what: []const u8, ok: *bool) Style {
    if (v.len > 0) switch (v[0]) {
        'a' => if (v.len == 1) return .all,
        't' => if (v.len == 1) return .nonempty,
        'n' => if (v.len == 1) return .none,
        'p' => {
            const r = &core.alloc(core.regex.Regex, 1)[0];
            r.* = core.regex.Regex.compile(core.arena, v[1..], .{ .utf8 = core.utf8 }) catch |e|
                core.die(1, "{s}", .{core.regex.message(e)});
            return .{ .matching = r };
        },
        else => {},
    };
    core.warn("invalid " ++ what ++ " numbering style: {f}", .{core.q(v)});
    ok.* = false;
    return .none;
}

fn integer(v: []const u8, min: i64, max: i64, comptime what: []const u8) i64 {
    const t = std.mem.trimStart(u8, v, " \t\n\r\x0b\x0c");
    const digits = if (t.len > 0 and (t[0] == '-' or t[0] == '+')) t[1..] else t;
    if (digits.len == 0 or std.mem.indexOfNone(u8, digits, "0123456789") != null)
        core.die(1, "invalid " ++ what ++ ": {f}", .{core.q(v)});
    const n = std.fmt.parseInt(i64, t, 10) catch core.dieErr(1, error.EOVERFLOW, "invalid " ++ what ++ ": {f}", .{core.q(v)});
    if (n < min or n > max) core.dieErr(1, error.ERANGE, "invalid " ++ what ++ ": {f}", .{core.q(v)});
    return n;
}
