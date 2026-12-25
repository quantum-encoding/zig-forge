//! What has to be true of every document, written without the code that it checks: used by
//! the tests and the fuzzer.

const std = @import("std");
const md = @import("markdown");
const Document = md.Document;
const Allocator = std.mem.Allocator;

pub const Failed = error{ Tree, Text, Html, Terminal, Size, Differs };

/// Parses `source` in memory of `gpa`, writes it out in all ways, and checks everything.
pub fn all(gpa: Allocator, source: []const u8, options: md.Options, width: usize) !void {
    var doc = try md.parse(gpa, source, options);
    defer doc.deinit();
    try tree(gpa, &doc, source);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for ([_]md.html.RawHtml{ .omit, .escape, .sanitize }) |raw| {
        out.clearRetainingCapacity();
        try md.html.render(&doc, &out.writer, .{ .raw_html = raw });
        try html(gpa, out.written());
        // Each byte can become six, and be part of the few tags that a node has.
        if (out.written().len > 400 + 150 * source.len + 100_000) return error.Size;
    }
    for ([_]md.html.RawHtml{ .filter, .keep }) |raw| {
        out.clearRetainingCapacity();
        try md.html.render(&doc, &out.writer, .{ .raw_html = raw, .any_scheme = true });
        if (!std.unicode.utf8ValidateSlice(out.written())) return error.Text;
    }
    for ([_]bool{ false, true }) |styles| {
        out.clearRetainingCapacity();
        try md.terminal.render(&doc, gpa, &out.writer, .{ .width = width, .styles = styles });
        try terminal(&doc, out.written(), width, styles);
        if (out.written().len > 1000 + (4 * width + 200) * (source.len + 1) + 100_000) return error.Size;
    }
    out.clearRetainingCapacity();
    try md.text.render(&doc, &out.writer);
    if (!std.unicode.utf8ValidateSlice(out.written())) return error.Text;
    var it = std.unicode.Utf8View.initUnchecked(out.written()).iterator();
    while (it.nextCodepoint()) |c| {
        if (c != '\n' and c != '\t' and (isControl(c) or reorders(c))) return error.Text;
    }
}

fn isControl(c: u21) bool {
    return c < 0x20 or (c >= 0x7f and c < 0xa0) or c == 0x2028 or c == 0x2029;
}

fn reorders(c: u21) bool {
    return switch (c) {
        0x061c, 0x200e, 0x200f, 0x202a...0x202e, 0x2066...0x2069 => true,
        else => false,
    };
}

/// Footnotes are the last blocks of the document, and have been referred to.
fn isPlaced(doc: *const Document, n: Document.Node) bool {
    return n.parent == 0 and n.extra.note.uses > 0 and (n.next == 0 or doc.nodes.items[n.next].tag == .footnote);
}

pub fn tree(gpa: Allocator, doc: *const Document, source: []const u8) !void {
    const nodes = doc.nodes.items;
    if (nodes.len > 10 + 4 * source.len + 10_000) return error.Size;
    if (!std.unicode.utf8ValidateSlice(doc.content.items) or !std.unicode.utf8ValidateSlice(doc.decoded.items)) return error.Text;
    const seen = try gpa.alloc(bool, nodes.len);
    defer gpa.free(seen);
    @memset(seen, false);
    // Links that are open, and the depth.
    var links: usize = 0;
    var entered: usize = 0;
    var left: usize = 0;
    var w = doc.walk(0);
    while (w.next()) |e| {
        const n = nodes[e.node];
        // A link in <> may be in the text of another one, as with cmark.
        const short = n.tag == .link and n.first != 0 and n.first == n.last and std.meta.eql(nodes[n.first].text, n.text);
        const step: usize = @intFromBool(n.tag == .link and !short);
        if (!e.enter) {
            links -= step;
            left += 1;
            continue;
        }
        if (seen[e.node]) return error.Tree;
        seen[e.node] = true;
        entered += 1;
        if (n.tag.isLeaf()) left += 1;
        links += step;
        if (links > 1) return error.Tree;
        if (!std.unicode.utf8ValidateSlice(doc.slice(n.text))) return error.Text;
        if (e.node != 0) {
            const p = nodes[n.parent];
            if (n.prev == 0 and p.first != e.node or n.prev != 0 and nodes[n.prev].next != e.node) return error.Tree;
            if (n.next == 0 and p.last != e.node or n.next != 0 and nodes[n.next].prev != e.node) return error.Tree;
            const fits = switch (p.tag) {
                .document, .quote, .item, .footnote => n.tag.isBlock() and (n.tag != .footnote or isPlaced(doc, n)) and n.tag != .item and n.tag != .row and n.tag != .cell and n.tag != .document,
                .list => n.tag == .item,
                .table => n.tag == .row,
                .row => n.tag == .cell,
                else => !n.tag.isBlock() and !p.tag.isLeaf(),
            };
            if (!fits) return error.Tree;
            if (n.tag.isBlock()) {
                if (n.line < p.line or n.end_line < n.line or n.end_line > p.end_line) return error.Tree;
                if (n.prev != 0 and n.tag != .cell and n.tag != .footnote and nodes[n.prev].end_line > n.line) return error.Tree;
            }
        }
        if (n.tag == .list and n.first == 0 or n.tag == .table and n.first == 0) return error.Tree;
    }
    if (entered != left) return error.Tree;
}

const elements =
    " a abbr b blockquote br caption center cite code dd del details dfn div dl dt em figcaption figure h1 h2 h3 h4 h5 h6 hr i img input ins kbd li" ++
    " mark ol p pre q rp rt ruby s samp section small span strike strong sub summary sup table tbody td tfoot th thead tr tt u ul var wbr ";
const attributes = " align alt aria-label checked class colspan data-footnote-backref-idx disabled height href id open rowspan src start title type width ";

fn listed(list: []const u8, name: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, list, ' ');
    while (it.next()) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

/// Only known elements and attributes, all closed in order, and no address with a scheme
/// that could run something.
pub fn html(gpa: Allocator, s: []const u8) !void {
    if (!std.unicode.utf8ValidateSlice(s)) return error.Html;
    var open: std.ArrayList([]const u8) = .empty;
    defer open.deinit(gpa);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '>') return error.Html;
        if (s[i] != '<') {
            i += 1;
            continue;
        }
        const comment = "<!-- raw HTML omitted -->";
        if (std.mem.startsWith(u8, s[i..], comment)) {
            i += comment.len;
            continue;
        }
        const closing = i + 1 < s.len and s[i + 1] == '/';
        i += if (closing) 2 else 1;
        const start = i;
        while (i < s.len and std.ascii.isAlphanumeric(s[i])) i += 1;
        const name = s[start..i];
        if (!listed(elements, name)) return error.Html;
        if (closing) {
            if (i == s.len or s[i] != '>') return error.Html;
            i += 1;
            if (!std.mem.eql(u8, open.pop() orelse return error.Html, name)) return error.Html;
            continue;
        }
        while (i + 1 < s.len and s[i] == ' ' and s[i + 1] != '/') {
            i += 1;
            const a = i;
            while (i < s.len and (std.ascii.isAlphabetic(s[i]) or s[i] == '-')) i += 1;
            const attribute = s[a..i];
            // Of footnotes. They have no value.
            if (listed(" data-footnotes data-footnote-ref data-footnote-backref ", attribute)) continue;
            if (!listed(attributes, attribute) or !std.mem.startsWith(u8, s[i..], "=\"")) return error.Html;
            i += 2;
            const end = std.mem.indexOfScalarPos(u8, s, i, '"') orelse return error.Html;
            const value = s[i..end];
            i = end + 1;
            if (std.mem.indexOfAny(u8, value, "<>") != null) return error.Html;
            // Nothing in a document can choose these freely.
            if (std.mem.eql(u8, attribute, "id") and !std.mem.startsWith(u8, value, "fn-") and !std.mem.startsWith(u8, value, "fnref-")) return error.Html;
            if (std.mem.eql(u8, attribute, "class") and !std.mem.startsWith(u8, value, "language-") and !listed(" footnotes footnote-ref footnote-backref ", value)) return error.Html;
            if (std.mem.eql(u8, attribute, "href") or std.mem.eql(u8, attribute, "src")) {
                for (value) |c| if (c <= ' ' or c >= 0x7f) return error.Html;
                const to = value[0 .. std.mem.indexOfAny(u8, value, "/?#") orelse value.len];
                if (std.mem.indexOfScalar(u8, to, ':')) |colon| {
                    const scheme = to[0..colon];
                    for ([_][]const u8{ "javascript", "vbscript", "data", "file", "blob" }) |x| {
                        if (std.ascii.eqlIgnoreCase(x, scheme) and !std.ascii.startsWithIgnoreCase(value, "data:image/")) return error.Html;
                    }
                }
            }
        }
        const empty = std.mem.startsWith(u8, s[i..], " />");
        if (empty) i += 3 else if (i < s.len and s[i] == '>') i += 1 else return error.Html;
        const is_empty = listed(" br hr img input wbr ", name);
        if (empty != is_empty) return error.Html;
        if (!empty) try open.append(gpa, name);
    }
    if (open.items.len != 0) return error.Html;
}

/// No control characters but line feeds and SGR sequences, which end on their line; none
/// that reorder; and no line that is too wide, except of code.
pub fn terminal(doc: *const Document, s: []const u8, width: usize, styles: bool) !void {
    if (!std.unicode.utf8ValidateSlice(s)) return error.Terminal;
    var code = false;
    for (doc.nodes.items) |n| code = code or n.tag == .code_block;
    // The renderer writes U+200E itself where a document has text that runs to the left.
    var marks = false;
    for ([_][]const u8{ doc.content.items, doc.decoded.items }) |text| {
        for (text) |c| marks = marks or c >= 0xd6;
    }
    var column: usize = 0;
    var styled = false;
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch return error.Terminal;
        const c = std.unicode.utf8Decode(s[i..][0..n]) catch return error.Terminal;
        i += n;
        if (c == '\n') {
            if (styled) return error.Terminal;
            if (!code and column > @max(width, 20)) return error.Terminal;
            column = 0;
            continue;
        }
        if (c == 0x1b) {
            if (!styles or i == s.len or s[i] != '[') return error.Terminal;
            const end = std.mem.indexOfScalarPos(u8, s, i, 'm') orelse return error.Terminal;
            const sequence = s[i + 1 .. end];
            for (sequence) |x| if (!std.ascii.isDigit(x) and x != ';') return error.Terminal;
            styled = !std.mem.eql(u8, sequence, "0");
            i = end + 1;
            continue;
        }
        if (isControl(c)) return error.Terminal;
        if (reorders(c) and !(c == 0x200e and marks)) return error.Terminal;
        column += md.chars.width(c);
    }
    if (styled or column != 0) return error.Terminal;
}
