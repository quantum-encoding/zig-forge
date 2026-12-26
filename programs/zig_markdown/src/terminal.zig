//! A document for a terminal.
//!
//! The only control characters in the output are line feeds and, with `styles`, the
//! sequences that `Style.write` makes. The document's own are shown as U+FFFD. Characters
//! that would reorder text are shown by their numbers, invisible ones are left out, and
//! every link shows where it goes, if its text is not the address itself.

const std = @import("std");
const chars = @import("chars.zig");
const Document = @import("Document.zig");
const Sanitizer = @import("Sanitizer.zig");
const url = @import("url.zig");
const Index = Document.Index;
const Writer = std.Io.Writer;
const Allocator = std.mem.Allocator;
const Error = error{ WriteFailed, OutOfMemory };

pub const Options = struct {
    /// Columns, from 20 to 1000.
    width: usize = 80,
    /// Bold, colors and the like. Without them, characters mark emphasis where it matters.
    styles: bool = false,
};

/// Of an address, what is more than this is cut out, but never of the host.
const address_max = 500;
const userinfo_max = 200;
const left_to_right_mark = "\u{200e}";

const Style = packed struct(u8) {
    bold: bool = false,
    italic: bool = false,
    underline: bool = false,
    strike: bool = false,
    dim: bool = false,
    code: bool = false,
    _: u2 = 0,

    fn isPlain(s: Style) bool {
        return s == Style{};
    }

    fn write(s: Style, w: *Writer) !void {
        try w.writeAll("\x1b[0");
        if (s.bold) try w.writeAll(";1");
        if (s.dim) try w.writeAll(";2");
        if (s.italic) try w.writeAll(";3");
        if (s.underline) try w.writeAll(";4");
        if (s.strike) try w.writeAll(";9");
        if (s.code) try w.writeAll(";36");
        try w.writeAll("m");
    }
};

/// What stands at the left of the lines inside a quote or an item.
const Margin = struct {
    /// Null for a quote.
    marker: ?struct { bytes: [12]u8, len: u8 },
    width: usize,
    /// The marker is not written yet.
    fresh: bool = true,
};

const Page = struct {
    gpa: Allocator,
    doc: *const Document,
    w: *Writer,
    o: Options,
    margins: std.ArrayList(Margin) = .empty,
    margins_width: usize = 0,
    /// Quotes and items that are too deep to be indented more.
    deeper: usize = 0,

    fn margin(p: *Page, w: *Writer) !void {
        for (p.margins.items) |*m| {
            if (m.marker) |k| {
                if (m.fresh) try w.writeAll(k.bytes[0..k.len]) else try w.splatByteAll(' ', m.width);
                m.fresh = false;
            } else try w.writeAll("│ ");
        }
    }

    fn enter(p: *Page, m: Margin) !void {
        if (p.deeper > 0 or p.margins_width + m.width > p.o.width / 2) {
            p.deeper += 1;
            return;
        }
        try p.margins.append(p.gpa, m);
        p.margins_width += m.width;
    }

    fn leave(p: *Page) !void {
        if (p.deeper > 0) {
            p.deeper -= 1;
            return;
        }
        const m = p.margins.items[p.margins.items.len - 1];
        // An empty item is a line too.
        if (m.marker != null and m.fresh) {
            try p.margin(p.w);
            try p.w.writeAll("\n");
        }
        _ = p.margins.pop();
        p.margins_width -= m.width;
    }

    fn blankLine(p: *Page) !void {
        var n: usize = p.margins.items.len;
        while (n > 0 and p.margins.items[n - 1].marker != null) n -= 1;
        for (p.margins.items[0..n], 1..) |m, i| {
            if (m.marker == null) try p.w.writeAll(if (i == n) "│" else "│ ") else try p.w.splatByteAll(' ', m.width);
        }
        try p.w.writeAll("\n");
    }

    fn flow(p: *Page) Flow {
        return .{ .gpa = p.gpa, .w = p.w, .page = p, .width = p.o.width - p.margins_width, .styles = p.o.styles };
    }
};

/// Words that become lines.
const Flow = struct {
    gpa: Allocator,
    w: *Writer,
    /// Null for a cell, which has no margin.
    page: ?*Page,
    width: usize,
    styles: bool,
    word: Writer.Allocating = undefined,
    word_width: usize = 0,
    column: usize = 0,
    line_open: bool = false,
    space: bool = false,
    space_style: Style = .{},
    style: Style = .{},
    /// Where the written part ends.
    written: Style = .{},
    word_start: Style = .{},
    word_end: Style = .{},
    /// The line has characters that are written from right to left.
    right_to_left: bool = false,
    ever_right_to_left: bool = false,
    longest: usize = 0,
    /// Of each line of a cell.
    widths: ?*std.ArrayList(usize) = null,

    fn start(f: *Flow) void {
        f.word = .init(f.gpa);
    }

    fn deinit(f: *Flow) void {
        f.word.deinit();
    }

    fn openLine(f: *Flow) !void {
        if (f.line_open) return;
        f.line_open = true;
        if (f.page) |p| try p.margin(f.w);
    }

    fn newLine(f: *Flow) !void {
        try f.openLine();
        try f.change(.{});
        try f.w.writeAll("\n");
        f.longest = @max(f.longest, f.column);
        if (f.widths) |l| try l.append(f.gpa, f.column);
        f.column = 0;
        f.line_open = false;
        f.space = false;
        f.right_to_left = false;
    }

    fn endWord(f: *Flow) !void {
        const bytes = f.word.written();
        if (bytes.len == 0) return;
        if (f.word_width > 0) {
            if (f.column > 0 and f.column + @intFromBool(f.space) + f.word_width > f.width) try f.newLine();
            try f.openLine();
            if (f.space) {
                try f.change(f.space_style);
                try f.w.writeAll(" ");
                f.column += 1;
            }
            f.space = false;
        }
        try f.openLine();
        try f.change(f.word_start);
        try f.w.writeAll(bytes);
        f.column += f.word_width;
        f.written = f.word_end;
        f.word_width = 0;
        f.word.clearRetainingCapacity();
    }

    fn change(f: *Flow, style: Style) !void {
        if (style != f.written) try style.write(f.w);
        f.written = style;
    }

    fn set(f: *Flow, style: Style) void {
        if (f.styles) f.style = style;
    }

    fn add(f: *Flow, bytes: []const u8) !void {
        if (f.word.written().len == 0) f.word_start = f.style else if (f.style != f.word_end) {
            f.style.write(&f.word.writer) catch return error.OutOfMemory;
        }
        f.word_end = f.style;
        f.word.writer.writeAll(bytes) catch return error.OutOfMemory;
    }

    fn char(f: *Flow, c: u21) !void {
        const width = chars.width(c);
        // Text without spaces, as in Chinese, can break at any wide character.
        if (width == 2 or f.word_width + width > f.width) try f.endWord();
        var b: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(c, &b) catch return;
        try f.add(b[0..n]);
        f.word_width += width;
        if (isRightToLeft(c)) {
            f.right_to_left = true;
            f.ever_right_to_left = true;
        }
        if (width == 2) try f.endWord();
    }

    fn ascii(f: *Flow, s: []const u8) !void {
        for (s) |c| if (c == ' ') try f.blank() else try f.char(c);
    }

    fn blank(f: *Flow) !void {
        try f.endWord();
        f.space = f.column > 0;
        f.space_style = f.style;
    }

    /// Text, with everything that a terminal would act on made harmless.
    fn text(f: *Flow, s: []const u8) !void {
        var i: usize = 0;
        while (i < s.len) {
            const d = chars.decode(s[i..]);
            i += d.len;
            switch (d.c) {
                ' ', '\t', '\n', 0x2028, 0x2029 => try f.blank(),
                0...8, 0xb...0x1f, 0x7f...0x9f => try f.char(0xfffd),
                0x202a...0x202e, 0x2066...0x2069 => try f.number(d.c),
                else => if (!chars.isHidden(d.c)) try f.char(d.c),
            }
        }
    }

    fn number(f: *Flow, c: u21) !void {
        var b: [16]u8 = undefined;
        try f.ascii(std.fmt.bufPrint(&b, "<U+{X:0>4}>", .{c}) catch return error.WriteFailed);
    }

    /// Keeps what comes from being ordered together with what is before it.
    fn boundary(f: *Flow) !void {
        if (f.right_to_left) try f.add(left_to_right_mark);
    }

    fn finish(f: *Flow) !void {
        try f.endWord();
        if (f.line_open) try f.newLine();
    }
};

fn isRightToLeft(c: u21) bool {
    return switch (c) {
        0x590...0x8ff, 0xfb1d...0xfdff, 0xfe70...0xfefe, 0x10800...0x10fff, 0x1e800...0x1efff => true,
        else => false,
    };
}

pub fn render(doc: *const Document, gpa: Allocator, w: *Writer, options: Options) Error!void {
    var p: Page = .{ .gpa = gpa, .doc = doc, .w = w, .o = options };
    p.o.width = @min(@max(options.width, 20), 1000);
    defer p.margins.deinit(gpa);
    var walk = doc.walk(0);
    while (walk.next()) |e| {
        const n = doc.at(e.node);
        if (e.enter and n.prev != Document.none and n.tag != .row) {
            const parent = doc.at(n.parent);
            const list = if (parent.tag == .item) doc.at(parent.parent) else parent;
            if (list.tag != .list or list.flags.loose) try p.blankLine();
        }
        switch (n.tag) {
            .document, .list => {},
            .quote => if (e.enter) try p.enter(.{ .marker = null, .width = 2 }) else try p.leave(),
            .item, .footnote => if (e.enter) try p.enter(try itemMargin(doc, e.node)) else try p.leave(),
            .paragraph, .heading => {
                walk.skip(e.node);
                var f = p.flow();
                f.start();
                defer f.deinit();
                var style: Style = .{};
                if (n.tag == .heading) {
                    style = .{ .bold = true, .underline = n.level == 1 };
                    if (!options.styles) {
                        try f.ascii("######"[0..n.level]);
                        try f.blank();
                    }
                }
                try inlines(&f, doc, e.node, style);
                try f.finish();
            },
            .code_block => try code(&p, doc.slice(n.text)),
            .html_block => {
                var f = p.flow();
                f.start();
                defer f.deinit();
                var pieces: Sanitizer.Text = .{ .s = doc.slice(n.text) };
                while (pieces.next()) |s| try htmlText(&f, s);
                try f.finish();
            },
            .thematic_break => {
                try p.margin(w);
                for (0..p.o.width - p.margins_width) |_| try w.writeAll("─");
                try w.writeAll("\n");
            },
            .table => {
                walk.skip(e.node);
                try table(&p, e.node);
            },
            else => unreachable,
        }
    }
}

fn itemMargin(doc: *const Document, item: Index) !Margin {
    const n = doc.at(item);
    const list = doc.at(n.parent);
    var m: Margin = .{ .marker = .{ .bytes = undefined, .len = 0 }, .width = 0 };
    const k = &m.marker.?;
    const s = if (n.tag == .footnote)
        std.fmt.bufPrint(&k.bytes, "[{d}] ", .{n.extra.note.number}) catch return error.WriteFailed
    else switch (@as(Document.Task, @enumFromInt(n.level))) {
        .open => "[ ] ",
        .done => "[x] ",
        .none => if (list.flags.ordered)
            std.fmt.bufPrint(&k.bytes, "{d}. ", .{n.extra.number}) catch return error.WriteFailed
        else
            "• ",
    };
    if (s.ptr != &k.bytes) @memcpy(k.bytes[0..s.len], s);
    k.len = @intCast(s.len);
    m.width = if (s[0] == 0xe2) 2 else s.len;
    return m;
}

fn htmlText(f: *Flow, s: []const u8) !void {
    var from: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, s, i, '&')) |at| {
        i = at + 1;
        const r = chars.reference(s[at..]) orelse continue;
        try f.text(s[from..at]);
        try f.text(r.bytes[0..r.bytes_len]);
        i = at + r.len;
        from = i;
    }
    try f.text(s[from..]);
}

/// Everything in a paragraph, heading or cell.
fn inlines(f: *Flow, doc: *const Document, block: Index, base: Style) !void {
    var bold: usize = @intFromBool(base.bold);
    var italic: usize = 0;
    var underline: usize = @intFromBool(base.underline);
    var strike: usize = 0;
    var image: usize = 0;
    var walk = doc.walk(block);
    while (walk.next()) |e| {
        const n = doc.at(e.node);
        const nested = switch (n.tag) {
            .strong => &bold,
            .emphasis => &italic,
            .strikethrough => &strike,
            .link => &underline,
            .image => &image,
            else => null,
        };
        if (nested) |x| if (e.enter) {
            x.* += 1;
        } else {
            x.* -= 1;
        };
        const style: Style = .{ .bold = bold > 0, .italic = italic > 0, .underline = underline > 0, .strike = strike > 0 };
        f.set(style);
        switch (n.tag) {
            .text => try f.text(doc.slice(n.text)),
            .soft_break => try f.blank(),
            .hard_break => {
                try f.endWord();
                if (f.line_open) try f.newLine();
            },
            .code => {
                var s = style;
                s.code = true;
                f.set(s);
                if (!f.styles) try f.char('`');
                try f.text(doc.slice(n.text));
                if (!f.styles) try f.char('`');
                f.set(style);
            },
            .note => {
                var b: [16]u8 = undefined;
                try f.ascii(std.fmt.bufPrint(&b, "[{d}]", .{n.extra.note.number}) catch return error.WriteFailed);
            },
            .strikethrough => if (!f.styles) try f.char('~'),
            .link, .image => if (e.enter) {
                if (n.tag == .image) try f.ascii("[image: ");
            } else {
                if (n.tag == .image) try f.ascii("]");
                if (!isAddress(doc, e.node)) try address(f, doc, e.node);
            },
            else => {},
        }
    }
}

/// Whether the text of a link is its address.
fn isAddress(doc: *const Document, link: Index) bool {
    const n = doc.at(link);
    if (n.tag != .link or n.first == Document.none or n.first != n.last or doc.at(n.first).tag != .text) return false;
    const s = doc.slice(doc.at(n.first).text);
    for (s) |c| if (c <= ' ' or c >= 0x7f) return false;
    return std.mem.eql(u8, s, doc.slice(n.text));
}

fn address(f: *Flow, doc: *const Document, link: Index) !void {
    const to = doc.slice(doc.at(link).text);
    try f.boundary();
    if (f.word_width > 0 or f.column > 0) try f.blank();
    try f.char('(');
    for (doc.prefix(link)) |c| try f.char(c);
    const host = url.host(to);
    if (to.len <= address_max or host.end <= address_max) {
        try addressPart(f, to[0..@min(to.len, address_max)]);
    } else if (host.start <= userinfo_max) {
        try addressPart(f, to[0..host.end]);
    } else {
        try addressPart(f, to[0..userinfo_max]);
        try f.char('…');
        try addressPart(f, to[host.start..host.end]);
    }
    if (to.len > @max(address_max, host.end)) try f.char('…');
    try f.char(')');
}

fn addressPart(f: *Flow, s: []const u8) !void {
    for (s) |c| {
        if (url.isPlain(c)) {
            try f.char(c);
        } else {
            const digits = "0123456789ABCDEF";
            for ([_]u8{ '%', digits[c >> 4], digits[c & 15] }) |x| try f.char(x);
        }
    }
}

fn code(p: *Page, s: []const u8) !void {
    const w = p.w;
    const style: Style = .{ .code = true };
    var lines = std.mem.splitScalar(u8, if (std.mem.endsWith(u8, s, "\n")) s[0 .. s.len - 1] else s, '\n');
    while (lines.next()) |line| {
        try p.margin(w);
        try w.writeAll("    ");
        if (p.o.styles) try style.write(w);
        var column: usize = 0;
        var i: usize = 0;
        while (i < line.len) {
            const d = chars.decode(line[i..]);
            switch (d.c) {
                '\t' => {
                    const n = 4 - column % 4;
                    try w.splatByteAll(' ', n);
                    column += n;
                },
                0...8, 0xa...0x1f, 0x7f...0x9f => {
                    try w.writeAll("\u{fffd}");
                    column += 1;
                },
                else => if (chars.isHidden(d.c)) {
                    // Where every character counts, all of them are shown.
                    try w.print("<U+{X:0>4}>", .{d.c});
                    column += 8;
                } else {
                    try w.writeAll(line[i..][0..d.len]);
                    column += chars.width(d.c);
                },
            }
            i += d.len;
        }
        if (p.o.styles) try w.writeAll("\x1b[0m");
        try w.writeAll("\n");
    }
}

/// A cell that is laid out: its lines, and how wide they are.
const Cell = struct {
    lines: Writer.Allocating,
    widths: std.ArrayList(usize) = .empty,
    from: usize = 0,
    right_to_left: bool = false,

    fn deinit(c: *Cell, gpa: Allocator) void {
        c.lines.deinit();
        c.widths.deinit(gpa);
    }
};

fn cellFlow(p: *Page, w: *Writer, width: usize) Flow {
    var f: Flow = .{ .gpa = p.gpa, .w = w, .page = null, .width = width, .styles = p.o.styles };
    f.start();
    return f;
}

fn table(p: *Page, node: Index) !void {
    const doc = p.doc;
    const gpa = p.gpa;
    const columns = doc.at(node).extra.number;
    const room = p.o.width - p.margins_width;
    const separators = 3 * (@as(usize, columns) - 1);
    if (separators + @as(usize, columns) * 3 > room) return narrowTable(p, node);

    // How wide are the columns?
    const widths = try gpa.alloc(usize, columns);
    defer gpa.free(widths);
    @memset(widths, 1);
    var row = doc.at(node).first;
    while (row != Document.none) : (row = doc.at(row).next) {
        var cell = doc.at(row).first;
        var i: usize = 0;
        while (cell != Document.none) : (cell = doc.at(cell).next) {
            var b: [64]u8 = undefined;
            var nowhere: Writer.Discarding = .init(&b);
            var f = cellFlow(p, &nowhere.writer, std.math.maxInt(u32));
            defer f.deinit();
            try inlines(&f, doc, cell, .{ .bold = doc.at(row).flags.header });
            try f.finish();
            widths[i] = @max(widths[i], f.longest);
            i += 1;
        }
    }
    // If there is not enough room, the widest ones get less.
    var most: usize = 3;
    var hi: usize = room;
    while (most < hi) {
        const mid = (most + hi + 1) / 2;
        var sum = separators;
        for (widths) |x| sum += @min(x, mid);
        if (sum <= room) most = mid else hi = mid - 1;
    }
    for (widths) |*x| x.* = @min(x.*, most);

    var cells: std.ArrayList(Cell) = .empty;
    defer {
        for (cells.items) |*c| c.deinit(gpa);
        cells.deinit(gpa);
    }
    row = doc.at(node).first;
    while (row != Document.none) : (row = doc.at(row).next) {
        for (cells.items) |*c| c.deinit(gpa);
        cells.clearRetainingCapacity();
        const header = doc.at(row).flags.header;
        var cell = doc.at(row).first;
        var height: usize = 1;
        while (cell != Document.none) : (cell = doc.at(cell).next) {
            try cells.append(gpa, .{ .lines = .init(gpa) });
            const c = &cells.items[cells.items.len - 1];
            var f = cellFlow(p, &c.lines.writer, widths[cells.items.len - 1]);
            defer f.deinit();
            f.widths = &c.widths;
            try inlines(&f, doc, cell, .{ .bold = header });
            try f.finish();
            height = @max(height, c.widths.items.len);
            c.right_to_left = f.ever_right_to_left;
        }
        for (0..height) |n| {
            try p.margin(p.w);
            cell = doc.at(row).first;
            for (cells.items, 0..) |*c, i| {
                defer cell = doc.at(cell).next;
                if (i > 0) try p.w.writeAll(" │ ");
                const lines = c.lines.written();
                const used = if (n < c.widths.items.len) c.widths.items[n] else 0;
                const free = widths[i] - @min(used, widths[i]);
                const before = switch (@as(Document.Alignment, @enumFromInt(doc.at(cell).level))) {
                    .none, .left => 0,
                    .center => free / 2,
                    .right => free,
                };
                try p.w.splatByteAll(' ', before);
                if (n < c.widths.items.len) {
                    const end = std.mem.indexOfScalarPos(u8, lines, c.from, '\n').?;
                    try p.w.writeAll(lines[c.from..end]);
                    c.from = end + 1;
                    if (c.right_to_left) try p.w.writeAll(left_to_right_mark);
                }
                if (i + 1 < cells.items.len) try p.w.splatByteAll(' ', free - before);
            }
            try p.w.writeAll("\n");
        }
        if (header) {
            try p.margin(p.w);
            for (widths, 0..) |x, i| {
                if (i > 0) try p.w.writeAll("─┼─");
                for (0..x) |_| try p.w.writeAll("─");
            }
            try p.w.writeAll("\n");
        }
    }
}

/// A table with too many columns: each row is a paragraph.
fn narrowTable(p: *Page, node: Index) !void {
    const doc = p.doc;
    var row = doc.at(node).first;
    while (row != Document.none) : (row = doc.at(row).next) {
        var f = p.flow();
        f.start();
        defer f.deinit();
        var cell = doc.at(row).first;
        while (cell != Document.none) : (cell = doc.at(cell).next) {
            if (doc.at(cell).prev != Document.none) {
                try f.boundary();
                try f.ascii(" | ");
            }
            try inlines(&f, doc, cell, .{ .bold = doc.at(row).flags.header });
        }
        try f.finish();
    }
}
