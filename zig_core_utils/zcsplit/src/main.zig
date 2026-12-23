//! zcsplit - split a file at line numbers and patterns, as GNU csplit does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const text = core.text;
const proc = core.proc;

pub const std_options = core.std_options;

const help =
    \\Usage: zcsplit [OPTION]... FILE PATTERN...
    \\Output pieces of FILE separated by PATTERN(s) to files 'xx00', 'xx01', ...,
    \\and output byte counts of each piece to standard output.
    \\
    \\Read standard input if FILE is -
    \\
    \\  -b, --suffix-format=FORMAT  use sprintf FORMAT instead of %02d
    \\  -f, --prefix=PREFIX        use PREFIX instead of 'xx'
    \\  -k, --keep-files           do not remove output files on errors
    \\      --suppress-matched     suppress the lines matching PATTERN
    \\  -n, --digits=DIGITS        use specified number of digits instead of 2
    \\  -s, -q, --quiet, --silent  do not print counts of output file sizes
    \\  -z, --elide-empty-files    suppress empty output files
    \\      --help                 display this help and exit
    \\      --version              output version information and exit
    \\
    \\Each PATTERN may be:
    \\  INTEGER            copy up to but not including specified line number
    \\  /REGEXP/[OFFSET]   copy up to but not including a matching line
    \\  %REGEXP%[OFFSET]   skip to, but not including a matching line
    \\  {INTEGER}          repeat the previous pattern specified number of times
    \\  {*}                repeat the previous pattern as many times as possible
    \\
    \\A line OFFSET is an integer optionally preceded by '+' or '-'
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zcsplit", help, run);
}

const O = enum { format, prefix, keep, suppress, digits, quiet, elide, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .format, .s = 'b', .l = "suffix-format", .arg = .required },
    .{ .id = .prefix, .s = 'f', .l = "prefix", .arg = .required },
    .{ .id = .keep, .s = 'k', .l = "keep-files" },
    .{ .id = .suppress, .l = "suppress-matched" },
    .{ .id = .digits, .s = 'n', .l = "digits", .arg = .required },
    .{ .id = .quiet, .s = 's', .l = "silent" },
    .{ .id = .quiet, .s = 'q', .l = "quiet" },
    .{ .id = .elide, .s = 'z', .l = "elide-empty-files" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

const Point = struct {
    arg: []const u8,
    at: union(enum) { line: u64, regex: *core.regex.Regex },
    /// Drop the lines before the match.
    skip: bool = false,
    offset: i64 = 0,
    repeat: u64 = 0,
    for_ever: bool = false,
};

var prefix: []const u8 = "xx";
var format: ?Format = null;
var digits: u64 = 2;
var keep = false;
var suppress = false;
var quiet = false;
var elide = false;

fn run(args: []const []const u8) u8 {
    core.text.guardStandard();
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .format => format = .parse(o.value.?),
        .prefix => prefix = o.value.?,
        .keep => keep = true,
        .suppress => suppress = true,
        .digits => digits = switch (text.number(o.value.?)) {
            .value => |v| if (v <= std.math.maxInt(i32)) v else badNumber(o.value.?),
            else => badNumber(o.value.?),
        },
        .quiet => quiet = true,
        .elide => elide = true,
        .help => core.help(),
        .version => core.version(),
    };
    const operands = p.operands.items;
    if (operands.len == 0) core.usageErr(1, "missing operand", .{});
    if (operands.len == 1) core.usageErr(1, "missing operand after {f}", .{core.q(args[args.len - 1])});
    const fd = if (std.mem.eql(u8, operands[0], "-")) 0 else sys.open(operands[0], .{}) catch |e|
        core.dieErr(1, e, "cannot open {f} for reading", .{core.qa(operands[0])});
    const points = parsePoints(operands[1..]);

    for ([_]u8{ proc.sig("HUP"), proc.sig("INT"), proc.sig("QUIT"), proc.sig("TERM") }) |s| {
        if (!sys.isIgnored(s)) sys.onSignal(s, .{ .call = interrupted }) catch {};
    }
    in = .{ .fd = fd };
    for (points) |x| {
        var n: u64 = 0;
        while (x.for_ever or n <= x.repeat) : (n += 1) {
            const more = switch (x.at) {
                .line => |l| toLine(x, l, n),
                .regex => |r| toMatch(x, r, n),
            };
            if (!more) return 0;
        }
    }
    create();
    rest();
    finish();
    return 0;
}

fn badNumber(v: []const u8) noreturn {
    core.die(1, "invalid number: {f}", .{core.q(v)});
}

// ── Patterns ────────────────────────────────────────────────────────────────

fn parsePoints(args: []const []const u8) []const Point {
    var o: std.ArrayListUnmanaged(Point) = .empty;
    var last: u64 = 0;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        var x: Point = undefined;
        if (a.len > 0 and (a[0] == '/' or a[0] == '%')) {
            x = parseRegex(a);
        } else {
            const n = switch (text.number(a)) {
                .value => |v| v,
                else => core.die(1, "{f}: invalid pattern", .{core.q(a)}),
            };
            if (n == 0) core.die(1, "{s}: line number must be greater than zero", .{a});
            if (n < last) core.die(1, "line number {f} is smaller than preceding line number, {d}", .{ core.q(a), last });
            if (n == last) core.warn("warning: line number {f} is the same as preceding line number", .{core.q(a)});
            last = n;
            x = .{ .arg = a, .at = .{ .line = n } };
        }
        if (i + 1 < args.len and args[i + 1].len > 0 and args[i + 1][0] == '{') {
            i += 1;
            parseRepeat(&x, args[i]);
        }
        o.append(core.arena, x) catch core.oom();
    }
    return o.items;
}

fn parseRegex(a: []const u8) Point {
    const end = std.mem.lastIndexOfScalar(u8, a, a[0]).?;
    if (end == 0) core.die(1, "{s}: closing delimiter '{c}' missing", .{ a, a[0] });
    const r = &core.alloc(core.regex.Regex, 1)[0];
    r.* = core.regex.Regex.compile(core.arena, a[1..end], .{ .utf8 = core.utf8 }) catch |e|
        core.die(1, "{f}: invalid regular expression: {s}", .{ core.q(a), core.regex.message(e) });
    var x: Point = .{ .arg = a, .at = .{ .regex = r }, .skip = a[0] == '%' };
    const t = a[end + 1 ..];
    if (t.len > 0) x.offset = std.fmt.parseInt(i64, t, 10) catch core.die(1, "{f}: integer expected after delimiter", .{core.q(a)});
    return x;
}

fn parseRepeat(x: *Point, a: []const u8) void {
    if (a[a.len - 1] != '}') core.die(1, "{f}: '}}' is required in repeat count", .{core.q(a)});
    const v = a[1 .. a.len - 1];
    if (std.mem.eql(u8, v, "*")) {
        x.for_ever = true;
        return;
    }
    x.repeat = switch (text.number(v)) {
        .value => |n| n,
        else => core.die(1, "{f}}}: integer required between '{{' and '}}'", .{core.q(a[0 .. a.len - 1])}),
    };
}

/// One printf conversion for an unsigned number, with text around it.
const Format = struct {
    before: []const u8 = "",
    after: []const u8 = "",
    left: bool = false,
    zeros: bool = false,
    alt: bool = false,
    width: usize = 0,
    precision: ?usize = null,
    letter: u8 = 'd',

    fn parse(s: []const u8) Format {
        var f: Format = .{};
        var found = false;
        var t: std.ArrayListUnmanaged(u8) = .empty;
        var i: usize = 0;
        while (i < s.len) : (i += 1) {
            if (s[i] != '%') {
                t.append(core.arena, s[i]) catch core.oom();
                continue;
            }
            if (i + 1 < s.len and s[i + 1] == '%') {
                i += 1;
                t.append(core.arena, '%') catch core.oom();
                continue;
            }
            if (found) core.die(1, "too many % conversion specifications in suffix", .{});
            found = true;
            i += 1;
            var grouped = false;
            while (i < s.len) : (i += 1) switch (s[i]) {
                '-' => f.left = true,
                '0' => f.zeros = true,
                '\'' => grouped = true,
                '#' => f.alt = true,
                else => break,
            };
            f.width = number(s, &i);
            if (i < s.len and s[i] == '.') {
                i += 1;
                f.precision = number(s, &i);
            }
            if (i == s.len) core.die(1, "missing conversion specifier in suffix", .{});
            f.letter = s[i];
            switch (s[i]) {
                'd', 'i', 'u' => if (f.alt) badFlag('#', s[i]),
                'o', 'x', 'X' => if (grouped) badFlag('\'', s[i]),
                else => |c| if (c >= ' ' and c < 0x7f)
                    core.die(1, "invalid conversion specifier in suffix: {c}", .{c})
                else
                    core.die(1, "invalid conversion specifier in suffix: \\{o:0>3}", .{c}),
            }
            f.before = t.items;
            t = .empty;
        }
        if (!found) core.die(1, "missing % conversion specification in suffix", .{});
        f.after = t.items;
        return f;
    }

    fn number(s: []const u8, i: *usize) usize {
        var n: usize = 0;
        while (i.* < s.len and std.ascii.isDigit(s[i.*])) : (i.* += 1) n = @min(n * 10 + (s[i.*] - '0'), 1 << 20);
        return n;
    }

    fn badFlag(flag: u8, letter: u8) noreturn {
        core.die(1, "invalid flags in conversion specification: %{c}{c}", .{ flag, letter });
    }

    fn put(f: Format, o: *std.ArrayListUnmanaged(u8), n: u64) void {
        var b: [32]u8 = undefined;
        const s = switch (f.letter) {
            'o' => std.fmt.bufPrint(&b, "{o}", .{n}),
            'x' => std.fmt.bufPrint(&b, "{x}", .{n}),
            'X' => std.fmt.bufPrint(&b, "{X}", .{n}),
            else => std.fmt.bufPrint(&b, "{d}", .{n}),
        } catch unreachable;
        const num = if (f.precision == 0 and n == 0) "" else s;
        const head: []const u8 = if (!f.alt or n == 0) "" else switch (f.letter) {
            'x' => "0x",
            'X' => "0X",
            else => "",
        };
        var zeros = (f.precision orelse 0) -| num.len;
        if (f.alt and f.letter == 'o' and zeros == 0 and (num.len == 0 or num[0] != '0')) zeros = 1;
        var pad = f.width -| (head.len + zeros + num.len);
        if (f.zeros and !f.left and f.precision == null) {
            zeros += pad;
            pad = 0;
        }
        const a = core.arena;
        o.appendSlice(a, f.before) catch core.oom();
        if (!f.left) o.appendNTimes(a, ' ', pad) catch core.oom();
        o.appendSlice(a, head) catch core.oom();
        o.appendNTimes(a, '0', zeros) catch core.oom();
        o.appendSlice(a, num) catch core.oom();
        if (f.left) o.appendNTimes(a, ' ', pad) catch core.oom();
        o.appendSlice(a, f.after) catch core.oom();
    }
};

// ── Input ───────────────────────────────────────────────────────────────────

/// The input as numbered lines. Lines that have been looked at stay until taken.
const Input = struct {
    fd: sys.fd_t,
    buf: []u8 = &.{},
    /// Bytes start..end are in `buf`; the lines in `ends` cover start..seen.
    start: usize = 0,
    seen: usize = 0,
    end: usize = 0,
    eof: bool = false,
    /// Number of the first line not taken.
    first: u64 = 1,
    /// Where each line that was looked at ends, counted from the start of the input;
    /// those before `head` have been taken.
    ends: std.ArrayListUnmanaged(u64) = .empty,
    /// How much has been taken.
    taken: u64 = 0,
    head: usize = 0,

    fn waiting(x: *const Input) usize {
        return x.ends.items.len - x.head;
    }

    /// Look at one more line.
    fn more(x: *Input) ?[]const u8 {
        var scanned = x.seen;
        while (true) {
            const nl = std.mem.indexOfScalarPos(u8, x.buf[0..x.end], scanned, '\n');
            if (nl != null or (x.eof and x.end > x.seen)) {
                const to = if (nl) |i| i + 1 else x.end;
                const line = x.buf[x.seen..to];
                x.ends.append(core.arena, x.taken + (to - x.start)) catch core.oom();
                x.seen = to;
                return line;
            }
            if (x.eof) return null;
            const seen = x.seen - x.start;
            if (x.start > 0) {
                std.mem.copyForwards(u8, x.buf[0 .. x.end - x.start], x.buf[x.start..x.end]);
                x.end -= x.start;
                x.start = 0;
                x.seen = seen;
            }
            scanned = x.end;
            if (x.end == x.buf.len) {
                const bigger = core.alloc(u8, @max(131072, x.buf.len * 2));
                @memcpy(bigger[0..x.end], x.buf[0..x.end]);
                x.buf = bigger;
            }
            const n = sys.read(x.fd, x.buf[x.end..]) catch |e| {
                core.fail(e, "read error", .{});
                fatal();
            };
            x.eof = n == 0;
            x.end += n;
        }
    }

    /// Take the first line.
    fn take(x: *Input) ?[]const u8 {
        if (x.waiting() == 0) _ = x.more() orelse return null;
        const len: usize = @intCast(x.ends.items[x.head] - x.taken);
        x.head += 1;
        if (x.head == x.ends.items.len) {
            x.ends.clearRetainingCapacity();
            x.head = 0;
        } else if (x.head >= 65536 and x.head * 2 > x.ends.items.len) {
            const left = x.waiting();
            std.mem.copyForwards(u64, x.ends.items[0..left], x.ends.items[x.head..]);
            x.ends.shrinkRetainingCapacity(left);
            x.head = 0;
        }
        const line = x.buf[x.start..][0..len];
        x.start += len;
        x.taken += len;
        x.first += 1;
        return line;
    }

    fn atEnd(x: *Input) bool {
        return x.waiting() == 0 and x.more() == null;
    }
};

var in: Input = undefined;
/// The last line a pattern was compared with, or that was passed by number.
var current: u64 = 0;

/// Copy up to a line number. False ends the program with success.
fn toLine(x: Point, line: u64, n: u64) bool {
    create();
    const to = std.math.mul(u64, line, n + 1) catch std.math.maxInt(u64);
    if (suppress and in.atEnd()) outOfRange(x, n);
    while (in.first < to) save(in.take() orelse outOfRange(x, n));
    finish();
    if (suppress) _ = in.take();
    current = @max(current, in.first - 1);
    if (!suppress and in.atEnd()) outOfRange(x, n);
    return true;
}

fn outOfRange(x: Point, n: u64) noreturn {
    if (n == 0) core.warn("{f}: line number out of range", .{core.q(x.arg)}) else core.warn("{f}: line number out of range on repetition {d}", .{ core.q(x.arg), n });
    fatal();
}

/// Copy or skip up to a match. False ends the program with success.
fn toMatch(x: Point, r: *core.regex.Regex, n: u64) bool {
    if (!x.skip) create();
    // Lines that a negative offset may still put in the next piece are held back.
    const back: u64 = if (x.offset < 0) @abs(x.offset) else 0;
    while (true) {
        current += 1;
        const line = lineAt(current);
        const l = line orelse {
            if (!x.for_ever) {
                if (n == 0) core.warn("{f}: match not found", .{core.q(x.arg)}) else core.warn("{f}: match not found on repetition {d}", .{ core.q(x.arg), n });
            }
            if (!x.skip) {
                rest();
                finish();
            }
            if (x.for_ever) return false;
            fatal();
        };
        if (r.matches(if (l.len > 0 and l[l.len - 1] == '\n') l[0 .. l.len - 1] else l)) break;
        while (in.first + back <= current) pass(x, in.take().?);
    }
    const to = @as(i128, current) + x.offset;
    if (in.first > to) {
        core.warn("{f}: line number out of range", .{core.q(x.arg)});
        fatal();
    }
    while (in.first < to) pass(x, in.take() orelse {
        core.warn("{f}: line number out of range", .{core.q(x.arg)});
        fatal();
    });
    if (!x.skip) finish();
    if (x.offset > 0) current = @intCast(to);
    if (suppress) _ = in.take();
    return true;
}

/// Look at a line by number, which is not before the first one left.
fn lineAt(n: u64) ?[]const u8 {
    if (n < in.first + in.waiting()) {
        const i = in.head + @as(usize, @intCast(n - in.first));
        const from = if (i == in.head) in.taken else in.ends.items[i - 1];
        return in.buf[in.start..][@intCast(from - in.taken)..@intCast(in.ends.items[i] - in.taken)];
    }
    while (in.more()) |l| if (in.first + in.waiting() - 1 == n) return l;
    return null;
}

fn pass(x: Point, line: []const u8) void {
    if (!x.skip) save(line);
}

fn rest() void {
    while (in.take()) |l| save(l);
}

// ── Output ──────────────────────────────────────────────────────────────────

var out: ?core.Out = null;
var out_buf: [65536]u8 = undefined;
/// Files made so far, for removing them. Read by the signal handler.
var made: std.ArrayListUnmanaged([:0]const u8) = .empty;

fn create() void {
    var name: std.ArrayListUnmanaged(u8) = .empty;
    name.appendSlice(core.arena, prefix) catch core.oom();
    const f: Format = format orelse .{ .zeros = true, .width = @intCast(digits) };
    f.put(&name, made.items.len);
    const z = core.dupeZ(name.items);
    const fd = sys.open(z, .{ .mode = .w, .create = true, .trunc = true }) catch |e| {
        core.fail(e, "{f}", .{core.qf(z)});
        fatal();
    };
    made.append(core.arena, z) catch core.oom();
    out = .init(fd, &out_buf);
}

fn save(line: []const u8) void {
    const o = &out.?;
    o.write(line);
    if (o.failed()) writeFailed(o.err.?);
}

fn writeFailed(e: sys.Error) noreturn {
    core.fail(e, "write error for {f}", .{core.qa(made.items[made.items.len - 1])});
    out = null;
    fatal();
}

/// Close the file being written and print its size.
fn finish() void {
    if (out == null) return;
    const o = &out.?;
    o.flush();
    const size = o.sent;
    const failed: ?sys.Error = o.err orelse if (sys.closeChecked(o.fd)) null else |e| e;
    if (failed) |e| {
        core.fail(e, "{f}", .{core.qf(made.items[made.items.len - 1])});
        out = null;
        fatal();
    }
    out = null;
    if (size == 0 and elide) {
        const name = made.pop().?;
        sys.unlinkAt(sys.cwd, name) catch |e| if (e != error.ENOENT) core.fail(e, "{f}", .{core.qf(name)});
    } else if (!quiet) core.out.print("{d}\n", .{size});
}

/// Leave after an error, without the files made unless they are wanted.
fn fatal() noreturn {
    finish();
    removeAll();
    core.exit(1);
}

fn removeAll() void {
    if (keep) return;
    for (made.items) |n| sys.unlinkAt(sys.cwd, n) catch {};
}

fn interrupted(sig: c_int) callconv(.c) void {
    removeAll();
    const s: u32 = @intCast(sig);
    sys.onSignal(s, .default) catch {};
    sys.kill(sys.getpid(), s) catch {};
}
