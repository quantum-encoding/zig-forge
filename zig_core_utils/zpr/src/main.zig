//! zpr - lay text out in pages and columns, as GNU pr does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const text = core.text;

pub const std_options = core.std_options;

const help =
    \\Usage: zpr [OPTION]... [FILE]...
    \\Paginate or columnate FILE(s) for printing.
    \\
    \\With no FILE, or when FILE is -, read standard input.
    \\
    \\  +FIRST_PAGE[:LAST_PAGE], --pages=FIRST_PAGE[:LAST_PAGE]
    \\                    begin [stop] printing with page FIRST_[LAST_]PAGE
    \\  -COLUMN, --columns=COLUMN
    \\                    output COLUMN columns and print columns down, unless -a is
    \\                    used. Balance number of lines in the columns on each page
    \\  -a, --across      print columns across rather than down
    \\  -c, --show-control-chars  use hat notation (^G) and octal backslash notation
    \\  -d, --double-space  double space the output
    \\  -D, --date-format=FORMAT  use FORMAT for the header date
    \\  -e[CHAR[WIDTH]], --expand-tabs[=CHAR[WIDTH]]
    \\                    expand input CHARs (TABs) to tab WIDTH (8)
    \\  -F, -f, --form-feed  use form feeds instead of newlines to separate pages
    \\  -h, --header=HEADER  use a centered HEADER instead of filename in page header
    \\  -i[CHAR[WIDTH]], --output-tabs[=CHAR[WIDTH]]
    \\                    replace spaces with CHARs (TABs) to tab WIDTH (8)
    \\  -J, --join-lines  merge full lines, turns off -W line truncation and column
    \\                    alignment; --sep-string[=STRING] sets separators
    \\  -l, --length=PAGE_LENGTH  set the page length to PAGE_LENGTH (66) lines
    \\                    (default number of lines of text 56, and with -F 63).
    \\                    implies -t if PAGE_LENGTH <= 10
    \\  -m, --merge       print all files in parallel, one in each column
    \\  -n[SEP[DIGITS]], --number-lines[=SEP[DIGITS]]
    \\                    number lines, use DIGITS (5) digits, then SEP (TAB)
    \\  -N, --first-line-number=NUMBER  start counting with NUMBER at 1st line of
    \\                    first page printed
    \\  -o, --indent=MARGIN  offset each line with MARGIN (zero) spaces
    \\  -r, --no-file-warnings  omit warning when a file cannot be opened
    \\  -s[CHAR], --separator[=CHAR]  separate columns by a single character, default
    \\                    for CHAR is the <TAB> character without -w and 'no char'
    \\                    with -w; turns off line truncation except with -w
    \\  -S[STRING], --sep-string[=STRING]  separate columns by STRING
    \\  -t, --omit-header  omit page headers and trailers
    \\  -T, --omit-pagination  as -t, and drop form feeds in the input
    \\  -v, --show-nonprinting  use octal backslash notation
    \\  -w, --width=PAGE_WIDTH  set page width to PAGE_WIDTH (72) characters for
    \\                    multiple text-column output only
    \\  -W, --page-width=PAGE_WIDTH  set page width to PAGE_WIDTH (72) characters
    \\                    always, truncate lines, except -J option is set
    \\      --help        display this help and exit
    \\      --version     output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zpr", help, run);
}

const O = enum { pages, columns, digit, across, balance, control, double, date, expand, form_feed, header, tabs, join, length, merge, number, first_number, indent, quiet, separator, sep_string, omit, omit_all, nonprinting, width, page_width, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .pages, .l = "pages", .arg = .required },
    .{ .id = .columns, .l = "columns", .arg = .required },
    .{ .id = .across, .s = 'a', .l = "across" },
    .{ .id = .balance, .s = 'b' },
    .{ .id = .control, .s = 'c', .l = "show-control-chars" },
    .{ .id = .double, .s = 'd', .l = "double-space" },
    .{ .id = .date, .s = 'D', .l = "date-format", .arg = .required },
    .{ .id = .expand, .s = 'e', .l = "expand-tabs", .arg = .optional },
    .{ .id = .form_feed, .s = 'f' },
    .{ .id = .form_feed, .s = 'F', .l = "form-feed" },
    .{ .id = .header, .s = 'h', .l = "header", .arg = .required },
    .{ .id = .tabs, .s = 'i', .l = "output-tabs", .arg = .optional },
    .{ .id = .join, .s = 'J', .l = "join-lines" },
    .{ .id = .length, .s = 'l', .l = "length", .arg = .required },
    .{ .id = .merge, .s = 'm', .l = "merge" },
    .{ .id = .number, .s = 'n', .l = "number-lines", .arg = .optional },
    .{ .id = .first_number, .s = 'N', .l = "first-line-number", .arg = .required },
    .{ .id = .indent, .s = 'o', .l = "indent", .arg = .required },
    .{ .id = .quiet, .s = 'r', .l = "no-file-warnings" },
    .{ .id = .separator, .s = 's', .l = "separator", .arg = .optional },
    .{ .id = .sep_string, .s = 'S', .l = "sep-string", .arg = .optional },
    .{ .id = .omit, .s = 't', .l = "omit-header" },
    .{ .id = .omit_all, .s = 'T', .l = "omit-pagination" },
    .{ .id = .nonprinting, .s = 'v', .l = "show-nonprinting" },
    .{ .id = .width, .s = 'w', .l = "width", .arg = .required },
    .{ .id = .page_width, .s = 'W', .l = "page-width", .arg = .required },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
} ++ digits: {
    var d: [10]P.Opt = undefined;
    for (&d, "0123456789") |*o, c| o.* = .{ .id = .digit, .s = c };
    break :digits d;
};

// ── Settings ────────────────────────────────────────────────────────────────

var columns: usize = 1;
var explicit_columns = false;
var across = false;
var merge = false;
/// Columns are read in full before they are printed, because they run downwards.
var storing = false;
var double = false;
var show_control = false;
var show_octal = false;
var form_feed = false;
/// Print page headers and trailers.
var extremities = true;
/// Pass on form feeds of the input.
var keep_feeds = false;
var ignore_missing = false;
var first_page: u64 = 0;
var last_page: u64 = std.math.maxInt(u64);
var page_length: i64 = 66;
var page_width: i64 = 72;
var margin: i64 = 0;
var truncate = false;
var join = false;
var use_separator = false;
var separator: []const u8 = "";
var expand = false;
var tab_in: u8 = '\t';
var tab_in_width: i64 = 8;
var tabify = false;
var tab_out: u8 = '\t';
var tab_out_width: i64 = 8;
var numbered = false;
var number_separator: u8 = '\t';
var number_digits: i64 = 5;
/// Lines passed over before the first page count too.
var count_skipped = true;
var first_number: i64 = 1;
var title: ?[]const u8 = null;
var date_format: ?[]const u8 = null;

fn run(args: []const []const u8) u8 {
    storing = true;
    var columns_text: std.ArrayListUnmanaged(u8) = .empty;
    var old_s = false;
    var old_w = false;
    var old = false;
    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    var p: P = .init(args, &options);
    while (true) {
        const next = p.next();
        // Digits make one number, even from several options in a row.
        if (columns_text.items.len > 0 and (next == null or next.?.id != .digit or p.operands.items.len > 0)) {
            columns = @intCast(number(columns_text.items, 1, "invalid number of columns"));
            explicit_columns = true;
            columns_text.clearRetainingCapacity();
        }
        for (p.operands.items) |s| {
            // The first "+N" that is a page range is one, wherever it stands.
            if (first_page == 0 and s.len > 0 and s[0] == '+' and pageRange(s[1..], "+")) continue;
            names.append(core.arena, s) catch core.oom();
        }
        p.operands.clearRetainingCapacity();
        const o = next orelse break;
        switch (o.id) {
            .pages => if (!pageRange(o.value.?, "--pages")) core.die(1, "invalid page range {f}", .{core.q(o.value.?)}),
            .columns => {
                columns = @intCast(number(o.value.?, 1, "invalid number of columns"));
                explicit_columns = true;
            },
            .digit => {
                const a = args[p.i - 1];
                columns_text.append(core.arena, a[a.len - p.cluster.len - 1]) catch core.oom();
                continue;
            },
            .across => {
                across = true;
                storing = false;
            },
            .balance => {},
            .control => show_control = true,
            .double => double = true,
            .date => date_format = o.value.?,
            .expand => {
                if (o.value) |v| charAndNumber(v, 'e', &tab_in, &tab_in_width);
                expand = true;
            },
            .form_feed => form_feed = true,
            .header => title = o.value.?,
            .tabs => {
                if (o.value) |v| charAndNumber(v, 'i', &tab_out, &tab_out_width);
                tabify = true;
            },
            .join => join = true,
            .length => page_length = number(o.value.?, 1, "'-l PAGE_LENGTH' invalid number of lines"),
            .merge => {
                merge = true;
                storing = false;
            },
            .number => {
                numbered = true;
                if (o.value) |v| charAndNumber(v, 'n', &number_separator, &number_digits);
            },
            .first_number => {
                count_skipped = false;
                first_number = number(o.value.?, std.math.minInt(i32), "'-N NUMBER' invalid starting line number");
            },
            .indent => margin = number(o.value.?, 0, "'-o MARGIN' invalid line offset"),
            .quiet => ignore_missing = true,
            .separator => {
                old = true;
                old_s = true;
                if (!use_separator) if (o.value) |v| {
                    separator = v;
                };
            },
            .sep_string => {
                old_s = false;
                separator = o.value orelse "";
                use_separator = true;
            },
            .omit => {
                extremities = false;
                keep_feeds = true;
            },
            .omit_all => {
                extremities = false;
                keep_feeds = false;
            },
            .nonprinting => show_octal = true,
            .width => {
                old = true;
                old_w = true;
                const n = number(o.value.?, 1, "'-w PAGE_WIDTH' invalid number of characters");
                if (!truncate) page_width = n;
            },
            .page_width => {
                old_w = false;
                truncate = true;
                page_width = number(o.value.?, 1, "'-W PAGE_WIDTH' invalid number of characters");
            },
            .help => core.help(),
            .version => core.version(),
        }
    }
    if (first_page == 0) first_page = 1;
    if (merge and explicit_columns) core.die(1, "cannot specify number of columns when printing in parallel", .{});
    if (merge and across) core.die(1, "cannot specify both printing across and printing in parallel", .{});

    // -s and -w are old options whose effect depends on each other.
    const several = merge or explicit_columns;
    if (old and old_w) {
        if (several) {
            truncate = true;
            if (old_s) use_separator = true;
        } else join = true;
    } else if (old and !use_separator and old_s and several) {
        if (!truncate) {
            join = true;
            if (separator.len > 0) use_separator = true;
        } else use_separator = true;
    }

    var ok = true;
    if (names.items.len == 0) {
        ok = document(&.{"-"}, false);
    } else if (merge) {
        ok = document(names.items, true);
    } else for (names.items) |*n| {
        ok = document(n[0..1], false) and ok;
        if (core.out.failed()) break;
    }
    return @intFromBool(!ok);
}

fn number(v: []const u8, least: i64, what: []const u8) i64 {
    const t = std.mem.trimStart(u8, v, " \t\n\r\x0b\x0c");
    const digits = if (t.len > 0 and (t[0] == '-' or t[0] == '+')) t[1..] else t;
    if (digits.len == 0 or std.mem.indexOfNone(u8, digits, "0123456789") != null) core.die(1, "{s}: {f}", .{ what, core.q(v) });
    const n = std.fmt.parseInt(i32, t, 10) catch core.dieErr(1, error.EOVERFLOW, "{s}: {f}", .{ what, core.q(v) });
    if (n < least) core.dieErr(1, if (least == 0) error.EOVERFLOW else error.ERANGE, "{s}: {f}", .{ what, core.q(v) });
    return n;
}

/// "FIRST[:LAST]". False when it is some other text, which may be a file name.
fn pageRange(v: []const u8, option: []const u8) bool {
    var i: usize = 0;
    while (i < v.len and std.ascii.isDigit(v[i])) i += 1;
    const first = std.fmt.parseInt(u64, v[0..i], 10) catch core.die(1, "invalid {s} argument {f}", .{ option, core.q(v) });
    if (first == 0) return false;
    var last: u64 = std.math.maxInt(u64);
    if (i < v.len) {
        if (v[i] != ':') return false;
        last = switch (text.number(v[i + 1 ..])) {
            .value => |n| n,
            else => core.die(1, "invalid {s} argument {f}", .{ option, core.q(v) }),
        };
        if (last < first) return false;
    }
    first_page = first;
    last_page = last;
    return true;
}

/// "[CHAR][NUMBER]" of -e, -i and -n.
fn charAndNumber(v: []const u8, letter: u8, char: *u8, n: *i64) void {
    var s = v;
    if (s.len > 0 and !std.ascii.isDigit(s[0])) {
        char.* = s[0];
        s = s[1..];
    }
    if (s.len == 0) return;
    const digits = std.mem.indexOfNone(u8, s, "0123456789") == null;
    if (digits) if (std.fmt.parseInt(i32, s, 10)) |x| {
        if (x > 0) {
            n.* = x;
            return;
        }
    } else |_| {
        core.fail(error.EOVERFLOW, "'-{c}' extra characters or invalid number in the argument: {f}", .{ letter, core.q(s) });
        core.usage(1);
    };
    core.usageErr(1, "'-{c}' extra characters or invalid number in the argument: {f}", .{ letter, core.q(s) });
}

// ── Input ───────────────────────────────────────────────────────────────────

const Source = struct {
    fd: sys.fd_t,
    name: []const u8,
    buf: []u8,
    at: usize = 0,
    end: usize = 0,

    inline fn get(s: *Source) ?u8 {
        if (s.at == s.end and !s.fill()) return null;
        s.at += 1;
        return s.buf[s.at - 1];
    }

    /// Pass over a newline if one comes next.
    fn dropNewline(s: *Source) void {
        if (s.at == s.end and !s.fill()) return;
        if (s.buf[s.at] == '\n') s.at += 1;
    }

    fn fill(s: *Source) bool {
        core.out.flush();
        s.at = 0;
        s.end = sys.read(s.fd, s.buf) catch |e| core.dieErr(1, e, "{f}", .{core.qf(s.name)});
        return s.end > 0;
    }
};

const Status = enum {
    open,
    /// A form feed ended the page; storing columns, it must still be acted on.
    feed_found,
    on_hold,
    closed,
};

const Column = struct {
    src: *Source,
    status: Status = .open,
    /// Lines still to come on this page.
    left: i64 = 0,
    stored: i64 = 0,
    /// First stored line not printed yet.
    line: usize = 0,
    /// Column of the page it starts in; null when lines are joined.
    start: ?i64 = null,
    has_number: bool = false,
    /// The last page was filled to its last line, so a form feed right after it
    /// must not make an empty one.
    full: bool = false,
};

var cols: []Column = &.{};
/// Files that are neither at a form feed nor at their end.
var ready: i64 = 0;

// ── Layout of a document ────────────────────────────────────────────────────

var body: i64 = 0;
var column_width: i64 = 0;
var number_width: i64 = 0;
/// Settings as this document needs them.
const Layout = struct { truncate: bool, expand: bool, tabify: bool, use_separator: bool, separator: []const u8, storing: bool };
var lay: Layout = undefined;
var headers = true;
var feeds = false;
const header_lines = 5;
const footer_lines = 5;
var date: []const u8 = "";
var name: []const u8 = "";
var name_room: i64 = 0;
var page: u64 = 0;
/// Number of the next line.
var line_number: i64 = 1;
/// Lines passed over on the way to the first page.
var counted: i64 = 1;

/// Print one file, or several side by side. False when one could not be opened.
fn document(files: []const []const u8, parallel: bool) bool {
    if (parallel) columns = files.len;
    settle(parallel);
    var ok = true;
    var list: std.ArrayListUnmanaged(Column) = .empty;
    var stamp: ?sys.Stat = null;
    for (files) |f| {
        const std_in = std.mem.eql(u8, f, "-");
        const fd = if (std_in) 0 else sys.open(f, .{}) catch |e| {
            ok = false;
            if (!ignore_missing) core.fail(e, "{f}", .{core.qf(f)});
            continue;
        };
        const src = &core.alloc(Source, 1)[0];
        src.* = .{ .fd = fd, .name = if (std_in) "standard input" else f, .buf = core.alloc(u8, 32768) };
        list.append(core.arena, .{ .src = src }) catch core.oom();
        if (!parallel and !std_in) stamp = sys.fstat(fd) catch null;
    }
    if (list.items.len == 0) return ok;
    if (parallel) columns = list.items.len else for (1..columns) |_| {
        const same = list.items[0];
        list.append(core.arena, same) catch core.oom();
    }
    defer for (list.items[0..if (parallel) list.items.len else 1]) |c| if (c.src.fd != 0) sys.close(c.src.fd);
    cols = list.items;
    ready = if (parallel) @intCast(cols.len) else 1;
    makeHeader(if (parallel or std.mem.eql(u8, files[0], "-")) "" else files[0], stamp);

    page = 1;
    if (first_page > 1) {
        if (!skipTo(first_page)) return ok;
        page = first_page;
    }
    place(parallel);
    line_number = counted;
    while (printPage(parallel)) if (core.out.failed()) break;
    return ok;
}

fn settle(parallel: bool) void {
    headers = extremities;
    feeds = keep_feeds;
    body = page_length - header_lines - footer_lines;
    if (body <= 0) {
        headers = false;
        feeds = true;
    }
    if (!headers) body = page_length;
    if (double) body = @divTrunc(body, 2);
    lay = .{ .truncate = truncate, .expand = expand, .tabify = tabify, .use_separator = use_separator, .separator = separator, .storing = storing };
    if (columns > 1) {
        if (!lay.use_separator) {
            lay.separator = if (join) "\t" else " ";
            lay.use_separator = true;
        } else if (!join and std.mem.eql(u8, lay.separator, "\t")) lay.separator = " ";
        lay.truncate = true;
        if (!std.mem.eql(u8, lay.separator, "\t")) lay.expand = true;
        lay.tabify = true;
    } else lay.storing = false;
    if (join) lay.truncate = false;
    var used: i64 = 0;
    if (numbered) {
        counted = first_number;
        number_width = number_digits + if (number_separator == '\t') 8 - @mod(number_digits, 8) else 1;
        // Side by side, the number is not part of the first file's column.
        if (parallel) used = number_width;
    }
    const gaps = @as(i64, @intCast(columns - 1)) *| @as(i64, @intCast(lay.separator.len));
    column_width = @divTrunc(page_width - used -| gaps, @as(i64, @intCast(columns)));
    if (column_width < 1) core.die(1, "page width too narrow", .{});
}

/// Settle where each column starts.
fn place(parallel: bool) void {
    var at: ?i64 = margin;
    const gap: i64 = @intCast(lay.separator.len);
    for (cols, 0..) |*c, i| {
        c.has_number = numbered and (!parallel or i == 0);
        // Separators are printed just before the start of a column. The first one has
        // none, so with a margin its start is moved to make up for that.
        c.start = if (i == 0 and margin > 0) margin + gap else at;
        at = if (lay.truncate) at.? + column_width + gap + (if (i == 0 and parallel and numbered) number_width else 0) else null;
    }
}

fn makeHeader(file: []const u8, st: ?sys.Stat) void {
    const when = if (st) |s| s.mtime else sys.now(.real);
    const default: []const u8 = if (core.getenv("POSIXLY_CORRECT") != null) "%b %e %H:%M %Y" else "%Y-%m-%d %H:%M";
    var t: text.float.Text = .{};
    core.time.strftime(&t, date_format orelse default, core.time.Zone.local().tm(when));
    date = t.list.items;
    name = title orelse file;
    name_room = page_width - textWidth(date) - textWidth(name);
}

fn textWidth(s: []const u8) i64 {
    var n: i64 = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] >= 0x80 and core.utf8) if (text.decode(s[i..])) |c| {
            n += text.width.of(c.cp);
            i += c.len;
            continue;
        };
        n += @intFromBool(printable(s[i]));
        i += 1;
    }
    return n;
}

fn printable(c: u8) bool {
    return c >= ' ' and c < 0x7f;
}

// ── Pages ───────────────────────────────────────────────────────────────────

/// A header is due before the next text.
var header_due = false;
/// A form feed is due at the end of the page.
var feed_due = false;
/// The line has something on it, so it needs its newline.
var line_used = false;
/// Nothing but a form feed was found on a line.
var only_feed = false;
/// Columns before the current one were empty and are lined up when text comes.
var align_empty = false;
var line_empty = true;
/// Column reached in the output line, and blanks and separators that are due.
var out_at: i64 = 0;
var blanks_due: i64 = 0;
var separators_due: usize = 0;
var start_due: ?i64 = null;
/// Column reached in the column being read.
var in_at: i64 = 0;

fn printing() usize {
    var n: usize = 0;
    for (cols) |c| n += @intFromBool(c.status == .open or c.status == .feed_found or (lay.storing and c.stored > 0 and c.left > 0));
    return n;
}

fn printPage(parallel: bool) bool {
    const out = core.out;
    if (lay.storing) {
        store();
        for (cols) |*c| c.left = c.stored;
    } else for (cols) |*c| c.left = if (c.status == .open) body else 0;
    if (printing() == 0) return false;
    if (headers) header_due = true;
    line_used = false;
    var any = false;
    var left = body * @as(i64, if (double) 2 else 1);
    while (left > 0 and printing() > 0) {
        out_at = 0;
        blanks_due = 0;
        separators_due = 0;
        line_used = false;
        align_empty = false;
        line_empty = true;
        for (cols) |*c| {
            in_at = 0;
            if (c.left > 0 or c.status == .feed_found) {
                only_feed = false;
                start_due = c.start;
                const whole = if (lay.storing) printStored(c) else readLine(c, parallel);
                if (!whole) finishLine(c, parallel);
                any = any or line_used;
                c.left -= 1;
                if (c.left <= 0 and printing() == 0) break;
                if (parallel and c.status != .open) {
                    if (line_empty) align_empty = true else if (c.status == .closed or (c.status == .on_hold and only_feed)) alignColumn(c);
                }
            } else if (parallel) {
                if (line_empty) align_empty = true else alignColumn(c);
            }
            if (lay.use_separator) separators_due += 1;
        }
        if (line_used) {
            out.byte('\n');
            left -= 1;
        }
        if (printing() == 0 and !headers) break;
        if (double and any) {
            out.byte('\n');
            left -= 1;
        }
    }
    if (left == 0) for (cols) |*c| {
        if (c.status == .open) c.full = true;
    };
    line_used = any;
    if (any and headers) {
        if (form_feed) out.byte('\x0c') else out.splat('\n', @intCast(left + footer_lines));
    } else if (feeds and feed_due) {
        out.byte('\x0c');
        feed_due = false;
    }
    page += 1;
    if (page > last_page) return false;
    release();
    return true;
}

/// Go on after a form feed.
fn release() void {
    ready = 0;
    for (cols) |*c| if (c.status == .on_hold) {
        c.status = .open;
        ready += 1;
    } else {
        ready += @intFromBool(c.status == .open);
    };
    if (lay.storing) ready = @intFromBool(cols[0].status != .closed);
}

fn printHeader() void {
    const out = core.out;
    out_at = 0;
    padTo(margin);
    writeBlanks();
    out.write("\n\n");
    out.splat(' ', @intCast(margin));
    var b: [32]u8 = undefined;
    const p = std.fmt.bufPrint(&b, "Page {d}", .{page}) catch unreachable;
    const room = @max(0, name_room - @as(i64, @intCast(p.len)));
    const before = @divTrunc(room, 2);
    out.write(date);
    out.splat(' ', @intCast(@max(1, before)));
    out.write(name);
    out.splat(' ', @intCast(@max(1, room - before)));
    out.write(p);
    out.write("\n\n\n");
    header_due = false;
    out_at = 0;
}

/// Pass over pages. False when there are not that many.
fn skipTo(to: u64) bool {
    const parallel = merge;
    var n: u64 = 1;
    while (n < to) : (n += 1) {
        var i: i64 = 1;
        while (i <= body) : (i += 1) for (cols, 0..) |*c, k| {
            if (c.status == .open) skipLine(c, k, i == body, parallel);
        };
        if (lay.storing) for (cols) |*c| if (c.status != .closed) {
            c.status = .on_hold;
        };
        release();
        if (ready < 1) {
            core.warn("starting page number {d} exceeds page count {d}", .{ to, n });
            return false;
        }
    }
    return true;
}

fn skipLine(c: *Column, k: usize, last: bool, parallel: bool) void {
    var b = c.src.get();
    if (b == '\x0c' and c.full) {
        b = c.src.get();
        if (b == '\n') b = c.src.get();
    }
    c.full = false;
    const feed = b == '\x0c';
    if (last) c.full = true;
    while (b != '\n') : (b = c.src.get()) {
        if (b == '\x0c') {
            if (last) if (parallel) {
                c.full = false;
            } else for (cols) |*x| {
                x.full = false;
            };
            c.src.dropNewline();
            hold(c, parallel);
            break;
        }
        if (b == null) {
            close(c, parallel);
            break;
        }
    }
    if (count_skipped and (!parallel or k == 0) and !feed) counted +%= 1;
}

fn hold(c: *Column, parallel: bool) void {
    if (parallel) c.status = .on_hold else for (cols) |*x| {
        x.status = if (lay.storing) .feed_found else .on_hold;
    }
    c.left = 0;
    ready -= 1;
}

fn close(c: *Column, parallel: bool) void {
    if (c.status == .closed) return;
    if (parallel) {
        c.status = .closed;
        c.left = 0;
    } else for (cols) |*x| {
        x.status = .closed;
        if (x.stored == 0) x.left = 0;
    }
    ready -= 1;
}

// ── Lines ───────────────────────────────────────────────────────────────────

/// Text of columns that run downwards, with where each line starts and how wide it is.
var kept: std.ArrayListUnmanaged(u8) = .empty;
const Kept = struct { from: usize, width: i64 };
var kept_lines: std.ArrayListUnmanaged(Kept) = .empty;
var keeping = false;

/// Read a page of lines and share them out evenly.
fn store() void {
    kept.clearRetainingCapacity();
    kept_lines.clearRetainingCapacity();
    for (cols) |*c| c.stored = 0;
    keeping = true;
    var from: usize = 0;
    for (cols) |*c| {
        if (ready <= 0) break;
        var n = body;
        while (n > 0 and ready > 0) : (n -= 1) {
            if (c.status != .open) continue;
            in_at = 0;
            if (!readLine(c, false)) finishLine(c, false);
            if (c.status == .open or from != kept.items.len) {
                c.stored += 1;
                kept_lines.append(core.arena, .{ .from = from, .width = in_at }) catch core.oom();
                from = kept.items.len;
            }
        }
    }
    keeping = false;
    const total = kept_lines.items.len;
    kept_lines.append(core.arena, .{ .from = from, .width = 0 }) catch core.oom();
    var line: usize = 0;
    for (cols, 0..) |*c, i| {
        const n = total / cols.len + @intFromBool(i < total % cols.len);
        c.stored = @intCast(n);
        c.line = line;
        line += n;
    }
}

fn printStored(c: *Column) bool {
    const l = c.line;
    c.line += 1;
    line_used = true;
    if (header_due) printHeader();
    if (c.status == .feed_found) {
        for (cols) |*x| x.status = .on_hold;
        if (cols[0].left <= 0) {
            // Only a header is printed.
            if (!headers) line_used = false;
            return true;
        }
    }
    padToStart();
    if (lay.use_separator) writeSeparators();
    for (kept.items[kept_lines.items[l].from..kept_lines.items[l + 1].from]) |b| writeChar(b);
    if (blanks_due == 0) {
        const gap: i64 = @intCast(lay.separator.len);
        out_at = (c.start orelse 0) + kept_lines.items[l].width;
        if ((c.start orelse 0) - gap == margin) out_at -= gap;
    }
    return true;
}

/// Read a line of a column and print or keep it. False when it was cut off before
/// its end.
fn readLine(c: *Column, parallel: bool) bool {
    var b = c.src.get();
    if (b == '\x0c' and c.full) {
        b = c.src.get();
        if (b == '\n') b = c.src.get();
    }
    c.full = false;
    var last = in_at;
    var clump: []const u8 = "";
    if (b == '\x0c') {
        c.src.dropNewline();
        only_feed = true;
        if (header_due and !lay.storing) {
            line_used = true;
            printHeader();
        } else if (feeds) feed_due = true;
        hold(c, parallel);
        return true;
    }
    if (b == null) {
        close(c, parallel);
        return true;
    }
    if (b != '\n') clump = expandChar(b.?);
    if (lay.truncate and in_at > column_width) {
        in_at = last;
        return false;
    }
    if (!keeping) {
        line_used = true;
        if (header_due and !lay.storing) printHeader();
        if (parallel and align_empty) {
            const k = separators_due;
            separators_due = 0;
            for (cols[0..k]) |*x| {
                alignColumn(x);
                separators_due += 1;
            }
            start_due = c.start;
            blanks_due = if (lay.truncate) column_width else 0;
            align_empty = false;
        }
        padToStart();
        if (lay.use_separator) writeSeparators();
    }
    if (c.has_number) addNumber(parallel);
    line_empty = false;
    if (b == '\n') return true;
    put(clump);
    while (true) {
        plainText(c.src);
        b = c.src.get();
        if (b == '\n') return true;
        if (b == '\x0c') {
            c.src.dropNewline();
            if (feeds) feed_due = true;
            hold(c, parallel);
            return true;
        }
        if (b == null) {
            close(c, parallel);
            return true;
        }
        last = in_at;
        clump = expandChar(b.?);
        if (lay.truncate and in_at > column_width) {
            in_at = last;
            return false;
        }
        put(clump);
    }
}

/// Pass over what is left of a line that was cut off.
fn finishLine(c: *Column, parallel: bool) void {
    while (c.src.get()) |b| {
        if (b == '\n') return;
        if (b == '\x0c') {
            c.src.dropNewline();
            if (feeds) feed_due = true;
            return hold(c, parallel);
        }
    }
    close(c, parallel);
}

/// Print or keep the characters that come next, as far as they are ordinary ones that
/// have been read already and fit in the column.
inline fn plainText(src: *Source) void {
    var most = src.end - src.at;
    if (lay.truncate) most = @min(most, @as(usize, @intCast(@max(0, column_width - in_at))));
    const s = src.buf[src.at..][0..most];
    const blanks = keeping or !lay.tabify;
    const n = for (s, 0..) |b, i| {
        if (!printable(b) or b == tab_in or (b == ' ' and !blanks)) break i;
    } else s.len;
    if (n == 0) return;
    src.at += n;
    in_at += @intCast(n);
    if (keeping) return kept.appendSlice(core.arena, s[0..n]) catch core.oom();
    if (lay.tabify) {
        if (blanks_due > 0) writeBlanks();
        out_at += @intCast(n);
    }
    core.out.write(s[0..n]);
}

fn put(s: []const u8) void {
    if (keeping) return kept.appendSlice(core.arena, s) catch core.oom();
    for (s) |b| writeChar(b);
}

var clump_buf: std.ArrayListUnmanaged(u8) = .empty;

/// How a byte is shown; moves `in_at` by its width.
fn expandChar(b: u8) []const u8 {
    clump_buf.clearRetainingCapacity();
    var wide: i64 = 1;
    if (b == tab_in or b == '\t') {
        const n = if (b == tab_in) tab_in_width else 8;
        wide = n - @mod(in_at, n);
        if (lay.expand) clump_buf.appendNTimes(core.arena, ' ', @intCast(wide)) catch core.oom() else one(b);
    } else if (printable(b)) {
        one(b);
    } else if (show_octal or (show_control and b >= 0x80)) {
        wide = 4;
        for ([_]u8{ '\\', '0' + (b >> 6), '0' + (b >> 3 & 7), '0' + (b & 7) }) |x| one(x);
    } else if (show_control) {
        wide = 2;
        one('^');
        one(b ^ 0x40);
    } else {
        wide = if (b == 0x08) -1 else 0;
        one(b);
    }
    // Backspaces at the start of a line have nothing to go back over.
    if (wide < 0 and in_at == 0) return "";
    in_at = @max(0, in_at + wide);
    return clump_buf.items;
}

fn one(b: u8) void {
    clump_buf.append(core.arena, b) catch core.oom();
}

fn addNumber(parallel: bool) void {
    var b: [24]u8 = undefined;
    const s = std.fmt.bufPrint(&b, "{d}", .{line_number}) catch unreachable;
    line_number +%= 1;
    const width: usize = @intCast(number_digits);
    // The first digits are dropped when there is no room for all.
    for (s.len..@max(s.len, width)) |_| put(" ");
    put(s[s.len -| width..]);
    if (columns > 1) {
        if (number_separator == '\t') {
            for (0..@intCast(number_width - number_digits)) |_| put(" ");
        } else put(&.{number_separator});
    } else {
        core.out.byte(number_separator);
        out_at += if (number_separator == '\t') tab_out_width - @mod(out_at, tab_out_width) else 1;
    }
    if (lay.truncate and !parallel) in_at += number_width;
}

// ── Output ──────────────────────────────────────────────────────────────────

fn writeChar(b: u8) void {
    if (lay.tabify) {
        if (b == ' ') {
            blanks_due += 1;
            return;
        }
        if (blanks_due > 0) writeBlanks();
        if (printable(b)) out_at += 1 else if (b == 0x08) out_at -= 1;
    }
    core.out.byte(b);
}

/// Print the blanks that are due, with tabs where they fit.
fn writeBlanks() void {
    const goal = out_at + blanks_due;
    while (goal - out_at > 1) {
        const stop = out_at + tab_out_width - @mod(out_at, tab_out_width);
        if (stop > goal) break;
        core.out.byte(tab_out);
        out_at = stop;
    }
    while (out_at < goal) : (out_at += 1) core.out.byte(' ');
    blanks_due = 0;
}

fn padTo(at: i64) void {
    if (lay.tabify) {
        blanks_due = at - out_at;
    } else while (out_at < at) : (out_at += 1) core.out.byte(' ');
}

/// Go to where the column starts, leaving room for its separator.
fn padToStart() void {
    const at = start_due orelse return;
    const gap: i64 = @intCast(lay.separator.len);
    if (at - gap > 0) {
        padTo(at - gap);
        start_due = null;
    }
}

fn writeSeparators() void {
    if (separators_due == 0) {
        if (blanks_due > 0) writeBlanks();
        return;
    }
    for (lay.separator) |b| {
        if (b == ' ') {
            blanks_due += 1;
            continue;
        }
        if (blanks_due > 0) writeBlanks();
        core.out.byte(b);
        out_at += 1;
    }
    if (blanks_due > 0) writeBlanks();
    separators_due = 0;
}

fn alignColumn(c: *Column) void {
    start_due = c.start;
    padToStart();
    if (lay.use_separator) writeSeparators();
    if (c.has_number) addNumber(true);
}
