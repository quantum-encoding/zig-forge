//! What a page says, as plain text with Markdown's marks for headings, links, lists, tables and
//! code, for a reader that wants the words and not the looks. Nothing is laid out and no script or
//! style sheet is used, so text that only these would hide or make is in, or missing.

const std = @import("std");
const Allocator = std.mem.Allocator;
const dom = @import("html/dom.zig");
const parser = @import("html/parser.zig");
pub const charset = @import("charset.zig");
pub const url = @import("url.zig");
const Document = dom.Document;
const NodeId = dom.NodeId;
const none = dom.none;

pub const Page = struct {
    title: []const u8,
    text: []const u8,
    /// The text is of the page's `main` element; menus and the like around it are left out.
    main_only: bool,
    /// The page has scripts and next to no text: a browser would show more.
    needs_scripts: bool,
};

/// `html` as it came over the network. All of the result is from `arena`.
pub fn read(arena: Allocator, html: []const u8, content_type: ?[]const u8, address: *const url.Url) !Page {
    const decoded = try charset.decodeHtml(arena, html, content_type);
    const doc = try parser.parse(arena, arena, decoded.text, .{ .max_nodes = 300_000 });
    var w: Writer = .{ .a = arena, .doc = &doc, .base = address };
    var base: url.Url = undefined;
    const b = doc.find(.base);
    if (b != none) if (doc.attr(b, "href")) |h| if (url.parse(arena, h, address)) |u| {
        base = u;
        w.base = &base;
    } else |e| if (e == error.OutOfMemory) return error.OutOfMemory;

    const t = doc.find(.title);
    const title = if (t == none) "" else try collapse(arena, try doc.textContent(t, arena));
    var main_only = false;
    const m = mainOf(&doc);
    if (m != none) {
        try w.children(m);
        // An empty frame that a script would fill is no main part.
        main_only = std.mem.trim(u8, w.out.items, " \n").len >= 200;
    }
    if (!main_only) {
        w.out.clearRetainingCapacity();
        w.reset();
        try w.children(Document.root);
    }
    const text = std.mem.trim(u8, w.out.items, " \n");
    return .{ .title = title, .text = text, .main_only = main_only, .needs_scripts = text.len < 60 and doc.find(.script) != none };
}

fn mainOf(doc: *const Document) NodeId {
    var n = doc.nextInTree(Document.root, Document.root);
    while (n != none) : (n = doc.nextInTree(n, Document.root)) {
        if (doc.get(n).kind != .element or isHidden(doc, n)) continue;
        if (std.mem.eql(u8, doc.get(n).data, "main")) return n;
        if (doc.attr(n, "role")) |r| if (std.ascii.eqlIgnoreCase(r, "main")) return n;
    }
    return none;
}

fn isHidden(doc: *const Document, n: NodeId) bool {
    if (doc.attr(n, "hidden") != null) return true;
    const h = doc.attr(n, "aria-hidden") orelse return false;
    return std.ascii.eqlIgnoreCase(h, "true");
}

fn collapse(a: Allocator, s: []const u8) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeAny(u8, s, " \t\r\n\x0c");
    while (it.next()) |word| {
        if (o.items.len > 0) try o.append(a, ' ');
        try o.appendSlice(a, word);
    }
    return o.items;
}

const Writer = struct {
    a: Allocator,
    doc: *const Document,
    base: *const url.Url,
    out: std.ArrayList(u8) = .empty,
    /// Line ends owed before the next text.
    breaks: u8 = 0,
    space: bool = false,
    pre: bool = false,
    in_link: bool = false,
    /// A list item's mark was just written: what comes first in the item goes on its line.
    marked: bool = false,
    /// What starts each line, for lists in lists and quotes.
    indent: std.ArrayList(u8) = .empty,

    fn reset(w: *Writer) void {
        w.breaks = 0;
        w.space = false;
        w.pre = false;
        w.in_link = false;
        w.marked = false;
        w.indent.clearRetainingCapacity();
    }

    fn block(w: *Writer, n: u8) void {
        w.breaks = @max(w.breaks, n);
        w.space = false;
    }

    /// What is owed before text: line ends with the indent, or one space.
    fn settle(w: *Writer) !void {
        if (w.marked) {
            try w.out.append(w.a, ' ');
        } else if (w.breaks > 0) {
            if (w.out.items.len > 0) for (0..w.breaks) |_| try w.out.append(w.a, '\n');
            try w.out.appendSlice(w.a, w.indent.items);
        } else if (w.space and w.out.items.len > 0) {
            try w.out.append(w.a, ' ');
        }
        w.breaks = 0;
        w.space = false;
        w.marked = false;
    }

    fn put(w: *Writer, s: []const u8) !void {
        try w.settle();
        try w.out.appendSlice(w.a, s);
    }

    fn text(w: *Writer, s: []const u8) !void {
        if (w.pre) {
            var it = std.mem.splitScalar(u8, s, '\n');
            var first = true;
            while (it.next()) |line| {
                if (!first) {
                    try w.settle();
                    try w.out.append(w.a, '\n');
                    try w.out.appendSlice(w.a, w.indent.items);
                }
                first = false;
                if (line.len > 0) try w.put(line);
            }
            return;
        }
        var i: usize = 0;
        while (i < s.len) {
            if (isSpace(s[i])) {
                w.space = true;
                i += 1;
                continue;
            }
            const start = i;
            while (i < s.len and !isSpace(s[i])) i += 1;
            try w.put(s[start..i]);
        }
    }

    fn isSpace(c: u8) bool {
        return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == '\x0c';
    }

    fn children(w: *Writer, n: NodeId) error{OutOfMemory}!void {
        var c = w.doc.get(n).first;
        while (c != none) : (c = w.doc.get(c).next) try w.node(c);
    }

    /// The parser keeps the tree at most `parser.limits.max_depth` deep.
    fn node(w: *Writer, n: NodeId) error{OutOfMemory}!void {
        const x = w.doc.get(n);
        if (x.kind == .text) return w.text(x.data);
        if (x.kind != .element) return;
        if (isHidden(w.doc, n)) return;
        const name = x.data;
        if (x.ns != .html) return;
        switch (what.get(name) orelse .plain) {
            .plain => try w.children(n),
            .skip => {},
            .block => {
                w.block(1);
                try w.children(n);
                w.block(1);
            },
            .paragraph => {
                w.block(2);
                try w.children(n);
                w.block(2);
            },
            .heading => {
                w.block(2);
                try w.put("######"[0 .. name[1] - '0']);
                w.space = true;
                try w.children(n);
                w.block(2);
            },
            .br => w.breaks = @max(w.breaks, 1),
            .rule => {
                w.block(2);
                try w.put("---");
                w.block(2);
            },
            .code => {
                if (w.pre) return w.children(n);
                try w.put("`");
                const space = w.space;
                w.space = false;
                try w.children(n);
                const owed = w.space;
                w.space = false;
                try w.put("`");
                w.space = owed or space;
            },
            .pre => {
                w.block(2);
                try w.put("```");
                w.block(1);
                w.pre = true;
                try w.children(n);
                w.pre = false;
                if (w.out.items.len > 0 and w.out.items[w.out.items.len - 1] == '\n') w.breaks = 0 else w.block(1);
                try w.put("```");
                w.block(2);
            },
            .list => {
                w.block(2);
                if (w.indent.items.len > 0) w.breaks = 1;
                try w.list(n, std.mem.eql(u8, name, "ol"));
                w.block(if (w.indent.items.len > 0) 1 else 2);
            },
            .quote => {
                w.block(2);
                const was = w.indent.items.len;
                try w.indent.appendSlice(w.a, "> ");
                try w.children(n);
                w.indent.shrinkRetainingCapacity(was);
                w.block(2);
            },
            .row => {
                w.block(1);
                var c = x.first;
                while (c != none) : (c = w.doc.get(c).next) {
                    if (w.doc.get(c).kind != .element) continue;
                    try w.put("|");
                    w.space = true;
                    // A cell stays on its row's line.
                    try w.put(try w.cell(c));
                    w.space = true;
                }
                try w.put("|");
                w.block(1);
            },
            .link => try w.link(n),
            .image => {
                const alt = try collapse(w.a, w.doc.attr(n, "alt") orelse "");
                if (alt.len == 0) return;
                try w.put("[image: ");
                try w.out.appendSlice(w.a, alt);
                try w.out.append(w.a, ']');
            },
        }
    }

    fn inside(w: *Writer, n: NodeId) ![]const u8 {
        var in: Writer = .{ .a = w.a, .doc = w.doc, .base = w.base, .in_link = w.in_link };
        try in.children(n);
        return collapse(w.a, in.out.items);
    }

    fn cell(w: *Writer, n: NodeId) ![]const u8 {
        if (isHidden(w.doc, n)) return "";
        return w.inside(n);
    }

    fn link(w: *Writer, n: NodeId) !void {
        const href = std.mem.trim(u8, w.doc.attr(n, "href") orelse "", " \t\r\n");
        // A place on the same page, or a link in a link: its words only.
        if (w.in_link or href.len == 0 or href[0] == '#') return w.children(n);
        const to = url.parse(w.a, href, w.base) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidUrl => return w.children(n),
        };
        if (!to.isHttp() and !std.mem.eql(u8, to.scheme, "mailto")) return w.children(n);
        w.in_link = true;
        const words = try w.inside(n);
        w.in_link = false;
        if (words.len == 0) return;
        try w.put("[");
        try w.out.appendSlice(w.a, words);
        try w.out.appendSlice(w.a, "](");
        try w.out.appendSlice(w.a, try to.toString(w.a));
        try w.out.append(w.a, ')');
    }

    fn list(w: *Writer, n: NodeId, numbered: bool) !void {
        var k: usize = 1;
        var c = w.doc.get(n).first;
        while (c != none) : (c = w.doc.get(c).next) {
            const x = w.doc.get(c);
            if (x.kind != .element or !std.mem.eql(u8, x.data, "li")) {
                try w.node(c);
                continue;
            }
            if (isHidden(w.doc, c)) continue;
            w.block(1);
            if (numbered) try w.put(try std.fmt.allocPrint(w.a, "{d}.", .{k})) else try w.put("-");
            k += 1;
            w.marked = true;
            const was = w.indent.items.len;
            try w.indent.appendSlice(w.a, "  ");
            try w.children(c);
            w.marked = false;
            w.indent.shrinkRetainingCapacity(was);
            w.block(1);
        }
    }
};

const What = enum { plain, skip, block, paragraph, heading, br, rule, code, pre, list, quote, row, link, image };

const what = std.StaticStringMap(What).initComptime(.{
    .{ "script", .skip },      .{ "style", .skip },     .{ "template", .skip }, .{ "head", .skip },     .{ "iframe", .skip },   .{ "object", .skip },
    .{ "canvas", .skip },      .{ "audio", .skip },     .{ "video", .skip },    .{ "select", .skip },   .{ "textarea", .skip }, .{ "button", .skip },
    .{ "nav", .skip },         .{ "footer", .skip },    .{ "div", .block },     .{ "section", .block }, .{ "article", .block }, .{ "main", .block },
    .{ "header", .block },     .{ "aside", .block },    .{ "form", .block },    .{ "address", .block }, .{ "figure", .block },  .{ "figcaption", .block },
    .{ "details", .block },    .{ "summary", .block },  .{ "fieldset", .block }, .{ "dt", .block },     .{ "dd", .block },      .{ "dl", .paragraph },
    .{ "table", .paragraph },  .{ "caption", .block },  .{ "p", .paragraph },   .{ "h1", .heading },    .{ "h2", .heading },    .{ "h3", .heading },
    .{ "h4", .heading },       .{ "h5", .heading },     .{ "h6", .heading },    .{ "br", .br },         .{ "hr", .rule },       .{ "code", .code },
    .{ "kbd", .code },         .{ "pre", .pre },        .{ "ul", .list },       .{ "ol", .list },       .{ "menu", .list },     .{ "blockquote", .quote },
    .{ "tr", .row },           .{ "a", .link },         .{ "img", .image },     .{ "li", .block },
});

fn expectText(html: []const u8, want: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const at = try url.parse(arena.allocator(), "https://a.test/docs/x.html", null);
    const p = try read(arena.allocator(), html, null, &at);
    try std.testing.expectEqualStrings(want, p.text);
}

test "headings, links made whole, lists in lists, code, tables, quotes" {
    try expectText(
        \\<title> A  page </title><nav><a href=/>Home</a></nav>
        \\<h1>The <em>title</em></h1>
        \\<p>See <a href="../b?c=1">the
        \\other</a>, and <a href="#x">here</a>; not <a href="javascript:x()">that</a>.</p>
        \\<ul><li>one<li><p>two</p><ol><li>deep</ol></ul>
        \\<pre><code>a  {
        \\  b
        \\}</code></pre>
        \\<table><tr><th>k<th>v<tr><td>1<td><p>two</p><p>three</p></table>
        \\<blockquote><p>said</p><p>so</p></blockquote>
        \\<p>Use <code>x = 1</code> now.<br>Then go.</p><script>no()</script>
    ,
        \\# The title
        \\
        \\See [the other](https://a.test/b?c=1), and here; not that.
        \\
        \\- one
        \\- two
        \\  1. deep
        \\
        \\```
        \\a  {
        \\  b
        \\}
        \\```
        \\
        \\| k | v |
        \\| 1 | two three |
        \\
        \\> said
        \\
        \\> so
        \\
        \\Use `x = 1` now.
        \\Then go.
    );
}

test "what the page hides is not text, and the main part is taken alone" {
    const long = comptime blk: {
        var s: []const u8 = "";
        for (0..60) |_| s = s ++ "word ";
        break :blk s;
    };
    try expectText("<div>menu</div><main><p hidden>secret orders</p><p>" ++ long ++ "</p></main>", std.mem.trimEnd(u8, long, " "));
    try expectText("<div>menu</div><main></main>", "menu");
}

test "a page that scripts would fill says so" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const at = try url.parse(arena.allocator(), "https://a.test/", null);
    const p = try read(arena.allocator(), "<title>App &amp; co</title><div id=root></div><script src=a.js></script>", null, &at);
    try std.testing.expect(p.needs_scripts);
    try std.testing.expectEqualStrings("App & co", p.title);
}
