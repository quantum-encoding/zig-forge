//! A document as HTML, in the form that cmark writes.

const std = @import("std");
const Document = @import("Document.zig");
const Sanitizer = @import("Sanitizer.zig");
const url = @import("url.zig");
const Writer = std.Io.Writer;

pub const RawHtml = enum {
    /// A comment stands where HTML was.
    omit,
    /// It is shown as text.
    escape,
    /// Harmless elements and attributes stay, the rest is dropped. See Sanitizer.zig.
    sanitize,
    /// It stays, except for the nine elements that GitHub's tag filter disables. **Not safe**
    /// for text of strangers: <img onerror=...> stays.
    filter,
    /// It stays as it is. **Not safe** for text of strangers.
    keep,
};

pub const Options = struct {
    raw_html: RawHtml = .omit,
    /// Allows links with any scheme, `javascript:` too. **Not safe** for text of strangers.
    any_scheme: bool = false,
    /// Leaves out <strong> directly inside <strong>, as GitHub does.
    merge_strong: bool = false,
};

const Renderer = struct {
    doc: *const Document,
    w: *Writer,
    o: Options,
    sanitizer: Sanitizer,
    at_line_start: bool = true,

    fn text(r: *Renderer, s: []const u8) !void {
        if (s.len == 0) return;
        try r.w.writeAll(s);
        r.at_line_start = s[s.len - 1] == '\n';
    }

    fn line(r: *Renderer) !void {
        if (!r.at_line_start) try r.text("\n");
    }

    fn escaped(r: *Renderer, s: []const u8) !void {
        if (s.len == 0) return;
        try escape(r.w, s);
        r.at_line_start = s[s.len - 1] == '\n';
    }

    fn html(r: *Renderer, s: []const u8, block: bool) !void {
        switch (r.o.raw_html) {
            .omit => try r.text("<!-- raw HTML omitted -->"),
            .escape => if (block) {
                try r.text("<p>");
                try r.escaped(std.mem.trimEnd(u8, s, "\n"));
                try r.text("</p>");
            } else try r.escaped(s),
            .sanitize => {
                try r.sanitizer.write(s);
                r.at_line_start = std.mem.endsWith(u8, s, "\n");
            },
            .filter => {
                var from: usize = 0;
                var i: usize = 0;
                while (std.mem.indexOfScalarPos(u8, s, i, '<')) |at| {
                    i = at + 1;
                    if (!isFiltered(s[i..])) continue;
                    try r.text(s[from..at]);
                    try r.text("&lt;");
                    from = i;
                }
                try r.text(s[from..]);
            },
            .keep => try r.text(s),
        }
    }

    fn address(r: *Renderer, node: Document.Index, kind: url.Kind) !void {
        const to = r.doc.slice(r.doc.at(node).text);
        const prefix = r.doc.prefix(node);
        try r.w.writeAll(prefix);
        if (r.o.any_scheme or prefix.len > 0 or url.isSafe(to, kind)) try writeAddress(r.w, to);
    }

    fn title(r: *Renderer, node: Document.Index) !void {
        const t = r.doc.slice(r.doc.at(node).extra.span);
        if (t.len == 0) return;
        try r.w.writeAll(" title=\"");
        try escape(r.w, t);
        try r.w.writeAll("\"");
    }

    /// The links from the end of a footnote to the references to it.
    fn backs(r: *Renderer, node: Document.Index) !void {
        const n = r.doc.at(node);
        const x = n.extra.note;
        for (1..@as(usize, x.uses) + 1) |i| {
            if (i > 1) try r.w.writeAll(" ");
            try r.w.writeAll("<a href=\"#fnref-");
            try writeAddress(r.w, r.doc.slice(n.text));
            if (i > 1) try r.w.print("-{d}", .{i});
            try r.w.print("\" class=\"footnote-backref\" data-footnote-backref data-footnote-backref-idx=\"{d}", .{x.number});
            if (i > 1) try r.w.print("-{d}", .{i});
            try r.w.print("\" aria-label=\"Back to reference {d}", .{x.number});
            if (i > 1) try r.w.print("-{d}", .{i});
            try r.w.writeAll("\">\u{21a9}");
            if (i > 1) try r.w.print("<sup class=\"footnote-ref\">{d}</sup>", .{i});
            try r.text("</a>");
        }
    }
};

const filtered = [_][]const u8{ "title", "textarea", "style", "xmp", "iframe", "noembed", "noframes", "script", "plaintext" };

fn isFiltered(after: []const u8) bool {
    const s = if (after.len > 0 and after[0] == '/') after[1..] else after;
    for (filtered) |name| {
        if (!std.ascii.startsWithIgnoreCase(s, name)) continue;
        if (s.len == name.len) return true;
        return switch (s[name.len]) {
            ' ', '\t'...'\r', '>' => true,
            '/' => s.len > name.len + 1 and s[name.len + 1] == '>',
            else => false,
        };
    }
    return false;
}

pub fn escape(w: *Writer, s: []const u8) Writer.Error!void {
    var from: usize = 0;
    for (s, 0..) |c, i| {
        const as = switch (c) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            else => continue,
        };
        try w.writeAll(s[from..i]);
        try w.writeAll(as);
        from = i + 1;
    }
    try w.writeAll(s[from..]);
}

/// Writes an address for between the quotes of an attribute.
pub fn writeAddress(w: *Writer, s: []const u8) Writer.Error!void {
    var from: usize = 0;
    for (s, 0..) |c, i| {
        if (url.isPlain(c) and c != '&' and c != '\'') continue;
        try w.writeAll(s[from..i]);
        from = i + 1;
        switch (c) {
            '&' => try w.writeAll("&amp;"),
            '\'' => try w.writeAll("&#x27;"),
            else => try w.print("%{X:0>2}", .{c}),
        }
    }
    try w.writeAll(s[from..]);
}

const alignments = [_][]const u8{ "", " align=\"left\"", " align=\"center\"", " align=\"right\"" };

/// Fails if the writer does, and with `WriteFailed` too if `sanitize` finds no memory.
pub fn render(doc: *const Document, w: *Writer, options: Options) Writer.Error!void {
    var r: Renderer = .{ .doc = doc, .w = w, .o = options, .sanitizer = .{ .gpa = doc.gpa, .w = w, .any_scheme = options.any_scheme } };
    defer r.sanitizer.deinit();
    var walk = doc.walk(0);
    while (walk.next()) |e| {
        const n = doc.at(e.node);
        // Elements that raw HTML opened end with the element that they are in.
        if (!n.tag.isLeaf()) {
            if (e.enter) r.sanitizer.enter() else try r.sanitizer.leave();
        }
        switch (n.tag) {
            .document => {},
            .quote => {
                try r.line();
                try r.text(if (e.enter) "<blockquote>\n" else "</blockquote>\n");
            },
            .list => {
                try r.line();
                if (!e.enter) {
                    try r.text(if (n.flags.ordered) "</ol>\n" else "</ul>\n");
                } else if (!n.flags.ordered) {
                    try r.text("<ul>\n");
                } else {
                    if (n.extra.number == 1) try w.writeAll("<ol") else try w.print("<ol start=\"{d}\"", .{n.extra.number});
                    try r.text(">\n");
                }
            },
            .item => if (e.enter) {
                try r.line();
                try r.text("<li>");
                switch (@as(Document.Task, @enumFromInt(n.level))) {
                    .none => {},
                    .open => try r.text("<input type=\"checkbox\" disabled=\"\" /> "),
                    .done => try r.text("<input type=\"checkbox\" checked=\"\" disabled=\"\" /> "),
                }
            } else try r.text("</li>\n"),
            .paragraph => {
                const parent = doc.at(n.parent);
                if (parent.tag == .item and !doc.at(parent.parent).flags.loose) continue;
                if (e.enter) {
                    try r.line();
                    try r.text("<p>");
                    continue;
                }
                if (parent.tag == .footnote and n.next == Document.none) {
                    try r.text(" ");
                    try r.backs(n.parent);
                }
                try r.text("</p>\n");
            },
            .heading => {
                if (e.enter) try r.line();
                try w.print("<{s}h{d}>", .{ if (e.enter) "" else "/", n.level });
                r.at_line_start = false;
                if (!e.enter) try r.text("\n");
            },
            .code_block => {
                try r.line();
                try w.writeAll("<pre><code");
                const info = doc.slice(n.extra.span);
                const language = info[0 .. std.mem.indexOfAny(u8, info, &std.ascii.whitespace) orelse info.len];
                if (language.len > 0) {
                    try w.writeAll(if (std.mem.startsWith(u8, language, "language-")) " class=\"" else " class=\"language-");
                    try escape(w, language);
                    try w.writeAll("\"");
                }
                try w.writeAll(">");
                try r.escaped(doc.slice(n.text));
                try r.text("</code></pre>\n");
            },
            .html_block => {
                try r.line();
                try r.html(doc.slice(n.text), true);
                try r.line();
            },
            .thematic_break => {
                try r.line();
                try r.text("<hr />\n");
            },
            .table => {
                try r.line();
                if (e.enter) try r.text("<table>\n") else {
                    if (n.first != n.last) try r.text("</tbody>\n");
                    try r.text("</table>\n");
                }
            },
            .row => {
                if (e.enter) {
                    if (n.flags.header) try r.text("<thead>\n") else if (doc.at(n.prev).flags.header) try r.text("<tbody>\n");
                    try r.text("<tr>\n");
                } else {
                    try r.text("</tr>\n");
                    if (n.flags.header) try r.text("</thead>\n");
                }
            },
            .cell => {
                const name = if (n.flags.header) "th" else "td";
                if (e.enter) try w.print("<{s}{s}>", .{ name, alignments[n.level] }) else {
                    try w.print("</{s}", .{name});
                    try r.text(">\n");
                }
            },
            .footnote => if (e.enter) {
                try r.line();
                if (n.extra.note.number == 1) try r.text("<section class=\"footnotes\" data-footnotes>\n<ol>\n");
                try w.writeAll("<li id=\"fn-");
                try writeAddress(w, doc.slice(n.text));
                try r.text("\">\n");
            } else {
                if (n.last == Document.none or doc.at(n.last).tag != .paragraph) {
                    try r.line();
                    try r.backs(e.node);
                    try r.text("\n");
                }
                try r.text("</li>\n");
                if (n.next == Document.none) try r.text("</ol>\n</section>\n");
            },
            .note => {
                const x = n.extra.note;
                for ([_][]const u8{ "<sup class=\"footnote-ref\"><a href=\"#fn-", "\" id=\"fnref-" }) |s| {
                    try w.writeAll(s);
                    try writeAddress(w, doc.slice(n.text));
                }
                if (x.uses > 1) try w.print("-{d}", .{x.uses});
                try w.print("\" data-footnote-ref>{d}", .{x.number});
                try r.text("</a></sup>");
            },
            .text => try r.escaped(doc.slice(n.text)),
            .soft_break => try r.text("\n"),
            .hard_break => try r.text("<br />\n"),
            .code => {
                try w.writeAll("<code>");
                try escape(w, doc.slice(n.text));
                try r.text("</code>");
            },
            .html => try r.html(doc.slice(n.text), false),
            .emphasis => try r.text(if (e.enter) "<em>" else "</em>"),
            .strong => if (!options.merge_strong or doc.at(n.parent).tag != .strong) try r.text(if (e.enter) "<strong>" else "</strong>"),
            .strikethrough => try r.text(if (e.enter) "<del>" else "</del>"),
            .link => if (e.enter) {
                try w.writeAll("<a href=\"");
                try r.address(e.node, .link);
                try w.writeAll("\"");
                try r.title(e.node);
                try r.text(">");
            } else try r.text("</a>"),
            .image => {
                try w.writeAll("<img src=\"");
                try r.address(e.node, .image);
                try w.writeAll("\" alt=\"");
                var inner = doc.walk(e.node);
                while (inner.next()) |x| {
                    if (!x.enter) continue;
                    switch (doc.at(x.node).tag) {
                        .text, .code => try escape(w, doc.slice(doc.at(x.node).text)),
                        .soft_break, .hard_break => try w.writeAll(" "),
                        else => {},
                    }
                }
                try w.writeAll("\"");
                try r.title(e.node);
                try r.text(" />");
                walk.skip(e.node);
                try r.sanitizer.leave();
            },
        }
    }
}
