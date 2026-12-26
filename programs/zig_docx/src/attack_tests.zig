//! Files made by somebody who wants something else than their contents read:
//! small ones that ask for much, damaged ones, and text that would run as a
//! script in the page the Markdown ends up in.

const std = @import("std");
const docx = @import("docx.zig");
const mdx = docx.mdx;
const t = std.testing;

const Part = struct { []const u8, []const u8 };

const ns = "xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\" xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\"";

/// The body of the Markdown a .docx of these parts gives. `a` is an arena.
fn read(a: std.mem.Allocator, body: []const u8, parts: []const Part, options: mdx.MdxOptions) ![]const u8 {
    var archive = try open(a, body, parts);
    const doc = try docx.parseDocument(a, &archive);
    const result = try mdx.generateMdx(a, &doc, options);
    return std.mem.trim(u8, result.mdx[std.mem.indexOf(u8, result.mdx, "---\n\n").? + 5 ..], "\n");
}

fn open(a: std.mem.Allocator, body: []const u8, parts: []const Part) !docx.zip.ZipArchive {
    var zw = docx.zip_writer.ZipWriter.init(a);
    try zw.addFile("word/document.xml", try std.fmt.allocPrint(a, "<w:document " ++ ns ++ "><w:body>{s}</w:body></w:document>", .{body}));
    for (parts) |p| try zw.addFile(p[0], p[1]);
    return docx.zip.ZipArchive.openFromMemory(a, try zw.finish());
}

fn repeated(a: std.mem.Allocator, piece: []const u8, n: usize) ![]const u8 {
    const out = try a.alloc(u8, piece.len * n);
    for (0..n) |i| @memcpy(out[i * piece.len ..][0..piece.len], piece);
    return out;
}

/// `fmt` for 0, 1, … n-1.
fn numbered(a: std.mem.Allocator, comptime fmt: []const u8, n: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..n) |i| try out.print(a, fmt, .{i});
    return out.items;
}

fn paragraph(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "<w:p><w:r><w:t xml:space=\"preserve\">{s}</w:t></w:r></w:p>", .{text});
}

const hyperlink = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/hyperlink";

fn relationship(a: std.mem.Allocator, id: []const u8, target: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "<Relationship Id=\"{s}\" Type=\"" ++ hyperlink ++ "\" Target=\"{s}\"/>", .{ id, target });
}

fn rels(a: std.mem.Allocator, inner: []const u8) !Part {
    return .{ "word/_rels/document.xml.rels", try std.fmt.allocPrint(a, "<Relationships>{s}</Relationships>", .{inner}) };
}

test "many comments in a row take no stack" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = try std.mem.concat(a, u8, &.{ try repeated(a, "<!---->", 300_000), try paragraph(a, "end") });
    try t.expectEqualStrings("end", try read(a, body, &.{}, .{}));
}

test "one long text shown many times is refused, not copied without end" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long = try repeated(a, "x", 1 << 20);
    const n = docx.MAX_REPEATED_BYTES / long.len + 1;

    const link = try rels(a, try relationship(a, "r1", try std.mem.concat(a, u8, &.{ "http://", long })));
    const label: Part = .{ "word/numbering.xml", try std.fmt.allocPrint(a, "<w:numbering><w:abstractNum w:abstractNumId=\"0\"><w:lvl w:ilvl=\"0\"><w:numFmt w:val=\"decimal\"/><w:lvlText w:val=\"{s}\"/></w:lvl></w:abstractNum><w:num w:numId=\"1\"><w:abstractNumId w:val=\"0\"/></w:num></w:numbering>", .{long}) };
    const note: Part = .{ "word/footnotes.xml", try std.fmt.allocPrint(a, "<w:footnotes><w:footnote w:id=\"2\"><w:p><w:r><w:t>{s}</w:t></w:r></w:p></w:footnote></w:footnotes>", .{long}) };
    const cases = [_]struct { []const u8, Part }{
        .{ "<w:p><w:hyperlink r:id=\"r1\"><w:r><w:t>a</w:t></w:r></w:hyperlink></w:p>", link },
        .{ "<w:p><w:pPr><w:numPr><w:ilvl w:val=\"0\"/><w:numId w:val=\"1\"/></w:numPr></w:pPr><w:r><w:t>a</w:t></w:r></w:p>", label },
        .{ "<w:p><w:r><w:footnoteReference w:id=\"2\"/></w:r></w:p>", note },
    };
    for (cases) |c| {
        var archive = try open(a, try repeated(a, c[0], n), &.{c[1]});
        try t.expectError(error.TooLarge, docx.parseDocument(t.allocator, &archive));
        var one = try open(a, c[0], &.{c[1]});
        var doc = try docx.parseDocument(t.allocator, &one);
        doc.deinit();
    }
}

test "a document of more nodes than the limit is refused" {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var archive = try open(a, try repeated(a, "<w:p/>", docx.MAX_NODES + 1), &.{});
    try t.expectError(error.TooLarge, docx.parseDocument(a, &archive));
}

test "styles, lists and relationships are found by id, not by going through all of them" {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const n = 60_000;
    const body = try std.mem.concat(a, u8, &.{
        try repeated(a, "<w:p><w:pPr><w:pStyle w:val=\"s59999\"/><w:numPr><w:ilvl w:val=\"0\"/><w:numId w:val=\"59999\"/></w:numPr></w:pPr><w:hyperlink r:id=\"r59999\"><w:r><w:t>a</w:t></w:r></w:hyperlink></w:p>", n),
        try numbered(a, "<w:p><w:pPr><w:numPr><w:ilvl w:val=\"0\"/><w:numId w:val=\"{d}\"/></w:numPr></w:pPr><w:r><w:t>b</w:t></w:r></w:p>", n),
    });
    const got = try read(a, body, &.{
        try rels(a, try numbered(a, "<Relationship Id=\"r{d}\" Target=\"http://e.x/\"/>", n)),
        .{ "word/styles.xml", try std.fmt.allocPrint(a, "<w:styles>{s}</w:styles>", .{try numbered(a, "<w:style w:styleId=\"s{d}\"><w:name w:val=\"x\"/><w:basedOn w:val=\"s0\"/></w:style>", n)}) },
        .{ "word/numbering.xml", try std.fmt.allocPrint(a, "<w:numbering><w:abstractNum w:abstractNumId=\"0\"><w:lvl w:ilvl=\"0\"><w:start w:val=\"5\"/><w:numFmt w:val=\"decimal\"/></w:lvl></w:abstractNum>{s}</w:numbering>", .{try numbered(a, "<w:num w:numId=\"{d}\"><w:abstractNumId w:val=\"0\"/></w:num>", n)}) },
    }, .{});
    try t.expect(std.mem.startsWith(u8, got, "5. [a](http://e.x/)\n\n6. [a](http://e.x/)"));
    try t.expect(std.mem.endsWith(u8, got, "5. b\n\n60005. b"));
}

test "a picture used many times is one picture; more pictures than 65,535 have names" {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rel = try rels(a, "<Relationship Id=\"r0\" Target=\"media/a.png\"/><Relationship Id=\"r1\" Target=\"other/a.png\"/><Relationship Id=\"r2\" Target=\"media/b.png\"/>");
    var archive = try open(a, "<w:p><w:r><w:drawing><a:blip r:embed=\"r0\"/></w:drawing><w:drawing><a:blip r:embed=\"r2\"/></w:drawing><w:drawing><a:blip r:embed=\"r1\"/></w:drawing></w:r></w:p>", &.{rel});
    const doc = try docx.parseDocument(a, &archive);
    const few = try mdx.generateMdx(a, &doc, .{});
    try t.expectEqual(@as(usize, 2), few.images.len);
    try t.expect(std.mem.endsWith(u8, few.mdx, "![Image 1](./images/1-a.png)![Image 2](./images/2-b.png)![Image 1](./images/1-a.png)\n\n"));

    const many = try read(a, try numbered(a, "<w:p><w:r><w:drawing><a:blip r:embed=\"x{d}\"/></w:drawing></w:r></w:p>", 65_537), &.{}, .{});
    try t.expect(std.mem.endsWith(u8, many, "![Image 65537](./images/65537-image.png)"));
}

test "a part that breaks off is an error, wherever, and so is a damaged one" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = "<w:p><w:r><w:t>first</w:t></w:r></w:p><w:p><w:r><w:t>second</w:t></w:r></w:p>";
    const whole = "<w:document " ++ ns ++ "><w:body>" ++ body ++ "</w:body></w:document>";
    for (1..whole.len) |n| {
        var zw = docx.zip_writer.ZipWriter.init(a);
        try zw.addFile("word/document.xml", whole[0..n]);
        var archive = try docx.zip.ZipArchive.openFromMemory(a, try zw.finish());
        try t.expectError(error.Malformed, docx.parseDocument(t.allocator, &archive));
    }
    for ([_][]const u8{ "word/_rels/document.xml.rels", "word/styles.xml", "word/numbering.xml", "word/footnotes.xml", "word/endnotes.xml" }) |name| {
        var archive = try open(a, body ++ "<w:p><w:r><w:footnoteReference w:id=\"2\"/><w:endnoteReference w:id=\"2\"/></w:r></w:p>", &.{.{ name, "<a><b>" }});
        try t.expectError(error.Malformed, docx.parseDocument(t.allocator, &archive));
    }
}

test "UTF-16 parts are read" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "<w:document " ++ ns ++ "><w:body><w:p><w:r><w:t>Zürich \u{1F600}</w:t></w:r></w:p></w:body></w:document>";
    const units = try std.unicode.utf8ToUtf16LeAlloc(a, text);
    var zw = docx.zip_writer.ZipWriter.init(a);
    try zw.addFile("word/document.xml", try std.mem.concat(a, u8, &.{ "\xFF\xFE", std.mem.sliceAsBytes(units) }));
    var archive = try docx.zip.ZipArchive.openFromMemory(a, try zw.finish());
    const doc = try docx.parseDocument(a, &archive);
    try t.expectEqualStrings("Zürich \u{1F600}", doc.elements[0].paragraph.runs[0].text);
}

test "an attribute counts wherever it stands, and r:id before another id" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const many = try numbered(a, " a{d}=\"x\"", 100);
    const body = try std.fmt.allocPrint(a, "<w:p><w:hyperlink{s} w:id=\"r2\" r:id=\"r1\"><w:r><w:t>a</w:t></w:r></w:hyperlink></w:p>", .{many});
    const rel = try rels(a, "<Relationship Id=\"r1\" Target=\"http://one/\"/><Relationship Id=\"r2\" Target=\"http://two/\"/>");
    try t.expectEqualStrings("[a](http://one/)", try read(a, body, &.{rel}, .{}));
}

test "typed text does not become a tag, a link, an expression or a script" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][2][]const u8{
        .{ "&lt;img src=x onerror=alert(1)&gt;", "&lt;img src=x onerror=alert(1)>" },
        .{ "\\&lt;b&gt;", "\\\\&lt;b>" },
        .{ "[x](javascript:alert(1))", "[x]\\(javascript:alert(1))" },
        .{ "[x][y] [y]: javascript:1", "[x]\\[y] [y]\\: javascript:1" },
        .{ "{process.env.KEY}", "\\{process.env.KEY}" },
        .{ "&amp;lt;b&amp;gt; &amp;#60; AT&amp;T; R&amp;D", "\\&lt;b\\&gt; \\&#60; AT\\&T; R&D" },
        .{ "import x from 'y'", " import x from 'y'" },
        .{ "export const a = 1", " export const a = 1" },
        .{ "a\nimport b", "a\n import b" },
        .{ "important exports", "important exports" },
        .{ "C:\\dir\\", "C:\\dir\\\\" },
        .{ "a [note] (b) *c* #1 5 > 4", "a [note] (b) *c* #1 5 > 4" },
        .{ "import {x} \u{2022} &lt;b&gt;", " import \\{x}\n\n- &lt;b>" },
    };
    for (cases) |c| try t.expectEqualStrings(c[1], try read(a, try paragraph(a, c[0]), &.{}, .{}));

    // The same in a cell, in a link's text and across runs that look different.
    const row = try std.fmt.allocPrint(a, "<w:tbl><w:tr><w:tc>{s}</w:tc></w:tr></w:tbl>", .{try paragraph(a, "&lt;b&gt;|\\|")});
    try t.expectEqualStrings("| &lt;b>\\|\\\\\\| |\n|---|", try read(a, row, &.{}, .{}));
    const rel = try rels(a, "<Relationship Id=\"r1\" Target=\"http://e.x/\"/>");
    try t.expectEqualStrings("\\![a\\]\\[b](http://e.x/)", try read(a, "<w:p><w:r><w:t>!</w:t></w:r><w:hyperlink r:id=\"r1\"><w:r><w:t>a][b</w:t></w:r></w:hyperlink></w:p>", &.{rel}, .{}));
    try t.expectEqualStrings("[x\\]**(javascript:1)**", try read(a, "<w:p><w:r><w:t>[x]</w:t></w:r><w:r><w:rPr><w:b/></w:rPr><w:t>(javascript:1)</w:t></w:r></w:p>", &.{}, .{}));
    // GitHub's Markdown takes a backslash after an address for a part of it.
    try t.expectEqualStrings("https://e.x/&lt;b>[a]\\(javascript:1)", try read(a, try paragraph(a, "https://e.x/&lt;b&gt;[a](javascript:1)"), &.{}, .{}));
    // An empty line does not end a link.
    const broken = "<w:p><w:hyperlink r:id=\"r1\"><w:r><w:t>a</w:t><w:br/><w:br/><w:t>b</w:t></w:r></w:hyperlink></w:p>";
    try t.expectEqualStrings("[a  b](http://e.x/)", try read(a, broken, &.{rel}, .{}));
    // A `}` in text that stands inside a mark of its own.
    try t.expectEqualStrings("{--a--\\}b--}", try read(a, "<w:p><w:r><w:rPr><w:strike/><w:color w:val=\"A00000\"/><w:shd w:fill=\"FDDADA\"/></w:rPr><w:t>a--}b</w:t></w:r></w:p>", &.{}, .{ .marks = true }));
}

test "a list's label and a picture's name do not become a tag" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const numbering: Part = .{ "word/numbering.xml", "<w:numbering><w:abstractNum w:abstractNumId=\"0\"><w:lvl w:ilvl=\"0\"><w:numFmt w:val=\"decimal\"/><w:lvlText w:val=\"&lt;script&gt;&#10;%1{a}\"/></w:lvl></w:abstractNum><w:num w:numId=\"1\"><w:abstractNumId w:val=\"0\"/></w:num></w:numbering>" };
    try t.expectEqualStrings("- &lt;script> 1\\{a} x", try read(a, "<w:p><w:pPr><w:numPr><w:ilvl w:val=\"0\"/><w:numId w:val=\"1\"/></w:numPr></w:pPr><w:r><w:t>x</w:t></w:r></w:p>", &.{numbering}, .{}));

    const picture = "<w:p><w:r><w:drawing><a:blip r:embed=\"r1\"/></w:drawing></w:r></w:p>";
    const rel = try rels(a, "<Relationship Id=\"r1\" Target=\"media/a)&lt;script&gt;ü{b}.png\"/>");
    try t.expectEqualStrings("![Image 1](./images/1-a__script_ü_b_.png)", try read(a, picture, &.{rel}, .{}));
    const long = try rels(a, try std.fmt.allocPrint(a, "<Relationship Id=\"r1\" Target=\"media/{s}.png\"/>", .{try repeated(a, "ü", 500)}));
    const got = try read(a, picture, &.{long}, .{});
    try t.expect(std.unicode.utf8ValidateSlice(got) and got.len < 200 and std.mem.endsWith(u8, got, "ü.png)"));
}

test "a link is live only if nobody can read a script in it" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][2][]const u8{
        .{ "javascript:alert(1)", "a" },
        .{ "java&amp;#115;cript:alert(1)", "a" },
        .{ "javascript&amp;colon;alert(1)", "a" },
        .{ "javascript\\:alert(1)", "[a](javascript%5C:alert%281%29)" },
        .{ "http://e.x/?a=1&amp;b=2", "[a](http://e.x/?a=1&b=2)" },
        .{ "http://e.x/?a&amp;lt;b", "[a](http://e.x/?a&amp;lt;b)" },
        .{ "http://e.x/&lt;b&gt;{c}`", "[a](http://e.x/%3Cb%3E%7Bc%7D%60)" },
    };
    for (cases) |c| {
        const rel = try rels(a, try relationship(a, "r1", c[0]));
        try t.expectEqualStrings(c[1], try read(a, "<w:p><w:hyperlink r:id=\"r1\"><w:r><w:t>a</w:t></w:r></w:hyperlink></w:p>", &.{rel}, .{}));
    }
}

test "text that was escaped comes back from Markdown as it was typed" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "<b> \\<b> \\(a\\) https://e.x/<b> [x](y) [x][z] [x]: y {a} {--b--} &lt; C:\\*\\ !",
        "a | \\| <c>",
    }) |text| {
        const runs = [_]docx.Run{.{ .text = text }};
        const link = [_]docx.Run{ .{ .text = "!" }, .{ .text = text, .hyperlink_url = "http://e.x/" } };
        const cell = [_]docx.Paragraph{.{ .runs = @constCast(&runs) }};
        const cells = [_]docx.TableCell{.{ .paragraphs = @constCast(&cell) }};
        const rows = [_]docx.TableRow{.{ .cells = @constCast(&cells) }};
        const elements = [_]docx.Element{
            .{ .paragraph = .{ .runs = @constCast(&runs) } },
            .{ .paragraph = .{ .runs = @constCast(&link) } },
            .{ .table = .{ .rows = @constCast(&rows) } },
        };
        const doc: docx.Document = .{ .elements = @constCast(&elements), .media = &.{}, .allocator = a };
        const result = try mdx.generateMdx(a, &doc, .{ .title = "t" });
        const back = (try docx.md_parser.parseMarkdown(a, result.mdx)).document.elements;
        try t.expectEqualStrings(text, back[0].paragraph.runs[0].text);
        try t.expectEqualStrings(text, back[1].paragraph.runs[1].text);
        try t.expectEqualStrings(text, back[2].table.rows[0].cells[0].paragraphs[0].runs[0].text);
    }
}

fn u32At(data: []u8, at: usize) *align(1) u32 {
    return @ptrCast(data[at..][0..4]);
}

fn extractFirst(a: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    var archive = try docx.zip.ZipArchive.openFromMemory(a, bytes);
    return archive.extract(&archive.entries[0]);
}

test "more pictures than the limit, in number or in size, are an error" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var zw = docx.zip_writer.ZipWriter.init(a);
    try zw.addFile("word/document.xml", "<w:document/>");
    for (0..docx.MAX_MEDIA_FILES + 1) |i| try zw.addFile(try std.fmt.allocPrint(a, "word/media/{d}.png", .{i}), "x");
    var archive = try docx.zip.ZipArchive.openFromMemory(a, try zw.finish());
    try t.expectError(error.TooLarge, docx.parseDocument(a, &archive));

    archive = try open(a, "", &.{.{ "word/media/a.png", "x" }});
    for (archive.entries) |*e| if (std.mem.endsWith(u8, e.filename, ".png")) {
        e.uncompressed_size = docx.MAX_MEDIA_TOTAL_BYTES + 1;
    };
    try t.expectError(error.TooLarge, docx.parseDocument(a, &archive));
}

test "of two definitions with one id the first counts" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const link = try rels(a, "<Relationship Id=\"r1\" Target=\"http://one/\"/><Relationship Id=\"r1\" Target=\"http://two/\"/>");
    try t.expectEqualStrings("[a](http://one/)", try read(a, "<w:p><w:hyperlink r:id=\"r1\"><w:r><w:t>a</w:t></w:r></w:hyperlink></w:p>", &.{link}, .{}));
    const styles: Part = .{ "word/styles.xml", "<w:styles><w:style w:styleId=\"s\"><w:name w:val=\"heading 1\"/><w:rPr><w:b w:val=\"off\"/></w:rPr></w:style><w:style w:styleId=\"s\"><w:name w:val=\"heading 2\"/></w:style></w:styles>" };
    try t.expectEqualStrings("# a", try read(a, "<w:p><w:pPr><w:pStyle w:val=\"s\"/></w:pPr><w:r><w:t>a</w:t></w:r></w:p>", &.{styles}, .{}));
    const off = "<w:p><w:r><w:rPr><w:b w:val=\"off\"/></w:rPr><w:t>a</w:t></w:r></w:p>";
    try t.expectEqualStrings("a", try read(a, off, &.{}, .{}));
    const level = "<w:abstractNum w:abstractNumId=\"{d}\"><w:lvl w:ilvl=\"0\"><w:start w:val=\"{d}\"/><w:numFmt w:val=\"decimal\"/></w:lvl></w:abstractNum>";
    const numbering: Part = .{ "word/numbering.xml", try std.fmt.allocPrint(a, "<w:numbering>" ++ level ++ level ++ "<w:num w:numId=\"1\"><w:abstractNumId w:val=\"3\"/></w:num><w:num w:numId=\"1\"><w:abstractNumId w:val=\"5\"/></w:num></w:numbering>", .{ 3, 3, 5, 5 }) };
    try t.expectEqualStrings("3. x", try read(a, "<w:p><w:pPr><w:numPr><w:ilvl w:val=\"0\"/><w:numId w:val=\"1\"/></w:numPr></w:pPr><w:r><w:t>x</w:t></w:r></w:p>", &.{numbering}, .{}));
}

test "a document put together in memory keeps to what Word has" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var runs = [_]docx.Run{ .{ .text = "x", .hyperlink_url = "http://e.x/" }, .{ .text = "y", .hyperlink_url = "http://e.x/" }, .{ .text = "", .image_rel_id = try a.dupe(u8, "a.png") } };
    var elements = [_]docx.Element{.{ .paragraph = .{ .runs = &runs, .is_list_item = true, .numbering_level = 200 } }};
    var media = [_]docx.MediaFile{ .{ .name = "a.png", .data = "one" }, .{ .name = "a.png", .data = "two" } };
    const doc: docx.Document = .{ .elements = &elements, .media = &media, .allocator = a };
    const result = try mdx.generateMdx(a, &doc, .{});
    try t.expect(std.mem.indexOf(u8, result.mdx, "\n                - [xy]") != null);
    var archive = try docx.zip.ZipArchive.openFromMemory(a, try docx.docx_writer.generateDocx(a, &doc, .{}));
    const text = try archive.extract(archive.findEntry("word/document.xml").?);
    try t.expect(std.mem.indexOf(u8, text, "<w:ilvl w:val=\"8\"/>") != null);
    // One relationship for a link used twice, and the first of two pictures of one name.
    const relations = try archive.extract(archive.findEntry("word/_rels/document.xml.rels").?);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, relations, "http://e.x/"));
    const at = std.mem.indexOf(u8, relations, "media/image1.png").?;
    const id = relations[std.mem.lastIndexOf(u8, relations[0..at], "Id=\"").? + 4 ..];
    const embed = try std.fmt.allocPrint(a, "r:embed=\"{s}\"", .{id[0..std.mem.indexOfScalar(u8, id, '"').?]});
    try t.expect(std.mem.indexOf(u8, text, embed) != null);
}

test "a zip that two readers would read in two ways is refused" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var zw = docx.zip_writer.ZipWriter.init(a);
    try zw.addFile("a.txt", "one");
    const good = try zw.finish();

    // Another name in front of the data than in the directory.
    const renamed = try a.dupe(u8, good);
    renamed[30] = 'b';
    var archive = try docx.zip.ZipArchive.openFromMemory(a, renamed);
    try t.expectError(error.CorruptArchive, archive.extract(archive.findEntry("a.txt").?));
    // Data that would start past the end, added in 32 bits.
    const far = try a.dupe(u8, good);
    const directory = u32At(far, far.len - 6).*;
    u32At(far, directory + 42).* = 0xFFFFFFF0;
    archive = try docx.zip.ZipArchive.openFromMemory(a, far);
    try t.expectError(error.CorruptArchive, archive.extract(archive.findEntry("a.txt").?));
    // Fields of the directory (from `directory`) and of the header in front of
    // the data that say something else than the rest does.
    const Change = struct { at: usize, to: u8, err: anyerror };
    for ([_]Change{
        .{ .at = directory, .to = 0, .err = error.CorruptArchive }, // signature
        .{ .at = directory + 29, .to = 0xFF, .err = error.CorruptArchive }, // length of the name
        .{ .at = directory + 21, .to = 0xFF, .err = error.CorruptArchive }, // packed size
        .{ .at = directory + 24, .to = 4, .err = error.ChecksumMismatch }, // size
        .{ .at = 0, .to = 0, .err = error.CorruptArchive }, // signature in front of the data
    }) |c| {
        const changed = try a.dupe(u8, good);
        changed[c.at] = c.to;
        try t.expectError(c.err, extractFirst(a, changed));
    }
    // A second entry of which only the signature fits.
    const cut = try std.mem.concat(a, u8, &.{ good[0 .. good.len - 22], "PK\x01\x02", good[good.len - 22 ..] });
    cut[cut.len - 12] = 2;
    cut[cut.len - 14] = 2;
    cut[cut.len - 10] += 4;
    try t.expectError(error.CorruptArchive, docx.zip.ZipArchive.openFromMemory(a, cut));
    // An end record inside the comment is part of the comment; two that both
    // end with the file are none.
    const comment = "PK\x05\x06" ++ "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x07\x00";
    var inside = try std.mem.concat(a, u8, &.{ good, comment });
    inside[good.len - 2] = comment.len;
    archive = try docx.zip.ZipArchive.openFromMemory(a, inside);
    try t.expect(archive.findEntry("A.TXT") != null);
    inside[inside.len - 2] = 0;
    try t.expectError(error.NotAZipFile, docx.zip.ZipArchive.openFromMemory(a, inside));
}

test "every allocation that fails while a document is read is reported, and nothing leaks" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = "<w:p><w:pPr><w:pStyle w:val=\"s\"/><w:numPr><w:ilvl w:val=\"0\"/><w:numId w:val=\"1\"/></w:numPr></w:pPr>" ++
        "<w:hyperlink r:id=\"r1\"><w:r><w:t>a</w:t><w:drawing><a:blip r:embed=\"r2\"/></w:drawing></w:r></w:hyperlink><w:r><w:footnoteReference w:id=\"2\"/>" ++
        "<w:txbxContent><w:p><w:r><w:t>box</w:t></w:r></w:p></w:txbxContent></w:r></w:p>" ++
        "<w:tbl><w:tr><w:trPr><w:gridBefore w:val=\"1\"/></w:trPr><w:tc><w:p><w:r><w:t>c</w:t></w:r></w:p></w:tc></w:tr></w:tbl>";
    var archive = try open(a, body, &.{
        try rels(a, "<Relationship Id=\"r1\" Target=\"http://e.x/\"/><Relationship Id=\"r2\" Target=\"media/a.png\"/>"),
        .{ "word/styles.xml", "<w:styles><w:style w:styleId=\"s\"><w:name w:val=\"x\"/><w:basedOn w:val=\"b\"/></w:style><w:style w:styleId=\"b\"><w:name w:val=\"heading 1\"/></w:style></w:styles>" },
        .{ "word/numbering.xml", "<w:numbering><w:abstractNum w:abstractNumId=\"0\"><w:lvl w:ilvl=\"0\"><w:numFmt w:val=\"decimal\"/><w:lvlText w:val=\"(%1)\"/></w:lvl></w:abstractNum><w:num w:numId=\"1\"><w:abstractNumId w:val=\"0\"/></w:num></w:numbering>" },
        .{ "word/footnotes.xml", "<w:footnotes><w:footnote w:id=\"2\"><w:p><w:r><w:t>note</w:t></w:r></w:p></w:footnote></w:footnotes>" },
        .{ "word/media/a.png", "png" },
    });
    try t.checkAllAllocationFailures(t.allocator, struct {
        fn run(failing: std.mem.Allocator, from: *docx.zip.ZipArchive) !void {
            var no_in_place: @import("test_alloc.zig").NoInPlace = .{ .child = failing };
            const b = no_in_place.allocator();
            from.bytes_decompressed = 0;
            var doc = try docx.parseDocument(b, from);
            defer doc.deinit();
            try t.expectEqual(@as(usize, 1), doc.media.len);
            var result = try mdx.generateMdx(b, &doc, .{});
            result.deinit();
        }
    }.run, .{&archive});
}

fn sheet(a: std.mem.Allocator, rows: []const u8, strings: []const u8) !docx.xlsx.Workbook {
    var zw = docx.zip_writer.ZipWriter.init(a);
    try zw.addFile("xl/workbook.xml", "<workbook><sheets><sheet name=\"S\" r:id=\"r1\"/><sheet name=\"Chart\" r:id=\"r2\"/></sheets></workbook>");
    try zw.addFile("xl/_rels/workbook.xml.rels", "<Relationships><Relationship Id=\"r1\" Type=\"x/worksheet\" Target=\"./ws/../s.xml\"/><Relationship Id=\"r2\" Type=\"x/chartsheet\" Target=\"c.xml\"/><Relationship Id=\"r3\" Type=\"x/sharedStrings\" Target=\"/other/strings.xml\"/><Relationship Id=\"r4\" Type=\"x/styles\" Target=\"looks.xml\"/></Relationships>");
    try zw.addFile("xl/looks.xml", "<styleSheet><cellXfs><xf numFmtId=\"0\"/><xf numFmtId=\"14\"/></cellXfs></styleSheet>");
    try zw.addFile("xl/s.xml", try std.fmt.allocPrint(a, "<worksheet><sheetData>{s}</sheetData></worksheet>", .{rows}));
    try zw.addFile("other/strings.xml", try std.fmt.allocPrint(a, "<sst>{s}</sst>", .{strings}));
    var archive = try docx.zip.ZipArchive.openFromMemory(a, try zw.finish());
    return docx.xlsx.parseXlsx(a, &archive);
}

test "xlsx: what a workbook says is read, or an error" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][3][]const u8{
        .{ "<row r=\"1\"><c r=\"A1\" t=\"s\"><v> 0 </v></c></row>", "<si><t>one</t></si>", "one\n" },
        .{ "<row r=\"1\"><c r=\"A1\" t=\"b\"><v>true</v></c><c r=\"B1\" t=\"b\"><v>false</v></c></row>", "", "TRUE,FALSE\n" },
        .{ "<row><c r=\"A2\"><v>2</v></c></row><row><c r=\"A1\"><v>1</v></c></row>", "", "1\n2\n" },
        .{ "<row><c r=\"A2\"><v>2</v></c></row><row><c><v>3</v></c></row><row><c r=\"A1\"><v>1</v></c></row>", "", "1\n2\n3\n" },
        // The styles are where the relationships say.
        .{ "<row><c s=\"1\"><v>1</v></c></row>", "", "1900-01-01\n" },
        // A string or a cell that opens inside a text drops what was open.
        .{ "<row r=\"1\"><c r=\"A1\" t=\"s\"><v>0</v></c></row>", "<si><t>long<si><t>b</t></si></t></si>", "b\n" },
        .{ "<row r=\"1\"><c r=\"A1\" t=\"inlineStr\"><is><t>long<c r=\"B1\"/></t></is></c><c r=\"C1\"><v>3</v></c></row>", "", ",,3\n" },
    };
    for (cases) |c| {
        const book = try sheet(a, c[0], c[1]);
        try t.expectEqual(@as(usize, 1), book.sheets.len);
        const csv = try docx.xlsx.sheetToCsv(a, &book.sheets[0]);
        try t.expectEqualStrings(c[2], csv);
    }
    try t.expectError(error.Malformed, sheet(a, "<row r=\"1\"><c r=\"A1\" t=\"s\"><v>1</v></c></row>", "<si><t>one</t></si>"));
    try t.expectError(error.Malformed, sheet(a, "<row r=\"1\"><c>", ""));
    const long = try std.fmt.allocPrint(a, "<si><t>{s}</t></si>", .{try repeated(a, "x", 1 << 20)});
    try t.expectError(error.TooLarge, sheet(a, try repeated(a, "<row><c t=\"s\"><v>0</v></c></row>", (docx.xlsx.max_text_bytes >> 20) + 1), long));

    const book = try sheet(a, "<row r=\"1\"><c t=\"inlineStr\"><is><t>&lt;b&gt;|{x}</t></is></c></row>", "");
    try t.expectEqualStrings("| &lt;b>\\|\\{x} |\n|---|\n", try docx.xlsx.sheetToMarkdown(a, &book.sheets[0]));
}

test "Markdown that nobody types is read in proportion to its length" {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const n = 200_000;
    for ([_]struct { []const u8, []const u8 }{
        .{ "{--", "}" }, .{ "{~~", "~~}" },  .{ "[a](", "" },    .{ "[a]{", "}" }, .{ "\\*", "" },
        .{ "*", "" },    .{ "*a", "" },      .{ "***a *b", "" }, .{ "a***", "" },  .{ "[", "" },
        .{ "![", "" },   .{ "*a **b ", "" }, .{ "~~", " " },     .{ "`", "" },
    }) |c| {
        const line = try std.mem.concat(a, u8, &.{ try repeated(a, c[0], n), c[1] });
        _ = try docx.md_parser.parseInlineFormatting(a, line);
    }
    var links = try docx.md_parser.parseMarkdown(a, try numbered(a, "[a](http://e.x/{d})\n", n));
    const bytes = try docx.docx_writer.generateDocx(a, &links.document, .{});
    try t.expect(bytes.len > n);
}

test "an odd number of bytes is no UTF-16" {
    try t.expectError(error.Malformed, docx.xml.toUtf8(t.allocator, try t.allocator.dupe(u8, "\xFF\xFE<")));
}

test "word pairs are taken from one budget" {
    var effort: docx.word_diff.Effort = .{ .pairs_left = 10 };
    try t.expect(effort.take("a", "b"));
    try t.expect(!effort.take("a", "b"));
}

test "Markdown at the edges of its syntax" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A link inside brackets that turn out to be none, and a text too long for one.
    const inner = try docx.md_parser.parseInlineFormatting(a, "[[b](http://e.x/)](x");
    try t.expectEqualStrings("b", inner[1].text);
    try t.expectEqualStrings("http://e.x/", inner[1].hyperlink_url.?);
    const long = try std.mem.concat(a, u8, &.{ "[", try repeated(a, "x", 5000), "](http://e.x/)" });
    try t.expectEqual(null, (try docx.md_parser.parseInlineFormatting(a, long))[0].hyperlink_url);
    for ([_][]const u8{ "<!-->", "<!--->" }) |line| {
        const got = try docx.md_parser.parseMarkdown(a, line);
        try t.expectEqualStrings(line, got.document.elements[0].paragraph.runs[0].text);
    }
    for ([_][]const u8{ "- x", "1. x", "\t- x" }) |item| {
        const got = try docx.md_parser.parseMarkdown(a, try std.mem.concat(a, u8, &.{ try repeated(a, " ", 1000), item }));
        try t.expectEqual(@as(u8, 8), got.document.elements[0].paragraph.numbering_level);
    }
    const row = (try docx.md_parser.parseMarkdown(a, "| f\\|oo |\n| ------ |\n| b `\\|` az |")).document.elements[0].table.rows;
    try t.expectEqualStrings("f|oo", row[0].cells[0].paragraphs[0].runs[0].text);
    try t.expectEqualStrings("|", row[1].cells[0].paragraphs[0].runs[1].text);
}

fn documentOf(a: std.mem.Allocator, markdown: []const u8) ![]const u8 {
    var parsed = try docx.md_parser.parseMarkdown(a, markdown);
    const bytes = try docx.docx_writer.generateDocx(a, &parsed.document, .{});
    var archive = try docx.zip.ZipArchive.openFromMemory(a, bytes);
    return archive.extract(archive.findEntry("word/document.xml").?);
}

test "a .docx is written that Word can open, whatever the Markdown holds" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try documentOf(a, "a\xFFb\xC3 \xED\xA0\x80 \u{FFFE}c\u{FFFF}\x01d ü\u{1F600}");
    try t.expect(std.unicode.utf8ValidateSlice(text));
    try t.expect(std.mem.indexOf(u8, text, "a\u{FFFD}b\u{FFFD} \u{FFFD}\u{FFFD}\u{FFFD} \u{FFFD}c\u{FFFD}d ü\u{1F600}<") != null);
    const wide = try documentOf(a, try std.mem.concat(a, u8, &.{ "|", try repeated(a, "a|", 70_000) }));
    try t.expectEqual(@as(usize, 70_000), std.mem.count(u8, wide, "<w:gridCol "));
    const deep = try documentOf(a, "                    - x");
    try t.expect(std.mem.indexOf(u8, deep, "<w:ilvl w:val=\"8\"/>") != null);

    // The extension of a picture's name goes into [Content_Types].xml.
    var media = [_]docx.MediaFile{ .{ .name = "a.PNG", .data = "x" }, .{ .name = "b.\"/>", .data = "x" } };
    const doc: docx.Document = .{ .elements = &.{}, .media = &media, .allocator = a };
    var archive = try docx.zip.ZipArchive.openFromMemory(a, try docx.docx_writer.generateDocx(a, &doc, .{}));
    const types = try archive.extract(archive.findEntry("[Content_Types].xml").?);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, types, "<Default Extension=\"png\" ContentType=\"image/png\"/>"));
    try t.expectEqual(@as(usize, 3), std.mem.count(u8, types, "<Default "));
}

test "a picture whose name has an endless extension is an error" {
    var media = [_]docx.MediaFile{.{ .name = "a.xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx", .data = "x" }};
    const doc: docx.Document = .{ .elements = &.{}, .media = &media, .allocator = t.allocator };
    try t.expectError(error.ExtensionTooLong, docx.docx_writer.generateDocx(t.allocator, &doc, .{}));
}

test "comparing documents with nothing in common ends" {
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes: [2][]const u8 = undefined;
    for (&bytes, "ab") |*b, letter| {
        const body = try repeated(a, try paragraph(a, try repeated(a, &.{ letter, ' ' }, 2000)), 300);
        var zw = docx.zip_writer.ZipWriter.init(a);
        try zw.addFile("word/document.xml", try std.fmt.allocPrint(a, "<w:document " ++ ns ++ "><w:body>{s}</w:body></w:document>", .{body}));
        b.* = try zw.finish();
    }
    const got = try docx.redline.compareDocx(a, bytes[0], bytes[1], .{});
    var items: usize = 0;
    for (got.groups) |g| items += g.items.len;
    try t.expectEqual(@as(usize, 600), items);
}
