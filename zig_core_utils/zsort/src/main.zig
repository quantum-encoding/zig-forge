//! zsort - sort lines of text, as GNU sort does.
//!
//! Lines stay where they were read; what moves is a small record holding a line's
//! place and an 8-byte summary of its first key that settles most comparisons.
//! Input larger than the memory limit is sorted in pieces kept in temporary files,
//! which are unlinked as soon as they are open.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const Order = std.math.Order;

pub const std_options = core.std_options;

const help =
    \\Usage: zsort [OPTION]... [FILE]...
    \\  or:  zsort [OPTION]... --files0-from=F
    \\Write sorted concatenation of all FILE(s) to standard output.
    \\
    \\Ordering options:
    \\  -b, --ignore-leading-blanks  ignore leading blanks
    \\  -d, --dictionary-order      consider only blanks and alphanumeric characters
    \\  -f, --ignore-case           fold lower case to upper case characters
    \\  -g, --general-numeric-sort  compare according to general numerical value
    \\  -i, --ignore-nonprinting    consider only printable characters
    \\  -M, --month-sort            compare (unknown) < 'JAN' < ... < 'DEC'
    \\  -h, --human-numeric-sort    compare human readable numbers (e.g., 2K 1G)
    \\  -n, --numeric-sort          compare according to string numerical value
    \\  -R, --random-sort           shuffle, but group identical keys
    \\      --random-source=FILE    get random bytes from FILE
    \\  -r, --reverse               reverse the result of comparisons
    \\      --sort=WORD             general-numeric -g, human-numeric -h, month -M,
    \\                                numeric -n, random -R, version -V
    \\  -V, --version-sort          natural sort of (version) numbers within text
    \\
    \\Other options:
    \\      --batch-size=NMERGE     accepted; merging adapts by itself
    \\  -c, --check, --check=diagnose-first  check for sorted input; do not sort
    \\  -C, --check=quiet, --check=silent  like -c, but do not report first bad line
    \\      --compress-program=PROG  accepted; temporaries are not compressed
    \\      --files0-from=F         read input from the files specified by
    \\                                NUL-terminated names in file F
    \\  -k, --key=KEYDEF            sort via a key: F[.C][OPTS][,F[.C][OPTS]]
    \\  -m, --merge                 merge already sorted files; do not sort
    \\  -o, --output=FILE           write result to FILE instead of standard output
    \\  -s, --stable                stabilize sort by disabling last-resort comparison
    \\  -S, --buffer-size=SIZE      use SIZE for main memory buffer
    \\  -t, --field-separator=SEP   use SEP instead of non-blank to blank transition
    \\  -T, --temporary-directory=DIR  use DIR for temporaries, not $TMPDIR or /tmp
    \\      --parallel=N            change the number of sorts run concurrently to N
    \\  -u, --unique                output only the first of lines with equal keys
    \\  -z, --zero-terminated       line delimiter is NUL, not newline
    \\      --help                  display this help and exit
    \\      --version               output version information and exit
    \\
    \\Text is compared byte by byte, as in the C locale.
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zsort", help, run);
}

const O = enum {
    blanks, dict, fold, general, nonprint, month, human, numeric, random, random_source, reverse, sort, natural, batch,
    check, check_quiet, compress, debug, files0, key, merge, output, stable, buffer, tab, temp, parallel, unique, zero, help, version,
};
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .blanks, .s = 'b', .l = "ignore-leading-blanks" },
    .{ .id = .dict, .s = 'd', .l = "dictionary-order" },
    .{ .id = .fold, .s = 'f', .l = "ignore-case" },
    .{ .id = .general, .s = 'g', .l = "general-numeric-sort" },
    .{ .id = .nonprint, .s = 'i', .l = "ignore-nonprinting" },
    .{ .id = .month, .s = 'M', .l = "month-sort" },
    .{ .id = .human, .s = 'h', .l = "human-numeric-sort" },
    .{ .id = .numeric, .s = 'n', .l = "numeric-sort" },
    .{ .id = .random, .s = 'R', .l = "random-sort" },
    .{ .id = .random_source, .l = "random-source", .arg = .required },
    .{ .id = .reverse, .s = 'r', .l = "reverse" },
    .{ .id = .sort, .l = "sort", .arg = .required },
    .{ .id = .natural, .s = 'V', .l = "version-sort" },
    .{ .id = .batch, .l = "batch-size", .arg = .required },
    .{ .id = .check, .s = 'c' },
    .{ .id = .check, .l = "check", .arg = .optional },
    .{ .id = .check_quiet, .s = 'C' },
    .{ .id = .compress, .l = "compress-program", .arg = .required },
    .{ .id = .debug, .l = "debug" },
    .{ .id = .files0, .l = "files0-from", .arg = .required },
    .{ .id = .key, .s = 'k', .l = "key", .arg = .required },
    .{ .id = .merge, .s = 'm', .l = "merge" },
    .{ .id = .output, .s = 'o', .l = "output", .arg = .required },
    .{ .id = .stable, .s = 's', .l = "stable" },
    .{ .id = .buffer, .s = 'S', .l = "buffer-size", .arg = .required },
    .{ .id = .tab, .s = 't', .l = "field-separator", .arg = .required },
    .{ .id = .temp, .s = 'T', .l = "temporary-directory", .arg = .required },
    .{ .id = .parallel, .l = "parallel", .arg = .required },
    .{ .id = .unique, .s = 'u', .l = "unique" },
    .{ .id = .zero, .s = 'z', .l = "zero-terminated" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

const none = std.math.maxInt(usize);

const Key = struct {
    /// First and last field, counted from 0; `eword` is `none` for end of line.
    sword: usize = 0,
    schar: usize = 0,
    eword: usize = none,
    echar: usize = 0,
    start_blanks: bool = false,
    end_blanks: bool = false,
    skip: enum { nothing, dict, nonprint } = .nothing,
    fold: bool = false,
    kind: Kind = .text,
    /// Ordering letters given for this key, to notice contradictions.
    kinds: u8 = 0,
    reverse: bool = false,

    const Kind = enum(u3) { text, general, human, month, numeric, random, natural };

    fn plain(k: Key) bool {
        return !k.start_blanks and !k.end_blanks and k.skip == .nothing and !k.fold and k.kind == .text;
    }

    fn setKind(k: *Key, x: Kind) void {
        k.kind = x;
        k.kinds |= @as(u8, 1) << @intFromEnum(x);
    }

    /// Apply one ordering letter; false when it is not one. `end` is set after the
    /// comma of a key, where "b" concerns the end of the key only.
    fn letter(k: *Key, c: u8, start: bool, end: bool) bool {
        switch (c) {
            'b' => {
                if (start) k.start_blanks = true;
                if (end) k.end_blanks = true;
            },
            'd' => k.skip = .dict,
            'f' => k.fold = true,
            'g' => k.setKind(.general),
            'h' => k.setKind(.human),
            'i' => if (k.skip == .nothing) {
                k.skip = .nonprint;
            },
            'M' => k.setKind(.month),
            'n' => k.setKind(.numeric),
            'R' => k.setKind(.random),
            'r' => k.reverse = true,
            'V' => k.setKind(.natural),
            else => return false,
        }
        return true;
    }

    /// Exit when the letters contradict each other.
    fn check(k: Key) void {
        const has = struct {
            fn f(m: u8, x: Kind) bool {
                return m >> @intFromEnum(x) & 1 != 0;
            }
        }.f;
        const m = k.kinds;
        const other = has(m, .natural) or has(m, .random) or k.skip != .nothing;
        const n = @as(u8, @intFromBool(has(m, .general))) + @intFromBool(has(m, .human)) + @intFromBool(has(m, .month)) +
            @intFromBool(has(m, .numeric)) + @intFromBool(other);
        if (n <= 1) return;
        var b: [16]u8 = undefined;
        var i: usize = 0;
        for ([_]struct { u8, bool }{
            .{ 'd', k.skip == .dict },     .{ 'f', k.fold },          .{ 'g', has(m, .general) }, .{ 'h', has(m, .human) },
            .{ 'i', k.skip == .nonprint }, .{ 'M', has(m, .month) }, .{ 'n', has(m, .numeric) }, .{ 'R', has(m, .random) },
            .{ 'V', has(m, .natural) },
        }) |x| if (x[1]) {
            b[i] = x[0];
            i += 1;
        };
        core.die(2, "options '-{s}' are incompatible", .{b[0..i]});
    }
};

var keys: std.ArrayListUnmanaged(Key) = .empty;
var tab: ?u8 = null;
var delim: u8 = '\n';
var stable = false;
var unique = false;
/// Direction of the whole-line comparison that settles ties.
var reverse_all = false;
var salt: [16]u8 = @splat(0);
var temp_dir: ?[]const u8 = null;
var threads: usize = 1;

const Line = struct {
    /// Orders lines on its own where it differs; equal values decide nothing.
    hint: u64,
    text: []const u8,
};

fn run(args: []const []const u8) u8 {
    core.write_error_status = 2;
    var global: Key = .{};
    var check: enum { no, loud, quiet } = .no;
    var merge = false;
    var output: ?[]const u8 = null;
    var files0: ?[]const u8 = null;
    var source: ?[]const u8 = null;
    var limit: ?u64 = null;
    var want_threads: ?usize = null;
    var p: P = .init(args, &options);
    p.usage_status = 2;
    while (p.next()) |o| switch (o.id) {
        .blanks => _ = global.letter('b', true, true),
        .dict => _ = global.letter('d', true, true),
        .fold => _ = global.letter('f', true, true),
        .general => _ = global.letter('g', true, true),
        .nonprint => _ = global.letter('i', true, true),
        .month => _ = global.letter('M', true, true),
        .human => _ = global.letter('h', true, true),
        .numeric => _ = global.letter('n', true, true),
        .random => _ = global.letter('R', true, true),
        .natural => _ = global.letter('V', true, true),
        .reverse => global.reverse = true,
        .sort => _ = global.letter(core.opts.choice(u8, "--sort", o.value.?, &.{
            .{ "general-numeric", 'g' }, .{ "human-numeric", 'h' }, .{ "month", 'M' },
            .{ "numeric", 'n' },         .{ "random", 'R' },        .{ "version", 'V' },
        }, 1), true, true),
        .random_source => source = o.value,
        .batch => if (core.size.parse(o.value.?, &.{})) |n| {
            if (n < 2) core.die(2, "invalid --batch-size argument {f}\n{s}: minimum --batch-size argument is '2'", .{ core.q(o.value.?), core.name });
        } else |_| core.die(2, "invalid --batch-size argument {f}", .{core.q(o.value.?)}),
        .check => {
            check = if (o.value) |v| (if (core.opts.choice(bool, "--check", v, &.{
                .{ "quiet", true }, .{ "silent", true }, .{ "diagnose-first", false },
            }, 2)) .quiet else .loud) else .loud;
        },
        .check_quiet => check = .quiet,
        .compress, .debug => {},
        .files0 => files0 = o.value,
        .key => keys.append(core.arena, parseKey(o.value.?)) catch core.oom(),
        .merge => merge = true,
        .output => {
            if (output) |x| if (!std.mem.eql(u8, x, o.value.?)) core.die(2, "multiple output files specified", .{});
            output = o.value;
        },
        .stable => stable = true,
        .buffer => limit = bufferSize(o.value.?),
        .tab => {
            const v = o.value.?;
            if (v.len == 0) core.die(2, "empty tab", .{});
            const c = if (v.len == 1) v[0] else if (std.mem.eql(u8, v, "\\0")) 0 else core.die(2, "multi-character tab {f}", .{core.q(v)});
            if (tab) |t| if (t != c) core.die(2, "incompatible tabs", .{});
            tab = c;
        },
        .temp => temp_dir = o.value,
        .parallel => {
            const n = std.fmt.parseInt(usize, o.value.?, 10) catch core.die(2, "invalid --parallel argument {f}", .{core.q(o.value.?)});
            if (n == 0) core.die(2, "number in parallel must be nonzero", .{});
            want_threads = n;
        },
        .unique => unique = true,
        .zero => delim = 0,
        .help => core.help(),
        .version => core.version(),
    };
    var files: []const []const u8 = p.operands.items;
    if (files0) |f| files = namesFrom(f, files);
    if (files.len == 0) files = &.{"-"};

    // A key without letters of its own takes the global ones.
    for (keys.items) |*k| if (k.plain() and !k.reverse) {
        k.start_blanks = global.start_blanks;
        k.end_blanks = global.end_blanks;
        k.skip = global.skip;
        k.fold = global.fold;
        k.kind = global.kind;
        k.kinds = global.kinds;
        k.reverse = global.reverse;
    };
    if (keys.items.len == 0 and !global.plain()) keys.append(core.arena, global) catch core.oom();
    global.check();
    for (keys.items) |k| k.check();
    reverse_all = global.reverse;
    for (keys.items) |k| if (k.kind == .random) {
        randomSalt(source);
        break;
    };

    if (check != .no) {
        if (files.len > 1) core.die(2, "extra operand {f} not allowed with -{c}", .{ core.q(files[1]), @as(u8, if (check == .loud) 'c' else 'C') });
        if (output != null) core.die(2, "options '-{c}o' are incompatible", .{@as(u8, if (check == .loud) 'c' else 'C')});
        return if (inOrder(files[0], check == .loud)) 0 else 1;
    }
    // Every input must be readable, and the output writable, before any work.
    for (files) |f| if (!std.mem.eql(u8, f, "-")) sys.access(sys.cwd, f, .{ .r = true }) catch |e|
        core.dieErr(2, e, "cannot read: {f}", .{core.qf(f)});
    if (output) |f| {
        const fd = sys.open(f, .{ .mode = .w, .create = true }) catch |e| core.dieErr(2, e, "open failed: {f}", .{core.qf(f)});
        output_fd = fd;
        output_name = f;
    }
    threads = @min(want_threads orelse @min(sys.cpuCount(), 8), 64);
    if (merge) mergeFiles(files) else sortFiles(files, limit orelse defaultLimit());
    core.out.flush();
    if (core.out.err) |e| {
        core.out.err = null;
        core.dieErr(2, e, "write failed: {f}", .{core.qf(output_name)});
    }
    if (output != null) sys.closeChecked(output_fd) catch |e| core.dieErr(2, e, "close failed: {f}", .{core.qa(output_name)});
    return 0;
}

var output_fd: sys.fd_t = 1;
var output_name: []const u8 = "standard output";

/// Point output at the -o file, now that all input has been read.
fn startOutput() void {
    if (output_fd == 1) return;
    sys.truncate(output_fd, 0) catch |e| if (e != error.EINVAL)
        core.dieErr(2, e, "open failed: {f}", .{core.qf(output_name)});
    core.out.fd = output_fd;
}

fn namesFrom(f: []const u8, given: []const []const u8) []const []const u8 {
    if (given.len > 0) core.usageErr(2, "extra operand {f}\nfile operands cannot be combined with --files0-from", .{core.qa(given[0])});
    const fd = if (std.mem.eql(u8, f, "-")) 0 else sys.open(f, .{}) catch |e| core.dieErr(2, e, "open failed: {f}", .{core.qf(f)});
    const text = core.input.readAll(fd) catch |e| core.dieErr(2, e, "read failed: {f}", .{core.qf(f)});
    if (text.len == 0) core.die(2, "no input from {f}", .{core.qa(f)});
    var r: std.ArrayListUnmanaged([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, if (text[text.len - 1] == 0) text[0 .. text.len - 1] else text, 0);
    var n: usize = 0;
    while (it.next()) |x| {
        n += 1;
        if (x.len == 0) core.die(2, "{f}:{d}: invalid zero-length file name", .{ core.qf(f), n });
        r.append(core.arena, x) catch core.oom();
    }
    return r.items;
}

fn parseKey(s: []const u8) Key {
    var k: Key = .{};
    var i: usize = 0;
    const bad = struct {
        fn f(spec: []const u8, why: []const u8) noreturn {
            core.die(2, "{s}: invalid field specification {f}", .{ why, core.q(spec) });
        }
        fn count(spec: []const u8, at: *usize, why: []const u8) usize {
            const b = at.*;
            while (at.* < spec.len and std.ascii.isDigit(spec[at.*])) at.* += 1;
            if (b == at.*) core.die(2, "{s}: invalid count at start of {f}", .{ why, core.q(spec[b..]) });
            return std.fmt.parseInt(usize, spec[b..at.*], 10) catch none;
        }
    };
    k.sword = bad.count(s, &i, "invalid number at field start");
    if (k.sword == 0) bad.f(s, "field number is zero");
    k.sword -= 1;
    if (i < s.len and s[i] == '.') {
        i += 1;
        k.schar = bad.count(s, &i, "invalid number after '.'");
        if (k.schar == 0) bad.f(s, "character offset is zero");
        k.schar -= 1;
    }
    while (i < s.len and k.letter(s[i], true, false)) i += 1;
    if (i < s.len and s[i] == ',') {
        i += 1;
        k.eword = bad.count(s, &i, "invalid number after ','");
        if (k.eword == 0) bad.f(s, "field number is zero");
        k.eword -= 1;
        if (i < s.len and s[i] == '.') {
            i += 1;
            k.echar = bad.count(s, &i, "invalid number after '.'");
        }
        while (i < s.len and k.letter(s[i], false, true)) i += 1;
    }
    if (i < s.len) bad.f(s, "stray character in field spec");
    return k;
}

fn bufferSize(s: []const u8) u64 {
    if (s.len > 1 and s[s.len - 1] == '%') {
        const n = std.fmt.parseInt(u64, s[0 .. s.len - 1], 10) catch core.die(2, "invalid -S argument {f}", .{core.q(s)});
        return totalMemory() / 100 * @min(n, 100);
    }
    // A bare number counts KiB here; "b" means bytes.
    const v = core.size.parse(s, &.{ .{ "b", 1 }, .{ "", 1024 } }) catch |e|
        core.die(2, "{s}-S argument {f}{s}", .{ if (e == error.Suffix) "invalid suffix in " else if (e == error.Invalid) "invalid " else "", core.q(s), if (e == error.Overflow) " too large" else "" });
    return @max(v, 65536);
}

fn totalMemory() u64 {
    var b: [256]u8 = undefined;
    const t = core.input.readInto(sys.cwd, "/proc/meminfo", &b) catch return 4 << 30;
    var it = std.mem.tokenizeAny(u8, t, " \n");
    _ = it.next();
    const kb = std.fmt.parseInt(u64, it.next() orelse return 1 << 30, 10) catch return 1 << 30;
    return kb * 1024;
}

/// Half the machine's memory, and always at least 16 MiB.
fn defaultLimit() u64 {
    return @max(totalMemory() / 2, 16 << 20);
}

// ── Comparing ───────────────────────────────────────────────────────────────

fn isBlank(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n';
}

fn skipFields(s: []const u8, from: usize, n0: usize, last_sep: bool) usize {
    var i = from;
    var n = n0;
    if (tab) |t| {
        while (i < s.len and n > 0) {
            n -= 1;
            i = std.mem.indexOfScalarPos(u8, s, i, t) orelse s.len;
            if (i < s.len and (n > 0 or last_sep)) i += 1;
        }
    } else while (i < s.len and n > 0) : (n -= 1) {
        while (i < s.len and isBlank(s[i])) i += 1;
        while (i < s.len and !isBlank(s[i])) i += 1;
    }
    return i;
}

/// The part of the line a key covers.
fn extract(k: Key, s: []const u8) []const u8 {
    var b = if (k.sword > 0) skipFields(s, 0, k.sword, true) else 0;
    if (k.start_blanks) while (b < s.len and isBlank(s[b])) {
        b += 1;
    };
    b = @min(s.len, b +| k.schar);
    if (k.eword == none) return s[b..];
    // Without a character offset the whole last field belongs to the key.
    var e = skipFields(s, 0, k.eword + @intFromBool(k.echar == 0), k.echar != 0);
    if (k.echar != 0) {
        if (k.end_blanks) while (e < s.len and isBlank(s[e])) {
            e += 1;
        };
        e = @min(s.len, e +| k.echar);
    }
    return s[b..@max(b, e)];
}

fn ignored(k: Key, c: u8) bool {
    return switch (k.skip) {
        .nothing => false,
        .dict => !(std.ascii.isAlphanumeric(c) or isBlank(c)),
        .nonprint => c < 32 or c > 126,
    };
}

fn textOrder(k: Key, a: []const u8, b: []const u8) Order {
    if (k.skip == .nothing and !k.fold) return std.mem.order(u8, a, b);
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        while (i < a.len and ignored(k, a[i])) i += 1;
        while (j < b.len and ignored(k, b[j])) j += 1;
        if (i == a.len or j == b.len) return std.math.order(@intFromBool(i < a.len), @intFromBool(j < b.len));
        const x = if (k.fold) std.ascii.toUpper(a[i]) else a[i];
        const y = if (k.fold) std.ascii.toUpper(b[j]) else b[j];
        if (x != y) return std.math.order(x, y);
        i += 1;
        j += 1;
    }
}

/// A decimal number as text: sign, digits without leading zeros, fraction without
/// trailing ones. Any length is exact.
const Num = struct {
    neg: bool,
    int: []const u8,
    frac: []const u8,
    /// Where the number ends.
    end: usize,

    fn read(s: []const u8) Num {
        var i: usize = 0;
        while (i < s.len and isBlank(s[i])) i += 1;
        const neg = i < s.len and s[i] == '-';
        if (neg) i += 1;
        while (i < s.len and s[i] == '0') i += 1;
        const b = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        const int = s[b..i];
        var frac: []const u8 = "";
        if (i < s.len and s[i] == '.') {
            i += 1;
            const f = i;
            while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
            frac = std.mem.trimEnd(u8, s[f..i], "0");
        }
        return .{ .neg = neg and (int.len > 0 or frac.len > 0), .int = int, .frac = frac, .end = i };
    }

    fn zero(n: Num) bool {
        return n.int.len == 0 and n.frac.len == 0;
    }

    fn order(a: Num, b: Num) Order {
        if (a.neg != b.neg) return if (a.neg) .lt else .gt;
        var o = std.math.order(a.int.len, b.int.len);
        if (o == .eq) o = std.mem.order(u8, a.int, b.int);
        if (o == .eq) o = std.mem.order(u8, a.frac, b.frac);
        return if (a.neg) o.invert() else o;
    }
};

fn humanOrder(a: []const u8, b: []const u8) Order {
    const x = Num.read(a);
    const y = Num.read(b);
    const rx = unitRank(a, x);
    const ry = unitRank(b, y);
    return if (rx != ry) std.math.order(rx, ry) else x.order(y);
}

/// The suffix's power, negative for negative numbers, 0 without one.
fn unitRank(s: []const u8, n: Num) i8 {
    if (n.zero()) return 0;
    const c = if (n.end < s.len) s[n.end] else return 0;
    const r: i8 = switch (c) {
        'K', 'k' => 1,
        'M' => 2,
        'G' => 3,
        'T' => 4,
        'P' => 5,
        'E' => 6,
        'Z' => 7,
        'Y' => 8,
        'R' => 9,
        'Q' => 10,
        else => 0,
    };
    return if (n.neg) -r else r;
}

fn monthOf(s: []const u8) u8 {
    var i: usize = 0;
    while (i < s.len and isBlank(s[i])) i += 1;
    if (s.len - i < 3) return 0;
    for (core.time.month_names, 1..) |m, n| if (std.ascii.eqlIgnoreCase(m[0..3], s[i..][0..3])) return @intCast(n);
    return 0;
}

/// Leading part of the text as a floating-point number; null when there is none.
fn floatOf(s: []const u8) ?f64 {
    var i: usize = 0;
    while (i < s.len and std.ascii.isWhitespace(s[i])) i += 1;
    const b = i;
    if (i < s.len and (s[i] == '-' or s[i] == '+')) i += 1;
    const neg = i > b and s[b] == '-';
    const rest = s[i..];
    if (std.ascii.startsWithIgnoreCase(rest, "inf")) return if (neg) -std.math.inf(f64) else std.math.inf(f64);
    if (std.ascii.startsWithIgnoreCase(rest, "nan")) return std.math.nan(f64);
    const hex = rest.len > 2 and rest[0] == '0' and (rest[1] | 32) == 'x' and (std.ascii.isHex(rest[2]) or rest[2] == '.');
    if (hex) i += 2;
    var digits: usize = 0;
    while (i < s.len and (std.ascii.isDigit(s[i]) or (hex and std.ascii.isHex(s[i])))) : (i += 1) digits += 1;
    if (i < s.len and s[i] == '.') {
        i += 1;
        while (i < s.len and (std.ascii.isDigit(s[i]) or (hex and std.ascii.isHex(s[i])))) : (i += 1) digits += 1;
    }
    if (digits == 0) return null;
    if (i < s.len and (s[i] | 32) == @as(u8, if (hex) 'p' else 'e')) {
        var j = i + 1;
        if (j < s.len and (s[j] == '-' or s[j] == '+')) j += 1;
        const d = j;
        while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
        if (j > d) i = j;
    }
    return std.fmt.parseFloat(f64, s[b..i]) catch null;
}

/// Text that is no number sorts first, then NaN, then by value.
fn generalOrder(a: []const u8, b: []const u8) Order {
    const x = floatOf(a);
    const y = floatOf(b);
    if (x == null or y == null) return std.math.order(@intFromBool(x != null), @intFromBool(y != null));
    const nx = std.math.isNan(x.?);
    const ny = std.math.isNan(y.?);
    if (nx or ny) return std.math.order(@intFromBool(ny), @intFromBool(nx));
    return std.math.order(x.?, y.?);
}

fn randomSalt(source: ?[]const u8) void {
    if (source) |f| {
        const fd = sys.open(f, .{}) catch |e| core.dieErr(2, e, "open failed: {f}", .{core.qf(f)});
        const n = sys.readFull(fd, &salt) catch |e| core.dieErr(2, e, "read failed: {f}", .{core.qf(f)});
        if (n < salt.len) core.die(2, "{f}: end of file", .{core.qf(f)});
        sys.close(fd);
    } else sys.random(&salt) catch |e| core.dieErr(2, e, "getrandom", .{});
}

fn randomOrder(k: Key, a: []const u8, b: []const u8) Order {
    const H = std.crypto.auth.siphash.SipHash128(1, 3);
    var x: [16]u8 = undefined;
    var y: [16]u8 = undefined;
    for ([_]*[16]u8{ &x, &y }, [_][]const u8{ a, b }) |d, s| {
        var h = H.init(&salt);
        for (s) |c| if (!ignored(k, c)) h.update(&.{if (k.fold) std.ascii.toUpper(c) else c});
        h.final(d);
    }
    const o = std.mem.order(u8, &x, &y);
    return if (o != .eq) o else textOrder(k, a, b);
}

fn keyOrder(k: Key, a: []const u8, b: []const u8) Order {
    const o = switch (k.kind) {
        .text => textOrder(k, a, b),
        .numeric => Num.read(a).order(Num.read(b)),
        .general => generalOrder(a, b),
        .human => humanOrder(a, b),
        .month => std.math.order(monthOf(a), monthOf(b)),
        .natural => core.vercmp.order(a, b),
        .random => randomOrder(k, a, b),
    };
    return if (k.reverse) o.invert() else o;
}

/// Order by the keys alone.
fn byKeys(a: []const u8, b: []const u8) Order {
    if (keys.items.len == 0) {
        const o = std.mem.order(u8, a, b);
        return if (reverse_all) o.invert() else o;
    }
    for (keys.items) |k| {
        const o = keyOrder(k, extract(k, a), extract(k, b));
        if (o != .eq) return o;
    }
    return .eq;
}

fn lineOrder(a: Line, b: Line) Order {
    if (a.hint != b.hint) return std.math.order(a.hint, b.hint);
    const o = byKeys(a.text, b.text);
    if (o != .eq or stable or unique or keys.items.len == 0) return o;
    const w = std.mem.order(u8, a.text, b.text);
    return if (reverse_all) w.invert() else w;
}

/// The first eight bytes, or the leading digits, of the first key, such that a
/// smaller hint always means an earlier line.
fn hintOf(s: []const u8) u64 {
    var h: u64 = 0;
    var rev = reverse_all;
    if (keys.items.len == 0) {
        h = prefix(s);
    } else {
        const k = keys.items[0];
        rev = k.reverse;
        switch (k.kind) {
            .text => {
                if (k.skip != .nothing) return 0;
                const t = extract(k, s);
                if (k.fold) {
                    var b: [8]u8 = undefined;
                    const n = @min(8, t.len);
                    h = prefix(std.ascii.upperString(&b, t[0..n]));
                } else h = prefix(t);
            },
            .numeric => {
                const n = Num.read(extract(k, s));
                // Whole part, cut off at a value that longer numbers share.
                var v: u64 = 0;
                if (n.int.len > 18) v = 1 << 62 else for (n.int) |c| {
                    v = v * 10 + (c - '0');
                }
                h = if (n.neg) (1 << 63) - v else (1 << 63) + v;
            },
            else => return 0,
        }
    }
    return if (rev) ~h else h;
}

fn prefix(s: []const u8) u64 {
    if (s.len >= 8) return std.mem.readInt(u64, s[0..8], .big);
    var b: [8]u8 = @splat(0);
    @memcpy(b[0..s.len], s);
    return std.mem.readInt(u64, &b, .big);
}

fn less(_: void, a: Line, b: Line) bool {
    return lineOrder(a, b) == .lt;
}

// ── Sorting ─────────────────────────────────────────────────────────────────

/// Stable merge sort of `a`, using `tmp` of the same length.
fn mergeSort(a: []Line, tmp: []Line) void {
    if (a.len <= 12) {
        for (1..a.len) |i| {
            const x = a[i];
            var j = i;
            while (j > 0 and less({}, x, a[j - 1])) : (j -= 1) a[j] = a[j - 1];
            a[j] = x;
        }
        return;
    }
    const m = a.len / 2;
    mergeSort(a[0..m], tmp[0..m]);
    mergeSort(a[m..], tmp[m..]);
    joinHalves(a, m, tmp);
}

fn joinHalves(a: []Line, m: usize, tmp: []Line) void {
    if (!less({}, a[m], a[m - 1])) return;
    @memcpy(tmp[0..m], a[0..m]);
    var i: usize = 0;
    var j = m;
    var k: usize = 0;
    while (i < m and j < a.len) : (k += 1) {
        if (less({}, a[j], tmp[i])) {
            a[k] = a[j];
            j += 1;
        } else {
            a[k] = tmp[i];
            i += 1;
        }
    }
    @memcpy(a[k..][0 .. m - i], tmp[i..m]);
}

/// Sort with helper threads: each half of the work may go to another thread. When
/// a thread cannot be started the work is done here.
fn sortWith(n: usize, a: []Line, tmp: []Line) void {
    if (n < 2 or a.len < 50000) return mergeSort(a, tmp);
    const m = a.len / 2;
    if (std.Thread.spawn(.{ .stack_size = 1 << 20 }, sortWith, .{ n / 2, a[0..m], tmp[0..m] })) |t| {
        sortWith(n - n / 2, a[m..], tmp[m..]);
        t.join();
    } else |_| {
        mergeSort(a[0..m], tmp[0..m]);
        mergeSort(a[m..], tmp[m..]);
    }
    joinHalves(a, m, tmp);
}

const pages = std.heap.page_allocator;

/// Lines read so far, in blocks of memory that are given back after a spill.
const Batch = struct {
    blocks: std.ArrayListUnmanaged([]u8) = .empty,
    lines: std.ArrayListUnmanaged(Line) = .empty,
    bytes: u64 = 0,

    fn sort(b: *Batch) void {
        const tmp = pages.alloc(Line, b.lines.items.len) catch core.oom();
        defer pages.free(tmp);
        sortWith(threads, b.lines.items, tmp);
    }

    fn clear(b: *Batch) void {
        for (b.blocks.items) |x| pages.free(x);
        b.blocks.clearRetainingCapacity();
        b.lines.clearRetainingCapacity();
        b.bytes = 0;
    }

    fn add(b: *Batch, s: []const u8) void {
        b.lines.append(pages, .{ .text = s, .hint = hintOf(s) }) catch core.oom();
    }
};

fn openInput(f: []const u8) sys.fd_t {
    if (std.mem.eql(u8, f, "-")) return 0;
    return sys.open(f, .{}) catch |e| core.dieErr(2, e, "open failed: {f}", .{core.qf(f)});
}

fn sortFiles(files: []const []const u8, limit: u64) void {
    var b: Batch = .{};
    var runs: std.ArrayListUnmanaged(Run) = .empty;
    for (files) |f| {
        const fd = openInput(f);
        defer if (fd != 0) sys.close(fd);
        const size: u64 = if (sys.fstat(fd)) |st| (if (st.isReg()) st.size else 0) else |_| 0;
        const unit: usize = @intCast(std.math.clamp(size + 1, 1 << 16, @max(1 << 16, @min(limit, 64 << 20))));
        // The unfinished line at the end of one block is copied to the next.
        var rest: []const u8 = "";
        while (true) {
            const block = pages.alloc(u8, @max(unit, rest.len * 2)) catch core.oom();
            @memcpy(block[0..rest.len], rest);
            var n = rest.len;
            n += sys.readFull(fd, block[n..]) catch |e| core.dieErr(2, e, "read failed: {f}", .{core.qf(f)});
            const more = n == block.len;
            b.blocks.append(core.arena, block) catch core.oom();
            b.bytes += block.len;
            var at: usize = 0;
            while (std.mem.indexOfScalarPos(u8, block[0..n], at, delim)) |e| {
                b.add(block[at..e]);
                at = e + 1;
            }
            rest = block[at..n];
            if (!more) {
                if (rest.len > 0) b.add(rest);
                break;
            }
            if (b.bytes + b.lines.items.len * 2 * @sizeOf(Line) >= limit and b.lines.items.len > 0) {
                const kept = pages.dupe(u8, rest) catch core.oom();
                b.sort();
                runs.append(core.arena, spill(&b)) catch core.oom();
                b.clear();
                if (runs.items.len == 64) {
                    // Few files stay open however large the input is.
                    const one = joinRuns(runs.items);
                    runs.clearRetainingCapacity();
                    runs.append(core.arena, one) catch core.oom();
                }
                rest = kept;
            }
        }
    }
    b.sort();
    if (runs.items.len == 0) {
        startOutput();
        var last: ?[]const u8 = null;
        for (b.lines.items) |l| {
            if (unique) {
                if (last) |x| if (byKeys(x, l.text) == .eq) continue;
                last = l.text;
            }
            core.out.write(l.text);
            core.out.byte(delim);
            if (core.out.failed()) return;
        }
        return;
    }
    runs.append(core.arena, spill(&b)) catch core.oom();
    b.clear();
    startOutput();
    for (runs.items) |*r| r.rewind();
    mergeRuns(runs.items, core.out);
}

// ── Temporary files and merging ─────────────────────────────────────────────

/// One sorted input being merged.
const Run = struct {
    src: core.input.Lines,
    name: []const u8,
    cur: ?Line = null,

    fn rewind(r: *Run) void {
        _ = sys.seek(r.src.fd, 0, .set) catch |e| core.dieErr(2, e, "read failed: {f}", .{core.qf(r.name)});
        r.src.start = 0;
        r.src.end = 0;
        r.src.eof = false;
    }

    fn advance(r: *Run) void {
        const l = r.src.next() catch |e| core.dieErr(2, e, "read failed: {f}", .{core.qf(r.name)});
        r.cur = if (l) |x| .{ .text = x.text, .hint = hintOf(x.text) } else null;
    }
};

fn tempFile() Run {
    const dir = temp_dir orelse core.getenv("TMPDIR") orelse "/tmp";
    var tries: usize = 0;
    while (true) : (tries += 1) {
        var r: [8]u8 = undefined;
        sys.random(&r) catch |e| core.dieErr(2, e, "getrandom", .{});
        const p = std.fmt.allocPrint(core.arena, "{s}/sort{x:0>16}", .{ dir, std.mem.readInt(u64, &r, .little) }) catch core.oom();
        const fd = sys.open(p, .{ .mode = .rw, .create = true, .excl = true, .perm = 0o600 }) catch |e| {
            if (e == error.EEXIST and tries < 100) continue;
            core.dieErr(2, e, "cannot create temporary file in {f}", .{core.qa(dir)});
        };
        sys.unlinkAt(sys.cwd, p) catch {};
        return .{ .src = .init(fd, delim), .name = p };
    }
}

fn finishTemp(o: *core.Out, r: Run) void {
    o.flush();
    if (o.err) |e| core.dieErr(2, e, "write failed: {f}", .{core.qf(r.name)});
}

fn spill(b: *Batch) Run {
    const r = tempFile();
    var buf: [65536]u8 = undefined;
    var o: core.Out = .init(r.src.fd, &buf);
    for (b.lines.items) |l| {
        o.write(l.text);
        o.byte(delim);
    }
    finishTemp(&o, r);
    return r;
}

fn joinRuns(runs: []Run) Run {
    const r = tempFile();
    var buf: [65536]u8 = undefined;
    var o: core.Out = .init(r.src.fd, &buf);
    for (runs) |*x| x.rewind();
    mergeRuns(runs, &o);
    finishTemp(&o, r);
    for (runs) |x| sys.close(x.src.fd);
    return r;
}

/// Merge sorted runs. Among equal lines the earlier run comes first.
fn mergeRuns(runs: []Run, o: *core.Out) void {
    const heap = core.alloc(*Run, runs.len);
    var n: usize = 0;
    for (runs) |*r| {
        r.advance();
        if (r.cur == null) continue;
        heap[n] = r;
        n += 1;
    }
    const H = struct {
        fn before(a: *Run, b: *Run) bool {
            const c = lineOrder(a.cur.?, b.cur.?);
            return if (c != .eq) c == .lt else @intFromPtr(a) < @intFromPtr(b);
        }
        fn down(h: []*Run, start: usize) void {
            var i = start;
            while (2 * i + 1 < h.len) {
                var c = 2 * i + 1;
                if (c + 1 < h.len and before(h[c + 1], h[c])) c += 1;
                if (!before(h[c], h[i])) return;
                std.mem.swap(*Run, &h[c], &h[i]);
                i = c;
            }
        }
    };
    var i = n / 2;
    while (i > 0) {
        i -= 1;
        H.down(heap[0..n], i);
    }
    var last: std.ArrayListUnmanaged(u8) = .empty;
    var any = false;
    while (n > 0) {
        const r = heap[0];
        const t = r.cur.?.text;
        if (!unique or !any or byKeys(last.items, t) != .eq) {
            o.write(t);
            o.byte(delim);
            if (o.failed()) return;
            if (unique) {
                any = true;
                last.clearRetainingCapacity();
                last.appendSlice(core.arena, t) catch core.oom();
            }
        }
        r.advance();
        if (r.cur == null) {
            n -= 1;
            heap[0] = heap[n];
        }
        H.down(heap[0..n], 0);
    }
}

fn copyToTemp(fd: sys.fd_t, name: []const u8) sys.fd_t {
    const t = tempFile();
    var b: [65536]u8 = undefined;
    while (true) {
        const n = sys.read(fd, &b) catch |e| core.dieErr(2, e, "read failed: {f}", .{core.qf(name)});
        if (n == 0) break;
        sys.writeAll(t.src.fd, b[0..n]) catch |e| core.dieErr(2, e, "write failed: {f}", .{core.qf(t.name)});
    }
    _ = sys.seek(t.src.fd, 0, .set) catch |e| core.dieErr(2, e, "read failed: {f}", .{core.qf(name)});
    return t.src.fd;
}

fn mergeFiles(files: []const []const u8) void {
    const runs = core.alloc(Run, files.len);
    const target: ?sys.Stat = if (output_fd != 1) sys.fstat(output_fd) catch null else null;
    for (files, runs) |f, *r| {
        var fd = openInput(f);
        const own = if (target) |t| (if (sys.fstat(fd)) |x| x.same(t) else |_| false) else false;
        // The output will replace this input, so work from a copy.
        if (own) fd = copyToTemp(fd, f);
        r.* = .{ .src = .init(fd, delim), .name = f };
    }
    startOutput();
    mergeRuns(runs, core.out);
}

/// Whether the input is sorted; reports the first line out of place.
fn inOrder(f: []const u8, loud: bool) bool {
    const fd = if (std.mem.eql(u8, f, "-")) 0 else sys.open(f, .{}) catch |e| core.dieErr(2, e, "cannot read: {f}", .{core.qf(f)});
    var in: core.input.Lines = .init(fd, delim);
    var last: std.ArrayListUnmanaged(u8) = .empty;
    var n: usize = 0;
    while (in.next() catch |e| core.dieErr(2, e, "read failed: {f}", .{core.qf(f)})) |l| {
        n += 1;
        if (n > 1) {
            const o = lineOrder(.{ .text = last.items, .hint = 0 }, .{ .text = l.text, .hint = 0 });
            if (o == .gt or (unique and o == .eq)) {
                if (loud) {
                    const e = core.errOut();
                    e.print("{s}: {f}:{d}: disorder: ", .{ core.name, core.qf(f), n });
                    e.write(l.text);
                    e.byte('\n');
                }
                return false;
            }
        }
        last.clearRetainingCapacity();
        last.appendSlice(core.arena, l.text) catch core.oom();
    }
    return true;
}
