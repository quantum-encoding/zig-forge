const std = @import("std");
const md = @import("markdown");
const check = @import("check");
const guard = @import("guard");
const recorded = @import("recorded.zig");
const testing = std.testing;
const gpa = testing.allocator;

const unsafe: md.html.Options = .{ .raw_html = .keep, .any_scheme = true };

fn expectHtml(source: []const u8, options: md.Options, output: md.html.Options, want: []const u8) !void {
    const got = try md.toHtml(gpa, source, options, output);
    defer gpa.free(got);
    testing.expectEqualStrings(want, got) catch |e| {
        std.debug.print("source: {s}\n", .{source});
        return e;
    };
}

test "the same as cmark and cmark-gfm" {
    for (recorded.cases) |c| {
        const output: md.html.Options = .{ .raw_html = if (c.gfm) .filter else .keep, .any_scheme = true, .merge_strong = c.gfm };
        try expectHtml(c.source, if (c.github) .github else if (c.gfm) .gfm else .commonmark, output, c.html);
    }
}

test "line endings make no difference" {
    for (recorded.cases) |c| {
        const output: md.html.Options = .{ .raw_html = if (c.gfm) .filter else .keep, .any_scheme = true, .merge_strong = c.gfm };
        for ([_][]const u8{ "\r\n", "\r" }) |end| {
            const s = try std.mem.replaceOwned(u8, gpa, c.source, "\n", end);
            defer gpa.free(s);
            try expectHtml(s, if (c.github) .github else if (c.gfm) .gfm else .commonmark, output, c.html);
        }
    }
}

// Where cmark or cmark-gfm answer something else. The specification is quoted.
test "as specified, though not as cmark" {
    const cm: md.Options = .commonmark;
    // "A list item can begin with at most one blank line."
    try expectHtml("-\n  \n  b", cm, unsafe, "<ul>\n<li></li>\n</ul>\n<p>b</p>\n");
    // "...a string of characters not including the string ?>, and the string ?>."
    try expectHtml("a <???>", cm, unsafe, "<p>a <???></p>\n");
    // "...the string <!--, a string of characters not including the string -->, and..."
    try expectHtml("a <!----->", cm, unsafe, "<p>a <!-----></p>\n");
    // "The paragraph's raw content is formed by ... removing initial and final spaces or tabs."
    try expectHtml("> `a\n `", cm, unsafe, "<blockquote>\n<p><code>a </code></p>\n</blockquote>\n");
    // "...directly contain two block-level elements with a blank line between them."
    try expectHtml("- ***\n\n  a", cm, unsafe, "<ul>\n<li>\n<hr />\n<p>a</p>\n</li>\n</ul>\n");
    // "...a title ... No further character may occur."
    try expectHtml("[a]: b\n't' [a]", cm, unsafe, "<p>'t' <a href=\"b\">a</a></p>\n");
    // "The backtick string that closes has the same length."
    try expectHtml("`>``<``]``*``", cm, unsafe, "<p>`&gt;<code>&lt;</code>]<code>*</code></p>\n");
    // "Links may not contain other links, at any level of nesting."
    try expectHtml("[[a](b)[]](c)", cm, unsafe, "<p>[<a href=\"b\">a</a>[]](c)</p>\n");
    // "Any ASCII punctuation character may be backslash-escaped."
    try expectHtml("[a](\\&#5;)", cm, unsafe, "<p><a href=\"&amp;#5;\">a</a></p>\n");
    // "...not end with - or _", and digits are not excluded.
    try expectHtml("a@b.c1", .gfm, unsafe, "<p><a href=\"mailto:a@b.c1\">a@b.c1</a></p>\n");
    // "...a matching pair of one or two tildes": the lengths have to be equal.
    try expectHtml("~~a~ b~~", .gfm, unsafe, "<p><del>a~ b</del></p>\n");
    // "The resource can contain all alphanumeric characters, as well as @ and .": no others.
    try expectHtml("xmpp:a@b.c/d_e", .gfm, unsafe, "<p><a href=\"xmpp:a@b.c/d\">xmpp:a@b.c/d</a>_e</p>\n");
    try expectHtml("- - [ ] a", .gfm, unsafe, "<ul>\n<li>\n<ul>\n<li><input type=\"checkbox\" disabled=\"\" /> a</li>\n</ul>\n</li>\n</ul>\n");
}

test "what is not text is replaced" {
    try expectHtml("a\x00b\xff\xe2\x80c\xed\xa0\x80\n", .gfm, .{}, "<p>a\u{fffd}b\u{fffd}\u{fffd}\u{fffd}c\u{fffd}\u{fffd}\u{fffd}</p>\n");
    try expectHtml("```\x00\n\x00\t\xff\n```\n", .gfm, .{}, "<pre><code class=\"language-\u{fffd}\">\u{fffd}\t\u{fffd}\n</code></pre>\n");
    try expectHtml("", .gfm, .{}, "");
    try expectHtml("\u{feff}", .gfm, .{}, "");
    try expectHtml("\n \n\t\n", .gfm, .{}, "");
}

test "links are safe unless asked otherwise" {
    try expectHtml("[a](javascript:x) ![b](data:text/html,x) [c](JAVA&#115;cript&colon;x)", .gfm, .{}, "<p><a href=\"\">a</a> <img src=\"\" alt=\"b\" /> <a href=\"\">c</a></p>\n");
    try expectHtml("<javascript:x> <file:///etc/passwd>", .gfm, .{}, "<p><a href=\"\">javascript:x</a> <a href=\"\">file:///etc/passwd</a></p>\n");
    try expectHtml("[a](javascript:x)", .gfm, .{ .any_scheme = true }, "<p><a href=\"javascript:x\">a</a></p>\n");
    try expectHtml("[a](/x \"\\\" onclick=y\") [b](</\"y>)", .gfm, .{}, "<p><a href=\"/x\" title=\"&quot; onclick=y\">a</a> <a href=\"/%22y\">b</a></p>\n");
    try expectHtml("```\" onclick=x\n```", .gfm, .{}, "<pre><code class=\"language-&quot;\"></code></pre>\n");
}

test "raw HTML" {
    const s = "a <b title=\"x\">c</b> <script>d</script>\n\n<div onclick=\"x\">\n<b>e";
    try expectHtml(s, .gfm, .{}, "<p>a <!-- raw HTML omitted -->c<!-- raw HTML omitted --> <!-- raw HTML omitted -->d<!-- raw HTML omitted --></p>\n<!-- raw HTML omitted -->\n");
    try expectHtml(s, .gfm, .{ .raw_html = .escape }, "<p>a &lt;b title=&quot;x&quot;&gt;c&lt;/b&gt; &lt;script&gt;d&lt;/script&gt;</p>\n<p>&lt;div onclick=&quot;x&quot;&gt;\n&lt;b&gt;e</p>\n");
    try expectHtml(s, .gfm, .{ .raw_html = .sanitize }, "<p>a <b title=\"x\">c</b> d</p>\n<div>\n<b>e\n</b></div>");
}

test "sanitized HTML" {
    for ([_][2][]const u8{
        // Only what is on the list, and written anew.
        .{ "<A HREF='http://a.b/?c&amp;d' onclick=x style=y target=z>e</A>", "<a href=\"http://a.b/?c&amp;d\">e</a>" },
        .{ "<img src=x onerror=alert(1)>", "<img src=\"x\" />" },
        .{ "<img src=a src=javascript:b alt='\"<>'>", "<img src=\"a\" alt=\"&quot;&lt;&gt;\" />" },
        .{ "<a href=\"java&#115;cript:x\">", "<a></a>" },
        .{ "<a href=\"javascript&colon;x\">", "<a></a>" },
        .{ "<a href=\" &#1;javascript:x\">", "<a></a>" },
        .{ "<a href=\"java&Tab;script:x\">", "<a></a>" },
        // A reference without a semicolon is one for browsers. Its '&' is written as text.
        .{ "<a href=\"&#106avascript:x\">", "<a href=\"&amp;#106avascript:x\"></a>" },
        .{ "<a href=\"data:text/html,x\">", "<a></a>" },
        .{ "<img src=\"data:image/svg+xml,x\">", "<img />" },
        .{ "<img src=a src=b>", "<img src=\"a\" />" },
        .{ "<abcdefghijklmnopqrstuvwxyz>a<b abcdefghijklmnopqrstuvwxyz=1>c", "a<b>c</b>" },
        .{ "a<wbr>b", "a<wbr />b" },
        .{ "<td colspan=2 rowspan=99999 width=50% height=-1>x</td>", "<td colspan=\"2\" width=\"50%\">x</td>" },
        .{ "<p align=center id=x class=y name=z>", "<p align=\"center\"></p>" },
        .{ "<p href=/x src=y width=1 start=2>a</p><img href=/x>", "<p>a</p><img />" },
        .{ "<p align='x\" y'>", "<p></p>" },
        // What does not belong to the text goes with its element.
        .{ "<script>a</script>b", "b" },
        .{ "<SCRIPT >a</sCRIPT\n>b", "b" },
        .{ "<style>a<b>c</style>d", "d" },
        .{ "<svg><a href=javascript:x>b</a></svg>c", "c" },
        .{ "<math><mtext><table><mglyph><style><img src=x onerror=y></math>c", "c" },
        .{ "<noscript><p title=\"</noscript><img src=x onerror=y>\"></noscript>c", "<img src=\"x\" />&quot;&gt;c" },
        .{ "<textarea><b></textarea>c", "c" },
        .{ "<iframe src=x>a", "" },
        .{ "<form action=x><input name=a><button>b</button></form>", "b" },
        .{ "<!-- <b> -->a<!---->b<!-->c<!d>e<?f?>g<![CDATA[h]]>i", "abcegi" },
        .{ "a<!-- never closed <b>", "a" },
        // Elements are closed, in order, and only here.
        .{ "<b><i>a</b>c</i></div></body>", "<b><i>a</i></b>c" },
        .{ "<details open><summary>a</summary>b", "<details open=\"\"><summary>a</summary>b</details>" },
        .{ "<br/><br></br><hr>", "<br /><br /><hr />" },
        .{ "<div/>a", "<div>a</div>" },
        // Text stays text.
        .{ "a < b & c > d \" &lt; &amp; &nosuch;", "a &lt; b &amp; c &gt; d &quot; &lt; &amp; &amp;nosuch;" },
        .{ "<b <i>a", "&lt;b <i>a</i>" },
        .{ "<<script>a</script>", "&lt;" },
        .{ "<x-y>a</x-y><marquee>b", "ab" },
        .{ "<a title=\"</a><script>x</script>\">b</a>", "<a title=\"&lt;/a&gt;&lt;script&gt;x&lt;/script&gt;\">b</a>" },
    }) |x| {
        // In a block of raw HTML, so that Markdown does not take part.
        const s = try std.mem.concat(gpa, u8, &.{ "<div>", x[0], "</div>" });
        defer gpa.free(s);
        const got = try md.toHtml(gpa, s, .gfm, .{ .raw_html = .sanitize });
        defer gpa.free(got);
        try check.html(gpa, got);
        const inner = std.mem.trim(u8, got, "\n");
        const body = if (std.mem.endsWith(u8, inner, "</div>")) inner["<div>".len .. inner.len - "</div>".len] else inner["<div>".len..];
        testing.expectEqualStrings(x[1], std.mem.trimEnd(u8, body, "\n")) catch |e| {
            std.debug.print("source: {s}\n", .{x[0]});
            return e;
        };
    }
}

test "raw elements end with the Markdown around them" {
    const o: md.html.Options = .{ .raw_html = .sanitize };
    try expectHtml("- <b>a\n- c</b>\n\nd</ul>", .gfm, o, "<ul>\n<li><b>a</b></li>\n<li>c</li>\n</ul>\n<p>d</p>\n");
    try expectHtml("<b>a *b</b> c* d", .gfm, o, "<p><b>a <em>b c</em> d</b></p>\n");
    try expectHtml("*a <b>c* d</b>", .gfm, o, "<p><em>a <b>c</b></em> d</p>\n");
    try expectHtml("<details>\n\n*a*\n\n</details>\n\nb", .gfm, o, "<details>\n<p><em>a</em></p>\n</details>\n<p>b</p>\n");
}

fn expectTerminal(source: []const u8, options: md.terminal.Options, want: []const u8) !void {
    var doc = try md.parse(gpa, source, .gfm);
    defer doc.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try md.terminal.render(&doc, gpa, &out.writer, options);
    try testing.expectEqualStrings(want, out.written());
}

test "terminal" {
    try expectTerminal("# A *b*\n\nc `d`\ne ~~f~~\n", .{}, "# A b\n\nc `d` e ~f~\n");
    try expectTerminal("# A\n## B *c*", .{ .styles = true }, "\x1b[0;1;4mA\x1b[0m\n\n\x1b[0;1mB \x1b[0;1;3mc\x1b[0m\n");
    try expectTerminal("aaa bbb ccc ddd eee fff ggg", .{ .width = 20 }, "aaa bbb ccc ddd eee\nfff ggg\n");
    try expectTerminal("aaaaaaaaaaaaaaaaaaaaaaaaa b", .{ .width = 20 }, "aaaaaaaaaaaaaaaaaaaa\naaaaa b\n");
    try expectTerminal("中中中中中中中中中中中", .{ .width = 20 }, "中中中中中中中中中中\n中\n");
    try expectTerminal("**aaaa aaaa aaaa aaaa aaaa**", .{ .width = 20, .styles = true }, "\x1b[0;1maaaa aaaa aaaa aaaa\x1b[0m\n\x1b[0;1maaaa\x1b[0m\n");
    try expectTerminal("> a\n>\n> - b\n>   - c\n> - d\n\n9. x\n1. y\n\n   z\n", .{}, "│ a\n│\n│ • b\n│   • c\n│ • d\n\n9. x\n\n10. y\n\n    z\n");
    try expectTerminal("- [ ] a\n- [x] b\n-\n- c", .{}, "[ ] a\n[x] b\n• \n• c\n");
    try expectTerminal("```\na\tb\n\n<c>\n```\n***\nd  \ne", .{ .width = 20 }, "    a   b\n    \n    <c>\n\n────────────────────\n\nd\ne\n");
    try expectTerminal("a | b | c\n--|--:|:-:\n中 | 1 | x\nlong | 22 | yyy", .{}, "a    │  b │  c\n─────┼────┼────\n中   │  1 │  x\nlong │ 22 │ yyy\n");
    try expectTerminal("|a|b|\n|-|-|\n|one two three four five|x|", .{ .width = 20 }, "a                │ b\n─────────────────┼──\none two three    │ x\nfour five        │ \n");
    try expectTerminal("<p align=center>\n<b>a</b> &amp; b <!-- c --><script>d</script>\n</p>", .{}, "a & b\n");
}

test "a terminal shows where links go" {
    try expectTerminal("[a](http://b.c/ü?d) <http://e.f> [http://good.example](http://bad.example)", .{}, "a (http://b.c/%C3%BC?d) http://e.f http://good.example (http://bad.example)\n");
    try expectTerminal("![a](b.png) www.x.y", .{}, "[image: a] (b.png) www.x.y\n");
    try expectTerminal("a@b.c [a@b.c](x@y.z)", .{}, "a@b.c a@b.c (x@y.z)\n");
}

test "a terminal gets no control characters and no misleading order" {
    try expectTerminal("a\x1b[31mb\x07\x08\x7f\u{9b}c", .{}, "a\u{fffd}[31mb\u{fffd}\u{fffd}\u{fffd}\u{fffd}c\n");
    try expectTerminal("a&#27;b&#x9b;", .{}, "a\u{fffd}b\u{fffd}\n");
    try expectTerminal("`\x1b]0;x\x07`", .{}, "`\u{fffd}]0;x\u{fffd}`\n");
    try expectTerminal("```\n\x1b[2J\n\u{202e}x\u{200b}\n```", .{}, "    \u{fffd}[2J\n    <U+202E>x<U+200B>\n");
    try expectTerminal("a\u{202e}b\u{2066}&#x202e;c\u{200b}\u{200f}d\u{e0041}e", .{}, "a<U+202E>b<U+2066><U+202E>cde\n");
    try expectTerminal("[a](<x\x1b\u{202e}y>)", .{}, "a (x%1B%E2%80%AEy)\n");
    try expectTerminal("|a|b|\n|-|-|\n|\u{5d0}|\u{5d1}|", .{}, "a │ b\n──┼──\n\u{5d0}\u{200e} │ \u{5d1}\u{200e}\n");
}

test "a terminal shows the host of a long address" {
    // Up to the first of / \ ? #, a browser goes to what is behind the last @.
    const o: md.terminal.Options = .{ .width = 1000 };
    const zeros: [600]u8 = @splat('0');
    const slashes: [600]u8 = @splat('/');
    const good = "http://good.example:";
    try expectTerminal("[a](" ++ good ++ zeros ++ "@evil.example/b)", o, "a (" ++ good ++ zeros[0 .. 200 - good.len] ++ "…@evil.example…)\n");
    try expectTerminal("[a](//good.example:" ++ zeros ++ "@evil.example)", o, "a (//good.example:" ++ zeros[0 .. 200 - "//good.example:".len] ++ "…@evil.example)\n");
    // Browsers skip the zeros of a port.
    try expectTerminal("[a](http://x@evil.example:" ++ zeros ++ "80/b)", o, "a (http://x@evil.example:" ++ zeros ++ "80…)\n");
    try expectTerminal("[a](http:" ++ slashes ++ "evil.example\\?b)", o, "a (http:" ++ slashes[0..195] ++ "…evil.example…)\n");
    try expectTerminal("[a](http://b.c/" ++ zeros ++ ")", o, "a (http://b.c/" ++ zeros[0 .. 500 - "http://b.c/".len] ++ "…)\n");
}

test "characters that nobody sees" {
    // DerivedCoreProperties.txt of Unicode, Default_Ignorable_Code_Point.
    const unseen = [_]u21{ 0x34f, 0x115f, 0x1160, 0x17b4, 0x17b5, 0x180e, 0x200b, 0x2060, 0x2065, 0x3164, 0xfeff, 0xffa0, 0xfff0, 0xfff8, 0x1bca0, 0x1d173, 0xe0000, 0xe0002, 0xe0041, 0xe0080, 0xe0100, 0xe01ef, 0xe01f0, 0xe0fff };
    for (unseen) |c| {
        var b: [100]u8 = undefined;
        const source = try std.fmt.bufPrint(&b, "a{u}b&#{d};c\n\n```\nd{u}\n```\n", .{ c, c, c });
        var shown: [100]u8 = undefined;
        try expectTerminal(source, .{}, try std.fmt.bufPrint(&shown, "abc\n\n    d<U+{X:0>4}>\n", .{c}));
        var doc = try md.parse(gpa, source, .gfm);
        defer doc.deinit();
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try md.text.render(&doc, &out.writer);
        try testing.expectEqualStrings("abc\nd\n", out.written());
    }
    // These change how the character before or after them looks.
    for ([_][]const u8{ "\u{2764}\u{fe0f}", "\u{1f468}\u{200d}\u{1f469}", "\u{645}\u{200c}\u{647}", "\u{1820}\u{180b}", "1\u{fe0f}\u{20e3}", "\u{915}\u{94d}\u{200d}\u{937}" }) |s| {
        var doc = try md.parse(gpa, s, .gfm);
        defer doc.deinit();
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try md.text.render(&doc, &out.writer);
        try testing.expectEqualStrings(s, std.mem.trimEnd(u8, out.written(), "\n"));
        out.clearRetainingCapacity();
        try md.terminal.render(&doc, gpa, &out.writer, .{});
        try testing.expectEqualStrings(s, std.mem.trimEnd(u8, out.written(), "\n"));
    }
}

test "footnotes" {
    const s = "a[^x] ![^X] [^y] [^*z*]\n\n[^y]:\n    b\n\n    - c\n[^x]: d\n[^x]: e\n[^unused]: f\n";
    var doc = try md.parse(gpa, s, .github);
    defer doc.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try md.terminal.render(&doc, gpa, &out.writer, .{});
    try testing.expectEqualStrings("a[1] ![1] [2] [^*z*]\n\n[1] d\n\n[2] b\n\n    • c\n", out.written());
    try expectHtml("[^a]\n\n[^a]: b", .gfm, .{}, "<p><a href=\"b\">^a</a></p>\n");
}

test "words only" {
    var doc = try md.parse(gpa, "# A *b*\n\n[c](d) `e` ![f](g)\nh\n\n- i\n- j\n\n|k|l|\n|-|-|\n|m\u{202e}|\x1bn|\n\n    o\n\n<b>p &lt;</b>\n", .gfm);
    defer doc.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try md.text.render(&doc, &out.writer);
    try testing.expectEqualStrings("A b\nc e f\nh\ni\nj\nk\tl\nm\tn\no\np <\n", out.written());
}

test "lines of blocks" {
    var doc = try md.parse(gpa, "a\nb\n\n> c\n> - d\n>\n>   e\n\n```\nf\n```\n| g |\n|---|\n| h |\n", .gfm);
    defer doc.deinit();
    const want = [_]struct { md.Document.Tag, u32, u32 }{
        .{ .document, 1, 14 }, .{ .paragraph, 1, 2 }, .{ .quote, 4, 7 },       .{ .paragraph, 4, 4 }, .{ .list, 5, 7 },  .{ .item, 5, 7 },
        .{ .paragraph, 5, 5 }, .{ .paragraph, 7, 7 }, .{ .code_block, 9, 11 }, .{ .table, 12, 14 },   .{ .row, 12, 12 }, .{ .cell, 12, 12 },
        .{ .row, 14, 14 },     .{ .cell, 14, 14 },
    };
    var i: usize = 0;
    var w = doc.walk(0);
    while (w.next()) |e| {
        const n = doc.at(e.node);
        if (!e.enter or !n.tag.isBlock()) continue;
        try testing.expectEqual(want[i], .{ n.tag, n.line, n.end_line });
        i += 1;
    }
    try testing.expectEqual(want.len, i);
}

const Part = struct { []const u8, usize };

fn repeat(parts: []const Part) ![]u8 {
    var s: std.ArrayList(u8) = .empty;
    errdefer s.deinit(gpa);
    for (parts) |p| for (0..p[1]) |_| try s.appendSlice(gpa, p[0]);
    return s.toOwnedSlice(gpa);
}

// Of cmark's test/pathological_tests.py, with the same counts and answers.
test "long and deep documents" {
    const n = 32500;
    for ([_][2][]const Part{
        .{ &.{ .{ "*a **a ", n }, .{ "b", 1 }, .{ " a** a*", n } }, &.{ .{ "<p>", 1 }, .{ "<em>a <strong>a ", n }, .{ "b", 1 }, .{ " a</strong> a</em>", n }, .{ "</p>\n", 1 } } },
        .{ &.{.{ "a_ ", n }}, &.{ .{ "<p>", 1 }, .{ "a_ ", n - 1 }, .{ "a_</p>\n", 1 } } },
        .{ &.{.{ "_a ", n }}, &.{ .{ "<p>", 1 }, .{ "_a ", n - 1 }, .{ "_a</p>\n", 1 } } },
        .{ &.{.{ "*a_ ", n }}, &.{ .{ "<p>", 1 }, .{ "*a_ ", n - 1 }, .{ "*a_</p>\n", 1 } } },
        .{ &.{ .{ "a**b", 1 }, .{ "c* ", n } }, &.{ .{ "<p>a**b", 1 }, .{ "c* ", n - 1 }, .{ "c*</p>\n", 1 } } },
        .{ &.{.{ "[ (](", n }}, &.{ .{ "<p>", 1 }, .{ "[ (](", n }, .{ "</p>\n", 1 } } },
        .{ &.{.{ "![[]()", n }}, &.{ .{ "<p>", 1 }, .{ "![<a href=\"\"></a>", n }, .{ "</p>\n", 1 } } },
        .{ &.{ .{ "[", n }, .{ "a", 1 }, .{ "]", n } }, &.{ .{ "<p>", 1 }, .{ "[", n }, .{ "a", 1 }, .{ "]", n }, .{ "</p>\n", 1 } } },
        .{ &.{ .{ "> ", n }, .{ "a", 1 } }, &.{ .{ "<blockquote>\n", n }, .{ "<p>a</p>\n", 1 }, .{ "</blockquote>\n", n } } },
        .{ &.{.{ "[a](<b", n }}, &.{ .{ "<p>", 1 }, .{ "[a](&lt;b", n }, .{ "</p>\n", 1 } } },
        .{ &.{.{ "[a](b", n }}, &.{ .{ "<p>", 1 }, .{ "[a](b", n }, .{ "</p>\n", 1 } } },
        .{ &.{ .{ "</", 1 }, .{ "<!--", 300_000 } }, &.{ .{ "<p>&lt;/", 1 }, .{ "&lt;!--", 300_000 }, .{ "</p>\n", 1 } } },
        .{ &.{ .{ "- ", n }, .{ "x", 1 }, .{ "\n", n } }, &.{ .{ "<ul>\n<li>\n", n - 1 }, .{ "<ul>\n<li>x</li>\n</ul>\n", 1 }, .{ "</li>\n</ul>\n", n - 1 } } },
        .{ &.{ .{ "*", 20_000 }, .{ "a", 1 }, .{ "*", 20_000 } }, &.{ .{ "<p>", 1 }, .{ "<strong>", 10_000 }, .{ "a", 1 }, .{ "</strong>", 10_000 }, .{ "</p>\n", 1 } } },
    }) |x| {
        const source = try repeat(x[0]);
        defer gpa.free(source);
        const want = try repeat(x[1]);
        defer gpa.free(want);
        const got = try md.toHtml(gpa, source, .commonmark, unsafe);
        defer gpa.free(got);
        try testing.expect(std.mem.eql(u8, want, got));
        try check.all(gpa, source, .github, 80);
    }
}

test "output is bounded where a short document could ask for much" {
    // One long definition that is used many times.
    const definition = try repeat(&.{ .{ "[a]: ", 1 }, .{ "b", 50_000 }, .{ "\n\n", 1 }, .{ "[a]", 10_000 } });
    defer gpa.free(definition);
    const links = try md.toHtml(gpa, definition, .gfm, .{});
    defer gpa.free(links);
    try testing.expectEqual(2, std.mem.count(u8, links, "<a "));
    // Many columns, and rows that have only one.
    const table = try repeat(&.{ .{ "|a", 5000 }, .{ "\n", 1 }, .{ "|-", 5000 }, .{ "\n", 1 }, .{ "a\n", 5000 } });
    defer gpa.free(table);
    const cells = try md.toHtml(gpa, table, .gfm, .{});
    defer gpa.free(cells);
    try testing.expectEqual(5000 + 10_000 + table.len, std.mem.count(u8, cells, "<td>"));
    try testing.expectError(error.InputTooLong, md.parse(gpa, "abcd", .{ .max_len = 3 }));
}

test "limits of the specification" {
    // "A link label can have at most 999 characters inside the square brackets."
    inline for (.{ 999, 1000 }) |n| {
        const label = @as([n]u8, @splat('a'));
        try expectHtml("[" ++ label ++ "]: /b\n\n[" ++ label ++ "]", .gfm, .{}, if (n == 999)
            "<p><a href=\"/b\">" ++ label ++ "</a></p>\n"
        else
            "<p>[" ++ label ++ "]: /b</p>\n<p>[" ++ label ++ "]</p>\n");
    }
    inline for (.{ 999, 1000 }) |n| {
        const label = @as([n]u8, @splat('a'));
        try expectHtml("[^" ++ label ++ "]: b c", .github, .{}, if (n == 999) "" else "<p>[^" ++ label ++ "]: b c</p>\n");
    }
    const wide = "a" ++ @as([1000]u8, @splat(' ')) ++ "b";
    try expectHtml("[a b]: /c\n\n[" ++ wide ++ "]", .gfm, .{}, "<p>[" ++ wide ++ "]</p>\n");
    // "Implementations may impose limits on parentheses nesting": cmark's is 32.
    inline for (.{ 32, 33 }) |n| {
        const to = @as([n]u8, @splat('(')) ++ @as([n]u8, @splat(')'));
        try expectHtml("[a](" ++ to ++ ")", .gfm, .{}, if (n == 32) "<p><a href=\"" ++ to ++ "\">a</a></p>\n" else "<p>[a](" ++ to ++ ")</p>\n");
    }
}

test "definitions" {
    // The first of many that are alike counts, and none is slow to find.
    var s: std.Io.Writer.Allocating = .init(gpa);
    defer s.deinit();
    for (0..20_000) |i| try s.writer.print("[x{d}]: /{d}\n", .{ i % 10_000, i });
    try s.writer.writeAll("\n[X0] [x9999] [x10000]\n");
    try expectHtml(s.written(), .gfm, .{}, "<p><a href=\"/0\">X0</a> <a href=\"/9999\">x9999</a> [x10000]</p>\n");
}

fn everything(a: std.mem.Allocator, source: []const u8) !void {
    check.all(a, source, .github, 40) catch |e| return if (e == error.WriteFailed) error.OutOfMemory else e;
}

test "memory may run out at any time" {
    const s = "# a[^s]\n\n[^s]: t\n\n> - b *c* [d](e) [f]\n> - `g` ~~h~~\n\n[f]: g 'h'\n\n|i|j|\n|-|-|\n|k www.l.m|<b>n@o.p</b>&amp;|\n\n<details>\n<b>q\n";
    try testing.checkAllAllocationFailures(gpa, everything, .{s});
}

test "between pages that may not be touched" {
    if (!guard.supported) return error.SkipZigTest;
    inline for (.{ guard.Place.end, guard.Place.start }) |place| {
        const a = comptime place.allocator();
        for (recorded.cases) |c| {
            const s = try a.dupe(u8, c.source);
            defer a.free(s);
            for ([_]md.Options{ .github, .gfm, .commonmark }) |o| try check.all(a, s, o, 30);
            // Cut off at any place.
            var i: usize = 0;
            while (i < s.len) : (i += 7) {
                const cut = try a.dupe(u8, c.source[0..i]);
                defer a.free(cut);
                try check.all(a, cut, .github, 50);
            }
        }
    }
}
