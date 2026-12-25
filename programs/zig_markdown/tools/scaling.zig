//! Looks for input that takes more than its share of time: scaling SECONDS SEED
//!
//! First the patterns below, at four sizes. Then random pieces of syntax, each repeated to
//! a long document, for SECONDS. Prints what took long per byte, and fails if a pattern
//! takes much more per byte when it is longer.

const std = @import("std");
const md = @import("markdown");

const Pattern = struct { []const u8, []const u8, []const u8, []const u8, []const u8 };

/// Name, what comes first, what is repeated, what is in the middle, what is repeated then.
const patterns = [_]Pattern{
    // Of cmark's and cmark-gfm's test/pathological_tests.py.
    .{ "nested strong emph", "", "*a **a ", "b", " a** a*" },
    .{ "emph closers with no openers", "", "a_ ", "", "" },
    .{ "emph openers with no closers", "", "_a ", "", "" },
    .{ "link closers with no openers", "", "a]", "", "" },
    .{ "link openers with no closers", "", "[a", "", "" },
    .{ "mismatched openers and closers", "", "*a_ ", "", "" },
    .{ "issue 389", "", "*a ", "", "_a*_ " },
    .{ "openers and closers multiple of 3", "a**b", "c* ", "", "" },
    .{ "link openers and emph closers", "", "[ a_", "", "" },
    .{ "[ (](", "", "[ (](", "", "" },
    .{ "![[]()", "", "![[]()", "", "" },
    .{ "nested brackets", "", "[", "a", "]" },
    .{ "nested block quotes", "", "> ", "a", "" },
    .{ "unclosed links A", "", "[a](<b", "", "" },
    .{ "unclosed links B", "", "[a](b", "", "" },
    .{ "unclosed <!--", "</", "<!--", "", "" },
    .{ "empty lines in nested lists", "", "- ", "x", "\n" },
    .{ "the same in a quote", "> ", "- ", "x\n", ">\n" },
    .{ "emph in deep quote", "", ">", "", "a*" },
    .{ "nested inlines", "", "*", "a", "*" },
    .{ "tables", "", "aaa\rbbb\n-\x0b\n", "", "" },
    // Others.
    .{ "lazy lines in deep quote", "", ">", "a\n", "a\n" },
    .{ "blank lines in deep quote", "", ">", "a\n", "\n" },
    .{ "indented lines in deep list", "", "- ", "a\n", "      b\n\n" },
    .{ "spaces in deep list", "", "- ", "a\n", " " },
    .{ "items or a rule", "", "* ", "a", "" },
    .{ "two kinds of items or a rule", "", "* - ", "a", "" },
    .{ "wide table, short rows", "", "|a", "\n", "" },
    .{ "nested links", "", "[", "a", "](b)" },
    .{ "nested images", "", "![", "a", "](b)" },
    .{ "links in open brackets", "", "[", "", "[a](b)" },
    .{ "references", "[a]: b\n\n", "[a]", "", "" },
    .{ "definitions", "", "[a]: b\n", "", "[a]" },
    .{ "definitions with open titles", "", "[a]: b \"c\n", "", "" },
    .{ "definitions with open titles 2", "", "[a]: b\n(c\n", "", "" },
    .{ "open titles", "", "[a](b \"c", "", "" },
    .{ "open titles 2", "", "[a](b 'c", "\"", "[a](b \"c" },
    .{ "escaped parentheses", "", "[a](b\\(", "", "" },
    .{ "attributes", "", "<a b=\"", "", "" },
    .{ "attributes 2", "", " a=\"<a a=' a=\"'", "", "" },
    .{ "open tags", "", "<a b ", "", "" },
    .{ "<?", "", "<?", "", "" },
    .{ "<!A", "", "<!A", "", "" },
    .{ "<![CDATA[", "", "a<![CDATA[", "", "" },
    .{ "raw elements", "<div>\n", "<b>", "", "</i>" },
    .{ "nested raw elements", "<div>\n", "<b><i>", "", "</b>" },
    .{ "raw scripts", "<div>\n", "<script></", "", "" },
    .{ "hosts", "", "www._", "", "" },
    .{ "hosts 2", "", "www.a._._", "", "" },
    .{ "addresses", "", "http://a.b)", "", "" },
    .{ "closing parentheses", "http://a.b", ")", "", "" },
    .{ "mail", "", "a@", "", "" },
    .{ "mail 2", "", "a.b_", "@", "a_b." },
    .{ "colons in a bracket", "[", "http://a_b_", "", "" },
    .{ "references of characters", "", "&a", "", ";" },
    .{ "tildes", "", "~a ", "", "a~~ " },
    .{ "setext", "", "a\n", "", "=\n=\n" },
    .{ "pipes", "", "a|\n-|-\n", "", "" },
    .{ "marks", "", "a\u{301}", "", "" },
    .{ "wide characters", "", "中", "", "" },
    .{ "references to one footnote", "[^a]: b\n\n", "[^a]", "", "" },
    .{ "footnotes in each other", "", "[^a]: ", "", "" },
    .{ "footnotes of one label", "", "[^a]: b\n", "", "[^a]" },
    .{ "footnotes that do not end", "", "[^a", "", "]" },
    .{ "emphasis in footnotes", "[^a]: b\n\n", "[^*a", "", "*]" },
    .{ "right to left", "", "\u{5d0}|", "", "" },
};

const pieces = [_][]const u8{
    "a",  " ",    "\n",  "\n\n", "*",  "**",  "_",    "`",    "``",  "~", "~~",    "[",       "]",    "(",       ")",  "![",  "](",   "]: ",   "[a]",
    "<",  ">",    "> ",  "- ",   "* ", "1. ", "\t",   "    ", "---", "#", "\"",    "'",       "\\",   "&",       ";",  "|",   "|-|",  "-|-\n", "<a ",
    "b=", "<!--", "-->", "<?",   "/",  ":",   "www.", "@",    ".",   "=", "```\n", "<div>\n", "[ ] ", "http://", "</", "<!A", "\n- ", "\n> ",
    "é",
    "[^a]", "[^b]", "\n[^a]: ", "\n    ",
};

fn now() u64 {
    var t: std.posix.timespec = undefined;
    _ = std.posix.system.clock_gettime(.MONOTONIC, &t);
    return @as(u64, @intCast(t.sec)) * std.time.ns_per_s + @as(u64, @intCast(t.nsec));
}

const Times = struct { parse: u64 = std.math.maxInt(u64), html: u64 = std.math.maxInt(u64), terminal: u64 = std.math.maxInt(u64), out: usize = 0 };

fn measure(gpa: std.mem.Allocator, s: []const u8, runs: usize) !Times {
    var t: Times = .{};
    for (0..runs) |_| {
        const a = now();
        var doc = try md.parse(gpa, s, .github);
        defer doc.deinit();
        const b = now();
        var buffer: [4096]u8 = undefined;
        var w: std.Io.Writer.Discarding = .init(&buffer);
        try md.html.render(&doc, &w.writer, .{ .raw_html = .sanitize });
        const c = now();
        t.out = w.fullCount();
        try md.terminal.render(&doc, gpa, &w.writer, .{ .styles = true });
        try md.text.render(&doc, &w.writer);
        const d = now();
        t.parse = @min(t.parse, b - a);
        t.html = @min(t.html, c - b);
        t.terminal = @min(t.terminal, d - c);
    }
    return t;
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = std.heap.smp_allocator;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const seconds = try std.fmt.parseInt(u64, args[1], 10);
    var prng: std.Random.DefaultPrng = .init(try std.fmt.parseInt(u64, args[2], 10));
    const random = prng.random();
    var buffer: [4096]u8 = undefined;
    var file = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const out = &file.interface;
    var bad: usize = 0;
    var s: std.ArrayList(u8) = .empty;
    defer s.deinit(gpa);

    const sizes = [_]usize{ 1 << 15, 1 << 17, 1 << 19, 1 << 21 };
    try out.print("ns per byte at 32 KiB, 128 KiB, 512 KiB and 2 MiB: parse; HTML; terminal and text; bytes of HTML per byte\n", .{});
    for (patterns) |p| {
        var rate: [3][sizes.len]f64 = undefined;
        var size: f64 = 0;
        for (sizes, 0..) |n, i| {
            s.clearRetainingCapacity();
            try s.appendSlice(gpa, p[1]);
            while (s.items.len < n / 2 or (p[4].len == 0 and s.items.len < n)) try s.appendSlice(gpa, p[2]);
            const table = std.mem.eql(u8, p[0], "wide table, short rows");
            if (table) {
                try s.append(gpa, '\n');
                while (s.items.len < n) try s.appendSlice(gpa, "|-");
                try s.append(gpa, '\n');
                while (s.items.len < 2 * n) try s.appendSlice(gpa, "b\n");
            }
            try s.appendSlice(gpa, p[3]);
            while (s.items.len < n) try s.appendSlice(gpa, p[4]);
            const t = try measure(gpa, s.items, if (i < 2) 5 else 2);
            const len: f64 = @floatFromInt(s.items.len);
            for ([_]u64{ t.parse, t.html, t.terminal }, 0..) |x, k| rate[k][i] = @as(f64, @floatFromInt(x)) / len;
            size = @as(f64, @floatFromInt(t.out)) / len;
        }
        var slow = false;
        for (rate) |r| slow = slow or (r[3] > 4 * r[0] + 20) or size > 100;
        if (slow) bad += 1;
        try out.print("{s} {s:<34}", .{ if (slow) "SLOW" else "ok  ", p[0] });
        for (rate) |r| try out.print(" {d:6.1} {d:6.1} {d:6.1} {d:6.1};", .{ r[0], r[1], r[2], r[3] });
        try out.print(" {d:.1}\n", .{size});
        try out.flush();
    }

    const start = now();
    var tried: usize = 0;
    var worst: f64 = 0;
    while (now() - start < seconds * std.time.ns_per_s) {
        // One to three pieces of syntax before the middle, and as many after it.
        var unit: [2][64]u8 = undefined;
        var len: [2]usize = .{ 0, 0 };
        for (0..2) |k| for (0..random.intRangeAtMost(usize, 1, 5)) |_| {
            const x = pieces[random.uintLessThan(usize, pieces.len)];
            if (len[k] + x.len > 64) break;
            @memcpy(unit[k][len[k]..][0..x.len], x);
            len[k] += x.len;
        };
        s.clearRetainingCapacity();
        while (s.items.len < 100_000) try s.appendSlice(gpa, unit[0][0..len[0]]);
        while (s.items.len < 200_000) try s.appendSlice(gpa, unit[1][0..len[1]]);
        tried += 1;
        var t = try measure(gpa, s.items, 1);
        const limit = 200_000 * 1000;
        if (t.parse + t.html + t.terminal > limit) t = try measure(gpa, s.items, 3);
        const total = t.parse + t.html + t.terminal;
        worst = @max(worst, @as(f64, @floatFromInt(total)) / 200_000);
        if (total > limit) {
            bad += 1;
            if (bad < 30) try out.print("SLOW \"{f}\" then \"{f}\": {d} {d} {d} ns per byte\n", .{
                std.ascii.hexEscape(unit[0][0..len[0]], .lower), std.ascii.hexEscape(unit[1][0..len[1]], .lower), t.parse / 200_000, t.html / 200_000, t.terminal / 200_000,
            });
        }
    }
    try out.print("{d} random patterns, at most {d:.0} ns per byte; {d} slow\n", .{ tried, worst, bad });
    try out.flush();
    return @intFromBool(bad > 0);
}
