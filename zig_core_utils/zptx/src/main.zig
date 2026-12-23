//! zptx - make a permuted index: every word of a text in its context, sorted, as
//! GNU ptx does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const Regex = core.regex.Regex;

pub const std_options = core.std_options;

const help =
    \\Usage: zptx [OPTION]... [INPUT]...   (without -G)
    \\  or:  zptx -G [OPTION]... [INPUT [OUTPUT]]
    \\Output a permuted index, including context, of the words in the input files.
    \\
    \\With no FILE, or when FILE is -, read standard input.
    \\
    \\  -A, --auto-reference           output automatically generated references
    \\  -G, --traditional              behave more like System V 'ptx'
    \\  -F, --flag-truncation=STRING   use STRING for flagging line truncations.
    \\                                   The default is '/'
    \\  -M, --macro-name=STRING        macro name to use instead of 'xx'
    \\  -O, --format=roff              generate output as roff directives
    \\  -R, --right-side-refs          put references at right, not counted in -w
    \\  -S, --sentence-regexp=REGEXP   for end of lines or end of sentences
    \\  -T, --format=tex               generate output as TeX directives
    \\  -W, --word-regexp=REGEXP       use REGEXP to match each keyword
    \\  -b, --break-file=FILE          word break characters in this FILE
    \\  -f, --ignore-case              fold lower case to upper case for sorting
    \\  -g, --gap-size=NUMBER          gap size in columns between output fields
    \\  -i, --ignore-file=FILE         read ignore word list from FILE
    \\  -o, --only-file=FILE           read only word list from this FILE
    \\  -r, --references               first field of each line is a reference
    \\  -t, --typeset-mode               - not implemented -
    \\  -w, --width=NUMBER             output width in columns, reference excluded
    \\      --help                     display this help and exit
    \\      --version                  output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zptx", help, run);
}

const O = enum { auto, traditional, flag, macro, roff, right, sentence, tex, word, break_file, fold, gap, ignore, only, references, typeset, width, format, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .auto, .s = 'A', .l = "auto-reference" },
    .{ .id = .traditional, .s = 'G', .l = "traditional" },
    .{ .id = .flag, .s = 'F', .l = "flag-truncation", .arg = .required },
    .{ .id = .macro, .s = 'M', .l = "macro-name", .arg = .required },
    .{ .id = .roff, .s = 'O' },
    .{ .id = .right, .s = 'R', .l = "right-side-refs" },
    .{ .id = .sentence, .s = 'S', .l = "sentence-regexp", .arg = .required },
    .{ .id = .tex, .s = 'T' },
    .{ .id = .word, .s = 'W', .l = "word-regexp", .arg = .required },
    .{ .id = .break_file, .s = 'b', .l = "break-file", .arg = .required },
    .{ .id = .fold, .s = 'f', .l = "ignore-case" },
    .{ .id = .format, .l = "format", .arg = .required },
    .{ .id = .gap, .s = 'g', .l = "gap-size", .arg = .required },
    .{ .id = .ignore, .s = 'i', .l = "ignore-file", .arg = .required },
    .{ .id = .only, .s = 'o', .l = "only-file", .arg = .required },
    .{ .id = .references, .s = 'r', .l = "references" },
    .{ .id = .typeset, .s = 't', .l = "typeset-mode" },
    .{ .id = .width, .s = 'w', .l = "width", .arg = .required },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

const Format = enum { plain, roff, tex };

var gnu = true;
var auto_refs = false;
var input_refs = false;
var right_refs = false;
var fold = false;
var format: Format = .plain;
var macro: []const u8 = "xx";
var flag: []const u8 = "/";
var gap: isize = 3;
var line_width: isize = 72;
var word_regex: ?Regex = null;
var context_regex: ?Regex = null;
var context_source: []const u8 = "";
/// Bytes that make up words, when no expression says what a word is.
var in_word: [256]bool = undefined;

const File = struct {
    name: []const u8,
    text: []const u8,
    /// Newlines in this file and those before it, and one for each of these files.
    lines: usize = 0,
};

/// A word to list: where it is and what surrounds it, as places in the file's text.
const Occurrence = struct {
    file: u32,
    from: usize,
    to: usize,
    left: usize,
    right: usize,
    /// The number of its line, or where the reference of its line starts.
    ref: usize,
    /// The first eight bytes of the word as a number, which settles most comparisons.
    start: u64,
};

var files: []File = &.{};
var found: std.ArrayListUnmanaged(Occurrence) = .empty;
var longest_word: isize = 0;
var ref_width: isize = 0;

fn run(args: []const []const u8) u8 {
    core.text.guardStandard();
    var chosen: ?Format = null;
    var word: ?[]const u8 = null;
    var sentence: ?[]const u8 = null;
    var break_file: ?[]const u8 = null;
    var ignore_file: ?[]const u8 = null;
    var only_file: ?[]const u8 = null;
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .auto => auto_refs = true,
        .traditional => gnu = false,
        .flag => flag = unescape(o.value.?),
        .macro => macro = o.value.?,
        .roff => chosen = .roff,
        .tex => chosen = .tex,
        .format => chosen = core.opts.choice(Format, "--format", o.value.?, &.{ .{ "roff", .roff }, .{ "tex", .tex } }, 1),
        .right => right_refs = true,
        .sentence => sentence = unescape(o.value.?),
        .word => word = unescape(o.value.?),
        .break_file => break_file = o.value.?,
        .fold => fold = true,
        .gap => gap = positive(o.value.?, "invalid gap width"),
        .width => line_width = positive(o.value.?, "invalid line width"),
        .ignore => ignore_file = o.value.?,
        .only => only_file = o.value.?,
        .references => input_refs = true,
        .typeset => {},
        .help => core.help(),
        .version => core.version(),
    };
    var names = p.operands.items;
    if (!gnu and names.len > 1) {
        const fd = sys.open(names[1], .{ .mode = .w, .create = true, .trunc = true }) catch |e| core.dieErr(1, e, "{f}", .{core.qf(names[1])});
        sys.dup2(fd, 1) catch |e| core.dieErr(1, e, "{f}", .{core.qf(names[1])});
        sys.close(fd);
        if (names.len > 2) core.usageErr(1, "extra operand {f}", .{core.q(names[2])});
        names = names[0..1];
    }
    format = chosen orelse if (gnu) .plain else .roff;

    const s = sentence orelse if (gnu and !input_refs) "[.?!][]\"')}]*\\($\\|\t\\|  \\)[ \t\n]*" else "\n";
    context_source = s;
    if (s.len > 0) context_regex = compile(s);
    if (word) |w| if (w.len > 0) {
        word_regex = compile(w);
    };
    wordBytes(break_file);
    // An empty list is as good as none.
    var ignored = if (ignore_file) |f| Words.read(f) else null;
    if (ignored != null and ignored.?.list.len == 0) ignored = null;
    var only = if (only_file) |f| Words.read(f) else null;
    if (only != null and only.?.list.len == 0) only = null;

    files = core.alloc(File, @max(1, names.len));
    var lines: usize = 0;
    for (files, 0..) |*f, i| {
        const name = if (names.len > 0) names[i] else "-";
        const std_in = std.mem.eql(u8, name, "-");
        f.* = .{ .name = if (std_in) "" else name, .text = contents(name) };
        scan(f, @intCast(i), &lines, ignored, only);
        lines += 1;
        f.lines = lines;
    }
    std.sort.pdq(Occurrence, found.items, {}, struct {
        fn less(_: void, a: Occurrence, b: Occurrence) bool {
            if (a.start != b.start) return a.start < b.start;
            const o = compare(files[a.file].text[a.from..a.to], files[b.file].text[b.from..b.to]);
            return if (o != .eq) o == .lt else if (a.file != b.file) a.file < b.file else a.from < b.from;
        }
    }.less);
    settle();
    for (found.items) |x| {
        write(fields(x));
        if (core.out.failed()) break;
    }
    return 0;
}

fn positive(v: []const u8, comptime what: []const u8) isize {
    switch (core.text.number(v)) {
        .value => |n| if (n > 0 and n <= std.math.maxInt(i32)) return @intCast(n),
        else => {},
    }
    core.die(1, what ++ ": {f}", .{core.q(v)});
}

fn contents(name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "-")) return core.input.readAll(0) catch |e| core.dieErr(1, e, "-", .{});
    return core.input.readFile(name) catch |e| core.dieErr(1, e, "{f}", .{core.qf(name)});
}

/// Replace escapes as in C, with \c ending the string.
fn unescape(s: []const u8) []const u8 {
    var o: std.ArrayListUnmanaged(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        i += 1;
        if (c != '\\' or i == s.len) {
            o.append(core.arena, c) catch core.oom();
            continue;
        }
        const e = s[i];
        i += 1;
        const plain: ?u8 = switch (e) {
            'a' => 7,
            'b' => 8,
            'f' => 12,
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            'v' => 11,
            'c' => return o.items,
            'x', '0' => blk: {
                const base: u8 = if (e == 'x') 16 else 8;
                var v: u32 = 0;
                var n: usize = 0;
                while (i < s.len and n < 3) : (n += 1) {
                    v = v * base + (std.fmt.charToDigit(s[i], base) catch break);
                    i += 1;
                }
                if (n == 0 and e == 'x') {
                    o.appendSlice(core.arena, "\\x") catch core.oom();
                    continue;
                }
                break :blk @truncate(v);
            },
            else => null,
        };
        if (plain) |b| o.append(core.arena, b) catch core.oom() else o.appendSlice(core.arena, &.{ '\\', e }) catch core.oom();
    }
    return o.items;
}

fn compile(s: []const u8) Regex {
    return Regex.compile(core.arena, s, .{ .syntax = .emacs, .icase = fold, .newline = true, .utf8 = core.utf8 }) catch |e|
        core.die(1, "{s} (for regexp {f})", .{ core.regex.message(e), core.q(s) });
}

fn wordBytes(break_file: ?[]const u8) void {
    if (break_file) |f| {
        in_word = @splat(true);
        for (contents(f)) |c| in_word[c] = false;
        if (gnu) return;
    } else if (gnu) {
        for (&in_word, 0..) |*w, c| w.* = std.ascii.isAlphabetic(@intCast(c));
        return;
    } else in_word = @splat(true);
    for (" \t\n") |c| in_word[c] = false;
}

fn compare(a: []const u8, b: []const u8) std.math.Order {
    if (!fold) return std.mem.order(u8, a, b);
    const n = @min(a.len, b.len);
    for (a[0..n], b[0..n]) |x, y| {
        const o = std.math.order(std.ascii.toUpper(x), std.ascii.toUpper(y));
        if (o != .eq) return o;
    }
    return std.math.order(a.len, b.len);
}

fn firstBytes(w: []const u8) u64 {
    var v: u64 = 0;
    for (0..8) |i| v = v << 8 | if (i >= w.len) 0 else if (fold) std.ascii.toUpper(w[i]) else w[i];
    return v;
}

/// A sorted list of words, one from each line of a file.
const Words = struct {
    list: [][]const u8,

    fn read(name: []const u8) Words {
        var l: std.ArrayListUnmanaged([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, contents(name), '\n');
        while (it.next()) |w| if (w.len > 0) l.append(core.arena, w) catch core.oom();
        std.mem.sort([]const u8, l.items, {}, struct {
            fn less(_: void, a: []const u8, b: []const u8) bool {
                return compare(a, b) == .lt;
            }
        }.less);
        return .{ .list = l.items };
    }

    fn has(w: Words, s: []const u8) bool {
        var lo: usize = 0;
        var hi = w.list.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            switch (compare(s, w.list[mid])) {
                .eq => return true,
                .lt => hi = mid,
                .gt => lo = mid + 1,
            }
        }
        return false;
    }
};

// ── Moving through text ─────────────────────────────────────────────────────

fn isSpace(c: u8) bool {
    return c == ' ' or c -% 9 < 5;
}

fn skipWhite(s: []const u8, at: usize, end: usize) usize {
    var i = at;
    while (i < end and isSpace(s[i])) i += 1;
    return i;
}

fn skipText(s: []const u8, at: usize, end: usize) usize {
    var i = at;
    while (i < end and !isSpace(s[i])) i += 1;
    return i;
}

fn backOverWhite(s: []const u8, at: usize, start: usize) usize {
    var i = at;
    while (i > start and isSpace(s[i - 1])) i -= 1;
    return i;
}

/// Pass over a word, or over a single byte that is not in one.
fn skipOne(s: []const u8, at: usize, end: usize) usize {
    if (word_regex) |*r| {
        var caps: [1]?core.regex.Span = undefined;
        const here = s[at..end];
        if (r.search(here, 0, &caps) and caps[0].?.start == 0 and caps[0].?.end > 0) return at + caps[0].?.end;
        return at + 1;
    }
    var i = at;
    while (i < end and in_word[s[i]]) i += 1;
    return @max(i, at + 1);
}

/// List the words of a file.
fn scan(f: *File, number: u32, lines: *usize, ignored: ?Words, only: ?Words) void {
    const s = f.text;
    var caps: [1]?core.regex.Span = undefined;
    // The line being read: its start, how far newlines have been counted, and how
    // long its reference is.
    var line: usize = 0;
    var counted: usize = 0;
    var ref_len: usize = 0;
    if (input_refs) {
        counted = skipText(s, 0, s.len);
        ref_len = counted;
        counted = skipWhite(s, counted, s.len);
    }
    var at: usize = 0;
    while (at < s.len) {
        var start = at;
        var next = s.len;
        if (context_regex) |*r| if (r.search(s[at..], 0, &caps)) {
            const m = caps[0].?;
            if (m.end == 0) core.die(1, "error: regular expression has a match of length zero: {f}", .{core.q(context_source)});
            next = at + m.end;
        };
        const end = backOverWhite(s, next, start);
        while (true) {
            var from: usize = undefined;
            var to: usize = undefined;
            if (word_regex) |*r| {
                if (at >= end or !r.search(s[at..end], 0, &caps)) break;
                from = at + caps[0].?.start;
                to = at + caps[0].?.end;
            } else {
                from = at;
                while (from < end and !in_word[s[from]]) from += 1;
                if (from >= end) break;
                to = from;
                while (to < end and in_word[s[to]]) to += 1;
            }
            at = from;
            if (to == from) {
                at += 1;
                continue;
            }
            at = to;
            // Words that are not listed count too: lines may be cut inside any word.
            longest_word = @max(longest_word, @as(isize, @intCast(to - from)));
            if (input_refs or auto_refs) {
                while (counted < from) {
                    if (s[counted] == '\n') {
                        lines.* += 1;
                        counted += 1;
                        line = counted;
                        counted = skipText(s, counted, s.len);
                        ref_len = counted - line;
                    } else counted += 1;
                }
                // A word of the reference itself is not listed.
                if (input_refs and counted > from) continue;
            }
            const w = s[from..to];
            if (ignored) |t| if (t.has(w)) continue;
            if (only) |t| if (!t.has(w)) continue;
            if (input_refs and !auto_refs) ref_width = @max(ref_width, @as(isize, @intCast(ref_len)));
            if (input_refs and line == start) {
                start = skipText(s, start, end);
                start = skipWhite(s, start, end);
            }
            found.append(core.arena, .{
                .file = number,
                .from = from,
                .to = to,
                .left = start,
                .right = end,
                .ref = if (auto_refs) lines.* else line,
                .start = firstBytes(w),
            }) catch core.oom();
        }
        at = next;
    }
}

// ── Fields ──────────────────────────────────────────────────────────────────

var half: isize = 0;
var before_width: isize = 0;
var after_width: isize = 0;

fn settle() void {
    if (auto_refs) {
        ref_width = 0;
        for (files, 0..) |f, i| {
            const n = f.lines + 1 - if (i > 0) files[i - 1].lines else 0;
            ref_width = @max(ref_width, @as(isize, @intCast(std.fmt.count("{d}", .{n}) + f.name.len)));
        }
        ref_width += 1;
    }
    if ((auto_refs or input_refs) and !right_refs) line_width = @max(0, line_width - ref_width - gap);
    half = @divTrunc(line_width, 2);
    before_width = half - gap;
    after_width = half;
    const marks: isize = @intCast(2 * flag.len);
    if (gnu) {
        before_width = @max(0, before_width - marks);
        after_width -= marks;
    } else after_width -= marks + 1;
}

const Field = struct {
    text: []const u8 = "",
    /// Something was left out here.
    cut: bool = false,

    fn width(f: Field) isize {
        return @intCast(f.text.len + if (f.cut) flag.len else 0);
    }
};

/// The parts of an output line. The end of the context can wrap around to the left
/// of it, and the start to the right.
const Fields = struct {
    /// Room the text before the word takes. Below 0 when only blanks are before it,
    /// which GNU does not count.
    before_len: isize,
    tail: Field = .{},
    before: Field,
    after: Field,
    head: Field = .{},
    ref: []const u8 = "",
};

var ref_text: core.text.float.Text = .{};

fn fields(x: Occurrence) Fields {
    const s = files[x.file].text;
    const key: isize = @intCast(x.from);

    var after_end = x.to;
    var i = x.to;
    while (i < x.right and @as(isize, @intCast(i)) <= key + after_width) {
        after_end = i;
        i = skipOne(s, i, x.right);
    }
    if (@as(isize, @intCast(i)) <= key + after_width) after_end = i;
    var after: Field = .{ .cut = flag.len > 0 and after_end < x.right };
    after_end = backOverWhite(s, after_end, x.from);

    // Far from the start of a long context, begin near the word.
    var left = x.left;
    const reach: usize = @intCast(@max(0, half + longest_word));
    if (x.from - x.left > reach) left = skipOne(s, x.from - reach, x.from);

    var before_from = left;
    const before_to = backOverWhite(s, x.from, before_from);
    while (@as(isize, @intCast(before_from)) + before_width < @as(isize, @intCast(before_to))) before_from = skipOne(s, before_from, before_to);
    var before: Field = .{ .cut = flag.len > 0 and backOverWhite(s, before_from, 0) > x.left };
    before_from = skipWhite(s, before_from, s.len);

    var r: Fields = undefined;
    r.tail = .{};
    r.head = .{};
    r.ref = "";
    const before_len = @as(isize, @intCast(before_to)) - @as(isize, @intCast(before_from));
    const tail_room = before_width - before_len - gap;
    if (tail_room > 0) {
        const from = skipWhite(s, after_end, s.len);
        var end = from;
        i = from;
        while (i < x.right and @as(isize, @intCast(i - from)) < tail_room) {
            end = i;
            i = skipOne(s, i, x.right);
        }
        if (@as(isize, @intCast(i - from)) < tail_room) end = i;
        if (end > from) {
            after.cut = false;
            r.tail.cut = flag.len > 0 and end < x.right;
        }
        r.tail.text = s[from..backOverWhite(s, end, from)];
    }
    const head_room = after_width - @as(isize, @intCast(after_end - x.from)) - gap;
    if (head_room > 0) {
        const end = backOverWhite(s, before_from, 0);
        var from = left;
        while (@as(isize, @intCast(from)) + head_room < @as(isize, @intCast(end))) from = skipOne(s, from, end);
        if (end > from) {
            before.cut = false;
            r.head.cut = flag.len > 0 and from > x.left;
            r.head.text = s[skipWhite(s, from, end)..end];
        }
    }
    before.text = if (before_len > 0) s[before_from..before_to] else "";
    after.text = s[x.from..after_end];
    r.before = before;
    r.before_len = before_len;
    r.after = after;
    if (auto_refs) {
        ref_text.list.clearRetainingCapacity();
        ref_text.write(files[x.file].name);
        var b: [24]u8 = undefined;
        const first = if (x.file > 0) files[x.file - 1].lines else 0;
        ref_text.write(std.fmt.bufPrint(&b, ":{d}", .{x.ref + 1 - first}) catch unreachable);
        r.ref = ref_text.list.items;
    } else if (input_refs) r.ref = s[x.ref..skipText(s, x.ref, x.right)];
    return r;
}

// ── Output ──────────────────────────────────────────────────────────────────

fn write(f: Fields) void {
    const out = core.out;
    const refs = auto_refs or input_refs;
    switch (format) {
        .plain => {
            if (!right_refs) {
                show(f.ref);
                if (auto_refs) {
                    out.byte(':');
                    spaces(ref_width + gap - len(f.ref) - 1);
                } else spaces(ref_width + gap - len(f.ref));
            }
            var room = half - gap - f.before_len - if (f.before.cut) len(flag) else 0;
            if (f.tail.text.len > 0) {
                show(f.tail.text);
                if (f.tail.cut) out.write(flag);
                room -= f.tail.width();
            }
            spaces(room);
            if (f.before.cut) out.write(flag);
            show(f.before.text);
            spaces(gap);
            show(f.after.text);
            if (f.after.cut) out.write(flag);
            if (f.head.text.len > 0) {
                spaces(half - f.after.width() - f.head.width());
                if (f.head.cut) out.write(flag);
                show(f.head.text);
            } else if (refs and right_refs) spaces(half - f.after.width());
            if (refs and right_refs) {
                spaces(gap);
                show(f.ref);
            }
        },
        .roff => {
            out.byte('.');
            out.write(macro);
            out.write(" \"");
            show(f.tail.text);
            if (f.tail.cut) out.write(flag);
            out.write("\" \"");
            if (f.before.cut) out.write(flag);
            show(f.before.text);
            out.write("\" \"");
            show(f.after.text);
            if (f.after.cut) out.write(flag);
            out.write("\" \"");
            if (f.head.cut) out.write(flag);
            show(f.head.text);
            out.byte('"');
            if (refs) {
                out.write(" \"");
                show(f.ref);
                out.byte('"');
            }
        },
        .tex => {
            const key = skipOne(f.after.text, 0, f.after.text.len);
            out.byte('\\');
            out.write(macro);
            out.write(" {");
            show(f.tail.text);
            out.write("}{");
            show(f.before.text);
            out.write("}{");
            show(f.after.text[0..key]);
            out.write("}{");
            show(f.after.text[key..]);
            out.write("}{");
            show(f.head.text);
            out.byte('}');
            if (refs) {
                out.byte('{');
                show(f.ref);
                out.byte('}');
            }
        },
    }
    out.byte('\n');
}

fn len(s: []const u8) isize {
    return @intCast(s.len);
}

fn spaces(n: isize) void {
    if (n > 0) core.out.splat(' ', @intCast(n));
}

/// Print text with blanks as spaces, and what is special to the format quoted.
fn show(s: []const u8) void {
    const out = core.out;
    for (s) |c| switch (c) {
        '"' => out.write(if (format == .roff) "\"\"" else "\""),
        '$', '%', '&', '#', '_' => {
            if (format == .tex) out.byte('\\');
            out.byte(c);
        },
        '{', '}' => if (format == .tex) out.print("$\\{c}$", .{c}) else out.byte(c),
        '\\' => out.write(if (format == .tex) "\\backslash{}" else "\\"),
        else => out.byte(if (isSpace(c)) ' ' else c),
    };
}
