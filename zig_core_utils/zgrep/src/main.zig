//! zgrep - print lines that match patterns, as GNU grep does.
//!
//! Files are searched a buffer at a time, not line by line: the matcher finds where
//! some match ends, and only the line around it is looked at closer.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const regex = core.regex;
const Regex = regex.Regex;

pub const std_options = core.std_options;

const help =
    \\Usage: zgrep [OPTION]... PATTERNS [FILE]...
    \\Print the lines of each FILE that match one of PATTERNS, which are separated by
    \\newlines. With no FILE, read standard input, or with -r the current directory.
    \\
    \\Patterns:
    \\  -E, --extended-regexp     PATTERNS are extended regular expressions
    \\  -F, --fixed-strings       PATTERNS are plain text
    \\  -G, --basic-regexp        PATTERNS are basic regular expressions (default)
    \\  -P, --perl-regexp         PATTERNS is one regular expression as in Perl
    \\  -e, --regexp=PATTERNS     use PATTERNS; may be given several times
    \\  -f, --file=FILE           take PATTERNS from FILE
    \\  -i, --ignore-case         ignore case; --no-ignore-case undoes this
    \\  -w, --word-regexp         match only whole words
    \\  -x, --line-regexp         match only whole lines
    \\  -z, --null-data           lines end with NUL, not newline
    \\  -v, --invert-match        select the lines that do not match
    \\
    \\What to print:
    \\  -c, --count               only the number of selected lines in each FILE
    \\  -l, --files-with-matches  only the names of FILEs with selected lines
    \\  -L, --files-without-match only the names of FILEs without selected lines
    \\  -o, --only-matching       only the parts of lines that match
    \\  -q, --quiet, --silent     nothing; stop at the first selected line
    \\  -m, --max-count=NUM       stop a FILE after NUM selected lines
    \\  -s, --no-messages         no messages about files that cannot be read
    \\  -n, --line-number         line numbers
    \\  -b, --byte-offset         offsets in bytes
    \\  -H, --with-filename       file names, the default for several FILEs
    \\  -h, --no-filename         no file names
    \\      --label=LABEL         the name for standard input
    \\  -T, --initial-tab         line up what follows these with a tab
    \\  -Z, --null                NUL after file names
    \\  -A, --after-context=NUM   NUM lines after each selected line
    \\  -B, --before-context=NUM  NUM lines before each selected line
    \\  -C, --context=NUM, -NUM   both
    \\      --group-separator=SEP what stands between groups with context (default --)
    \\      --no-group-separator  nothing there
    \\      --color[=WHEN], --colour[=WHEN]
    \\                            highlight: always, never or auto (on a terminal), in
    \\                              the colours of GREP_COLORS
    \\      --line-buffered       write each line at once
    \\
    \\Files:
    \\  -r, --recursive           search directories, but follow links only when named
    \\                              on the command line
    \\  -R, --dereference-recursive  search directories and follow all links
    \\      --include=GLOB        search only files whose names match GLOB
    \\      --exclude=GLOB        skip files whose names match GLOB
    \\      --exclude-from=FILE   skip files whose names match a GLOB in FILE
    \\      --exclude-dir=GLOB    skip directories whose names match GLOB
    \\  -d, --directories=ACTION  read, skip or recurse
    \\  -D, --devices=ACTION      read or skip
    \\      --binary-files=TYPE   binary (default: only say that a file matches),
    \\                              text (-a) or without-match (-I)
    \\  -a, --text                treat all files as text
    \\  -I                        treat binary files as if nothing matched
    \\      --help                display this help and exit
    \\  -V, --version             output version information and exit
    \\
    \\Exit status: 0 if a line was selected, 1 if none was, 2 if there was an error (but
    \\0 with -q once a line was selected).
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zgrep", help, run);
}

const O = enum {
    extended, fixed, basic, perl, regexp, file, ignore_case, no_ignore_case, word, line, zero, invert, count, with, without, only, quiet, max, silent, number,
    offset, names, no_names, label, tab, null_names, after, before, context, separator, no_separator, color, line_buffered, recursive, dereference,
    include, exclude, exclude_from, exclude_dir, directories, devices, binary_files, text, no_binary, ignored, digit, help, version,
};
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .extended, .s = 'E', .l = "extended-regexp" },
    .{ .id = .fixed, .s = 'F', .l = "fixed-strings" },
    .{ .id = .fixed, .l = "fixed-regexp" },
    .{ .id = .basic, .s = 'G', .l = "basic-regexp" },
    .{ .id = .perl, .s = 'P', .l = "perl-regexp" },
    .{ .id = .regexp, .s = 'e', .l = "regexp", .arg = .required },
    .{ .id = .file, .s = 'f', .l = "file", .arg = .required },
    .{ .id = .ignore_case, .s = 'i', .l = "ignore-case" },
    .{ .id = .ignore_case, .s = 'y' },
    .{ .id = .no_ignore_case, .l = "no-ignore-case" },
    .{ .id = .word, .s = 'w', .l = "word-regexp" },
    .{ .id = .line, .s = 'x', .l = "line-regexp" },
    .{ .id = .zero, .s = 'z', .l = "null-data" },
    .{ .id = .invert, .s = 'v', .l = "invert-match" },
    .{ .id = .count, .s = 'c', .l = "count" },
    .{ .id = .with, .s = 'l', .l = "files-with-matches" },
    .{ .id = .without, .s = 'L', .l = "files-without-match" },
    .{ .id = .only, .s = 'o', .l = "only-matching" },
    .{ .id = .quiet, .s = 'q', .l = "quiet" },
    .{ .id = .quiet, .l = "silent" },
    .{ .id = .max, .s = 'm', .l = "max-count", .arg = .required },
    .{ .id = .silent, .s = 's', .l = "no-messages" },
    .{ .id = .number, .s = 'n', .l = "line-number" },
    .{ .id = .offset, .s = 'b', .l = "byte-offset" },
    .{ .id = .names, .s = 'H', .l = "with-filename" },
    .{ .id = .no_names, .s = 'h', .l = "no-filename" },
    .{ .id = .label, .l = "label", .arg = .required },
    .{ .id = .tab, .s = 'T', .l = "initial-tab" },
    .{ .id = .null_names, .s = 'Z', .l = "null" },
    .{ .id = .after, .s = 'A', .l = "after-context", .arg = .required },
    .{ .id = .before, .s = 'B', .l = "before-context", .arg = .required },
    .{ .id = .context, .s = 'C', .l = "context", .arg = .required },
    .{ .id = .separator, .l = "group-separator", .arg = .required },
    .{ .id = .no_separator, .l = "no-group-separator" },
    .{ .id = .color, .l = "color", .arg = .optional },
    .{ .id = .color, .l = "colour", .arg = .optional },
    .{ .id = .line_buffered, .l = "line-buffered" },
    .{ .id = .recursive, .s = 'r', .l = "recursive" },
    .{ .id = .dereference, .s = 'R', .l = "dereference-recursive" },
    .{ .id = .include, .l = "include", .arg = .required },
    .{ .id = .exclude, .l = "exclude", .arg = .required },
    .{ .id = .exclude_from, .l = "exclude-from", .arg = .required },
    .{ .id = .exclude_dir, .l = "exclude-dir", .arg = .required },
    .{ .id = .directories, .s = 'd', .l = "directories", .arg = .required },
    .{ .id = .devices, .s = 'D', .l = "devices", .arg = .required },
    .{ .id = .binary_files, .l = "binary-files", .arg = .required },
    .{ .id = .text, .s = 'a', .l = "text" },
    .{ .id = .no_binary, .s = 'I' },
    .{ .id = .ignored, .s = 'U', .l = "binary" },
    .{ .id = .ignored, .s = 'u', .l = "unix-byte-offsets" },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .s = 'V', .l = "version" },
    .{ .id = .digit, .s = '0' }, .{ .id = .digit, .s = '1' }, .{ .id = .digit, .s = '2' }, .{ .id = .digit, .s = '3' }, .{ .id = .digit, .s = '4' },
    .{ .id = .digit, .s = '5' }, .{ .id = .digit, .s = '6' }, .{ .id = .digit, .s = '7' }, .{ .id = .digit, .s = '8' }, .{ .id = .digit, .s = '9' },
};

const trouble = 2;
const forever = std.math.maxInt(u64);

var eol: u8 = '\n';
var invert = false;
var out_mode: enum { lines, count, with, without, quiet } = .lines;
var only = false;
var most: u64 = forever;
var quiet_errors = false;
var numbers = false;
var offsets = false;
/// Null until it is known whether several files are searched.
var show_names: ?bool = null;
var label: []const u8 = "(standard input)";
var tab = false;
var name_end: ?u8 = null;
var after: u64 = 0;
var before: u64 = 0;
var context_given = false;
var separator: ?[]const u8 = "--";
var color = false;
var follow_all = false;
var directories: enum { read, skip, recurse } = .read;
var devices: enum { by_kind, read, skip } = .by_kind;
var binary_files: enum { message, text, without } = .message;

var failed = false;
var selected_any = false;

/// The patterns: one matcher for all that can be joined, and one for each with a
/// back-reference.
var joined: ?Regex = null;
var single: std.ArrayListUnmanaged(Regex) = .empty;
/// The pattern of -P.
var perl_pattern: ?core.perl.Perl = null;

const Glob = struct { text: []const u8, include: bool };
var globs: std.ArrayListUnmanaged(Glob) = .empty;
var dir_globs: std.ArrayListUnmanaged(Glob) = .empty;

const Colors = struct {
    ms: []const u8 = "01;31",
    mc: []const u8 = "01;31",
    sl: []const u8 = "",
    cx: []const u8 = "",
    fn_: []const u8 = "35",
    ln: []const u8 = "32",
    bn: []const u8 = "32",
    se: []const u8 = "36",
    rv: bool = false,
    ne: bool = false,
};
var colors: Colors = .{};

fn hint(_: []const []const u8) void {
    core.errOut().print("Usage: {s} [OPTION]... PATTERNS [FILE]...\n", .{core.name});
}

fn run(args: []const []const u8) u8 {
    core.write_error_status = trouble;
    var patterns: std.ArrayListUnmanaged(u8) = .empty;
    var given = false;
    var syntax: ?regex.Syntax = null;
    var perl = false;
    var icase = false;
    var wrap: regex.Wrap = .none;
    var around: ?u64 = null;
    var short: ?u64 = null;
    var after_given: ?u64 = null;
    var before_given: ?u64 = null;
    var last_digit_at: usize = std.math.maxInt(usize);
    var files_mode: ?bool = null;
    var quiet = false;
    var count = false;

    var p: P = .init(args, &options);
    p.usage_status = trouble;
    p.hint = &hint;
    while (true) {
        const rest = p.cluster;
        const o = p.next() orelse break;
        const v = o.value orelse "";
        switch (o.id) {
            .extended, .fixed, .basic, .perl => {
                const s: regex.Syntax = switch (o.id) {
                    .extended => .extended,
                    .fixed => .fixed,
                    else => .basic,
                };
                if (syntax != null and (syntax.? != s or perl != (o.id == .perl))) core.die(trouble, "conflicting matchers specified", .{});
                syntax = s;
                perl = o.id == .perl;
            },
            .regexp => {
                if (given) put(&patterns, "\n");
                put(&patterns, v);
                given = true;
            },
            .file => {
                const text = (if (std.mem.eql(u8, v, "-")) core.input.readAll(0) else core.input.readFile(v)) catch |e|
                    core.dieErr(trouble, e, "{s}", .{v});
                // An empty file holds no pattern at all, not an empty one.
                if (text.len > 0) {
                    if (given) put(&patterns, "\n");
                    put(&patterns, if (std.mem.endsWith(u8, text, "\n")) text[0 .. text.len - 1] else text);
                    given = true;
                } else if (!given) {
                    given = true;
                    no_patterns = true;
                    continue;
                }
                no_patterns = false;
            },
            .ignore_case => icase = true,
            .no_ignore_case => icase = false,
            .word => if (wrap != .line) {
                wrap = .word;
            },
            .line => wrap = .line,
            .zero => eol = 0,
            .invert => invert = true,
            .count => count = true,
            .with => files_mode = true,
            .without => files_mode = false,
            .only => only = true,
            .quiet => quiet = true,
            .max => most = limit(v) orelse core.die(trouble, "invalid max count", .{}),
            .silent => quiet_errors = true,
            .number => numbers = true,
            .offset => offsets = true,
            .names => show_names = true,
            .no_names => show_names = false,
            .label => label = v,
            .tab => tab = true,
            .null_names => name_end = 0,
            .after => after_given = context(v),
            .before => before_given = context(v),
            .context => around = context(v),
            .digit => {
                // "-12" is one number; a digit after anything else starts anew.
                const from = if (rest.len > 0) @intFromPtr(rest.ptr) else @intFromPtr(p.args[p.i - 1].ptr) + 1;
                const d = @as([*]const u8, @ptrFromInt(from))[0] - '0';
                short = if (short != null and last_digit_at +% 1 == from) short.? *| 10 +| d else d;
                last_digit_at = from;
            },
            .separator => separator = v,
            .no_separator => separator = null,
            .color => color = switch (core.opts.choice(enum { always, never, auto }, "--color", if (o.value == null) "auto" else v, &.{
                .{ "always", .always }, .{ "yes", .always }, .{ "force", .always }, .{ "never", .never },     .{ "no", .never },
                .{ "none", .never },    .{ "auto", .auto },  .{ "tty", .auto },     .{ "if-tty", .auto },
            }, trouble)) {
                .always => true,
                .never => false,
                .auto => sys.isatty(1) and !std.mem.eql(u8, core.getenv("TERM") orelse "dumb", "dumb"),
            },
            .line_buffered => core.out.line_buffered = true,
            .recursive => {
                directories = .recurse;
                follow_all = false;
            },
            .dereference => {
                directories = .recurse;
                follow_all = true;
            },
            .include => glob(&globs, v, true),
            .exclude => glob(&globs, v, false),
            .exclude_from => {
                const text = core.input.readFile(v) catch |e| core.dieErr(trouble, e, "{s}", .{v});
                var it = std.mem.splitScalar(u8, text, '\n');
                while (it.next()) |l| if (l.len > 0) glob(&globs, l, false);
            },
            .exclude_dir => glob(&dir_globs, if (v.len > 1) std.mem.trimEnd(u8, v, "/") else v, false),
            .directories => directories = core.opts.choice(@TypeOf(directories), "--directories", v, &.{ .{ "read", .read }, .{ "recurse", .recurse }, .{ "skip", .skip } }, trouble),
            .devices => devices = if (std.mem.eql(u8, v, "read")) .read else if (std.mem.eql(u8, v, "skip")) .skip else core.die(trouble, "unknown devices method", .{}),
            .binary_files => binary_files = if (std.mem.eql(u8, v, "binary")) .message else if (std.mem.eql(u8, v, "text")) .text else if (std.mem.eql(u8, v, "without-match")) .without else core.die(trouble, "unknown binary-files type", .{}),
            .text => binary_files = .text,
            .no_binary => binary_files = .without,
            .ignored => {},
            .help => core.help(),
            .version => core.version(),
        }
    }
    const base = around orelse short;
    after = after_given orelse base orelse 0;
    before = before_given orelse base orelse 0;
    context_given = after_given != null or before_given != null or base != null;
    unseen = nullDevice();
    out_mode = if (quiet) .quiet else if (files_mode) |m| (if (m) .with else .without) else if (count) .count else .lines;
    if (out_mode != .lines) {
        after = 0;
        before = 0;
    }
    if (color) readColors();

    var files = p.operands.items;
    if (!given) {
        if (files.len == 0) {
            hint(args);
            core.usage(trouble);
        }
        put(&patterns, files[0]);
        files = files[1..];
    }
    if (perl) {
        if (std.mem.indexOfScalar(u8, patterns.items, '\n') != null) core.die(trouble, "the -P option only supports a single pattern", .{});
        if (!no_patterns) perl_pattern = core.perl.Perl.compile(core.arena, patterns.items, .{ .icase = icase, .utf8 = core.utf8, .wrap = wrap }) catch |e| switch (e) {
            error.Bad => core.die(trouble, "{s}", .{core.perl.problem}),
            error.OutOfMemory => core.oom(),
        };
    } else compile(patterns.items, syntax orelse .basic, icase, wrap);
    // Nothing can be selected: do not even open the files.
    if ((most == 0 or (no_patterns and !invert)) and out_mode != .without) return 1;

    if (files.len > 1 and show_names == null) show_names = true;
    if (files.len == 0) {
        if (directories == .recurse) tree(".", true) else standardInput();
    } else for (files) |f| {
        if (std.mem.eql(u8, f, "-")) standardInput() else operand(f);
        if (core.out.failed()) break;
    }
    if (perl_pattern) |*r| if (r.gave_up) {
        core.warn("exceeded the limit on backtracking; matching lines may be missing", .{});
        failed = true;
    };
    for (single.items) |*r| if (r.gave_up) {
        core.warn("a back-reference needed too many steps; matching lines may be missing", .{});
        failed = true;
    };
    core.out.flush();
    if (core.out.failed()) return core.finish(trouble);
    if (failed and !(out_mode == .quiet and selected_any)) return trouble;
    return if (selected_any) 0 else 1;
}

/// Nobody sees the output, so in each file the first match is all that counts.
var unseen = false;

fn nullDevice() bool {
    if (!sys.isOpen(1)) return false;
    const a = sys.fstat(1) catch return false;
    if (a.kind() != sys.S.IFCHR) return false;
    const b = sys.stat("/dev/null") catch return false;
    return a.rdev_major == b.rdev_major and a.rdev_minor == b.rdev_minor;
}

fn put(b: *std.ArrayListUnmanaged(u8), s: []const u8) void {
    b.appendSlice(core.arena, s) catch core.oom();
}

/// A number, or as large as can be; null if it is not one. Negative means no limit.
fn limit(v: []const u8) ?u64 {
    const neg = v.len > 1 and v[0] == '-';
    const d = if (neg) v[1..] else v;
    if (d.len == 0) return null;
    for (d) |c| if (!std.ascii.isDigit(c)) return null;
    if (neg) return forever;
    return std.fmt.parseInt(u64, d, 10) catch forever;
}

fn context(v: []const u8) u64 {
    if (v.len > 0 and v[0] != '-') if (limit(v)) |n| return n;
    core.die(trouble, "{s}: invalid context length argument", .{v});
}

fn glob(list: *std.ArrayListUnmanaged(Glob), v: []const u8, include: bool) void {
    list.append(core.arena, .{ .text = v, .include = include }) catch core.oom();
}

fn readColors() void {
    if (core.getenv("GREP_COLOR")) |v| if (v.len > 0) {
        core.warn("warning: GREP_COLOR='{s}' is deprecated; use GREP_COLORS='mt={s}'", .{ v, v });
        colors.ms = v;
        colors.mc = v;
    };
    const s = core.getenv("GREP_COLORS") orelse return;
    var it = std.mem.splitScalar(u8, s, ':');
    while (it.next()) |x| {
        const k = std.mem.indexOfScalar(u8, x, '=');
        const key = x[0 .. k orelse x.len];
        const v = if (k) |i| x[i + 1 ..] else "";
        for (v) |c| if (!std.ascii.isDigit(c) and c != ';') return;
        const is = struct {
            fn f(a: []const u8, b: []const u8) bool {
                return std.mem.eql(u8, a, b);
            }
        }.f;
        if (is(key, "mt")) {
            colors.ms = v;
            colors.mc = v;
        } else if (is(key, "ms")) colors.ms = v else if (is(key, "mc")) colors.mc = v else if (is(key, "sl")) colors.sl = v else if (is(key, "cx")) colors.cx = v else if (is(key, "fn")) colors.fn_ = v else if (is(key, "ln")) colors.ln = v else if (is(key, "bn")) colors.bn = v else if (is(key, "se")) colors.se = v else if (is(key, "rv")) colors.rv = true else if (is(key, "ne")) colors.ne = true;
    }
}

// ── Patterns ────────────────────────────────────────────────────────────────

/// -f with an empty file, and no other pattern.
var no_patterns = false;

fn compile(text: []const u8, syntax: regex.Syntax, icase: bool, wrap: regex.Wrap) void {
    if (no_patterns) return;
    var list: std.ArrayListUnmanaged([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| list.append(core.arena, l) catch core.oom();
    const o: regex.Options = .{
        .syntax = syntax,
        .icase = icase,
        .newline = true,
        .eol = eol,
        .confined = true,
        .utf8 = core.utf8,
        .wrap = wrap,
    };
    // Each is tried alone first, for the message, and to find the back-references.
    var many: std.ArrayListUnmanaged([]const u8) = .empty;
    if (syntax == .fixed) many = list else for (list.items) |l| {
        if (list.items.len > 1 and std.mem.indexOfAny(u8, l, "\\[(*+?{") == null) {
            many.append(core.arena, l) catch core.oom();
            continue;
        }
        checkClass(l);
        const r = Regex.compile(core.arena, l, o) catch |e| core.die(trouble, "{s}", .{regex.message(e)});
        if (r.has_backref or list.items.len == 1) single.append(core.arena, r) catch core.oom() else many.append(core.arena, l) catch core.oom();
    }
    if (many.items.len > 0) joined = Regex.compileAny(core.arena, many.items, o) catch |e| core.die(trouble, "{s}", .{regex.message(e)});
    if (joined == null and single.items.len == 1 and !single.items[0].has_backref) joined = single.pop();
}

/// "[:space:]" is a common slip for "[[:space:]]".
fn checkClass(s: []const u8) void {
    if (s.len < 5 or s[0] != '[' or s[1] != ':' or !std.mem.endsWith(u8, s, ":]")) return;
    if (std.mem.indexOfScalar(u8, s[1 .. s.len - 1], ']') == null)
        core.die(trouble, "character class syntax is [[:space:]], not [:space:]", .{});
}

/// The first line of `text` from `from` on that matches, where `from` is the start
/// of a line. `text` holds whole lines, without the end of the last one.
fn nextMatch(text: []const u8, from: usize) ?Line {
    if (perl_pattern) |*r| {
        var at = from;
        while (at <= text.len) {
            const l = lineAt(text, at);
            if (r.search(text[l.start..l.end], 0) != null) return l;
            at = l.end + 1;
        }
        return null;
    }
    var best: ?Line = null;
    if (joined) |*r| {
        var at = from;
        while (at <= text.len) {
            if (r.must) |m| if (r.literal == null) {
                // Only lines with this text need a closer look.
                const k = regex.find(text, at, m) orelse break;
                const l = lineAt(text, k);
                if (r.firstEnd(text[l.start..l.end], 0) != null) {
                    best = l;
                    break;
                }
                at = l.end + 1;
                continue;
            };
            if (r.firstEnd(text[at..], 0)) |e| best = lineAt(text, at + e);
            break;
        }
    }
    for (single.items) |*r| {
        var at = from;
        while (at <= text.len and (best == null or at < best.?.start)) {
            if (r.must) |m| at = lineAt(text, regex.find(text, at, m) orelse break).start;
            const l = lineAt(text, at);
            if (r.matches(text[l.start..l.end])) {
                if (best == null or l.start < best.?.start) best = l;
                break;
            }
            at = l.end + 1;
        }
    }
    return best;
}

const Line = struct { start: usize, end: usize };

/// The line that holds position `at`, or ends there.
fn lineAt(text: []const u8, at: usize) Line {
    return .{
        .start = if (std.mem.lastIndexOfScalar(u8, text[0..at], eol)) |k| k + 1 else 0,
        .end = std.mem.indexOfScalarPos(u8, text, at, eol) orelse text.len,
    };
}

/// The leftmost longest match in a line, from `from` on.
fn matchIn(line: []const u8, from: usize) ?regex.Span {
    if (perl_pattern) |*r| return r.search(line, from);
    var best: ?regex.Span = null;
    var caps: [1]?regex.Span = undefined;
    if (joined) |*r| if (r.search(line, from, &caps)) {
        best = caps[0].?;
    };
    for (single.items) |*r| if (r.search(line, from, &caps)) {
        const m = caps[0].?;
        if (best == null or m.start < best.?.start or (m.start == best.?.start and m.end > best.?.end)) best = m;
    };
    return best;
}

// ── Files ───────────────────────────────────────────────────────────────────

fn complain(name: []const u8, e: anyerror) void {
    failed = true;
    if (!quiet_errors) core.fail(e, "{s}", .{name});
}

/// Whether --include and --exclude leave out a file. The last one that matches
/// decides; if none does, the first says what the others are.
fn leftOut(list: []const Glob, path: []const u8, on_command_line: bool) bool {
    if (list.len == 0) return false;
    const base = if (std.mem.lastIndexOfScalar(u8, path, '/')) |k| path[k + 1 ..] else path;
    var i = list.len;
    while (i > 0) {
        i -= 1;
        const g = list[i];
        var hit = core.glob.match(g.text, base, .{ .utf8 = core.utf8 });
        // For operands a pattern may name more than the last component.
        if (!hit and on_command_line) {
            hit = core.glob.match(g.text, path, .{ .utf8 = core.utf8 });
            for (path, 0..) |c, k| if (c == '/' and !hit) {
                hit = core.glob.match(g.text, path[k + 1 ..], .{ .utf8 = core.utf8 });
            };
        }
        if (hit) return !g.include;
    }
    return list[0].include;
}

fn operand(name: []const u8) void {
    const st = sys.stat(name) catch |e| return complain(name, e);
    if (st.isDir()) switch (directories) {
        .skip => return,
        .recurse => return tree(name, false),
        .read => {},
    };
    if (leftOut(if (st.isDir()) dir_globs.items else globs.items, if (st.isDir()) std.mem.trimEnd(u8, name, "/") else name, true)) return;
    if (devices == .skip and !st.isReg() and !st.isDir()) return;
    const fd = sys.open(name, .{ .noctty = true }) catch |e| return complain(name, e);
    defer sys.close(fd);
    search(fd, name, show_names orelse false);
}

fn standardInput() void {
    search(0, label, show_names orelse false);
}

fn tree(name: []const u8, unnamed: bool) void {
    const names = show_names orelse true;
    var w: core.fs.Walk = .{ .operands = &.{name}, .recurse = true, .follow = if (follow_all) .always else .operands };
    while (w.next()) |e| {
        if (core.out.failed() or (out_mode == .quiet and selected_any)) return;
        const path = if (unnamed and e.path.len > 2) e.path[2..] else e.path;
        switch (e.kind) {
            .no_stat, .unreadable => complain(path, e.err),
            .post => {},
            .cycle => core.warn("{s}: warning: recursive directory loop", .{path}),
            .pre => if (leftOut(dir_globs.items, std.mem.trimEnd(u8, path, "/"), e.level == 0) and !(unnamed and e.level == 0)) w.skip(),
            .node => {
                // A link that is not followed is not searched either.
                if (e.st.isLink() and !e.followed) continue;
                if (devices != .read and !e.st.isReg() and !e.st.isLink()) continue;
                if (leftOut(globs.items, path, false)) continue;
                const fd = sys.openAt(e.dir, e.name, .{ .nofollow = !e.followed, .noctty = true, .nonblock = devices != .read }) catch |x| {
                    complain(path, x);
                    continue;
                };
                defer sys.close(fd);
                search(fd, path, names);
            },
        }
    }
}

// ── Searching one file ──────────────────────────────────────────────────────

/// Shared by all files. Holds whole lines, context that may still be printed, and
/// the beginning of the line that follows.
var buffer: []u8 = &.{};

const Search = struct {
    fd: sys.fd_t,
    name: []const u8,
    names: bool,
    /// Offset in the file of `buffer[0]`.
    base: u64 = 0,
    /// Lines before `counted`, an offset in `buffer`.
    lines: u64 = 0,
    counted: usize = 0,
    /// Offset in the file after the last line that has been printed.
    printed: u64 = 0,
    selected: u64 = 0,
    /// Lines of context still to be printed after the last selected one.
    pending: u64 = 0,
    /// Whether anything has been printed, so that the next group needs a separator.
    grouped: bool = false,
    binary: bool = false,
    /// A selected line had bytes that are no characters.
    garbled: bool = false,
    done: bool = false,
    /// Offset in the file after the last selected line.
    end: u64 = 0,
};

/// Whether any file has printed a group, for the separator between files.
var any_group = false;

fn grow(have: usize) void {
    const more = core.alloc(u8, buffer.len * 2);
    @memcpy(more[0..have], buffer[0..have]);
    buffer = more;
}

fn search(fd: sys.fd_t, name: []const u8, names: bool) void {
    const st = sys.fstat(fd) catch |e| return complain(name, e);
    if (st.isDir()) {
        failed = true;
        if (!quiet_errors) core.warn("{s}: Is a directory", .{name});
        if (out_mode == .without) printName(name);
        return;
    }
    const start: ?u64 = if (st.isReg()) (sys.seek(fd, 0, .cur) catch null) else null;
    // Reading what is being written would never end.
    if (st.isReg() and out_mode == .lines and most > 1) if (sys.fstat(1)) |o| if (o.same(st) and ((start orelse 0) < st.size or sys.isAppend(1))) {
        core.warn("{s}: input file is also the output", .{name});
        failed = true;
        return;
    } else {} else |_| {};
    if (buffer.len == 0) buffer = core.alloc(u8, 128 * 1024);

    largest = if (st.isReg()) st.size else std.math.maxInt(i64);
    var s: Search = .{ .fd = fd, .name = name, .names = names };
    var have: usize = 0;
    // Everything before this has been searched.
    var from: usize = 0;
    var eof = false;
    while (!eof and !s.done) {
        if (have == buffer.len) {
            // Keep the lines that may yet be printed as context.
            const keep = if (before == 0) from else @max(contextStart(buffer[0..from]), @min(from, @as(usize, @intCast(s.printed -| s.base))));
            if (keep > buffer.len / 2) {
                countLines(&s, keep);
                std.mem.copyForwards(u8, buffer[0 .. have - keep], buffer[keep..have]);
                have -= keep;
                from -= keep;
                s.base += keep;
                s.counted -= keep;
            } else grow(have);
        }
        const n = sys.read(fd, buffer[have..]) catch |e| {
            complain(name, e);
            break;
        };
        const new = buffer[have..][0..n];
        eof = n == 0;
        if (!s.binary and binary_files != .text and eol != 0 and std.mem.indexOfScalar(u8, new, 0) != null) {
            s.binary = true;
            if (binary_files == .without) {
                s.selected = 0;
                break;
            }
        }
        // Lines of a binary file end at NULs too, which keeps them short.
        if (s.binary) std.mem.replaceScalar(u8, new, 0, eol);
        have += n;
        var end = if (std.mem.lastIndexOfScalar(u8, new, eol)) |k| have - n + k + 1 else from;
        if (eof and have > from) {
            // The last line may lack its end; it is printed with one.
            if (have == buffer.len) grow(have);
            buffer[have] = eol;
            have += 1;
            end = have;
        }
        if (end > from) {
            lines(&s, from, end);
            from = end;
        }
        if (core.out.failed()) return;
    }

    if (s.selected > 0) selected_any = true;
    switch (out_mode) {
        .count => {
            if (names) nameField(name, ':');
            core.out.print("{d}\n", .{s.selected});
        },
        .with => if (s.selected > 0) printName(name),
        .without => if (s.selected == 0) printName(name),
        .quiet => if (s.selected > 0) sys.exit(0),
        .lines => if (s.garbled or (s.binary and s.selected > 0)) {
            core.warn("{s}: binary file matches", .{name});
        },
    }
    // Leave standard input after the last selected line for whoever reads next.
    if (fd == 0 and s.selected >= most) if (start) |b| {
        _ = sys.seek(0, @intCast(b + s.end), .set) catch {};
    };
}

/// Where the last `before` lines of `text` begin.
fn contextStart(text: []const u8) usize {
    var at = text.len;
    var n = before;
    while (n > 0 and at > 0) : (n -= 1) at = if (std.mem.lastIndexOfScalar(u8, text[0 .. at - 1], eol)) |k| k + 1 else 0;
    return at;
}

fn countLines(s: *Search, to: usize) void {
    if (numbers) s.lines += std.mem.count(u8, buffer[s.counted..to], &.{eol});
    s.counted = to;
}

/// Go through `buffer[from..end]`, which holds whole lines.
fn lines(s: *Search, from: usize, end: usize) void {
    const text = buffer[0 .. end - 1];
    var at = from;
    while (at < end) {
        if (s.done) return;
        if (s.selected >= most) {
            // Only context for the last selected line is left to print.
            trailing(s, at, end);
            if (s.pending == 0) s.done = true;
            return;
        }
        const hit = nextMatch(text, at);
        const stop = if (hit) |l| l.start else end;
        if (invert) {
            // All lines up to the one that matches.
            while (at < stop and !s.done and s.selected < most) {
                const e = std.mem.indexOfScalarPos(u8, text, at, eol) orelse text.len;
                select(s, at, e + 1);
                at = e + 1;
            }
            if (at < stop) continue;
            const l = hit orelse return;
            trailing(s, at, l.end + 1);
            at = l.end + 1;
        } else {
            trailing(s, at, stop);
            const l = hit orelse return;
            select(s, l.start, l.end + 1);
            at = l.end + 1;
        }
    }
    if (s.selected >= most and s.pending == 0) s.done = true;
}

fn select(s: *Search, from: usize, end: usize) void {
    s.selected += 1;
    s.end = s.base + end;
    if (unseen) {
        s.done = true;
        return;
    }
    switch (out_mode) {
        .count => return,
        .with, .without, .quiet => {
            s.done = true;
            return;
        },
        .lines => {},
    }
    if (s.binary) {
        any_group = true;
        s.done = true;
        return;
    }
    const top = if (before == 0) from else @max(contextStart(buffer[0..from]), @min(from, @as(usize, @intCast(s.printed -| s.base))));
    if (context_given and any_group and (!s.grouped or s.base + top > s.printed)) if (separator) |x| {
        colored(colors.se, x);
        core.out.byte('\n');
    };
    s.grouped = true;
    any_group = true;
    var at = top;
    while (at < from) at = printLine(s, at, '-');
    _ = printLine(s, from, ':');
    s.pending = after;
}

/// Lines that are not selected: some may be context for the one before.
fn trailing(s: *Search, from: usize, end: usize) void {
    var at = from;
    while (s.pending > 0 and at < end) : (s.pending -= 1) at = printLine(s, at, '-');
}

// ── Printing ────────────────────────────────────────────────────────────────

fn on(c: []const u8) void {
    if (!color or c.len == 0) return;
    core.out.print("\x1b[{s}m{s}", .{ c, if (colors.ne) "" else "\x1b[K" });
}
fn off(c: []const u8) void {
    if (!color or c.len == 0) return;
    core.out.write(if (colors.ne) "\x1b[m" else "\x1b[m\x1b[K");
}
fn colored(c: []const u8, s: []const u8) void {
    on(c);
    core.out.write(s);
    off(c);
}

fn nameField(name: []const u8, sep: u8) void {
    colored(colors.fn_, name);
    if (name_end) |c| core.out.byte(c) else colored(colors.se, &.{sep});
}

fn printName(name: []const u8) void {
    colored(colors.fn_, name);
    core.out.byte(name_end orelse '\n');
}

/// What stands before a line, or before a part of one at `offset`.
fn head(s: *Search, at: usize, offset: usize, sep: u8) void {
    if (s.names) nameField(s.name, sep);
    if (numbers) {
        countLines(s, at);
        numberField(colors.ln, s.lines + 1, largest +| 1, sep);
    }
    if (offsets) numberField(colors.bn, s.base + offset, largest, sep);
    if (tab and (s.names or numbers or offsets) and buffer[at] != eol) core.out.byte('\t');
}

/// The size of the file being searched, if that is known.
var largest: u64 = 0;

fn width(n: u64) usize {
    return @intCast(std.fmt.count("{d}", .{n}));
}

/// With -T, numbers are as wide as `max`.
fn numberField(c: []const u8, n: u64, max: u64, sep: u8) void {
    on(c);
    if (tab) core.out.splat(' ', width(max) -| std.fmt.count("{d}", .{n}));
    core.out.print("{d}", .{n});
    off(c);
    colored(colors.se, &.{sep});
}

/// Print the line at `at` as selected (':') or as context ('-'), and return where
/// the next one starts.
fn printLine(s: *Search, at: usize, sep: u8) usize {
    const end = std.mem.indexOfScalarPos(u8, buffer, at, eol).?;
    const line = buffer[at..end];
    const check = core.utf8 and binary_files != .text;
    if (check and !only and !std.unicode.utf8ValidateSlice(line)) {
        s.garbled = true;
        return end + 1;
    }
    s.printed = s.base + end + 1;
    // With -v it is the context that matches.
    const matching = (sep == ':') != invert;
    if (only) {
        if (!matching) return end + 1;
        var from: usize = 0;
        while (from <= line.len) {
            const m = matchIn(line, from) orelse break;
            if (m.end == m.start) {
                if (m.end >= line.len) break;
                from = m.end + regex.decode(line, m.end, core.utf8).len;
                continue;
            }
            from = m.end;
            if (check and !std.unicode.utf8ValidateSlice(line[m.start..m.end])) {
                s.garbled = true;
                break;
            }
            head(s, at, at + m.start, sep);
            colored(if (sep == ':') colors.ms else colors.mc, line[m.start..m.end]);
            core.out.byte(eol);
        }
        return end + 1;
    }
    head(s, at, at, sep);
    if (!color) {
        core.out.write(buffer[at .. end + 1]);
        return end + 1;
    }
    const base = if ((sep == ':') != (colors.rv and invert)) colors.sl else colors.cx;
    const mark = if (sep == ':') colors.ms else colors.mc;
    var done: usize = 0;
    if (matching and (base.len > 0 or mark.len > 0)) {
        var from: usize = 0;
        while (from <= line.len) {
            const m = matchIn(line, from) orelse break;
            if (m.end == m.start) {
                if (m.end >= line.len) break;
                from = m.end + regex.decode(line, m.end, core.utf8).len;
                continue;
            }
            on(base);
            core.out.write(line[done..m.start]);
            colored(mark, line[m.start..m.end]);
            done = m.end;
            from = m.end;
        }
    }
    if (done < line.len) colored(base, line[done..]);
    core.out.byte(eol);
    return end + 1;
}
