//! First half of the parser: lines to blocks. The text of paragraphs, headings and cells
//! is left in `Document.content` for inlines.zig.
//!
//! The work for a line depends on its length and not on how many containers are open:
//! an unbroken row of list items goes on over a blank line without being looked at.

const std = @import("std");
const chars = @import("chars.zig");
const scan = @import("scan.zig");
const Document = @import("Document.zig");
const References = @import("References.zig");
const Options = @import("root.zig").Options;
const Index = Document.Index;
const none = Document.none;
const Blocks = @This();

/// A container that is open.
const Frame = struct {
    node: Index,
    tag: Document.Tag,
    /// Of an item or footnote: columns that a line has to be indented by to belong to it.
    indent: u32 = 0,
    /// Of a list: the bullet, or what follows the number.
    marker: u8 = 0,
    /// Of an item: nothing stands behind the bullet or number.
    bare: bool = false,
    /// Number of the last line that added something. A block that starts later than the
    /// line after it has a blank line before it.
    last_line: u32,
};

const Leaf = union(enum) {
    none,
    paragraph,
    indented,
    fenced: struct { char: u8, len: usize, indent: u32 },
    html: scan.HtmlEnd,
    table: struct { row: Index, alignments: u32, columns: u32 },
};

doc: *Document,
refs: *References,
options: Options,
frames: std.ArrayList(Frame) = .empty,
/// Which of the frames are quotes.
quotes: std.ArrayList(u32) = .empty,
alignments: std.ArrayList(Document.Alignment) = .empty,

leaf: Leaf = .none,
leaf_node: Index = none,
/// Where its text starts in the document's content.
leaf_start: usize = 0,
/// Where the last line of a paragraph starts.
last_start: usize = 0,
/// The parent's `last_line` before the leaf.
leaf_before: u32 = 0,
/// The list that became loose because of the last block, if one did.
loosened: Index = none,
/// Cells that rows were short of and that may still be added.
spare_cells: usize,

line: []const u8 = "",
number: u32 = 0,
/// Offset and column of what is not used yet of the line. When a tab is used in part,
/// `offset` is at the tab, and `column` inside it.
offset: usize = 0,
column: u32 = 0,
in_tab: bool = false,
/// Offset and column of the first character that is neither space nor tab.
next: usize = 0,
next_column: u32 = 0,
/// For `*`, `-` and `_`: how much of the line's end consists of it, spaces and tabs.
rule_from: [3]?usize = @splat(null),

pub fn run(doc: *Document, refs: *References, source: []const u8, options: Options) !void {
    var b: Blocks = .{ .doc = doc, .refs = refs, .options = options, .spare_cells = 10_000 +| source.len };
    defer b.frames.deinit(doc.gpa);
    defer b.quotes.deinit(doc.gpa);
    defer b.alignments.deinit(doc.gpa);
    _ = try doc.create(.{ .tag = .document, .line = 1 });
    try b.frames.append(doc.gpa, .{ .node = 0, .tag = .document, .last_line = 1 });

    var at: usize = if (std.mem.startsWith(u8, source, "\u{feff}")) 3 else 0;
    while (at < source.len) {
        const end = std.mem.indexOfAnyPos(u8, source, at, "\r\n") orelse source.len;
        b.line = source[at..end];
        b.number += 1;
        try b.readLine();
        at = end + 1;
        if (end < source.len and source[end] == '\r' and at < source.len and source[at] == '\n') at += 1;
    }
    try b.closeLeaf();
    while (b.frames.items.len > 1) b.closeFrame();
    doc.at(0).end_line = @max(1, b.number);
}

// The line

fn find(b: *Blocks) void {
    if (b.next > b.offset) return;
    b.next = b.offset;
    b.next_column = b.column;
    while (b.next < b.line.len) : (b.next += 1) switch (b.line[b.next]) {
        ' ' => b.next_column += 1,
        '\t' => b.next_column += 4 - b.next_column % 4,
        else => break,
    };
}

fn blank(b: *const Blocks) bool {
    return b.next == b.line.len;
}

fn indent(b: *const Blocks) u32 {
    return b.next_column - b.column;
}

/// Uses up to `n` columns of space.
fn takeColumns(b: *Blocks, n: u32) void {
    const to = b.column + @min(n, b.indent());
    while (b.column < to) {
        const width: u32 = if (b.line[b.offset] == '\t') 4 - b.column % 4 else 1;
        if (b.column + width > to) {
            b.column = to;
            b.in_tab = true;
            return;
        }
        b.column += width;
        b.offset += 1;
        b.in_tab = false;
    }
}

fn takeSpace(b: *Blocks) void {
    b.offset = b.next;
    b.column = b.next_column;
    b.in_tab = false;
}

/// Uses `n` characters other than space, which `next` is at.
fn takeText(b: *Blocks, n: usize) void {
    b.offset = b.next + n;
    b.column = b.next_column + @as(u32, @intCast(n));
    b.next = b.offset;
    b.next_column = b.column;
    b.in_tab = false;
    b.find();
}

fn rest(b: *const Blocks) []const u8 {
    return b.line[b.next..];
}

fn readLine(b: *Blocks) !void {
    b.offset = 0;
    b.column = 0;
    b.in_tab = false;
    b.next = 0;
    b.next_column = 0;
    b.rule_from = @splat(null);
    b.find();

    // Which containers go on?
    var matched: usize = 1;
    var quotes: usize = 0;
    while (matched < b.frames.items.len) : (matched += 1) {
        const f = &b.frames.items[matched];
        switch (f.tag) {
            .quote => {
                if (b.blank() or b.indent() > 3 or b.line[b.next] != '>') break;
                b.takeQuote();
                quotes += 1;
            },
            .item, .footnote => if (b.indent() >= f.indent) {
                b.takeColumns(f.indent);
            } else if (b.blank()) {
                b.takeSpace();
                matched = if (quotes < b.quotes.items.len) b.quotes.items[quotes] else b.frames.items.len;
                break;
            } else break,
            else => {},
        }
    }
    // An item can start with only one blank line.
    if (b.blank() and matched == b.frames.items.len and b.top().bare and b.top().last_line == b.doc.at(b.top().node).line) matched -= 1;
    const all = matched == b.frames.items.len;
    if (all) switch (b.leaf) {
        .fenced => |f| {
            if (b.indent() <= 3 and !b.blank() and b.line[b.next] == f.char) {
                const text = b.rest();
                var n: usize = 0;
                while (n < text.len and text[n] == f.char) n += 1;
                if (n >= f.len and scan.skipBlanks(text, n) == text.len) {
                    b.done(matched);
                    return b.closeLeaf();
                }
            }
            b.takeColumns(f.indent);
            try b.addLine();
            return b.done(matched);
        },
        .indented => if (b.indent() >= 4 or b.blank()) {
            b.takeColumns(4);
            try b.addLine();
            // Blank lines at the end do not belong to it.
            return if (b.blank()) b.doneBlank(quotes) else b.done(matched);
        },
        .html => |how| if (how != .blank or !b.blank()) {
            const text = b.line[b.offset..];
            try b.addLine();
            if (b.blank()) b.doneBlank(quotes) else b.done(matched);
            if (scan.htmlEnds(text, how)) try b.closeLeaf();
            return;
        },
        else => {},
    };

    if (b.blank()) {
        if (all) try b.closeLeaf() else try b.closeTo(matched);
        return b.doneBlank(quotes);
    }
    try b.openBlocks(matched);
    b.done(b.frames.items.len);
}

fn done(b: *Blocks, frames: usize) void {
    b.frames.items[frames - 1].last_line = b.number;
}

/// A blank line belongs only to the quotes whose '>' is on it.
fn doneBlank(b: *Blocks, quotes: usize) void {
    if (quotes > 0) b.frames.items[b.quotes.items[quotes - 1]].last_line = b.number;
}

fn takeQuote(b: *Blocks) void {
    b.takeText(1);
    b.takeColumns(1);
}

fn openBlocks(b: *Blocks, matched_at_first: usize) !void {
    var matched = matched_at_first;
    while (true) {
        const all = matched == b.frames.items.len;
        const paragraph = b.leaf == .paragraph;
        const text = b.rest();
        const c = text[0];
        if (b.indent() >= 4) {
            if (paragraph) break;
            try b.closeTo(matched);
            try b.addLeaf(.{ .tag = .code_block }, .indented);
            b.takeColumns(4);
            return b.addLine();
        }
        if (all and paragraph) {
            if (try b.setext(text)) return;
            if (b.options.tables and try b.startTable(text)) return;
        }
        switch (c) {
            '>' => {
                try b.closeTo(matched);
                const node = try b.addBlock(.{ .tag = .quote });
                try b.quotes.append(b.doc.gpa, @intCast(b.frames.items.len));
                try b.frames.append(b.doc.gpa, .{ .node = node, .tag = .quote, .last_line = b.number });
                b.takeQuote();
            },
            '#' => {
                if (!try b.heading(text, matched)) break;
                return;
            },
            '[' => {
                const label = (if (b.options.footnotes) scan.footnote(text) else null) orelse break;
                try b.closeTo(matched);
                const start = b.doc.content.items.len;
                try b.append(text[label.start..label.end]);
                const node = try b.addBlock(.{ .tag = .footnote, .text = b.spanFrom(start) });
                try b.refs.defineNote(node);
                try b.frames.append(b.doc.gpa, .{ .node = node, .tag = .footnote, .indent = 4, .last_line = b.number });
                b.takeText(label.after);
                b.takeSpace();
            },
            '`', '~' => {
                var n: usize = 0;
                while (n < text.len and text[n] == c) n += 1;
                if (n < 3 or (c == '`' and std.mem.indexOfScalarPos(u8, text, n, '`') != null)) break;
                try b.closeTo(matched);
                const info = try b.refs.decode(.with_escapes, std.mem.trim(u8, text[n..], " \t"));
                try b.addLeaf(.{ .tag = .code_block, .flags = .{ .fenced = true }, .extra = .{ .span = info } }, .{ .fenced = .{ .char = c, .len = n, .indent = b.indent() } });
                return;
            },
            '<' => {
                const how = scan.htmlBlock(text, !paragraph) orelse break;
                try b.closeTo(matched);
                try b.addLeaf(.{ .tag = .html_block }, .{ .html = how });
                try b.addLine();
                if (scan.htmlEnds(text, how)) try b.closeLeaf();
                return;
            },
            '*', '-', '_', '+', '0'...'9' => {
                if (b.isRule(c)) {
                    try b.closeTo(matched);
                    _ = try b.addBlock(.{ .tag = .thematic_break });
                    return;
                }
                if (!try b.startItem(text, matched, all and paragraph)) break;
            },
            else => break,
        }
        matched = b.frames.items.len;
        if (b.blank()) return;
    }

    // The rest of the line is text.
    if (b.leaf == .paragraph) {
        // It may go on without the marks of its containers.
        b.last_start = b.doc.content.items.len;
        return b.addText(text: {
            b.takeSpace();
            break :text b.rest();
        });
    }
    if (b.leaf == .table and matched == b.frames.items.len) {
        var cells: Cells = .init(b.rest());
        if (cells.next() != null) return b.addRow(b.rest(), false);
    }
    try b.closeTo(matched);
    try b.addLeaf(.{ .tag = .paragraph }, .paragraph);
    try b.addText(b.rest());
}

/// Whether what is left of the line is a thematic break of the character `c`.
fn isRule(b: *Blocks, c: u8) bool {
    const from = &b.rule_from[
        switch (c) {
            '*' => 0,
            '-' => 1,
            '_' => 2,
            else => return false,
        }
    ];
    if (from.* == null) {
        var i = b.line.len;
        while (i > 0 and (b.line[i - 1] == c or chars.isBlank(b.line[i - 1]))) i -= 1;
        from.* = i;
    }
    if (b.next < from.*.?) return false;
    return std.mem.count(u8, b.rest(), &.{c}) >= 3;
}

fn heading(b: *Blocks, text: []const u8, matched: usize) !bool {
    var level: usize = 0;
    while (level < text.len and text[level] == '#') level += 1;
    if (level > 6 or (level < text.len and !chars.isBlank(text[level]))) return false;
    var title = std.mem.trim(u8, text[level..], " \t");
    const without = std.mem.trimEnd(u8, title, "#");
    if (without.len == 0) title = "" else if (chars.isBlank(without[without.len - 1])) title = std.mem.trimEnd(u8, without, " \t");
    try b.closeTo(matched);
    const start = b.doc.content.items.len;
    try b.append(title);
    _ = try b.addBlock(.{ .tag = .heading, .level = @intCast(level), .text = b.spanFrom(start) });
    return true;
}

fn setext(b: *Blocks, text: []const u8) !bool {
    if (text[0] != '=' and text[0] != '-') return false;
    if (std.mem.trimEnd(u8, std.mem.trimEnd(u8, text, " \t"), text[0..1]).len != 0) return false;
    try b.takeDefinitions();
    if (b.leaf_start == b.doc.content.items.len) return false;
    const n = b.doc.at(b.leaf_node);
    n.tag = .heading;
    n.level = if (text[0] == '=') 1 else 2;
    try b.closeLeaf();
    n.end_line = b.number;
    return true;
}

fn startItem(b: *Blocks, text: []const u8, matched_before: usize, in_paragraph: bool) !bool {
    var n: usize = 0;
    var number: u32 = 0;
    while (n < text.len and n < 9 and std.ascii.isDigit(text[n])) : (n += 1) number = number * 10 + (text[n] - '0');
    const ordered = n > 0;
    if (n == text.len) return false;
    const marker = text[n];
    if (if (ordered) marker != '.' and marker != ')' else marker != '-' and marker != '+' and marker != '*') return false;
    n += 1;
    if (n < text.len and !chars.isBlank(text[n])) return false;
    // Only text, or the number 1, can end a paragraph.
    if (in_paragraph and (scan.skipBlanks(text, n) == text.len or (ordered and number != 1))) return false;

    var matched = matched_before;
    const before = b.indent();
    b.takeText(n);
    const space = b.indent();
    const padding: u32 = if (b.blank() or space > 4) 1 else space;

    // A list is a container of its own, which is open as long as nothing else follows.
    const f = b.frames.items[matched - 1];
    if (f.tag != .list or f.marker != marker) {
        if (f.tag == .list) matched -= 1;
        try b.closeTo(matched);
        const list = try b.addBlock(.{ .tag = .list, .flags = .{ .ordered = ordered }, .extra = .{ .number = number } });
        try b.frames.append(b.doc.gpa, .{ .node = list, .tag = .list, .marker = marker, .last_line = b.number });
    } else try b.closeTo(matched);
    const before_it = b.doc.at(b.top().node).last;
    const ordinal = if (before_it == none) number else b.doc.at(before_it).extra.number + 1;
    const item = try b.addBlock(.{ .tag = .item, .extra = .{ .number = ordinal } });
    try b.frames.append(b.doc.gpa, .{ .node = item, .tag = .item, .indent = before + @as(u32, @intCast(n)) + padding, .bare = b.blank(), .last_line = b.number });
    if (!b.blank()) b.takeColumns(padding);
    return true;
}

// Tables

/// Splits a row into cells. `|` and `\|` are the only syntax that counts.
const Cells = struct {
    text: []const u8,
    at: usize,

    fn init(line: []const u8) Cells {
        const text = std.mem.trim(u8, line, &std.ascii.whitespace);
        return .{ .text = text, .at = @intFromBool(text.len > 0 and text[0] == '|') };
    }

    fn next(c: *Cells) ?[]const u8 {
        if (c.at >= c.text.len) return null;
        const start = c.at;
        while (c.at < c.text.len) : (c.at += 1) {
            if (c.text[c.at] == '|' and (c.at == 0 or c.text[c.at - 1] != '\\')) break;
        }
        defer c.at += 1;
        return std.mem.trim(u8, c.text[start..c.at], &std.ascii.whitespace);
    }
};

/// The paragraph's last line is the header of a table if `text` is the row of dashes for it.
fn startTable(b: *Blocks, text: []const u8) !bool {
    switch (text[0]) {
        '|', ':' => {},
        // This is an item.
        '-' => if (text.len == 1 or chars.isBlank(text[1])) return false,
        else => return false,
    }
    const first: u32 = @intCast(b.alignments.items.len);
    var ok = false;
    defer if (!ok) b.alignments.shrinkRetainingCapacity(first);
    var cells: Cells = .init(text);
    while (cells.next()) |cell| {
        const dashes = std.mem.trim(u8, cell, ":");
        if (dashes.len == 0 or std.mem.trimEnd(u8, dashes, "-").len != 0) return false;
        const left = cell[0] == ':';
        const right = cell[cell.len - 1] == ':';
        if (cell.len - dashes.len != @as(usize, @intFromBool(left)) + @intFromBool(right)) return false;
        try b.alignments.append(b.doc.gpa, if (left and right) .center else if (left) .left else if (right) .right else .none);
    }
    const columns: u32 = @intCast(b.alignments.items.len - first);
    const content = &b.doc.content;
    var header: Cells = .init(content.items[b.last_start..]);
    var n: usize = 0;
    while (header.next()) |_| n += 1;
    if (columns == 0 or n != columns) return false;

    // The lines before the header stay a paragraph.
    const line = try b.doc.gpa.dupe(u8, content.items[b.last_start..]);
    defer b.doc.gpa.free(line);
    const start = b.last_start;
    content.shrinkRetainingCapacity(start);
    if (start == b.leaf_start) {
        const node = b.leaf_node;
        b.leaf = .none;
        b.doc.unlink(node);
    } else {
        try b.closeLeaf();
        b.doc.at(b.leaf_node).end_line = b.number - 2;
    }
    try b.addLeaf(.{ .tag = .table, .extra = .{ .number = columns } }, .{ .table = .{ .row = none, .alignments = first, .columns = columns } });
    b.doc.at(b.leaf_node).line = b.number - 1;
    ok = true;
    try b.addRow(line, true);
    return true;
}

fn addRow(b: *Blocks, line: []const u8, header: bool) !void {
    const t = b.leaf.table;
    const number = if (header) b.number - 1 else b.number;
    const row = try b.doc.create(.{ .tag = .row, .flags = .{ .header = header }, .line = number, .end_line = number });
    b.doc.append(b.leaf_node, row);
    var cells: Cells = .init(line);
    for (b.alignments.items[t.alignments..][0..t.columns]) |alignment| {
        const start = b.doc.content.items.len;
        if (cells.next()) |cell| {
            var from: usize = 0;
            while (std.mem.indexOfPos(u8, cell, from, "\\|")) |at| : (from = at + 1) try b.append(cell[from..at]);
            try b.append(cell[from..]);
        } else {
            if (b.spare_cells == 0) break;
            b.spare_cells -= 1;
        }
        const node = try b.doc.create(.{ .tag = .cell, .level = @intFromEnum(alignment), .flags = .{ .header = header }, .text = b.spanFrom(start), .line = number, .end_line = number });
        b.doc.append(row, node);
    }
}

// The tree

fn top(b: *Blocks) *Frame {
    return &b.frames.items[b.frames.items.len - 1];
}

fn addBlock(b: *Blocks, node: Document.Node) !Index {
    if (b.top().tag == .list and node.tag != .item) b.closeFrame();
    const parent = b.top();
    b.loosened = none;
    if (parent.tag == .list or parent.tag == .item) {
        const list = if (parent.tag == .list) parent.node else b.frames.items[b.frames.items.len - 2].node;
        if (b.doc.at(parent.node).first != none and b.number - 1 > parent.last_line and !b.doc.at(list).flags.loose) {
            b.doc.at(list).flags.loose = true;
            b.loosened = list;
        }
    }
    const i = try b.doc.create(node);
    b.doc.at(i).line = b.number;
    b.doc.at(i).end_line = b.number;
    b.doc.append(parent.node, i);
    return i;
}

fn addLeaf(b: *Blocks, node: Document.Node, leaf: Leaf) !void {
    b.leaf_node = try b.addBlock(node);
    b.leaf = leaf;
    b.leaf_start = b.doc.content.items.len;
    b.last_start = b.leaf_start;
    b.leaf_before = b.top().last_line;
}

/// Closes the leaf, and all containers but the first `n`.
fn closeTo(b: *Blocks, n: usize) !void {
    try b.closeLeaf();
    while (b.frames.items.len > n) b.closeFrame();
}

fn closeFrame(b: *Blocks) void {
    const f = b.frames.pop().?;
    b.doc.at(f.node).end_line = f.last_line;
    const parent = b.top();
    parent.last_line = @max(parent.last_line, f.last_line);
    if (f.tag == .quote) _ = b.quotes.pop();
}

fn closeLeaf(b: *Blocks) !void {
    const leaf = b.leaf;
    if (leaf == .none) return;
    const n = b.leaf_node;
    if (leaf == .paragraph and b.doc.at(n).tag == .paragraph) try b.takeDefinitions();
    b.leaf = .none;
    const content = &b.doc.content;
    switch (leaf) {
        .none => unreachable,
        .paragraph => {
            const text = std.mem.trimEnd(u8, content.items[b.leaf_start..], &std.ascii.whitespace);
            content.shrinkRetainingCapacity(b.leaf_start + text.len);
            if (text.len == 0) {
                // What was only definitions leaves no trace, but a blank line before it
                // still counts if something follows.
                if (b.doc.at(n).line > b.leaf_before + 1) b.top().last_line = b.leaf_before;
                if (b.loosened != none) b.doc.at(b.loosened).flags.loose = false;
                b.doc.unlink(n);
                return;
            }
            if (b.options.task_lists and b.doc.at(n).tag == .paragraph) b.takeTask(n);
        },
        .indented => {
            // Without the blank lines at its end.
            const text = std.mem.trimEnd(u8, content.items[b.leaf_start..], " \t\n");
            const end = b.leaf_start + text.len;
            content.shrinkRetainingCapacity(std.mem.indexOfScalarPos(u8, content.items, end, '\n').? + 1);
        },
        .fenced, .html, .table => {},
    }
    const node = b.doc.at(n);
    node.end_line = @max(node.line, b.top().last_line);
    if (leaf != .table) node.text = b.spanFrom(b.leaf_start);
}

/// Takes link reference definitions from the start of a paragraph.
fn takeDefinitions(b: *Blocks) !void {
    const content = b.doc.content.items;
    while (b.leaf_start < content.len and content[b.leaf_start] == '[') {
        const text = content[b.leaf_start..];
        const d = scan.definition(text, 0) orelse break;
        try b.refs.define(text, d);
        b.leaf_start += d.after;
    }
    b.last_start = @max(b.last_start, b.leaf_start);
}

fn takeTask(b: *Blocks, paragraph: Index) void {
    const parent = b.doc.at(b.top().node);
    if (parent.tag != .item or parent.first != paragraph) return;
    const text = b.doc.content.items[b.leaf_start..];
    if (text.len < 5 or text[0] != '[' or text[2] != ']' or !chars.isSpace(text[3])) return;
    parent.level = @intFromEnum(switch (text[1]) {
        ' ' => Document.Task.open,
        'x', 'X' => .done,
        else => return,
    });
    b.leaf_start = scan.skipSpaces(b.doc.content.items, b.leaf_start + 3);
}

// Text

fn spanFrom(b: *Blocks, start: usize) Document.Span {
    return .{ .start = @intCast(start), .len = @intCast(b.doc.content.items.len - start) };
}

/// Adds the rest of the line to a block that keeps its spaces.
fn addLine(b: *Blocks) !void {
    var from = b.offset;
    if (b.in_tab) {
        try b.doc.content.appendNTimes(b.doc.gpa, ' ', 4 - b.column % 4);
        from += 1;
    }
    try b.addText(b.line[from..]);
}

fn addText(b: *Blocks, text: []const u8) !void {
    try b.append(text);
    try b.doc.content.append(b.doc.gpa, '\n');
}

fn append(b: *Blocks, text: []const u8) !void {
    try appendValid(b.doc.gpa, &b.doc.content, text);
}

/// Adds text, with U+FFFD for NUL and for what is not UTF-8.
pub fn appendValid(gpa: std.mem.Allocator, to: *std.ArrayList(u8), text: []const u8) !void {
    var from: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] != 0 and text[i] < 0x80) {
            i += 1;
            continue;
        }
        const d = chars.decode(text[i..]);
        if (d.c == 0 or !d.valid) {
            try to.appendSlice(gpa, text[from..i]);
            try to.appendSlice(gpa, "\u{fffd}");
            from = i + d.len;
        }
        i += d.len;
    }
    try to.appendSlice(gpa, text[from..]);
}
