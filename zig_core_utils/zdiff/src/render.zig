//! Writes changes as normal, context or unified output. Like `diff.zig` it knows
//! nothing of an operating system; everything goes to a `std.Io.Writer`.

const std = @import("std");
const Writer = std.Io.Writer;
const diff = @import("diff.zig");
const Text = diff.Text;
const Change = diff.Change;

pub const Style = enum { normal, context, unified };

/// What to put around parts of the output on a terminal: the numbers between
/// ESC [ and m.
pub const Palette = struct {
    reset: []const u8 = "0",
    header: []const u8 = "1",
    added: []const u8 = "32",
    deleted: []const u8 = "31",
    line: []const u8 = "36",
};

pub const Options = struct {
    style: Style = .normal,
    /// Unchanged lines to show around changes.
    context: usize = 3,
    /// Null: no colour.
    palette: ?Palette = null,
    /// A tab instead of a space after the marker, so that tabs in the text line up.
    initial_tab: bool = false,
    /// No marker in front of an empty line that did not change.
    bare_empty: bool = false,
    /// Write tabs as spaces, with a stop every so many columns.
    expand: ?u32 = null,
    chars: diff.Chars = .{},
    /// Lines that name the function or section a change is in.
    section: ?diff.Matcher = null,
};

/// The complete header lines, without marker and newline: "name<TAB>time" or a label.
pub const Header = struct { a: []const u8, b: []const u8 };

pub const missing_newline = "\\ No newline at end of file\n";

const Colour = enum { reset, header, added, deleted, line };

const Printer = struct {
    w: *Writer,
    o: Options,
    a: Text,
    b: Text,
    /// Where the search for a section line goes on, and the last one found.
    searched: usize = 0,
    section: ?usize = null,

    fn colour(p: *Printer, c: Colour) Writer.Error!void {
        const all = p.o.palette orelse return;
        const s = switch (c) {
            inline else => |t| @field(all, @tagName(t)),
        };
        try p.w.print("\x1b[{s}m", .{s});
    }

    /// One line of a text behind its marker. The newline comes after the colour ends,
    /// so that a terminal does not colour the rest of its row.
    fn line(p: *Printer, marker: []const u8, text: []const u8, c: ?Colour) Writer.Error!void {
        if (c) |x| try p.colour(x);
        const body = std.mem.cutSuffix(u8, text, "\n") orelse text;
        const bare = p.o.bare_empty and text.len == 1 and body.len == 0;
        if (bare) try p.w.writeAll(std.mem.trimEnd(u8, marker, " ")) else try p.lead(marker);
        if (p.o.expand) |tab| try p.expanded(marker, body, tab) else try p.w.writeAll(body);
        if (c != null) try p.colour(.reset);
        try p.w.writeByte('\n');
        if (body.len == text.len) try p.w.writeAll(missing_newline);
    }

    /// The marker and what separates it from the text.
    fn lead(p: *Printer, marker: []const u8) Writer.Error!void {
        if (p.o.style != .unified) {
            try p.w.writeAll(marker);
            try p.w.writeByte(if (p.o.initial_tab) '\t' else ' ');
        } else if (!p.o.initial_tab) {
            try p.w.writeAll(marker);
        } else {
            if (marker[0] != ' ') try p.w.writeAll(marker);
            try p.w.writeByte('\t');
        }
    }

    /// Tabs become spaces. A carriage return goes back over the marker, so the marker
    /// is written again; a backspace may not do so.
    fn expanded(p: *Printer, marker: []const u8, s: []const u8, tab: u32) Writer.Error!void {
        var column: i64 = 0;
        var i: usize = 0;
        while (i < s.len) {
            const c = diff.decode(s, i, p.o.chars.utf8);
            switch (c.c) {
                '\t' => {
                    const n = tab - @mod(column, tab);
                    try p.w.splatByteAll(' ', @intCast(n));
                    column += n;
                    i += 1;
                    continue;
                },
                '\r' => {
                    try p.w.writeByte('\r');
                    i += 1;
                    column = 0;
                    if (i < s.len and p.o.style != .unified) try p.lead(marker);
                    continue;
                },
                8 => {
                    if (column == 0) {
                        i += 1;
                        continue;
                    }
                    column -= 1;
                },
                0, 7, 11, 12 => {},
                else => column += if (c.bad) 1 else p.o.chars.width(c.c),
            }
            try p.w.writeAll(s[i..][0..c.len]);
            i += c.len;
        }
    }

    /// The last section line above line `before` of the first text. Called with
    /// rising values, so each line is looked at once.
    fn sectionBefore(p: *Printer, before: usize) ?[]const u8 {
        const m = p.o.section orelse return null;
        var i = before;
        while (i > p.searched) {
            i -= 1;
            const l = p.a.line(i);
            if (m.matches(std.mem.cutSuffix(u8, l, "\n") orelse l)) {
                p.section = i;
                break;
            }
        }
        p.searched = @max(p.searched, before);
        return p.a.line(p.section orelse return null);
    }

    /// At most 40 bytes of the section line, without the blanks around them.
    fn sectionName(p: *Printer, before: usize) Writer.Error!void {
        const s = p.sectionBefore(before) orelse return;
        const blank = " \t\x0b\x0c\r\n";
        const t = std.mem.trimStart(u8, s, blank);
        try p.w.writeByte(' ');
        try p.w.writeAll(std.mem.trimEnd(u8, t[0..@min(t.len, 40)], blank));
    }
};

/// Write the changes that are not to be passed over. Returns whether there were any;
/// if not, nothing is written, not even the header.
pub fn write(w: *Writer, a: Text, b: Text, changes: []const Change, header: Header, o: Options) Writer.Error!bool {
    var p: Printer = .{ .w = w, .o = o, .a = a, .b = b };
    var any = false;
    var rest = changes;
    while (rest.len > 0) {
        const n = if (o.style == .normal) 1 else hunkLength(rest, o.context);
        const hunk = rest[0..n];
        rest = rest[n..];
        for (hunk) |c| {
            if (!c.ignore) break;
        } else continue;
        if (!any and o.style != .normal) try writeHeader(&p, header);
        any = true;
        switch (o.style) {
            .normal => try normal(&p, hunk[0]),
            .context => try context(&p, hunk),
            .unified => try unified(&p, hunk),
        }
    }
    return any;
}

/// How many changes are close enough to share their context.
fn hunkLength(c: []const Change, around: usize) usize {
    for (c[0 .. c.len - 1], c[1..], 1..) |x, y, n| {
        const gap = y.a - (x.a + x.deleted);
        const least = if (y.ignore) around else around *| 2 +| 1;
        if (gap >= least) return n;
    }
    return c.len;
}

fn writeHeader(p: *Printer, h: Header) Writer.Error!void {
    const marks: [2][]const u8 = if (p.o.style == .context) .{ "*** ", "--- " } else .{ "--- ", "+++ " };
    for (marks, [2][]const u8{ h.a, h.b }) |m, s| {
        try p.colour(.header);
        try p.w.writeAll(m);
        try p.w.writeAll(s);
        try p.colour(.reset);
        try p.w.writeByte('\n');
    }
}

/// "5" or "5,7" for a range of lines counted from 0; an empty one is named by the
/// line before it.
fn range(w: *Writer, first: usize, count: usize) Writer.Error!void {
    if (count > 1) try w.print("{d},{d}", .{ first + 1, first + count }) else try w.print("{d}", .{first + count});
}

fn normal(p: *Printer, c: Change) Writer.Error!void {
    try p.colour(.line);
    try range(p.w, c.a, c.deleted);
    try p.w.writeByte(if (c.inserted == 0) 'd' else if (c.deleted == 0) 'a' else 'c');
    try range(p.w, c.b, c.inserted);
    try p.colour(.reset);
    try p.w.writeByte('\n');
    for (c.a..c.a + c.deleted) |i| try p.line("<", p.a.line(i), .deleted);
    if (c.deleted > 0 and c.inserted > 0) try p.w.writeAll("---\n");
    for (c.b..c.b + c.inserted) |i| try p.line(">", p.b.line(i), .added);
}

const Extent = struct { a: usize, a_end: usize, b: usize, b_end: usize };

fn extent(p: *const Printer, hunk: []const Change) Extent {
    const n = p.o.context;
    const first = hunk[0];
    const last = hunk[hunk.len - 1];
    return .{
        .a = first.a -| n,
        .b = first.b -| n,
        .a_end = @min(last.a + last.deleted +| n, p.a.count()),
        .b_end = @min(last.b + last.inserted +| n, p.b.count()),
    };
}

fn context(p: *Printer, hunk: []const Change) Writer.Error!void {
    const e = extent(p, hunk);
    var deleted = false;
    var inserted = false;
    for (hunk) |c| {
        if (c.deleted > 0) deleted = true;
        if (c.inserted > 0) inserted = true;
    }
    try p.w.writeAll("***************");
    try p.sectionName(e.a);
    try p.w.writeByte('\n');

    try p.colour(.line);
    try p.w.writeAll("*** ");
    try range(p.w, e.a, e.a_end - e.a);
    try p.w.writeAll(" ****");
    try p.colour(.reset);
    try p.w.writeByte('\n');
    if (deleted) {
        var k: usize = 0;
        for (e.a..e.a_end) |i| {
            while (k < hunk.len and hunk[k].a + hunk[k].deleted <= i) k += 1;
            const in = k < hunk.len and hunk[k].a <= i;
            try p.line(if (!in) " " else if (hunk[k].inserted > 0) "!" else "-", p.a.line(i), .deleted);
        }
    }

    try p.colour(.line);
    try p.w.writeAll("--- ");
    try range(p.w, e.b, e.b_end - e.b);
    try p.w.writeAll(" ----");
    try p.colour(.reset);
    try p.w.writeByte('\n');
    if (inserted) {
        var k: usize = 0;
        for (e.b..e.b_end) |i| {
            while (k < hunk.len and hunk[k].b + hunk[k].inserted <= i) k += 1;
            const in = k < hunk.len and hunk[k].b <= i;
            try p.line(if (!in) " " else if (hunk[k].deleted > 0) "!" else "+", p.b.line(i), .added);
        }
    }
}

/// "5" for one line, else "5,3": where it starts and how many.
fn unifiedRange(w: *Writer, first: usize, count: usize) Writer.Error!void {
    switch (count) {
        0 => try w.print("{d},0", .{first}),
        1 => try w.print("{d}", .{first + 1}),
        else => try w.print("{d},{d}", .{ first + 1, count }),
    }
}

fn unified(p: *Printer, hunk: []const Change) Writer.Error!void {
    const e = extent(p, hunk);
    try p.colour(.line);
    try p.w.writeAll("@@ -");
    try unifiedRange(p.w, e.a, e.a_end - e.a);
    try p.w.writeAll(" +");
    try unifiedRange(p.w, e.b, e.b_end - e.b);
    try p.w.writeAll(" @@");
    try p.colour(.reset);
    try p.sectionName(e.a);
    try p.w.writeByte('\n');
    var i = e.a;
    for (hunk) |c| {
        while (i < c.a) : (i += 1) try p.line(" ", p.a.line(i), null);
        while (i < c.a + c.deleted) : (i += 1) try p.line("-", p.a.line(i), .deleted);
        for (c.b..c.b + c.inserted) |j| try p.line("+", p.b.line(j), .added);
    }
    while (i < e.a_end) : (i += 1) try p.line(" ", p.a.line(i), null);
}
