//! zwc - count lines, words, characters and bytes, as GNU wc does.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const text = core.text;

pub const std_options = core.std_options;

const help =
    \\Usage: zwc [OPTION]... [FILE]...
    \\  or:  zwc [OPTION]... --files0-from=F
    \\Print newline, word, and byte counts for each FILE, and a total line if more
    \\than one FILE is specified. A word is a nonempty sequence of non white space
    \\delimited by white space characters or by start or end of input.
    \\
    \\With no FILE, or when FILE is -, read standard input.
    \\
    \\The options below select which counts are printed, always in this order:
    \\newline, word, character, byte, maximum line length.
    \\
    \\  -c, --bytes            print the byte counts
    \\  -m, --chars            print the character counts
    \\  -l, --lines            print the newline counts
    \\      --files0-from=F    read input from the files specified by NUL-terminated
    \\                           names in file F; if F is -, read names from
    \\                           standard input
    \\  -L, --max-line-length  print the maximum display width
    \\  -w, --words            print the word counts
    \\      --total=WHEN       when to print a line with total counts:
    \\                           auto, always, only or never
    \\      --help             display this help and exit
    \\      --version          output version information and exit
    \\
;

pub fn main(i: core.Init) u8 {
    return core.start(i, "zwc", help, run);
}

const O = enum { bytes, chars, lines, files, width, words, total, help, version };
const P = core.opts.Parser(O);
const options = [_]P.Opt{
    .{ .id = .bytes, .s = 'c', .l = "bytes" },
    .{ .id = .chars, .s = 'm', .l = "chars" },
    .{ .id = .lines, .s = 'l', .l = "lines" },
    .{ .id = .files, .l = "files0-from", .arg = .required },
    .{ .id = .width, .s = 'L', .l = "max-line-length" },
    .{ .id = .words, .s = 'w', .l = "words" },
    .{ .id = .total, .l = "total", .arg = .required },
    .{ .id = .help, .l = "help" },
    .{ .id = .version, .l = "version" },
};

const Total = enum { auto, always, only, never };

const Counts = struct {
    lines: u64 = 0,
    words: u64 = 0,
    chars: u64 = 0,
    bytes: u64 = 0,
    width: u64 = 0,
};

/// Which counts to print.
const Show = struct {
    lines: bool = false,
    words: bool = false,
    chars: bool = false,
    bytes: bool = false,
    width: bool = false,

    fn number(s: Show) usize {
        return @as(usize, @intFromBool(s.lines)) + @intFromBool(s.words) + @intFromBool(s.chars) + @intFromBool(s.bytes) + @intFromBool(s.width);
    }
};

var show: Show = .{};
var digits: usize = 1;
var status: u8 = 0;
/// No-break spaces separate words, unless POSIXLY_CORRECT is set.
var nbsp_splits = true;
var buf: [131072]u8 = undefined;

fn run(args: []const []const u8) u8 {
    var total: Total = .auto;
    var list: ?[]const u8 = null;
    var p: P = .init(args, &options);
    while (p.next()) |o| switch (o.id) {
        .bytes => show.bytes = true,
        .chars => show.chars = true,
        .lines => show.lines = true,
        .files => list = o.value.?,
        .width => show.width = true,
        .words => show.words = true,
        .total => total = core.opts.choice(Total, "--total", o.value.?, &.{
            .{ "auto", .auto }, .{ "always", .always }, .{ "only", .only }, .{ "never", .never },
        }, 1),
        .help => core.help(),
        .version => core.version(),
    };
    if (show.number() == 0) show = .{ .lines = true, .words = true, .bytes = true };
    nbsp_splits = core.getenv("POSIXLY_CORRECT") == null;

    var sum: Counts = .{};
    var files: u64 = 0;
    const operands = p.operands.items;
    if (list) |f| {
        if (operands.len > 0) {
            core.warn("extra operand {f}", .{core.q(operands[0])});
            core.errOut().write("file operands cannot be combined with --files0-from\n");
            core.usage(1);
        }
        listed(f, &sum, &files, total);
    } else if (operands.len == 0) {
        files = 1;
        if (total != .only) digits = if (show.number() == 1) 1 else widthFor(&.{"-"});
        one("-", null, &sum, total);
    } else {
        files = operands.len;
        if (total != .only) digits = widthFor(operands);
        for (operands) |f| one(f, f, &sum, total);
    }
    const wanted = switch (total) {
        .auto => files > 1,
        .always, .only => true,
        .never => false,
    };
    if (wanted) print(sum, if (total == .only) null else "total");
    return status;
}

/// Files named in a file. They are taken as they come when the list is a stream,
/// so the columns can be lined up only for a list that is a small file.
fn listed(from: []const u8, sum: *Counts, files: *u64, total: Total) void {
    const std_in = std.mem.eql(u8, from, "-");
    const fd = if (std_in) 0 else sys.open(from, .{}) catch |e| core.dieErr(1, e, "cannot open {f} for reading", .{core.qa(from)});
    var names: core.input.Lines = .init(fd, 0);
    var known: ?std.ArrayListUnmanaged([]const u8) = null;
    const small = if (sys.fstat(fd)) |st| st.isReg() and st.size <= 10 << 20 else |_| false;
    if (small) {
        known = .empty;
        while (names.next() catch |e| readFailed(e, from)) |l| known.?.append(core.arena, core.dupe(l.text)) catch core.oom();
        if (total != .only and known.?.items.len > 0) digits = widthFor(known.?.items);
    }
    var i: u64 = 0;
    while (true) {
        const name = if (known) |k| (if (i < k.items.len) k.items[@intCast(i)] else break) else (names.next() catch |e| readFailed(e, from) orelse break).text;
        i += 1;
        files.* += 1;
        if (std_in and std.mem.eql(u8, name, "-")) {
            core.warn("when reading file names from stdin, no file name of {f} allowed", .{core.qa(name)});
            status = 1;
            continue;
        }
        if (name.len == 0) {
            core.warn("{f}:{d}: invalid zero-length file name", .{ core.qf(from), i });
            status = 1;
            continue;
        }
        one(name, name, sum, total);
    }
}

fn readFailed(e: sys.Error, from: []const u8) noreturn {
    core.dieErr(1, e, "{f}: read error", .{core.qf(from)});
}

/// Columns needed for the counts of these files, judged by their sizes. Files that
/// are not regular get seven, and a single count of a single file gets one.
fn widthFor(names: []const []const u8) usize {
    if (names.len == 1 and show.number() == 1) return 1;
    var least: usize = 1;
    var size: u64 = 0;
    for (names) |n| {
        const st = (if (std.mem.eql(u8, n, "-")) sys.fstat(0) else sys.stat(n)) catch continue;
        if (st.isReg()) size +|= @intCast(st.size) else least = 7;
    }
    var n: usize = 1;
    while (size >= 10) : (size /= 10) n += 1;
    return @max(n, least);
}

fn one(name: []const u8, title: ?[]const u8, sum: *Counts, total: Total) void {
    const std_in = std.mem.eql(u8, name, "-");
    const fd = if (std_in) 0 else sys.open(name, .{}) catch |e| {
        core.fail(e, "{f}", .{core.qf(name)});
        status = 1;
        return;
    };
    defer if (!std_in) sys.close(fd);
    var c: Counts = .{};
    count(fd, &c) catch |e| {
        core.fail(e, "{f}", .{core.qf(if (title == null) "standard input" else name)});
        status = 1;
    };
    if (total != .only) print(c, title);
    sum.lines +|= c.lines;
    sum.words +|= c.words;
    sum.chars +|= c.chars;
    sum.bytes +|= c.bytes;
    sum.width = @max(sum.width, c.width);
}

fn print(c: Counts, title: ?[]const u8) void {
    const out = core.out;
    var first = true;
    inline for (.{ "lines", "words", "chars", "bytes", "width" }) |f| if (@field(show, f)) {
        if (!first) out.byte(' ');
        first = false;
        var b: [20]u8 = undefined;
        out.right(std.fmt.bufPrint(&b, "{d}", .{@field(c, f)}) catch unreachable, digits);
    };
    if (title) |t| {
        out.byte(' ');
        if (std.mem.indexOfScalar(u8, t, '\n') != null) out.print("{f}", .{core.qf(t)}) else out.write(t);
    }
    out.byte('\n');
    out.flush();
}

fn count(fd: sys.fd_t, c: *Counts) sys.Error!void {
    const chars_are_bytes = !core.utf8;
    const need_chars = show.chars and !chars_are_bytes;
    defer if (chars_are_bytes) {
        c.chars = c.bytes;
    };
    if (!show.lines and !show.words and !need_chars and !show.width) return bytes(fd, c);
    sys.adviseSequential(fd);
    if (show.width or need_chars or (show.words and core.utf8)) return if (core.utf8) characters(fd, c) else single(fd, c);
    // Words go on over the end of a block.
    var inside = false;
    while (true) {
        const n = try sys.read(fd, &buf);
        if (n == 0) return;
        c.bytes += n;
        if (show.lines) c.lines += text.count(buf[0..n], '\n');
        if (show.words) c.words += words(buf[0..n], &inside);
    }
}

/// The size of a file is known without reading most of it.
fn bytes(fd: sys.fd_t, c: *Counts) sys.Error!void {
    c.bytes = skipMost(fd);
    while (true) {
        const n = try sys.read(fd, &buf);
        if (n == 0) return;
        c.bytes += n;
    }
}

/// Move near the end of a regular file and return how far that was. Files the
/// kernel makes up can claim to have a page, or nothing, so the last part of any
/// file is left to be read.
fn skipMost(fd: sys.fd_t) u64 {
    const st = sys.fstat(fd) catch return 0;
    if (!st.isReg()) return 0;
    const at = sys.seek(fd, 0, .cur) catch return 0;
    const size: u64 = @intCast(st.size);
    if (size <= at + buf.len) return 0;
    const to = size - buf.len;
    _ = sys.seek(fd, @intCast(to), .set) catch return 0;
    return to - at;
}

const width = 64;
const V = @Vector(width, u8);

fn all(c: u8) V {
    return @splat(c);
}

/// Bits of the white space bytes.
inline fn spaces(v: V) u64 {
    const blank: u64 = @bitCast(v == all(' '));
    const control: u64 = @bitCast(v -% all(9) < all(5));
    if (core.utf8 or !nbsp_splits) return blank | control;
    // As in GNU, a no-break space of Latin-1 is one outside UTF-8.
    return blank | control | @as(u64, @bitCast(v == all(0xa0)));
}

inline fn isSpace(b: u8) bool {
    return b == ' ' or b -% 9 < 5 or (b == 0xa0 and nbsp_splits and !core.utf8);
}

/// Count the starts of words of single bytes.
fn words(s: []const u8, inside: *bool) u64 {
    var n: u64 = 0;
    var i: usize = 0;
    var before: u64 = @intFromBool(inside.*);
    while (i + width <= s.len) : (i += width) {
        const w = ~spaces(s[i..][0..width].*);
        n += @popCount(w & ~(w << 1 | before));
        before = w >> 63;
    }
    var in = before != 0;
    for (s[i..]) |b| {
        const w = !isSpace(b);
        n += @intFromBool(w and !in);
        in = w;
    }
    inside.* = in;
    return n;
}

/// Position on a line, and the longest line.
const Line = struct {
    at: u64 = 0,
    longest: u64 = 0,

    fn end(l: *Line) void {
        l.longest = @max(l.longest, l.at);
        l.at = 0;
    }
};

/// Everything for text of single bytes, with line lengths.
fn single(fd: sys.fd_t, c: *Counts) sys.Error!void {
    var inside = false;
    var line: Line = .{};
    while (true) {
        const n = try sys.read(fd, &buf);
        if (n == 0) break;
        c.bytes += n;
        c.lines += text.count(buf[0..n], '\n');
        c.words += words(buf[0..n], &inside);
        for (buf[0..n]) |b| step(&line, b);
    }
    line.end();
    c.width = line.longest;
}

inline fn step(line: *Line, b: u8) void {
    switch (b) {
        '\n', '\r', 0x0c => line.end(),
        '\t' => line.at += 8 - line.at % 8,
        else => line.at += @intFromBool(b >= 0x20 and b < 0x7f),
    }
}

/// Everything for UTF-8 text. Bytes that are not valid are parts of words, but no
/// characters.
fn characters(fd: sys.fd_t, c: *Counts) sys.Error!void {
    var inside = false;
    var line: Line = .{};
    var have: usize = 0; // start of a character whose rest is still to be read
    while (true) {
        const got = try sys.read(fd, buf[have..]);
        c.bytes += got;
        const s = buf[0 .. have + got];
        have = 0;
        if (s.len == 0) break;
        var i: usize = 0;
        while (i < s.len) {
            // Blocks of plain ASCII need no decoding.
            if (i + width <= s.len) {
                const v: V = s[i..][0..width].*;
                if (@reduce(.Max, v) < 0x80) {
                    const w = ~spaces(v);
                    c.words += @popCount(w & ~(w << 1 | @intFromBool(inside)));
                    inside = w >> 63 != 0;
                    c.lines += @popCount(@as(u64, @bitCast(v == all('\n'))));
                    c.chars += width;
                    if (show.width) for (s[i..][0..width]) |b| step(&line, b);
                    i += width;
                    continue;
                }
            }
            const end = @min(i + width, s.len);
            while (i < end) {
                const b = s[i];
                if (b < 0x80) {
                    const w = !isSpace(b);
                    c.words += @intFromBool(w and !inside);
                    inside = w;
                    c.lines += @intFromBool(b == '\n');
                    c.chars += 1;
                    if (show.width) step(&line, b);
                    i += 1;
                    continue;
                }
                if (text.decode(s[i..])) |x| {
                    const w = !splits(x.cp);
                    c.words += @intFromBool(w and !inside);
                    inside = w;
                    c.chars += 1;
                    if (show.width) line.at += text.width.of(x.cp);
                    i += x.len;
                    continue;
                }
                if (got > 0 and s.len - i < 4 and text.unfinished(s[i..])) break;
                c.words += @intFromBool(!inside);
                inside = true;
                i += 1;
            }
            if (i < end) break;
        }
        have = s.len - i;
        std.mem.copyForwards(u8, buf[0..have], s[i..]);
        if (got == 0) break;
    }
    line.end();
    c.width = line.longest;
}

fn splits(c: u21) bool {
    return switch (c) {
        0x1680, 0x2000...0x2006, 0x2008...0x200a, 0x2028, 0x2029, 0x205f, 0x3000 => true,
        0xa0, 0x2007, 0x202f, 0x2060 => nbsp_splits,
        else => false,
    };
}
