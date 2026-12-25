//! Markdown: CommonMark 0.31.2 and the extensions of GitHub's (tables, strikethrough,
//! addresses as links, task lists, footnotes). `parse` makes a tree of a document, and `html`, `text`
//! and `terminal` write it out.
//!
//! The time and the memory for a document are in proportion to its length, whatever is in
//! it. Nothing calls itself, so depth takes no stack.

const std = @import("std");
const Blocks = @import("blocks.zig");
const Inlines = @import("inlines.zig");
const References = @import("References.zig");

pub const Document = @import("Document.zig");
pub const chars = @import("chars.zig");
pub const url = @import("url.zig");
pub const html = @import("html.zig");
pub const text = @import("text.zig");
pub const terminal = @import("terminal.zig");

pub const Options = struct {
    tables: bool = true,
    strikethrough: bool = true,
    /// Links that are written without any mark, like www.example.com.
    autolinks: bool = true,
    task_lists: bool = true,
    /// `[^a]` and `[^a]: text`. GitHub has them, but not its specification.
    footnotes: bool = false,
    /// Longer documents are refused. At most `longest`. The tree of a document takes up to
    /// some 100 times its length, and usually less than 10 times.
    max_len: usize = 64 << 20,

    pub const longest = 256 << 20;
    pub const gfm: Options = .{};
    pub const github: Options = .{ .footnotes = true };
    pub const commonmark: Options = .{ .tables = false, .strikethrough = false, .autolinks = false, .task_lists = false };
};

pub const ParseError = error{ OutOfMemory, InputTooLong };

/// The document does not refer to `source` afterwards.
pub fn parse(gpa: std.mem.Allocator, source: []const u8, options: Options) ParseError!Document {
    if (source.len > @min(options.max_len, Options.longest)) return error.InputTooLong;
    var doc: Document = .{ .gpa = gpa };
    errdefer doc.deinit();
    var refs: References = .{ .doc = &doc, .budget = @max(100_000, source.len) };
    defer refs.deinit();
    try Blocks.run(&doc, &refs, source, options);
    refs.sort();
    try Inlines.run(&doc, &refs, options);
    refs.placeNotes();
    return doc;
}

/// The HTML of a document, in memory of the caller's.
pub fn toHtml(gpa: std.mem.Allocator, source: []const u8, options: Options, output: html.Options) ParseError![]u8 {
    var doc = try parse(gpa, source, options);
    defer doc.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    html.render(&doc, &out.writer, output) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

test {
    _ = chars;
    _ = url;
}
