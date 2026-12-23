//! Layout tests for the Markdown engine: nested lists, inline images, and
//! content that is larger than a line, a cell or a page. Test builds leave
//! page streams uncompressed, so the operators can be read back.

const std = @import("std");
const markdown = @import("markdown.zig");
const testing = std.testing;

// A 2 x 2 RGBA PNG written by Pillow: one row red, one row clear.
const png_alpha = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEElEQVR4nGP8z8DwnwEZAAAfBQIAHV7e+gAAAABJRU5ErkJggg==";

fn expectIn(hay: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, hay, needle) == null) {
        std.debug.print("missing: {s}\n", .{needle});
        return error.TestExpectedInPdf;
    }
}

const Pos = struct { x: f32, y: f32, page: usize };

/// Where `text` was drawn: the operands of the Td in front of its Tj, and
/// which page's content stream that is in.
fn drawnAt(pdf: []const u8, text: []const u8) !Pos {
    var buf: [128]u8 = undefined;
    const at = std.mem.indexOf(u8, pdf, try std.fmt.bufPrint(&buf, "({s}) Tj", .{text})) orelse {
        std.debug.print("not drawn: {s}\n", .{text});
        return error.TestExpectedInPdf;
    };
    const td = std.mem.lastIndexOf(u8, pdf[0..at], " Td\n").?;
    const line = std.mem.lastIndexOfScalar(u8, pdf[0..td], '\n').? + 1;
    var it = std.mem.splitScalar(u8, pdf[line..td], ' ');
    return .{
        .x = try std.fmt.parseFloat(f32, it.next().?),
        .y = try std.fmt.parseFloat(f32, it.next().?),
        .page = std.mem.count(u8, pdf[0..at], "/Type /Page /Parent"),
    };
}

const Item = struct { u8, bool, u32 };

fn expectItems(md: []const u8, want: []const Item) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const doc = try markdown.parse(arena.allocator(), md);
    var n: usize = 0;
    for (doc.blocks) |b| for (b.items) |item| {
        if (n >= want.len) return error.TooManyItems;
        errdefer std.debug.print("item {d} of:\n{s}\n", .{ n, md });
        try testing.expectEqual(want[n][0], item.depth);
        try testing.expectEqual(want[n][1], item.ordered);
        if (item.ordered) try testing.expectEqual(want[n][2], item.number);
        n += 1;
    };
    try testing.expectEqual(want.len, n);
}

test "lists nest by indentation, two spaces, four, or a tab" {
    // Structure as in CommonMark 0.31 section 5.3 (examples 312, 313 and the
    // tab rule of 2.2).
    try expectItems("- a\n  - b\n    - c\n- d", &.{ .{ 0, false, 0 }, .{ 1, false, 0 }, .{ 2, false, 0 }, .{ 0, false, 0 } });
    try expectItems("1. a\n   - b\n   - c\n2. d\n\t1. e", &.{ .{ 0, true, 1 }, .{ 1, false, 0 }, .{ 1, false, 0 }, .{ 0, true, 2 }, .{ 1, true, 1 } });
    // One space is not a level; back out two levels at once.
    try expectItems("- a\n - b\n    - c\n        - d\n- e", &.{ .{ 0, false, 0 }, .{ 0, false, 0 }, .{ 1, false, 0 }, .{ 2, false, 0 }, .{ 0, false, 0 } });
    // A nested list restarts under each item.
    try expectItems("1. a\n   1. x\n   2. y\n2. b\n   1. z", &.{ .{ 0, true, 1 }, .{ 1, true, 1 }, .{ 1, true, 2 }, .{ 0, true, 2 }, .{ 1, true, 1 } });
}

test "items print the numbers typed, across blank lines and gaps" {
    try expectItems("5. a\n6. b", &.{ .{ 0, true, 5 }, .{ 0, true, 6 } });
    try expectItems("1. a\n\n2. b\n\n3. c", &.{ .{ 0, true, 1 }, .{ 0, true, 2 }, .{ 0, true, 3 } });
    try expectItems("1. a\n1. b\n1. c", &.{ .{ 0, true, 1 }, .{ 0, true, 2 }, .{ 0, true, 3 } });
    try expectItems("1. a\n2. b\n4. d", &.{ .{ 0, true, 1 }, .{ 0, true, 2 }, .{ 0, true, 4 } });
    try expectItems("1. a\n2. b\n1. c", &.{ .{ 0, true, 1 }, .{ 0, true, 2 }, .{ 0, true, 1 } });
    try expectItems("1. a\n\nBetween.\n\n2. b", &.{ .{ 0, true, 1 }, .{ 0, true, 2 } });
    try expectItems("999999999. a", &.{.{ 0, true, 999999999 }});
    try expectItems("9999999999. not a list", &.{});
}

test "nesting is bounded: deeper items stay at the last level" {
    var md: std.ArrayList(u8) = .empty;
    defer md.deinit(testing.allocator);
    for (0..50) |i| {
        try md.appendNTimes(testing.allocator, ' ', i * 2);
        try md.print(testing.allocator, "- i{d}\n", .{i});
    }
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const doc = try markdown.parse(arena.allocator(), md.items);
    try testing.expectEqual(@as(usize, 50), doc.blocks[0].items.len);
    for (doc.blocks[0].items, 0..) |item, i| try testing.expectEqual(@min(i, markdown.MAX_LIST_DEPTH - 1), item.depth);
}

test "an indented line continues its item, and each level is drawn further right" {
    const pdf = try markdown.generateFromMarkdown(testing.allocator, "- outer\n  continued\n  1. inner\n     - deepest\n- last");
    defer testing.allocator.free(pdf);
    const outer = try drawnAt(pdf, "outer");
    try testing.expectEqual(outer.y, (try drawnAt(pdf, "continued")).y);
    const inner = try drawnAt(pdf, "inner");
    const deepest = try drawnAt(pdf, "deepest");
    try testing.expect(outer.x < inner.x and inner.x < deepest.x);
    try testing.expect(outer.y > inner.y and inner.y > deepest.y);
    try testing.expectEqual(outer.x, (try drawnAt(pdf, "last")).x);
    try expectIn(pdf, "(1.) Tj");
}

fn letter(body: []const u8) ![]u8 {
    return markdown.generateLetter(testing.allocator, .{
        .body_markdown = body,
        .company_name = "Example Ltd",
        .images = &.{ .{ .name = "logo.png", .base64 = png_alpha }, .{ .name = "bad.png", .base64 = "AAAA" } },
    });
}

test "an inline image sits between its words, once in the file however often shown" {
    const pdf = try letter("before ![x](logo.png) after ![y](./images/logo.png)\n\n| a |\n|---|\n| cell ![z](logo.png) |\n\n- item ![q](logo.png \"title\")");
    defer testing.allocator.free(pdf);
    try testing.expectEqual(@as(usize, 4), std.mem.count(u8, pdf, "/Im0 Do"));
    // One colour image and its soft mask.
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, pdf, "/Subtype /Image"));
    try expectIn(pdf, "/SMask ");
    const before = std.mem.indexOf(u8, pdf, "(before) Tj").?;
    const img = std.mem.indexOf(u8, pdf, "/Im0 Do").?;
    const after = std.mem.indexOf(u8, pdf, "(after) Tj").?;
    try testing.expect(before < img and img < after);
}

test "an inline image that is missing, broken or a path prints its alt text" {
    const pdf = try letter("a ![first](nope.png) b ![second](bad.png) c ![third](/etc/hosts) d ![fourth](https://example.com/x.png) e");
    defer testing.allocator.free(pdf);
    for ([_][]const u8{ "(first) Tj", "(second) Tj", "(third) Tj", "(fourth) Tj" }) |alt| try expectIn(pdf, alt);
    try testing.expect(std.mem.indexOf(u8, pdf, "/Subtype /Image") == null);
    try testing.expect(std.mem.indexOf(u8, pdf, "/URI") == null);
}

test "every link in a long document is clickable" {
    var md: std.ArrayList(u8) = .empty;
    defer md.deinit(testing.allocator);
    for (0..200) |i| try md.print(testing.allocator, "- [link {d}](https://example.com/{d})\n", .{ i, i });
    const pdf = try markdown.generateFromMarkdown(testing.allocator, md.items);
    defer testing.allocator.free(pdf);
    try testing.expectEqual(@as(usize, 200), std.mem.count(u8, pdf, "/Subtype /Link"));
}

test "formatting inside a link is formatting; an unsafe link is plain text" {
    const pdf = try markdown.generateFromMarkdown(testing.allocator, "[**strong** end](https://example.com/a) [bad](javascript:alert)");
    defer testing.allocator.free(pdf);
    try expectIn(pdf, "(strong) Tj");
    try expectIn(pdf, "(bad) Tj");
    try testing.expect(std.mem.indexOf(u8, pdf, "**") == null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, pdf, "/Subtype /Link"));
}

test "asterisks standing between spaces are multiplication signs" {
    const pdf = try markdown.generateFromMarkdown(testing.allocator, "2 * 3 * 4 and *real* emphasis");
    defer testing.allocator.free(pdf);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, pdf, "(*) Tj"));
    try expectIn(pdf, "(real) Tj");
}

test "a word wider than the line wraps inside the margins and keeps every character" {
    const word: [400]u8 = @splat('w');
    const pdf = try markdown.generateFromMarkdown(testing.allocator, "start " ++ word ++ " end");
    defer testing.allocator.free(pdf);
    // Helvetica 'w' is 722/1000 em: at 11 points in 475.276 points of text
    // width, 59 fit on a line.
    var total: usize = 0;
    var it = std.mem.splitSequence(u8, pdf, "(w");
    _ = it.first();
    while (it.next()) |rest| {
        const run = 1 + std.mem.indexOfScalar(u8, rest, ')').?;
        try testing.expect(run <= 59);
        total += run;
    }
    try testing.expectEqual(@as(usize, 400), total);
    try expectIn(pdf, "(end) Tj");
}

test "a table row or a code block taller than a page continues on the next" {
    var md: std.ArrayList(u8) = .empty;
    defer md.deinit(testing.allocator);
    try md.appendSlice(testing.allocator, "| A | B |\n|---|---|\n| ");
    for (0..900) |i| try md.print(testing.allocator, "w{d} ", .{i});
    try md.appendSlice(testing.allocator, "| right |\n| next | row |\n\n```\n");
    for (0..150) |i| try md.print(testing.allocator, "\tcode{d}\n", .{i});
    try md.appendSlice(testing.allocator, "```\n\nEnd.");
    const pdf = try markdown.generateFromMarkdown(testing.allocator, md.items);
    defer testing.allocator.free(pdf);
    // Nothing is drawn below the bottom margin (60 points), and it is all there.
    var buf: [32]u8 = undefined;
    for (0..900) |i| {
        const p = try drawnAt(pdf, try std.fmt.bufPrint(&buf, "w{d}", .{i}));
        try testing.expect(p.y >= 60 and p.y < 842 - 60);
    }
    for (0..150) |i| {
        const p = try drawnAt(pdf, try std.fmt.bufPrint(&buf, "    code{d}", .{i}));
        try testing.expect(p.y >= 60 and p.y < 842 - 60);
    }
    // The second cell starts level with the first, not where the first ended.
    const right = try drawnAt(pdf, "right");
    const first = try drawnAt(pdf, "w0");
    try testing.expectEqual(first.page, right.page);
    try testing.expectEqual(first.y, right.y);
    try testing.expect((try drawnAt(pdf, "next")).page > first.page);
}

test "a row with more cells than the header stays on the page; an escaped pipe is text" {
    const pdf = try markdown.generateFromMarkdown(testing.allocator, "| a | b |\n|---|---|\n| c1 | c2 | c3 | c4 |\n| x\\|y | z |");
    defer testing.allocator.free(pdf);
    try testing.expect((try drawnAt(pdf, "c4")).x < 595 - 60);
    try expectIn(pdf, "(|y) Tj");
    const z = try drawnAt(pdf, "z");
    try testing.expectEqual((try drawnAt(pdf, "c2")).x, z.x);
}

test "a blockquote across a page break has its bar beside its own text only" {
    var md: std.ArrayList(u8) = .empty;
    defer md.deinit(testing.allocator);
    // The quote starts well down the first page.
    for (0..15) |_| try md.appendSlice(testing.allocator, "Paragraph.\n\n");
    try md.appendSlice(testing.allocator, "> ");
    for (0..900) |i| try md.print(testing.allocator, "q{d} ", .{i});
    const pdf = try markdown.generateFromMarkdown(testing.allocator, md.items);
    defer testing.allocator.free(pdf);
    // The bars are the only 3-point lines; there is one a page, and each runs
    // downwards from the top of the text on its page.
    const pages = std.mem.count(u8, pdf, "/Type /Page /Parent");
    try testing.expect(pages > 1);
    try testing.expectEqual(pages, std.mem.count(u8, pdf, "3.00 w\n60.00 "));
    var it = std.mem.splitSequence(u8, pdf, "3.00 w\n60.00 ");
    _ = it.first();
    var page: usize = 0;
    while (it.next()) |rest| : (page += 1) {
        const top = try std.fmt.parseFloat(f32, rest[0..std.mem.indexOfScalar(u8, rest, ' ').?]);
        if (page == 0) try testing.expect(top < 500) else try testing.expect(top > 700);
    }
}

test "hostile margins and unbounded nesting end in a document or an error, never a hang" {
    for ([_]f32{ -1e9, 0, 290, 400, 1e9 }) |margin| {
        const r = markdown.generateLetter(testing.allocator, .{ .margin = margin, .body_markdown = "word word\n\n- a\n  - b\n\n| a | b |\n|---|---|\n| c | d |\n\n```\nx\n```" });
        if (r) |pdf| testing.allocator.free(pdf) else |_| {}
    }
}
