//! zfmt - fill and join lines of paragraphs, as GNU fmt does.
//!
//! Where to break is decided for a whole paragraph at once: every way to break it
//! has a cost, made up of how far each line is from the goal, how much its length
//! differs from the next one, and how good or bad its last word is to end a line.
//! The cheapest way wins. The weights are GNU's, so that the results are the same.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const text = core.text;

pub const std_options = core.std_options;

const help =
    \\Usage: zfmt [-WIDTH] [OPTION]... [FILE]...
    \\Reformat each paragraph in the FILE(s), writing to standard output.
    \\The option -WIDTH is an abbreviated form of --width=DIGITS.
    \\
    \\With no FILE, or when FILE is -, read standard input.
    \\
    \\  -c, --crown-margin        preserve indentation of first two lines
    \\  -p, --prefix=STRING       reformat only lines beginning with STRING,
    \\                              reattaching the prefix to reformatted lines
    \\  -s, --split-only          split long lines, but do not refill
    \\  -t, --tagged-paragraph    indentation of first line different from second
    \\  -u, --uniform-spacing     one space between words, two after sentences
    \\  -w, --width=WIDTH         maximum line width (default of 75 columns)
    \\  -g, --goal=WIDTH          goal width (default of 93% of width)
    \\      --help                display this help and exit
    \\      --version             output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zfmt", help, run);
}

const O = enum { crown, prefix, split, tagged, uniform, width, goal, digit, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .crown, .s = 'c', .l = "crown-margin" },
    .{ .id = .prefix, .s = 'p', .l = "prefix", .arg = .required },
    .{ .id = .split, .s = 's', .l = "split-only" },
    .{ .id = .tagged, .s = 't', .l = "tagged-paragraph" },
    .{ .id = .uniform, .s = 'u', .l = "uniform-spacing" },
    .{ .id = .width, .s = 'w', .l = "width", .arg = .required },
    .{ .id = .goal, .s = 'g', .l = "goal", .arg = .required },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
} ++ digits: {
    var d: [10]P.Opt = undefined;
    for (&d, "0123456789") |*o, c| o.* = .{ .id = .digit, .s = c };
    break :digits d;
};

const most_width = 2500;

var crown = false;
var tagged = false;
var split = false;
var uniform = false;
var max_width: i64 = 75;
var goal_width: i64 = 0;
/// The prefix without the blanks around it, and how many there were.
var prefix: []const u8 = "";
var prefix_lead: i64 = 0;
var prefix_full: i64 = 0;

fn run(all: []const []const u8) u8 {
    var args = all;
    var width: ?[]const u8 = null;
    var goal: ?[]const u8 = null;
    if (args.len > 0 and args[0].len > 1 and args[0][0] == '-' and std.ascii.isDigit(args[0][1])) {
        width = args[0][1..];
        args = args[1..];
    }
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .crown => crown = true,
        .split => split = true,
        .tagged => tagged = true,
        .uniform => uniform = true,
        .width => width = o.value.?,
        .goal => goal = o.value.?,
        .prefix => {
            const t = std.mem.trimStart(u8, o.value.?, " ");
            prefix_lead = @intCast(o.value.?.len - t.len);
            prefix_full = @intCast(t.len);
            prefix = std.mem.trimEnd(u8, t, " ");
        },
        .digit => {
            const a = args[p.i - 1];
            core.usageErr(1, "invalid option -- {c}; -WIDTH is recognized only when it is the first\noption; use -w N instead", .{a[a.len - p.cluster.len - 1]});
        },
        .help => core.help(),
        .version => core.version(),
    };
    if (width) |w| max_width = parseWidth(w, most_width);
    if (goal) |g| {
        goal_width = parseWidth(g, max_width);
        if (width == null) max_width = goal_width + 10;
    } else goal_width = @divTrunc(max_width * 187, 200);

    var status: u8 = 0;
    for (text.files(p.operands.items)) |name| {
        const fd = if (std.mem.eql(u8, name, "-")) 0 else sys.open(name, .{}) catch |e| {
            core.fail(e, "cannot open {f} for reading", .{core.qa(name)});
            status = 1;
            continue;
        };
        defer text.close(fd);
        in = .{ .fd = fd };
        format();
        if (in.failure) |e| {
            if (fd == 0) core.fail(e, "read error", .{}) else core.fail(e, "error reading {f}", .{core.qa(name)});
            status = 1;
        }
        if (core.out.failed()) break;
    }
    return status;
}

fn parseWidth(s: []const u8, most: i64) i64 {
    const v = text.number(s);
    if (v == .invalid) core.die(1, "invalid width: {f}", .{core.q(s)});
    if (v == .huge or v.value > most) core.dieErr(1, if (most == most_width) error.ERANGE else error.EOVERFLOW, "invalid width: {f}", .{core.q(s)});
    return @intCast(v.value);
}

// ── Reading ─────────────────────────────────────────────────────────────────

const Reader = struct {
    fd: sys.fd_t,
    buf: [65536]u8 = undefined,
    at: usize = 0,
    end: usize = 0,
    ended: bool = false,
    failure: ?sys.Error = null,

    /// The next byte, or null at the end.
    inline fn byte(r: *Reader) ?u8 {
        if (r.at == r.end and !r.fill()) return null;
        r.at += 1;
        return r.buf[r.at - 1];
    }

    fn fill(r: *Reader) bool {
        if (r.ended) return false;
        r.at = 0;
        r.end = text.read(r.fd, &r.buf) catch |e| blk: {
            r.failure = e;
            break :blk 0;
        };
        r.ended = r.end == 0;
        return !r.ended;
    }
};

var in: Reader = undefined;
/// Column in the input line.
var column: i64 = 0;
/// Input lines are indented with tabs, so output lines are too.
var tabs = false;

fn space(c: ?u8) bool {
    return c != null and (c.? == ' ' or c.? -% 9 < 5);
}

/// Pass over blanks from `c` on and return what follows them.
fn skipBlanks(first: ?u8) ?u8 {
    var c = first;
    while (true) : (c = in.byte()) {
        if (c == ' ') {
            column += 1;
        } else if (c == '\t') {
            tabs = true;
            column = (@divTrunc(column, 8) + 1) * 8;
        } else return c;
    }
}

/// Where the prefix of the line just begun is.
var next_prefix_indent: i64 = 0;

/// Read a line up to the text after its prefix, or to where the prefix is wrong.
fn startLine() ?u8 {
    column = 0;
    var c = skipBlanks(in.byte());
    if (prefix.len == 0) {
        next_prefix_indent = @min(prefix_lead, column);
        return c;
    }
    next_prefix_indent = column;
    for (prefix) |p| {
        if (c != p) return c;
        column += 1;
        c = in.byte();
    }
    return skipBlanks(c);
}

// ── Paragraphs ──────────────────────────────────────────────────────────────

const Word = struct {
    /// Place in `chars`.
    from: usize = 0,
    len: i64 = 0,
    /// Blanks after it.
    space: i64 = 0,
    /// It begins with a bracket or quote, ends with one of ".?!", or with any
    /// punctuation; and it ends a sentence.
    paren: bool = false,
    period: bool = false,
    punct: bool = false,
    final: bool = false,
    /// Best way to go on when a line begins here: the length of that line, the
    /// word after it, and what all that costs.
    line: i64 = 0,
    next: usize = 0,
    cost: i64 = 0,
};

const most_words = 1000;
const most_chars = 5000;
var words: [most_words]Word = undefined;
var word_n: usize = 0;
var chars: [most_chars]u8 = undefined;
var char_n: usize = 0;
/// Column of the first line, and of the others.
var first_indent: i64 = 0;
var other_indent: i64 = 0;
var prefix_indent: i64 = 0;
/// Length of the last line printed of a paragraph that did not fit in memory.
var last_line: i64 = 0;

fn format() void {
    tabs = false;
    other_indent = 0;
    var c = startLine();
    while (!core.out.failed()) {
        last_line = 0;
        // Blank lines and lines without the prefix are copied.
        while (c == '\n' or c == null or next_prefix_indent < prefix_lead or column < next_prefix_indent + prefix_full) {
            if (!copyRest(c)) return;
            core.out.byte('\n');
            c = startLine();
        }
        prefix_indent = next_prefix_indent;
        first_indent = column;
        word_n = 0;
        char_n = 0;
        c = readLine(c);
        indentOthers(belongs(c));
        if (split) {
            // Each line is a paragraph.
        } else if (crown or tagged) {
            if (belongs(c) and (crown or column != first_indent)) while (true) {
                c = readLine(c);
                if (!belongs(c) or column != other_indent) break;
            };
        } else while (belongs(c) and column == other_indent) {
            c = readLine(c);
        }
        words[word_n - 1].period = true;
        words[word_n - 1].final = true;
        choose();
        print(word_n);
    }
}

/// Whether the line just begun can be part of the paragraph.
fn belongs(c: ?u8) bool {
    return next_prefix_indent == prefix_indent and column >= next_prefix_indent + prefix_full and c != '\n' and c != null;
}

/// Settle the indentation of all lines but the first. `more` says that the next line
/// is part of the paragraph.
fn indentOthers(more: bool) void {
    if (split) {
        other_indent = first_indent;
    } else if (crown) {
        other_indent = if (more) column else first_indent;
    } else if (tagged) {
        if (more and column != first_indent) {
            other_indent = column;
        } else if (other_indent == first_indent) {
            // A single line keeps the indentation of the paragraph before, unless it
            // would then look like one that is not tagged.
            other_indent = if (first_indent == 0) 3 else 0;
        }
    } else other_indent = first_indent;
}

/// Copy a line that is not formatted, but not its newline. False at the end.
fn copyRest(first: ?u8) bool {
    const out = core.out;
    var c = first;
    printed = 0;
    if (column > next_prefix_indent or (c != '\n' and c != null)) {
        blanks(next_prefix_indent);
        for (prefix) |p| {
            if (printed == column) break;
            out.byte(p);
            printed += 1;
        }
        if (c != null and c != '\n') blanks(column - printed);
        if (c == null and column >= next_prefix_indent + @as(i64, @intCast(prefix.len))) out.byte('\n');
    }
    while (c) |b| : (c = in.byte()) {
        if (b == '\n') return true;
        out.byte(b);
    }
    return false;
}

/// Read the words of a line, and the start of the line after it.
fn readLine(first: ?u8) ?u8 {
    var c = first;
    while (true) {
        var w: Word = .{ .from = char_n };
        while (true) {
            if (char_n == most_chars) {
                words[word_n] = w;
                indentOthers(true);
                flush();
                w.from = words[word_n].from;
            }
            chars[char_n] = c.?;
            char_n += 1;
            c = in.byte();
            if (c == null or space(c)) break;
        }
        w.len = @intCast(char_n - w.from);
        column += w.len;
        punctuation(&w);
        const start = column;
        c = skipBlanks(c);
        w.space = column - start;
        const ended = c == null or c == '\n';
        w.final = c == null or (w.period and (c == '\n' or w.space > 1));
        if (ended or uniform) w.space = if (w.final) 2 else 1;
        words[word_n] = w;
        if (word_n == most_words - 2) {
            indentOthers(true);
            // The word just read counts only from the next round on.
            flush();
        }
        word_n += 1;
        if (ended) return startLine();
    }
}

fn punctuation(w: *Word) void {
    const s = chars[w.from..char_n];
    const last = s[s.len - 1];
    w.paren = std.mem.indexOfScalar(u8, "(['`\"", s[0]) != null;
    w.punct = last > ' ' and last < 0x7f and !std.ascii.isAlphanumeric(last);
    var n = s.len;
    while (n > 1 and std.mem.indexOfScalar(u8, ")]'\"", s[n - 1]) != null) n -= 1;
    w.period = std.mem.indexOfScalar(u8, ".?!", s[n - 1]) != null;
}

/// Make room in a paragraph that is too long by printing the first lines of it. The
/// word at `word_n` is still being read and stays.
fn flush() void {
    if (word_n == 0) {
        // A single endless word cannot be broken.
        core.out.write(chars[0..char_n]);
        char_n = 0;
        words[0].from = 0;
        return;
    }
    choose();
    // Print up to the line break that matters least, preferring late ones.
    const worst = std.math.maxInt(i64);
    var at = word_n;
    var best: i64 = worst;
    var w = words[0].next;
    while (w != word_n) : (w = words[w].next) {
        const cost = words[w].cost - words[words[w].next].cost;
        if (cost < best) {
            at = w;
            best = cost;
        }
        if (best <= worst - 9) best += 9;
    }
    print(at);
    const from = words[at].from;
    std.mem.copyForwards(u8, chars[0 .. char_n - from], chars[from..char_n]);
    char_n -= from;
    std.mem.copyForwards(Word, words[0 .. word_n - at + 1], words[at .. word_n + 1]);
    word_n -= at;
    for (words[0 .. word_n + 1]) |*x| x.from -= from;
}

// ── Choosing the breaks ─────────────────────────────────────────────────────

fn square(n: i64) i64 {
    return n * n;
}

/// Find the best breaks, from the last word back to the first.
fn choose() void {
    const n = word_n;
    const kept = words[n];
    // Stands for the end: nothing fits after it.
    words[n].cost = 0;
    words[n].len = max_width;
    var i = n;
    while (i > 0) {
        i -= 1;
        const w = &words[i];
        var best: i64 = std.math.maxInt(i64);
        var len = (if (i == 0) first_indent else other_indent) + w.len;
        var next = i + 1;
        while (true) : (next += 1) {
            var cost = words[next].cost;
            // The last line can have any length.
            if (next != n) {
                cost += square((goal_width - len) * 10);
                if (words[next].next != n) cost += @divTrunc(square((len - words[next].line) * 10), 2);
            }
            if (i == 0 and last_line > 0) cost += @divTrunc(square((len - last_line) * 10), 2);
            if (cost < best) {
                best = cost;
                w.next = next;
                w.line = len;
            }
            if (next == n) break;
            len += words[next - 1].space + words[next].len;
            if (len >= max_width) break;
        }
        w.cost = best + startCost(i);
    }
    const from = words[n].from;
    words[n] = kept;
    words[n].from = from;
    words[n].cost = 0;
}

/// What it costs to begin a line with word `i`.
fn startCost(i: usize) i64 {
    var cost: i64 = square(70);
    const w = words[i];
    if (i > 0) {
        const before = words[i - 1];
        if (before.period) {
            // Good after a sentence; bad after what only looks like the end of one.
            if (before.final) cost -= square(50) else cost += square(600);
        } else if (before.punct) {
            cost -= square(40);
        } else if (i > 1 and words[i - 2].final) {
            // The first word of a sentence would be left alone at the end of a line.
            cost += @divTrunc(square(200), before.len + 2);
        }
    }
    if (w.paren) {
        cost -= square(40);
    } else if (w.final) {
        // The last word of a sentence would be alone at the start of a line.
        cost += @divTrunc(square(150), w.len + 2);
    }
    return cost;
}

// ── Printing ────────────────────────────────────────────────────────────────

/// Column in the output line.
var printed: i64 = 0;

/// Print the lines before word `end`.
fn print(end: usize) void {
    var w: usize = 0;
    while (w != end) : (w = words[w].next) printLine(w, if (w == 0) first_indent else other_indent);
}

fn printLine(from: usize, indent: i64) void {
    const out = core.out;
    printed = 0;
    blanks(prefix_indent);
    out.write(prefix);
    printed += @intCast(prefix.len);
    blanks(indent - printed);
    const last = words[from].next - 1;
    for (words[from .. last + 1], from..) |w, i| {
        out.write(chars[w.from..][0..@intCast(w.len)]);
        printed += w.len;
        if (i < last) blanks(w.space);
    }
    last_line = printed;
    out.byte('\n');
}

fn blanks(n: i64) void {
    const out = core.out;
    const to = printed + n;
    if (tabs) {
        const stop = @divTrunc(to, 8) * 8;
        if (printed + 1 < stop) while (printed < stop) {
            out.byte('\t');
            printed = (@divTrunc(printed, 8) + 1) * 8;
        };
    }
    while (printed < to) : (printed += 1) out.byte(' ');
}
