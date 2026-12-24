//! zmore - show files one screenful at a time.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const out = core.out;
const host = core.digest.host;
const gpa = std.heap.page_allocator;

pub const std_options = core.std_options;

const help =
    \\Usage: zmore [OPTION]... [FILE]...
    \\Show each FILE on the terminal, one screenful at a time.
    \\
    \\Standard input comes first if it is not a terminal. When the output does not go
    \\to a terminal, everything is copied without stopping.
    \\
    \\  -c, --print-over     draw each page from the top instead of scrolling
    \\  -p, --clean-print    clear the screen before each page
    \\  -d, --silent         show a hint in the prompt
    \\  -e, --exit-on-eof    end after the last page even if POSIXLY_CORRECT is set
    \\  -f, --logical        count lines of the file, not lines of the screen
    \\  -l, --no-pause       do not stop at a line with a form feed
    \\  -n, --lines=NUM      show NUM lines at a time; also -NUM
    \\  -s, --squeeze        show several empty lines as one
    \\  -u, --plain          accepted and ignored
    \\  +NUM                 start at line NUM
    \\  +/REGEXP             start two lines before the first line matching REGEXP
    \\  -h, --help           display this help and exit
    \\  -V, --version        output version information and exit
    \\
    \\Options can also be set in the environment variable MORE. Press h at the prompt
    \\for the keys.
    \\
;

const keys =
    \\Keys, some with a number k typed before them; the usual k is in brackets.
    \\With * the number becomes the usual one.
    \\
    \\space           next k lines [a page]
    \\z               next k lines [a page]*
    \\Enter           next k lines [1]
    \\d, ctrl-D       next k lines [half a page]*
    \\s               skip k lines [1]
    \\f, ctrl-F       skip k pages [1]
    \\b, ctrl-B       go back k pages [1]
    \\/               go to the k-th line that matches a regular expression [1]
    \\n               go to the k-th next match [1]
    \\'               go back to where the last search started
    \\=               show the line number
    \\:f              show the file name and the line number
    \\:n, :p          go to the k-th next or previous file [1]
    \\!               run a shell command; % is the file name, ! the last command
    \\v               edit the file with $VISUAL or $EDITOR
    \\ctrl-L          draw the page again
    \\.               do the last command again
    \\h, ?            this help
    \\q               quit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zmore", help, run);
}

const O = enum { over, clean, silent, exit, logical, no_pause, lines, squeeze, plain, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .over, .s = 'c', .l = "print-over" },
    .{ .id = .clean, .s = 'p', .l = "clean-print" },
    .{ .id = .silent, .s = 'd', .l = "silent" },
    .{ .id = .exit, .s = 'e', .l = "exit-on-eof" },
    .{ .id = .logical, .s = 'f', .l = "logical" },
    .{ .id = .no_pause, .s = 'l', .l = "no-pause" },
    .{ .id = .lines, .s = 'n', .l = "lines", .arg = .required },
    .{ .id = .squeeze, .s = 's', .l = "squeeze" },
    .{ .id = .plain, .s = 'u', .l = "plain" },
    .{ .id = .help, .s = 'h', .l = "help" },
    .{ .id = .version, .s = 'V', .l = "version" },
};

var over = false;
var clean = false;
var hint = false;
var stay = false;
var fold = true;
var stop_at_feed = true;
var squeeze = false;

/// Lines shown at a time, and by d.
var page: usize = 0;
var scroll: usize = 0;
var size: sys.Size = .{ .rows = 24, .cols = 80 };
/// The terminal understands the usual control sequences.
var smart = true;

const Item = struct {
    name: []const u8,
    /// Standard input that was not named on the command line.
    implicit: bool = false,
};
var items: []const Item = &.{};
var failed = false;

fn run(args: []const []const u8) u8 {
    var all: std.ArrayListUnmanaged([]const u8) = .empty;
    var from_env = std.mem.tokenizeAny(u8, core.getenv("MORE") orelse "", " \t");
    var starts: [2]?[]const u8 = .{ null, null };
    var lines: usize = 0;
    while (from_env.next()) |a| old(a, &all, &starts, &lines);
    const dashes = for (args, 0..) |a, i| {
        if (std.mem.eql(u8, a, "--")) break i;
    } else args.len;
    for (args[0..dashes]) |a| old(a, &all, &starts, &lines);
    all.appendSlice(core.arena, args[dashes..]) catch core.oom();

    stay = core.getenv("POSIXLY_CORRECT") != null;
    var p: P = .init(all.items, &options);
    while (p.next()) |o| switch (o.id) {
        .over => over = true,
        .clean => clean = true,
        .silent => hint = true,
        .exit => stay = false,
        .logical => fold = false,
        .no_pause => stop_at_feed = false,
        .lines => lines = number(o.value.?) orelse core.usageErr(1, "invalid number of lines: {f}", .{core.q(o.value.?)}),
        .squeeze => squeeze = true,
        .plain => {},
        .help => core.help(),
        .version => core.version(),
    };

    var list: std.ArrayListUnmanaged(Item) = .empty;
    var named = false;
    for (p.operands.items) |f| named = named or std.mem.eql(u8, f, "-");
    if (!named and !sys.isatty(0)) list.append(core.arena, .{ .name = "-", .implicit = true }) catch core.oom();
    for (p.operands.items) |f| list.append(core.arena, .{ .name = f }) catch core.oom();
    if (list.items.len == 0) core.usageErr(1, "missing file", .{});
    items = list.items;

    if (!sys.isatty(1) or !terminalStart()) return copyAll();
    look();
    page = if (lines > 0) lines else @max(size.rows, 2) - 1;
    scroll = @max(size.rows / 2, 2) - 1;
    pageAll(starts);
    terminalEnd();
    return @intFromBool(failed);
}

/// Take out what is no usual option: -NUM, +NUM and +/REGEXP.
fn old(a: []const u8, rest: *std.ArrayListUnmanaged([]const u8), starts: *[2]?[]const u8, lines: *usize) void {
    if (a.len > 1 and a[0] == '-') if (number(a[1..])) |n| {
        lines.* = n;
        return;
    };
    if (a.len > 1 and a[0] == '+') {
        if (a[1] == '/') {
            starts[1] = a[2..];
            return;
        }
        if (number(a[1..]) != null) {
            starts[0] = a[1..];
            return;
        }
    }
    rest.append(core.arena, a) catch core.oom();
}

fn number(s: []const u8) ?usize {
    if (s.len == 0 or std.mem.indexOfNone(u8, s, "0123456789") != null) return null;
    return std.fmt.parseInt(u32, s, 10) catch std.math.maxInt(u32);
}

// ── What is shown ───────────────────────────────────────────────────────────

const Place = struct { offset: u64 = 0, line: u64 = 0 };

/// A file, of which only the part being shown is in memory, or input that cannot be
/// read twice, which is kept from the start.
const Source = struct {
    name: []const u8,
    fd: sys.fd_t,
    /// Of a regular file; null for others.
    length: ?u64,
    data: std.ArrayListUnmanaged(u8) = .empty,
    /// Where in the file `data` starts.
    base: u64 = 0,
    ended: bool = false,
    /// Where every `apart`-th line starts, as far as has been read.
    marks: std.ArrayListUnmanaged(u64) = .empty,
    at: Place = .{},

    const apart = 1024;

    fn open(name: []const u8) ?Source {
        const stdin = std.mem.eql(u8, name, "-");
        const fd = if (stdin) 0 else sys.open(name, .{}) catch |e| {
            core.fail(e, "cannot open {f}", .{core.qf(name)});
            failed = true;
            return null;
        };
        const st = sys.fstat(fd) catch |e| {
            core.fail(e, "{f}", .{core.qf(name)});
            failed = true;
            return null;
        };
        var s: Source = .{ .name = name, .fd = fd, .length = if (!stdin and st.isReg()) st.size else null };
        if (st.isDir()) {
            out.print("\n*** {s}: directory ***\n\n", .{name});
        } else if (std.mem.startsWith(u8, s.line(0, 4) orelse "", "\x7fELF")) {
            out.print("\n******** {s}: Not a text file ********\n\n", .{name});
        } else {
            s.marks.append(gpa, 0) catch core.oom();
            return s;
        }
        s.close();
        return null;
    }

    fn close(s: *Source) void {
        if (s.fd != 0) sys.close(s.fd);
        s.data.deinit(gpa);
        s.marks.deinit(gpa);
    }

    /// The text at `offset` up to and with the end of the line, but it can be cut off
    /// anywhere after `enough` bytes. Null at the end.
    fn line(s: *Source, offset: u64, enough: usize) ?[]const u8 {
        if (offset < s.base or offset > s.base + s.data.items.len) {
            s.data.clearRetainingCapacity();
            s.base = offset;
            s.ended = false;
        }
        var seen: usize = 0;
        while (true) {
            const from: usize = @intCast(offset - s.base);
            const have = s.data.items[from..];
            if (std.mem.indexOfScalarPos(u8, have, seen, '\n')) |i| return have[0 .. i + 1];
            if (have.len >= enough) return have;
            if (s.ended) return if (have.len > 0) have else null;
            seen = have.len;
            s.more(from);
        }
    }

    /// Read on, forgetting the first `used` bytes if they can be read again.
    fn more(s: *Source, used: usize) void {
        if (s.length != null and used > 0) {
            s.data.replaceRangeAssumeCapacity(0, used, "");
            s.base += used;
        }
        s.data.ensureUnusedCapacity(gpa, 65536) catch core.oom();
        const free = s.data.unusedCapacitySlice();
        const got = blk: {
            if (s.length != null) _ = sys.seek(s.fd, @intCast(s.base + s.data.items.len), .set) catch |e| break :blk e;
            break :blk sys.read(s.fd, free);
        };
        const n = got catch |e| blk: {
            core.fail(e, "{f}", .{core.qf(s.name)});
            failed = true;
            break :blk 0;
        };
        s.data.items.len += n;
        s.ended = n == 0;
    }

    fn atEnd(s: *Source) bool {
        return s.line(s.at.offset, 1) == null;
    }

    /// Move over text that was shown or skipped.
    fn pass(s: *Source, text: []const u8) void {
        s.at.offset += text.len;
        if (!std.mem.endsWith(u8, text, "\n")) return;
        s.at.line += 1;
        if (s.at.line == s.marks.items.len * apart) s.marks.append(gpa, s.at.offset) catch core.oom();
    }

    fn skip(s: *Source, lines: u64) void {
        const goal = s.at.line +| lines;
        while (s.at.line < goal) s.pass(s.line(s.at.offset, 65536) orelse return);
    }

    fn goTo(s: *Source, line_no: u64) void {
        const k = @min(line_no / apart, s.marks.items.len - 1);
        s.at = .{ .offset = s.marks.items[@intCast(k)], .line = k * apart };
        s.skip(line_no - s.at.line);
    }
};

/// One line of the screen. False at the end of the file.
fn row(s: *Source) bool {
    const text = s.line(s.at.offset, 65536) orelse return false;
    if (over) out.write(erase());
    const empty = text[0] == '\n';
    var col: usize = 0;
    var i: usize = 0;
    // Where the text not yet written starts.
    var from: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c == '\n') break;
        var len: usize = 1;
        var wide: usize = 0;
        if (c >= 0x20 and c < 0x7f) {
            wide = 1;
        } else if (c >= 0x80) {
            wide = 1;
            if (core.utf8) if (core.text.decode(text[i..])) |x| {
                len = x.len;
                wide = core.text.width.of(x.cp);
            };
        } else switch (c) {
            '\t' => wide = 8 - col % 8,
            '\r' => col = 0,
            8 => col -|= 1,
            0x1b => len = sequence(text[i..]),
            0x0c => if (stop_at_feed) {
                out.write(text[from..i]);
                out.write("^L");
                from = i + 1;
                col += 2;
                paused = true;
            },
            else => {},
        }
        if (fold and col + wide > size.cols and col > 0) break;
        col += wide;
        i += len;
    }
    out.write(text[from..i]);
    out.byte('\n');
    // A line that just fits ends here, not in an empty line below.
    if (i < text.len and text[i] == '\n') i += 1;
    s.pass(text[0..i]);
    if (squeeze and empty) while (s.line(s.at.offset, 1)) |t| {
        if (t[0] != '\n') break;
        s.pass(t[0..1]);
    };
    return true;
}

/// Bytes of the control sequence at the start of `s`, which takes no room.
fn sequence(s: []const u8) usize {
    if (s.len < 2 or s[1] != '[') return 1;
    for (s[2..], 2..) |c, i| {
        if (c >= 0x40 and c < 0x7f) return i + 1;
        if (c < 0x20 or c >= 0x7f) break;
    }
    return 1;
}

var paused = false;
/// Where the page on the screen starts.
var top: Place = .{};

/// Show `n` lines. False when the file has ended.
fn show(s: *Source, n: usize) bool {
    paused = false;
    top = s.at;
    var left = n;
    while (left > 0 and !paused) : (left -= 1) {
        if (!row(s)) return false;
        if (out.failed()) return false;
    }
    if (over and smart) out.write("\x1b[J");
    return !s.atEnd();
}

/// Start a page at the top of the screen, for the options that want this.
fn fresh(n: usize) void {
    if (n < page or !smart) return;
    if (clean) out.write("\x1b[H\x1b[2J") else if (over) out.write("\x1b[H");
}

/// Copy everything when there is no terminal to stop at.
fn copyAll() u8 {
    for (items) |item| {
        var s = Source.open(item.name) orelse continue;
        defer s.close();
        if (items.len > 1 and !item.implicit) header(item.name);
        while (s.line(s.at.offset, 1) != null) {
            // All that is in memory, not just that line.
            const have = s.data.items[@intCast(s.at.offset - s.base)..];
            out.write(have);
            s.at.offset += have.len;
            if (s.length == null) {
                s.data.clearRetainingCapacity();
                s.base = s.at.offset;
            }
            if (out.failed()) return 1;
        }
    }
    return @intFromBool(failed);
}

fn header(name: []const u8) void {
    out.print("::::::::::::::\n{s}\n::::::::::::::\n", .{name});
}

// ── One file after the other ────────────────────────────────────────────────

/// What a command leads to.
const Next = union(enum) {
    lines: usize,
    file: usize,
    quit,
};

fn pageAll(starts: [2]?[]const u8) void {
    var i: usize = 0;
    var first = true;
    while (i < items.len) {
        const item = items[i];
        var s = Source.open(item.name) orelse {
            first = false;
            i += 1;
            continue;
        };
        defer s.close();
        // Nothing on standard input is no reason to stop and ask.
        if (item.implicit and items.len > 1 and s.atEnd()) {
            i += 1;
            continue;
        }
        current = i;
        saved = .{};
        top = .{};
        var n: usize = page;
        if (first) {
            first = false;
            if (starts[0]) |x| s.skip((number(x) orelse 1) -| 1);
            if (starts[1]) |x| if (compile(x)) |_| {
                _ = search(&s, 1);
            } else |_| {};
        } else switch (ask(&s, .file)) {
            .lines => |x| n = x,
            .file => |x| {
                i = x;
                continue;
            },
            .quit => return,
        }
        fresh(n);
        if (items.len > 1 and !item.implicit) {
            header(item.name);
            n = @min(n, @max(size.rows, 4) - 4);
        }
        i = while (show(&s, n)) switch (ask(&s, .more)) {
            .lines => |x| {
                n = x;
                fresh(n);
            },
            .file => |x| break x,
            .quit => return,
        } else i + 1;
        if (out.failed()) return;
        if (stay and i == items.len) {
            var c = ask(&s, .end);
            while (c == .lines and !s.atEnd()) {
                fresh(c.lines);
                _ = show(&s, c.lines);
                c = ask(&s, .end);
            }
            switch (c) {
                .file => |x| i = x,
                else => return,
            }
        }
    }
}

// ── The prompt ──────────────────────────────────────────────────────────────

var current: usize = 0;
/// Where the last search started.
var saved: Place = .{};
var pattern: ?core.regex.Regex = null;
var last: struct { key: u8 = 0, count: ?usize = null } = .{};
var last_shell: []const u8 = "";
/// Bytes of the prompt on the screen, for terminals that cannot erase to the end.
var prompt_len: usize = 0;

fn erase() []const u8 {
    if (smart) return "\r\x1b[K";
    const n = @min(prompt_len, blanks.len - 2);
    prompt_len = 0;
    return if (n == 0) "\r" else blanks[blanks.len - 2 - n ..];
}
/// Enough blanks for a prompt between two returns, written from the second one on.
const blanks = "\r" ++ @as([254]u8, @splat(' ')) ++ "\r";

const What = enum { more, file, end };

fn prompt(s: *Source, what: What) void {
    var b: [600]u8 = undefined;
    var w: std.Io.Writer = .fixed(&b);
    if (smart) w.writeAll("\x1b[7m") catch {};
    w.writeAll("--More--") catch {};
    switch (what) {
        .file => w.print("(Next file: {s})", .{items[current].name[0..@min(items[current].name.len, 400)]}) catch {},
        .end => w.writeAll("(END)") catch {},
        .more => if (s.length) |n| if (n > 0)
            w.print("({d}%)", .{@min(@as(u128, s.at.offset) * 100 / n, 100)}) catch {},
    }
    if (hint) w.writeAll("[Press space to continue, 'q' to quit.]") catch {};
    if (smart) w.writeAll("\x1b[27m") catch {};
    out.write(w.buffered());
    prompt_len = w.end;
}

/// Replace the prompt with a message, which stays until the next key.
fn say(comptime fmt: []const u8, args: anytype) void {
    out.write(erase());
    const before = out.position();
    if (smart) out.write("\x1b[7m");
    out.print(fmt, args);
    if (smart) out.write("\x1b[27m");
    prompt_len = @intCast(out.position() - before);
}

fn tell(comptime fmt: []const u8, args: anytype) void {
    out.write(erase());
    const before = out.position();
    out.print(fmt, args);
    prompt_len = @intCast(out.position() - before);
}

/// Ask for commands until one shows something.
fn ask(s: *Source, what: What) Next {
    look();
    prompt(s, what);
    while (true) {
        var count: ?usize = null;
        const key = while (true) {
            const c = getKey() orelse return .quit;
            if (c < '0' or c > '9') break c;
            count = (count orelse 0) *| 10 +| (c - '0');
        };
        if (count == 0) count = null;
        if (key == '.') {
            if (last.key == 0) out.byte(7) else if (command(s, what, last.key, last.count, true)) |n| return n;
        } else {
            last = .{ .key = key, .count = count };
            if (command(s, what, key, count, false)) |n| return n;
        }
        if (out.failed()) return .quit;
    }
}

fn command(s: *Source, what: What, key: u8, count: ?usize, again: bool) ?Next {
    const k = count orelse 1;
    switch (key) {
        ' ', 'z' => {
            if (key == 'z') page = count orelse page;
            out.write(erase());
            return .{ .lines = count orelse page };
        },
        '\r', '\n' => {
            page = count orelse page;
            out.write(erase());
            return .{ .lines = k };
        },
        'd', 4 => {
            scroll = count orelse scroll;
            out.write(erase());
            return .{ .lines = scroll };
        },
        's', 'f', 6 => {
            const n = if (key == 's') k else k *| page;
            out.write(erase());
            if (!clean and !over) out.print("\n...skipping {d} line{s}\n", .{ n, if (n == 1) "" else "s" });
            s.skip(n);
            return .{ .lines = page };
        },
        'b', 2 => {
            out.write(erase());
            if (!clean and !over) out.print("...back {d} page{s}\n", .{ k, if (k == 1) "" else "s" });
            s.goTo(s.at.line -| (k +| 1) *| page -| 1);
            return .{ .lines = page };
        },
        '\'' => {
            out.write(erase());
            if (!clean and !over) out.write("\n***Back***\n\n");
            s.at = saved;
            return .{ .lines = page };
        },
        0x0c => {
            if (smart) out.write("\x1b[H\x1b[2J");
            s.at = top;
            return .{ .lines = page };
        },
        '=' => tell("{d}", .{s.at.line}),
        '/' => {
            if (!again) {
                const text = getLine('/') orelse {
                    out.write(erase());
                    prompt(s, what);
                    return null;
                };
                compile(text) catch return null;
            } else if (pattern == null) return null;
            if (search(s, k)) return .{ .lines = @max(page, 2) - 1 };
        },
        'n' => {
            if (pattern == null) {
                say("No previous regular expression", .{});
                return null;
            }
            tell("/", .{});
            if (search(s, k)) return .{ .lines = @max(page, 2) - 1 };
        },
        ':' => switch (getKey() orelse return .quit) {
            'f' => if (s.fd == 0) tell("[Not a file] line {d}", .{s.at.line}) else tell("\"{s}\" line {d}", .{ s.name, s.at.line }),
            'n' => {
                const to = if (current + 1 == items.len) items.len else @min(current +| k, items.len - 1);
                return jump(to, "");
            },
            'p' => return jump(current -| k, "back "),
            'q', 'Q' => return quit(),
            '!' => shell(s, what),
            else => {},
        },
        '!' => shell(s, what),
        'v' => edit(s, what),
        'h', '?' => {
            out.write(erase());
            out.write(keys);
            prompt(s, what);
        },
        'q', 'Q' => return quit(),
        else => {
            // Not worth repeating.
            last = .{};
            if (hint) say("[Press 'h' for instructions.]", .{});
        },
    }
    return null;
}

fn quit() Next {
    out.write(erase());
    return .quit;
}

fn jump(to: usize, comptime way: []const u8) Next {
    out.write(erase());
    if (to < items.len) out.print("\n...Skipping \n...Skipping " ++ way ++ "to file {s}\n\n", .{items[to].name});
    return .{ .file = to };
}

fn compile(text: []const u8) !void {
    const mem = gpa.dupe(u8, text) catch core.oom();
    pattern = core.regex.Regex.compile(gpa, mem, .{ .utf8 = core.utf8 }) catch |e| {
        say("Invalid regular expression: {s}", .{core.regex.message(e)});
        return e;
    };
}

/// Go to two lines before the k-th line that matches, or say that there is none and
/// stay.
fn search(s: *Source, k: usize) bool {
    const start = s.at;
    var before = [3]Place{ start, start, start };
    var left = k;
    var n: u64 = 0;
    while (s.line(s.at.offset, 1 << 28)) |text| {
        before = .{ before[1], before[2], s.at };
        n += 1;
        const matched = pattern.?.matches(std.mem.trimEnd(u8, text, "\n"));
        s.pass(text);
        if (!matched) continue;
        left -= 1;
        if (left > 0) continue;
        s.at = before[0];
        saved = start;
        if (n > 3 and !clean and !over) out.write("\n...skipping\n") else out.write(erase());
        return true;
    }
    s.at = start;
    say("Pattern not found", .{});
    return false;
}

// ── Other programs ──────────────────────────────────────────────────────────

fn shell(s: *Source, what: What) void {
    const typed = getLine('!') orelse {
        out.write(erase());
        prompt(s, what);
        return;
    };
    var text: std.ArrayListUnmanaged(u8) = .empty;
    var i: usize = 0;
    while (i < typed.len) : (i += 1) {
        const c = typed[i];
        const next = if (i + 1 < typed.len) typed[i + 1] else 0;
        const add: []const u8 = if (c == '\\' and (next == '%' or next == '!')) blk: {
            i += 1;
            break :blk typed[i..][0..1];
        } else if (c == '%' and s.fd != 0) quoted(s.name) else if (c == '!') last_shell else typed[i..][0..1];
        text.appendSlice(gpa, add) catch core.oom();
    }
    last_shell = text.items;
    out.byte('\n');
    spawn(&.{ core.getenv("SHELL") orelse "/bin/sh", "-c", last_shell });
    prompt(s, what);
}

/// A file name as one word of a shell command.
fn quoted(name: []const u8) []const u8 {
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "/._-+,:=@", c) == null) break else {} else return name;
    var b: std.ArrayListUnmanaged(u8) = .empty;
    b.append(core.arena, '\'') catch core.oom();
    for (name) |c| b.appendSlice(core.arena, if (c == '\'') "'\\''" else &.{c}) catch core.oom();
    b.append(core.arena, '\'') catch core.oom();
    return b.items;
}

fn edit(s: *Source, what: What) void {
    if (s.fd == 0) {
        out.byte(7);
        return;
    }
    const editor = core.getenv("VISUAL") orelse core.getenv("EDITOR") orelse "vi";
    const half = (@max(size.rows, 2)) / 2;
    const line = @max(s.at.line -| half, 1);
    out.write(erase());
    // The variable can hold options as well, so a shell takes it apart.
    spawn(&.{
        "/bin/sh",                                                           "-c",
        std.mem.concat(core.arena, u8, &.{ editor, " \"$@\"" }) catch core.oom(), "sh",
        std.fmt.allocPrint(core.arena, "+{d}", .{line}) catch core.oom(),    s.name,
    });
    prompt(s, what);
}

/// Run a program with the terminal as it was before.
fn spawn(args: []const []const u8) void {
    out.flush();
    host.setTerminal(tty, &before_us, true) catch {};
    if (sys.fork()) |pid| {
        if (pid == 0) {
            sys.dup2(tty, 0) catch sys.exit(126);
            const e = core.proc.exec(args, core.environ);
            core.fail(e, "cannot run {s}", .{args[0]});
            sys.exit(core.proc.execStatus(e));
        }
        inline for (stopping) |g| sys.onSignal(core.proc.sig(g), .ignore) catch {};
        _ = sys.wait(pid, .{}, false) catch {};
    } else |e| core.fail(e, "cannot fork", .{});
    signals();
    host.setTerminal(tty, &ours, true) catch {};
    out.write("------------------------\n");
}

// ── The terminal ────────────────────────────────────────────────────────────

/// Where keys come from.
var tty: sys.fd_t = 2;
var before_us: host.Terminal = .{};
var ours: host.Terminal = .{};
var waiting = false;

const icanon: u32 = if (sys.is_linux) 2 else 0x100;
const echo: u32 = 8;
const min_index = if (sys.is_linux) 6 else 16;
const time_index = if (sys.is_linux) 5 else 17;

const stopping = .{ "INT", "QUIT", "TSTP" };

/// Prepare the terminal for single keys. False if there is none to read them from.
fn terminalStart() bool {
    tty = sys.open("/dev/tty", .{ .mode = .rw }) catch 2;
    before_us = host.getTerminal(tty) catch return false;
    const term = core.getenv("TERM") orelse "dumb";
    smart = !std.mem.eql(u8, term, "dumb") and term.len > 0;
    ours = before_us;
    ours.local &= ~(icanon | echo);
    ours.cc[min_index] = 1;
    ours.cc[time_index] = 0;
    signals();
    host.setTerminal(tty, &ours, true) catch return false;
    return true;
}

fn terminalEnd() void {
    out.flush();
    host.setTerminal(tty, &before_us, true) catch {};
}

fn look() void {
    if (sys.winsize(1)) |x| {
        if (x.rows > 0) size.rows = x.rows;
        if (x.cols > 0) size.cols = x.cols;
    }
}

fn signals() void {
    sys.onSignal(core.proc.sig("INT"), .{ .call = &onEnd }) catch {};
    sys.onSignal(core.proc.sig("TERM"), .{ .call = &onEnd }) catch {};
    sys.onSignal(core.proc.sig("HUP"), .{ .call = &onEnd }) catch {};
    sys.onSignal(core.proc.sig("QUIT"), .{ .call = &onQuit }) catch {};
    sys.onSignal(core.proc.sig("TSTP"), .{ .call = &onStop }) catch {};
    sys.onSignal(core.proc.sig("CONT"), .{ .call = &onContinue }) catch {};
}

// The handlers use system calls only: no buffer or memory that may be half changed.

fn onEnd(sig: c_int) callconv(.c) void {
    sys.writeAll(1, if (smart) "\r\x1b[K" else "\n") catch {};
    host.setTerminal(tty, &before_us, false) catch {};
    if (sig == core.proc.sig("INT")) sys.exit(0);
    // End by the signal itself, once this returns, so that a waiting program sees it.
    sys.onSignal(@intCast(sig), .default) catch {};
    sys.kill(sys.getpid(), @intCast(sig)) catch sys.exit(@intCast(128 + sig));
}

fn onQuit(_: c_int) callconv(.c) void {
    if (waiting) sys.writeAll(1, "[Use q or Q to quit]") catch {};
}

/// Give the terminal back, then stop as the signal wants once this returns.
fn onStop(sig: c_int) callconv(.c) void {
    host.setTerminal(tty, &before_us, false) catch {};
    sys.onSignal(@intCast(sig), .default) catch {};
    sys.kill(sys.getpid(), @intCast(sig)) catch {};
}

fn onContinue(_: c_int) callconv(.c) void {
    sys.onSignal(core.proc.sig("TSTP"), .{ .call = &onStop }) catch {};
    host.setTerminal(tty, &ours, false) catch {};
    if (waiting) sys.writeAll(1, "--More--") catch {};
}

/// The next key, or null when there will be none.
fn getKey() ?u8 {
    out.flush();
    var b: [1]u8 = undefined;
    waiting = true;
    defer waiting = false;
    const n = sys.read(tty, &b) catch return null;
    return if (n == 1) b[0] else null;
}

/// A line typed after `mark` in the place of the prompt. Null if it was given up.
fn getLine(comptime mark: u8) ?[]const u8 {
    tell(&.{mark}, .{});
    var b: std.ArrayListUnmanaged(u8) = .empty;
    while (true) {
        const c = getKey() orelse return null;
        if (c == '\r' or c == '\n') return b.items;
        if (c == before_us.cc[erase_index] or c == 8 or c == 0x7f) {
            if (b.items.len == 0) return null;
            // A whole character.
            var n = b.items.len - 1;
            while (core.utf8 and n > 0 and b.items[n] & 0xc0 == 0x80) n -= 1;
            b.items.len = n;
        } else if (c == before_us.cc[kill_index]) {
            b.items.len = 0;
        } else if (c >= 0x20 or c == '\t') {
            b.append(gpa, c) catch core.oom();
            out.byte(c);
            prompt_len += 1;
            continue;
        } else continue;
        tell(&.{mark}, .{});
        out.write(b.items);
        prompt_len += b.items.len;
    }
}
const erase_index = if (sys.is_linux) 2 else 3;
const kill_index = if (sys.is_linux) 3 else 5;
