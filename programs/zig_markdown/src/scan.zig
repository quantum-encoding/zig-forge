//! Pieces of syntax that both the block and the inline parser look for. Each function
//! gets the text and an offset in it, and returns the offset behind what it found.

const std = @import("std");
const chars = @import("chars.zig");
const isSpace = chars.isSpace;

pub fn skipSpaces(s: []const u8, from: usize) usize {
    var i = from;
    while (i < s.len and isSpace(s[i])) i += 1;
    return i;
}

pub fn skipBlanks(s: []const u8, from: usize) usize {
    var i = from;
    while (i < s.len and chars.isBlank(s[i])) i += 1;
    return i;
}

pub const Piece = struct { start: usize, end: usize, after: usize };

/// `[label]`, without the brackets.
pub fn label(s: []const u8, from: usize) ?Piece {
    if (from >= s.len or s[from] != '[') return null;
    var i = from + 1;
    var blank = true;
    while (i < s.len and i - from <= 1000) : (i += 1) switch (s[i]) {
        '[' => return null,
        ']' => return if (blank) null else .{ .start = from + 1, .end = i, .after = i + 1 },
        '\\' => {
            blank = false;
            if (i + 1 < s.len and chars.isPunctuation(s[i + 1])) i += 1;
        },
        else => |c| blank = blank and isSpace(c),
    };
    return null;
}

/// The start of a footnote, `[^label]:`.
pub fn footnote(s: []const u8) ?Piece {
    if (!std.mem.startsWith(u8, s, "[^")) return null;
    var i: usize = 2;
    while (i < s.len and s[i] != ']' and !chars.isBlank(s[i])) i += 1;
    if (i == 2 or i > 1001 or !std.mem.startsWith(u8, s[i..], "]:")) return null;
    return .{ .start = 2, .end = i, .after = i + 2 };
}

/// The most parentheses inside each other in a destination without `<>`, as in cmark. It
/// also bounds how often a text full of unfinished links is read.
const parens_max = 32;

/// Where a link goes, not unescaped yet.
pub fn destination(s: []const u8, from: usize) ?Piece {
    var i = from;
    if (i < s.len and s[i] == '<') {
        i += 1;
        while (i < s.len) : (i += 1) switch (s[i]) {
            '>' => return .{ .start = from + 1, .end = i, .after = i + 1 },
            '<', '\n' => return null,
            '\\' => if (i + 1 < s.len and chars.isPunctuation(s[i + 1])) {
                i += 1;
            },
            else => {},
        };
        return null;
    }
    var open: usize = 0;
    while (i < s.len) : (i += 1) switch (s[i]) {
        '\\' => if (i + 1 < s.len and chars.isPunctuation(s[i + 1])) {
            i += 1;
        },
        '(' => {
            open += 1;
            if (open > parens_max) return null;
        },
        ')' => {
            if (open == 0) break;
            open -= 1;
        },
        0...' ', 0x7f => break,
        else => {},
    };
    if (open != 0) return null;
    return .{ .start = from, .end = i, .after = i };
}

pub fn title(s: []const u8, from: usize) ?Piece {
    if (from >= s.len) return null;
    const close: u8 = switch (s[from]) {
        '"', '\'' => |c| c,
        '(' => ')',
        else => return null,
    };
    var i = from + 1;
    while (i < s.len) : (i += 1) {
        if (s[i] == close) return .{ .start = from + 1, .end = i, .after = i + 1 };
        if (s[i] == '(' and close == ')') return null;
        if (s[i] == '\\' and i + 1 < s.len and chars.isPunctuation(s[i + 1])) i += 1;
    }
    return null;
}

pub const Definition = struct { label: Piece, destination: Piece, title: ?Piece, after: usize };

/// A link reference definition, up to and with the end of its last line.
pub fn definition(s: []const u8, from: usize) ?Definition {
    const l = label(s, from) orelse return null;
    if (l.after >= s.len or s[l.after] != ':') return null;
    const at = skipSpaces(s, l.after + 1);
    const to = destination(s, at) orelse return null;
    if (to.after == at) return null;
    const gap = skipSpaces(s, to.after);
    if (gap > to.after) if (title(s, gap)) |t| {
        const end = skipBlanks(s, t.after);
        if (end == s.len or s[end] == '\n') return .{ .label = l, .destination = to, .title = t, .after = @min(end + 1, s.len) };
    };
    const end = skipBlanks(s, to.after);
    if (end < s.len and s[end] != '\n') return null;
    return .{ .label = l, .destination = to, .title = null, .after = @min(end + 1, s.len) };
}

pub fn tagName(s: []const u8, from: usize) ?usize {
    if (from >= s.len or !std.ascii.isAlphabetic(s[from])) return null;
    var i = from + 1;
    while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '-')) i += 1;
    return i;
}

pub const Attribute = struct { name: []const u8, value: ?[]const u8, after: usize };

/// One attribute, with the space that has to come before it.
pub fn attribute(s: []const u8, from: usize) ?Attribute {
    const start = skipSpaces(s, from);
    if (start == from or start == s.len) return null;
    if (!std.ascii.isAlphabetic(s[start]) and s[start] != '_' and s[start] != ':') return null;
    var i = start + 1;
    while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or std.mem.indexOfScalar(u8, "_.:-", s[i]) != null)) i += 1;
    var a: Attribute = .{ .name = s[start..i], .value = null, .after = i };
    i = skipSpaces(s, i);
    if (i == s.len or s[i] != '=') return a;
    i = skipSpaces(s, i + 1);
    if (i == s.len) return null;
    if (s[i] == '"' or s[i] == '\'') {
        const end = std.mem.indexOfScalarPos(u8, s, i + 1, s[i]) orelse return null;
        a.value = s[i + 1 .. end];
        a.after = end + 1;
        return a;
    }
    const v = i;
    while (i < s.len and !isSpace(s[i]) and std.mem.indexOfScalar(u8, "\"'=<>`", s[i]) == null) i += 1;
    if (i == v) return null;
    a.value = s[v..i];
    a.after = i;
    return a;
}

/// An opening or closing tag that starts with the '<' at `from`.
pub fn tag(s: []const u8, from: usize) ?usize {
    if (from + 1 >= s.len) return null;
    if (s[from + 1] == '/') {
        const end = skipSpaces(s, tagName(s, from + 2) orelse return null);
        return if (end < s.len and s[end] == '>') end + 1 else null;
    }
    var i = tagName(s, from + 1) orelse return null;
    while (attribute(s, i)) |a| i = a.after;
    i = skipSpaces(s, i);
    if (i < s.len and s[i] == '/') i += 1;
    return if (i < s.len and s[i] == '>') i + 1 else null;
}

const block_names = [_][]const u8{
    "address",  "article",  "aside",   "base",     "basefont", "blockquote", "body",   "caption", "center",   "col",
    "colgroup", "dd",       "details", "dialog",   "dir",      "div",        "dl",     "dt",      "fieldset", "figcaption",
    "figure",   "footer",   "form",    "frame",    "frameset", "h1",         "h2",     "h3",      "h4",       "h5",
    "h6",       "head",     "header",  "hr",       "html",     "iframe",     "legend", "li",      "link",     "main",
    "menu",     "menuitem", "nav",     "noframes", "ol",       "optgroup",   "option", "p",       "param",    "search",
    "section",  "summary",  "table",   "tbody",    "td",       "tfoot",      "th",     "thead",   "title",    "tr",
    "track",    "ul",
};

/// How an HTML block goes on: until a line has a certain text, or until a blank line.
pub const HtmlEnd = enum { raw_text, comment, instruction, declaration, cdata, blank };

/// Whether the line, which starts with '<', starts an HTML block. `any` allows blocks that
/// start with a tag of any name, which cannot interrupt a paragraph.
pub fn htmlBlock(line: []const u8, any: bool) ?HtmlEnd {
    if (line.len < 2) return null;
    if (std.mem.startsWith(u8, line, "<!--")) return .comment;
    if (line[1] == '?') return .instruction;
    if (std.mem.startsWith(u8, line, "<![CDATA[")) return .cdata;
    if (line[1] == '!') return if (line.len > 2 and std.ascii.isAlphabetic(line[2])) .declaration else null;
    const closing = line[1] == '/';
    const start: usize = if (closing) 2 else 1;
    const end = tagName(line, start) orelse return null;
    const name = line[start..end];
    const last = end == line.len or isSpace(line[end]) or line[end] == '>';
    if (!closing and last) for ([_][]const u8{ "script", "pre", "style", "textarea" }) |n| {
        if (std.ascii.eqlIgnoreCase(n, name)) return .raw_text;
    };
    if (last or (line[end] == '/' and end + 1 < line.len and line[end + 1] == '>')) for (block_names) |n| {
        if (std.ascii.eqlIgnoreCase(n, name)) return .blank;
    };
    if (!any) return null;
    const after = tag(line, 0) orelse return null;
    return if (skipBlanks(line, after) == line.len) .blank else null;
}

pub fn htmlEnds(line: []const u8, how: HtmlEnd) bool {
    return switch (how) {
        .raw_text => {
            var i: usize = 0;
            while (std.mem.indexOfPos(u8, line, i, "</")) |at| : (i = at + 2) {
                for ([_][]const u8{ "script>", "pre>", "style>", "textarea>" }) |n| {
                    if (std.ascii.startsWithIgnoreCase(line[at + 2 ..], n)) return true;
                }
            }
            return false;
        },
        .comment => std.mem.indexOf(u8, line, "-->") != null,
        .instruction => std.mem.indexOf(u8, line, "?>") != null,
        .declaration => std.mem.indexOfScalar(u8, line, '>') != null,
        .cdata => std.mem.indexOf(u8, line, "]]>") != null,
        .blank => false,
    };
}
