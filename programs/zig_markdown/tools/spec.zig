//! Runs the examples of specifications: spec MODE FILE
//!
//! FILE has examples as in https://spec.commonmark.org/0.31.2/spec.txt. MODE is
//! "commonmark", or "gfm" for cmark-gfm's files, whose examples name the extensions that
//! they use. tools/spec.sh fetches the files and says how many have to pass.

const std = @import("std");
const md = @import("markdown");
const fence = "````````````````````````````````";

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len != 3) return 2;
    const gfm = std.mem.eql(u8, args[1], "gfm");
    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[2], gpa, .limited(1 << 24));
    var out_buffer: [4096]u8 = undefined;
    var out_file = std.Io.File.stdout().writerStreaming(init.io, &out_buffer);
    const out = &out_file.interface;

    var lines = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 0;
    var passed: usize = 0;
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, fence ++ " example")) continue;
        const start = lines.index.?;
        while (!std.mem.eql(u8, lines.next().?, ".")) {}
        const middle = lines.index.?;
        while (!std.mem.eql(u8, lines.next().?, fence)) {}
        const end = (lines.index orelse text.len + 1) - 1 - fence.len;
        number += 1;
        const names = line[fence.len + " example".len ..];
        const source = try std.mem.replaceOwned(u8, gpa, text[start .. middle - 2], "→", "\t");
        const want = try std.mem.replaceOwned(u8, gpa, text[middle..end], "→", "\t");
        // The specification itself has only the extensions that an example names; the file
        // of extension tests has all.
        const all = gfm and std.mem.indexOf(u8, text, "title: Extensions test") != null;
        const options: md.Options = .{
            .tables = all or std.mem.indexOf(u8, names, "table") != null,
            .strikethrough = all or std.mem.indexOf(u8, names, "strikethrough") != null,
            .autolinks = all or std.mem.indexOf(u8, names, "autolink") != null,
            .footnotes = all or std.mem.indexOf(u8, names, "footnotes") != null,
            .task_lists = all or std.mem.indexOf(u8, names, "disabled") != null,
        };
        const filter = all or std.mem.indexOf(u8, names, "tagfilter") != null;
        const got = try md.toHtml(gpa, source, options, .{ .raw_html = if (filter) .filter else .keep, .any_scheme = true, .merge_strong = gfm });
        const same = std.mem.eql(u8, try normal(gpa, got), try normal(gpa, want)) or std.mem.eql(u8, want, "<IGNORE>\n");
        if (same) passed += 1 else try out.print("--- example {d}{s}\n{s}--- want\n{s}--- got\n{s}", .{ number, names, source, want, got });
    }
    try out.print("{d} of {d} passed\n", .{ passed, number });
    try out.flush();
    return @intFromBool(passed != number);
}

/// The files disagree on the order of the attributes of check boxes.
fn normal(gpa: std.mem.Allocator, s: []const u8) ![]u8 {
    var t = try std.mem.replaceOwned(u8, gpa, s, "<input type=\"checkbox\" checked=\"\" disabled=\"\" />", "<input checked=\"\" disabled=\"\" type=\"checkbox\">");
    t = try std.mem.replaceOwned(u8, gpa, t, "<input type=\"checkbox\" disabled=\"\" />", "<input disabled=\"\" type=\"checkbox\">");
    return t;
}
