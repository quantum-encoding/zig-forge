//! The words of a document without any formatting, for search and summaries: a line for
//! each block, tabs between cells, and no addresses, HTML tags or invisible characters.

const std = @import("std");
const chars = @import("chars.zig");
const Document = @import("Document.zig");
const Sanitizer = @import("Sanitizer.zig");
const Writer = std.Io.Writer;

pub fn render(doc: *const Document, w: *Writer) Writer.Error!void {
    var walk = doc.walk(0);
    while (walk.next()) |e| {
        const n = doc.at(e.node);
        switch (n.tag) {
            .code_block => {
                const s = doc.slice(n.text);
                try write(w, s, true);
                if (s.len > 0 and s[s.len - 1] != '\n') try w.writeAll("\n");
            },
            .html_block => {
                var pieces: Sanitizer.Text = .{ .s = std.mem.trimEnd(u8, doc.slice(n.text), "\n") };
                while (pieces.next()) |s| try writeReferences(w, s);
                try w.writeAll("\n");
            },
            .text, .code => try write(w, doc.slice(n.text), false),
            .soft_break, .hard_break => try w.writeAll("\n"),
            .cell => if (e.enter and n.prev != Document.none) try w.writeAll("\t"),
            .paragraph, .heading, .row => if (!e.enter) try w.writeAll("\n"),
            else => {},
        }
    }
}

fn writeReferences(w: *Writer, s: []const u8) !void {
    var from: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, s, i, '&')) |at| {
        i = at + 1;
        const r = chars.reference(s[at..]) orelse continue;
        try write(w, s[from..at], false);
        try write(w, r.bytes[0..r.bytes_len], false);
        i = at + r.len;
        from = i;
    }
    try write(w, s[from..], false);
}

fn write(w: *Writer, s: []const u8, tabs: bool) !void {
    var from: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const d = chars.decode(s[i..]);
        const keep = switch (d.c) {
            '\n' => true,
            '\t' => tabs,
            0...8, 0xb...0x1f, 0x7f...0x9f => false,
            else => !chars.isHidden(d.c),
        };
        if (!keep) {
            try w.writeAll(s[from..i]);
            if (d.c == '\t' or d.c == 0x2028 or d.c == 0x2029) try w.writeAll(" ");
            from = i + d.len;
        }
        i += d.len;
    }
    try w.writeAll(s[from..]);
}
