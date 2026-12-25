//! Second half of the parser: the text of paragraphs, headings and cells to inline nodes.
//!
//! Nothing is read again more than a fixed number of times. Where a search could fail over
//! and over, the first failure is remembered: per kind of delimiter, per kind of HTML, and
//! for backticks by looking in a sorted list of all runs.

const std = @import("std");
const chars = @import("chars.zig");
const scan = @import("scan.zig");
const Autolink = @import("autolink.zig");
const Document = @import("Document.zig");
const References = @import("References.zig");
const Options = @import("root.zig").Options;
const Index = Document.Index;
const none = Document.none;
const Span = Document.Span;
const Inlines = @This();

/// A run of `*`, `_` or `~` that may start or end emphasis.
const Delimiter = struct {
    node: Index,
    char: u8,
    /// Of the run as it was written.
    len: u32,
    left: u32,
    can_open: bool,
    can_close: bool,
    prev: u32 = no_delimiter,
    next: u32 = no_delimiter,
};
const no_delimiter = std.math.maxInt(u32);

/// A `[` or `![` that may start a link or an image.
const Bracket = struct {
    node: Index,
    image: bool,
    after: usize,
    /// How many delimiters were before it.
    delimiters: usize,
    /// Another bracket opened inside, so what it holds is not a label.
    nested: bool = false,
};

const Run = struct {
    len: usize,
    start: usize,

    fn lessThan(_: void, a: Run, b: Run) bool {
        return if (a.len != b.len) a.len < b.len else a.start < b.start;
    }
};

doc: *Document,
refs: *References,
options: Options,
delimiters: std.ArrayList(Delimiter) = .empty,
brackets: std.ArrayList(Bracket) = .empty,
backticks: std.ArrayList(Run) = .empty,

/// The block at hand, and its text, which starts at `base` in the document's content.
block: Index = none,
s: []u8 = &.{},
base: u32 = 0,
pos: usize = 0,
/// Text from here to `pos` has no node yet.
pending: usize = 0,
special: [256]bool,
links: Autolink = .{ .text = "" },
/// Brackets below this one are around a link already.
inactive: usize = 0,
listed_backticks: bool = false,
missed_links: bool = false,
no_more: struct { comment: bool = false, instruction: bool = false, declaration: bool = false, cdata: bool = false } = .{},

pub fn run(doc: *Document, refs: *References, options: Options) !void {
    var p: Inlines = .{ .doc = doc, .refs = refs, .options = options, .special = @splat(false) };
    defer p.delimiters.deinit(doc.gpa);
    defer p.brackets.deinit(doc.gpa);
    defer p.backticks.deinit(doc.gpa);
    for ("\n\\`&<*_[]!") |c| p.special[c] = true;
    if (options.strikethrough) p.special['~'] = true;
    if (options.autolinks) for (":w") |c| {
        p.special[c] = true;
    };
    const blocks = doc.nodes.items.len;
    for (1..blocks) |i| switch (doc.nodes.items[i].tag) {
        .paragraph, .heading, .cell => try p.parse(@intCast(i)),
        else => {},
    };
}

fn parse(p: *Inlines, block: Index) !void {
    const span = p.doc.at(block).text;
    if (span.len == 0) return;
    p.block = block;
    p.s = p.doc.content.items[span.start..][0..span.len];
    p.base = span.start;
    p.pos = 0;
    p.pending = 0;
    p.delimiters.clearRetainingCapacity();
    p.brackets.clearRetainingCapacity();
    p.links = .{ .text = p.s };
    p.inactive = 0;
    p.listed_backticks = false;
    p.missed_links = false;
    p.no_more = .{};
    const s = p.s;
    while (p.pos < s.len) {
        const c = s[p.pos];
        if (!p.special[c]) {
            p.pos += 1;
            continue;
        }
        const done = switch (c) {
            '\n' => try p.lineEnd(),
            '\\' => try p.backslash(),
            '`' => try p.code(),
            '&' => try p.reference(),
            '<' => try p.angle(),
            '*', '_', '~' => try p.delimiter(c),
            '[' => try p.open(1),
            '!' => p.pos + 1 < s.len and s[p.pos + 1] == '[' and
                // Here the '!' is the end of a sentence.
                !(p.options.footnotes and p.pos + 2 < s.len and s[p.pos + 2] == '^') and try p.open(2),
            ']' => try p.close(),
            else => try p.address(c),
        };
        if (!done) p.pos += 1;
    }
    try p.flush(s.len);
    try p.emphasis(0);
    try p.finish();
}

// Nodes

fn spanOf(p: *const Inlines, start: usize, end: usize) Span {
    return .{ .start = p.base + @as(u32, @intCast(start)), .len = @intCast(end - start) };
}

fn add(p: *Inlines, node: Document.Node) !Index {
    const i = try p.doc.create(node);
    p.doc.append(p.block, i);
    return i;
}

/// Makes a node of the text before `end` that has none.
fn flush(p: *Inlines, end: usize) !void {
    if (end > p.pending) _ = try p.add(.{ .tag = .text, .text = p.spanOf(p.pending, end) });
    p.pending = end;
}

/// Adds a node for the text from `pos` to `end`.
fn put(p: *Inlines, node: Document.Node, end: usize) !Index {
    try p.flush(p.pos);
    p.pos = end;
    p.pending = end;
    return p.add(node);
}

// One function for each special character. They return false when it is only text.

fn lineEnd(p: *Inlines) !bool {
    const at = p.pos;
    var end = at;
    while (end > p.pending and chars.isBlank(p.s[end - 1])) end -= 1;
    const hard = at - p.pending >= 2 and p.s[at - 1] == ' ' and p.s[at - 2] == ' ';
    try p.flush(end);
    _ = try p.add(.{ .tag = if (hard) .hard_break else .soft_break });
    p.pos = scan.skipBlanks(p.s, at + 1);
    p.pending = p.pos;
    return true;
}

fn backslash(p: *Inlines) !bool {
    const next = p.pos + 1;
    if (next == p.s.len) return false;
    if (p.s[next] == '\n') {
        _ = try p.put(.{ .tag = .hard_break }, scan.skipBlanks(p.s, next + 1));
        return true;
    }
    if (!chars.isPunctuation(p.s[next])) return false;
    try p.flush(p.pos);
    p.pending = next;
    p.pos = next + 1;
    return true;
}

fn code(p: *Inlines) !bool {
    const s = p.s;
    var start = p.pos;
    while (start < s.len and s[start] == '`') start += 1;
    const len = start - p.pos;
    if (!p.listed_backticks) {
        p.listed_backticks = true;
        p.backticks.clearRetainingCapacity();
        var i = start;
        while (std.mem.indexOfScalarPos(u8, s, i, '`')) |at| {
            i = at;
            while (i < s.len and s[i] == '`') i += 1;
            try p.backticks.append(p.doc.gpa, .{ .len = i - at, .start = at });
        }
        std.sort.block(Run, p.backticks.items, {}, Run.lessThan);
    }
    const runs = p.backticks.items;
    const want: Run = .{ .len = len, .start = start };
    var lo: usize = 0;
    var hi = runs.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (Run.lessThan({}, runs[mid], want)) lo = mid + 1 else hi = mid;
    }
    if (lo == runs.len or runs[lo].len != len) {
        p.pos = start;
        return true;
    }
    var end = runs[lo].start;
    const after = end + len;
    std.mem.replaceScalar(u8, s[start..end], '\n', ' ');
    if (end - start > 2 and s[start] == ' ' and s[end - 1] == ' ' and std.mem.trim(u8, s[start..end], " ").len > 0) {
        start += 1;
        end -= 1;
    }
    _ = try p.put(.{ .tag = .code, .text = p.spanOf(start, end) }, after);
    return true;
}

fn reference(p: *Inlines) !bool {
    const r = chars.reference(p.s[p.pos..]) orelse return false;
    const out = &p.doc.decoded;
    const start = out.items.len;
    if (start + r.bytes_len >= Document.decoded_bit) return error.InputTooLong;
    try out.appendSlice(p.doc.gpa, r.bytes[0..r.bytes_len]);
    _ = try p.put(.{ .tag = .text, .text = .{ .start = @as(u32, @intCast(start)) | Document.decoded_bit, .len = r.bytes_len } }, p.pos + r.len);
    return true;
}

fn angle(p: *Inlines) !bool {
    const s = p.s;
    const at = p.pos;
    if (uriEnd(s, at + 1)) |end| {
        // Backslashes are part of an address, but references of characters are not.
        try p.addLink(try p.refs.decode(.only_references, s[at + 1 .. end]), .none, end + 1);
    } else if (emailEnd(s, at + 1)) |end| {
        try p.addLink(p.spanOf(at + 1, end), .mailto, end + 1);
    } else {
        const end = p.htmlEnd() orelse return false;
        _ = try p.put(.{ .tag = .html, .text = p.spanOf(at, end) }, end);
    }
    return true;
}

fn uriEnd(s: []const u8, from: usize) ?usize {
    if (from == s.len or !std.ascii.isAlphabetic(s[from])) return null;
    var i = from + 1;
    while (i < s.len and i - from < 32 and (std.ascii.isAlphanumeric(s[i]) or s[i] == '+' or s[i] == '.' or s[i] == '-')) i += 1;
    if (i == s.len or s[i] != ':' or i - from < 2) return null;
    while (i < s.len and s[i] > ' ' and s[i] != '<' and s[i] != '>') i += 1;
    return if (i < s.len and s[i] == '>') i else null;
}

fn emailEnd(s: []const u8, from: usize) ?usize {
    var i = from;
    while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or std.mem.indexOfScalar(u8, ".!#$%&'*+/=?^_`{|}~-", s[i]) != null)) i += 1;
    if (i == from or i == s.len or s[i] != '@') return null;
    while (true) {
        const start = i + 1;
        i = start;
        while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '-')) i += 1;
        if (i == start or i - start > 63 or s[start] == '-' or s[i - 1] == '-' or i == s.len) return null;
        if (s[i] == '>') return i;
        if (s[i] != '.') return null;
    }
}

fn htmlEnd(p: *Inlines) ?usize {
    const at = p.pos;
    const s = p.s[at..];
    if (scan.tag(p.s, at)) |end| return end;
    if (s.len < 3) return null;
    if (s[1] == '?') return p.until(at + 2, "?>", &p.no_more.instruction);
    if (s[1] != '!') return null;
    if (std.mem.startsWith(u8, s, "<!-->")) return at + 5;
    if (std.mem.startsWith(u8, s, "<!--->")) return at + 6;
    if (std.mem.startsWith(u8, s, "<!--")) return p.until(at + 4, "-->", &p.no_more.comment);
    if (std.mem.startsWith(u8, s, "<![CDATA[")) return p.until(at + 9, "]]>", &p.no_more.cdata);
    if (std.ascii.isAlphabetic(s[2])) return p.until(at + 2, ">", &p.no_more.declaration);
    return null;
}

fn until(p: *Inlines, from: usize, end: []const u8, missing: *bool) ?usize {
    if (missing.*) return null;
    if (std.mem.indexOfPos(u8, p.s, from, end)) |i| return i + end.len;
    missing.* = true;
    return null;
}

fn addLink(p: *Inlines, text: Span, prefix: Document.Prefix, after: usize) !void {
    const link = try p.put(.{ .tag = .link, .level = @intFromEnum(prefix), .text = text }, after);
    p.doc.append(link, try p.doc.create(.{ .tag = .text, .text = text }));
}

/// A ':' or 'w' that may be part of an address.
fn address(p: *Inlines, c: u8) !bool {
    if (c == 'w' and !std.mem.startsWith(u8, p.s[p.pos..], "www.") or c == ':' and !std.mem.startsWith(u8, p.s[p.pos..], "://")) return false;
    if (p.brackets.items.len > 0) {
        // It could become part of a link. `finish` looks again.
        p.missed_links = true;
        return false;
    }
    p.links.from = p.pending;
    const m = (if (c == 'w') p.links.www(p.pos, false) else p.links.url(p.pos, false)) orelse return false;
    p.pos = m.start;
    try p.addLink(p.spanOf(m.start, m.end), m.prefix, m.end);
    return true;
}

fn delimiter(p: *Inlines, c: u8) !bool {
    const s = p.s;
    const at = p.pos;
    var end = at;
    while (end < s.len and s[end] == c) end += 1;
    p.pos = end;
    if (c == '~' and end - at > 2) return true;
    const before: u21 = if (at == 0) '\n' else chars.decodeLast(s[0..at]);
    const after: u21 = if (end == s.len) '\n' else chars.decode(s[end..]).c;
    const space_before = chars.isUnicodeSpace(before);
    const space_after = chars.isUnicodeSpace(after);
    const mark_before = chars.isUnicodePunctuation(before);
    const mark_after = chars.isUnicodePunctuation(after);
    const left = !space_after and (!mark_after or space_before or mark_before);
    const right = !space_before and (!mark_before or space_after or mark_after);
    const can_open = left and (c != '_' or !right or mark_before);
    const can_close = right and (c != '_' or !left or mark_after);
    if (!can_open and !can_close) return true;
    p.pos = at;
    const node = try p.put(.{ .tag = .text, .text = p.spanOf(at, end) }, end);
    const len: u32 = @intCast(end - at);
    try p.delimiters.append(p.doc.gpa, .{ .node = node, .char = c, .len = len, .left = len, .can_open = can_open, .can_close = can_close });
    return true;
}

fn open(p: *Inlines, len: usize) !bool {
    const end = p.pos + len;
    const node = try p.put(.{ .tag = .text, .text = p.spanOf(p.pos, end) }, end);
    const b = &p.brackets;
    if (b.items.len > 0) b.items[b.items.len - 1].nested = true;
    try b.append(p.doc.gpa, .{ .node = node, .image = len == 2, .after = end, .delimiters = p.delimiters.items.len });
    return true;
}

const Target = struct { destination: Span, title: Span, after: usize };

fn close(p: *Inlines) !bool {
    const b = p.brackets.pop() orelse return false;
    const active = b.image or p.brackets.items.len >= p.inactive;
    p.inactive = @min(p.inactive, p.brackets.items.len);
    if (!active) return false;
    const to = try p.inlineTarget() orelse try p.referenceTarget(b) orelse return p.note(b);
    try p.flush(p.pos);
    p.pos = to.after;
    p.pending = to.after;
    try p.emphasis(b.delimiters);
    const doc = p.doc;
    const link = try doc.create(.{ .tag = if (b.image) .image else .link, .text = to.destination, .extra = .{ .span = to.title } });
    const first = doc.at(b.node).next;
    if (first != none) doc.move(first, doc.at(p.block).last, link);
    doc.insertAfter(b.node, link);
    doc.unlink(b.node);
    // A link holds no links.
    if (!b.image) p.inactive = p.brackets.items.len;
    return true;
}

/// Makes a reference to a footnote of what is in the brackets, if it is `^` and a label. If
/// there is no such footnote, all of it is plain text, as on GitHub.
fn note(p: *Inlines, b: Bracket) !bool {
    const label = p.s[b.after..p.pos];
    if (!p.options.footnotes or b.nested or label.len < 2 or label[0] != '^') return false;
    const n = try p.refs.useNote(label[1..]);
    try p.flush(p.pos);
    const doc = p.doc;
    while (doc.at(b.node).next != none) doc.unlink(doc.at(b.node).next);
    p.delimiters.shrinkRetainingCapacity(b.delimiters);
    const node = doc.at(b.node);
    if (n) |x| {
        node.tag = .note;
        node.text = doc.at(x.node).text;
        node.extra = .{ .note = .{ .number = x.number, .uses = x.uses } };
    } else node.text = p.spanOf(b.after - 1, p.pos + 1);
    p.pos += 1;
    p.pending = p.pos;
    return true;
}

fn inlineTarget(p: *Inlines) !?Target {
    const s = p.s;
    if (p.pos + 1 >= s.len or s[p.pos + 1] != '(') return null;
    const to = scan.destination(s, scan.skipSpaces(s, p.pos + 2)) orelse return null;
    var end = scan.skipSpaces(s, to.after);
    const title = if (end > to.after) scan.title(s, end) else null;
    if (title) |t| end = scan.skipSpaces(s, t.after);
    if (end == s.len or s[end] != ')') return null;
    return .{
        .destination = try p.refs.decode(.with_escapes, s[to.start..to.end]),
        .title = if (title) |t| try p.refs.decode(.with_escapes, s[t.start..t.end]) else .{},
        .after = end + 1,
    };
}

fn referenceTarget(p: *Inlines, b: Bracket) !?Target {
    const s = p.s;
    var label: []const u8 = s[b.after..p.pos];
    var after = p.pos + 1;
    if (scan.label(s, after)) |l| {
        label = s[l.start..l.end];
        after = l.after;
    } else {
        if (b.nested) return null;
        if (std.mem.startsWith(u8, s[after..], "[]")) after += 2;
    }
    const d = try p.refs.find(label) orelse return null;
    return .{ .destination = d.destination, .title = d.title, .after = after };
}

// Emphasis

/// Kinds of closing delimiters. What one of a kind did not match, no other of it does.
fn kindOf(d: *const Delimiter) usize {
    if (d.char == '~') return 11 + d.len;
    return @as(usize, @intFromBool(d.char == '_')) * 6 + @as(usize, @intFromBool(d.can_open)) * 3 + d.len % 3;
}

fn matches(o: *const Delimiter, c: *const Delimiter) bool {
    if (!o.can_open or o.char != c.char) return false;
    if (o.char == '~') return o.len == c.len;
    return !(o.can_close or c.can_open) or (o.len + c.len) % 3 != 0 or c.len % 3 == 0;
}

/// Makes emphasis of the delimiters from number `bottom` on, and forgets them.
fn emphasis(p: *Inlines, bottom: usize) !void {
    const list = p.delimiters.items;
    defer p.delimiters.shrinkRetainingCapacity(bottom);
    if (bottom == list.len) return;
    for (list[bottom..], bottom..) |*d, i| {
        d.prev = if (i == bottom) no_delimiter else @intCast(i - 1);
        d.next = if (i + 1 == list.len) no_delimiter else @intCast(i + 1);
    }
    var searched: [14]usize = @splat(bottom);
    const doc = p.doc;
    var at: u32 = @intCast(bottom);
    while (at != no_delimiter) {
        const c = &list[at];
        if (!c.can_close) {
            at = c.next;
            continue;
        }
        const from = &searched[kindOf(c)];
        var i = c.prev;
        while (i != no_delimiter and i >= from.* and !matches(&list[i], c)) i = list[i].prev;
        if (i == no_delimiter or i < from.*) {
            from.* = at;
            const next = c.next;
            if (!c.can_open) remove(list, at);
            at = next;
            continue;
        }
        const o = &list[i];
        const use: u32 = if (c.char == '~') c.len else if (o.left >= 2 and c.left >= 2) 2 else 1;
        const node = try doc.create(.{ .tag = if (c.char == '~') .strikethrough else if (use == 2) .strong else .emphasis });
        const first = doc.at(o.node).next;
        if (first != c.node) doc.move(first, doc.at(c.node).prev, node);
        doc.insertAfter(o.node, node);
        o.next = at;
        c.prev = i;
        o.left -= use;
        c.left -= use;
        doc.at(o.node).text.len -= use;
        doc.at(c.node).text.start += use;
        doc.at(c.node).text.len -= use;
        if (o.left == 0) {
            doc.unlink(o.node);
            remove(list, i);
        }
        if (c.left == 0) {
            doc.unlink(c.node);
            const next = c.next;
            remove(list, at);
            at = next;
        }
    }
}

fn remove(list: []Delimiter, i: u32) void {
    const d = list[i];
    if (d.prev != no_delimiter) list[d.prev].next = d.next;
    if (d.next != no_delimiter) list[d.next].prev = d.prev;
}

// Afterwards

/// Joins text nodes that lie side by side, and makes links of the addresses in them.
fn finish(p: *Inlines) !void {
    const doc = p.doc;
    const look = p.options.autolinks and (p.missed_links or std.mem.indexOfScalar(u8, p.s, '@') != null);
    var w = doc.walk(p.block);
    while (w.next()) |e| {
        if (!e.enter) continue;
        switch (doc.at(e.node).tag) {
            .link, .image => {
                w.skip(e.node);
                var inner = doc.walk(e.node);
                while (inner.next()) |x| {
                    if (x.enter and doc.at(x.node).tag == .text) {
                        p.join(x.node);
                        inner.skip(x.node);
                    }
                }
            },
            .text => {
                p.join(e.node);
                const last = if (look) try p.findLinks(e.node) else e.node;
                w.skip(last);
            },
            else => {},
        }
    }
}

fn join(p: *Inlines, node: Index) void {
    const doc = p.doc;
    const n = doc.at(node);
    while (n.next != none) {
        const m = doc.at(n.next);
        if (m.tag != .text or m.text.start != n.text.start + n.text.len) return;
        n.text.len += m.text.len;
        doc.unlink(n.next);
    }
}

/// Returns the last of the nodes that `node` became.
fn findLinks(p: *Inlines, node: Index) !Index {
    const doc = p.doc;
    const span = doc.at(node).text;
    if (span.start & Document.decoded_bit != 0) return node;
    var last = node;
    var start: usize = span.start - p.base;
    const end = start + span.len;
    var a: Autolink = .{ .text = p.s[0..end], .from = start };
    var i = start;
    while (std.mem.indexOfAnyPos(u8, a.text, i, "@:w")) |at| {
        const m = (switch (a.text[at]) {
            '@' => a.email(at),
            ':' => a.url(at, true),
            else => a.www(at, true),
        }) orelse {
            i = at + 1;
            continue;
        };
        const text = p.spanOf(m.start, m.end);
        const link = try doc.create(.{ .tag = .link, .level = @intFromEnum(m.prefix), .text = text });
        doc.append(link, try doc.create(.{ .tag = .text, .text = text }));
        doc.insertAfter(last, link);
        doc.at(last).text = p.spanOf(start, m.start);
        if (m.start == start) doc.unlink(last);
        last = link;
        start = m.end;
        i = m.end;
        a.from = m.end;
        if (m.end < end) {
            const more = try doc.create(.{ .tag = .text, .text = p.spanOf(m.end, end) });
            doc.insertAfter(link, more);
            last = more;
        }
    }
    return last;
}
