//! Converts many documents at once, for tools/compare.py: batch MODE IN OUT
//!
//! The documents, and the pages, are separated by bytes 0x1e. MODE is "commonmark" or
//! "gfm", or "github" with footnotes, and "safe-" before it leaves out raw HTML and dangerous links;
//! "escape-" and "sanitize-" do what `html.RawHtml` says of them.

const std = @import("std");
const md = @import("markdown");

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) return 2;
    const cwd = std.Io.Dir.cwd();
    const text = try cwd.readFileAlloc(init.io, args[2], gpa, .limited(1 << 30));
    defer gpa.free(text);
    const raw: md.html.RawHtml = if (std.mem.startsWith(u8, args[1], "safe-"))
        .omit
    else if (std.mem.startsWith(u8, args[1], "escape-"))
        .escape
    else if (std.mem.startsWith(u8, args[1], "sanitize-"))
        .sanitize
    else
        .keep;
    const github = std.mem.endsWith(u8, args[1], "github");
    const gfm = github or std.mem.endsWith(u8, args[1], "gfm");
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var docs = std.mem.splitScalar(u8, text, 0x1e);
    while (docs.next()) |source| {
        const page = try md.toHtml(gpa, source, if (github) .github else if (gfm) .gfm else .commonmark, .{
            .raw_html = raw,
            .any_scheme = raw == .keep,
            .merge_strong = gfm,
        });
        defer gpa.free(page);
        try out.writer.writeAll(page);
        if (docs.index != null) try out.writer.writeByte(0x1e);
    }
    try cwd.writeFile(init.io, .{ .sub_path = args[3], .data = out.written() });
    return 0;
}
