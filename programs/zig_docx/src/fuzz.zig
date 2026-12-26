//! Damages documents, workbooks and Markdown, and reads them.
//!
//!     zig build fuzz -- SEED SECONDS
//!
//! What must hold: no crash and no leak, also when memory runs out; the
//! Markdown is UTF-8 with no tag or expression of the document's own; a .docx
//! that is written is well-formed and can be read again; no file takes long.

const std = @import("std");
const docx = @import("docx.zig");
const Allocator = std.mem.Allocator;

const Part = struct { name: []const u8, data: []const u8 };

const document = [_]Part{
    .{ .name = "word/_rels/document.xml.rels", .data = "<Relationships><Relationship Id=\"r1\" Target=\"http://e.x/?a=1&amp;b\" TargetMode=\"External\"/><Relationship Id=\"r2\" Target=\"media/a.png\"/></Relationships>" },
    .{ .name = "word/styles.xml", .data = "<w:styles><w:style w:type=\"paragraph\" w:styleId=\"H\"><w:name w:val=\"heading 1\"/><w:rPr><w:b/><w:i w:val=\"0\"/></w:rPr></w:style><w:style w:type=\"paragraph\" w:styleId=\"L\"><w:name w:val=\"x\"/><w:basedOn w:val=\"H\"/><w:pPr><w:numPr><w:ilvl w:val=\"1\"/><w:numId w:val=\"1\"/></w:numPr></w:pPr></w:style></w:styles>" },
    .{ .name = "word/numbering.xml", .data = "<w:numbering><w:abstractNum w:abstractNumId=\"0\"><w:lvl w:ilvl=\"0\"><w:start w:val=\"3\"/><w:numFmt w:val=\"upperRoman\"/><w:lvlText w:val=\"%1.\"/></w:lvl><w:lvl w:ilvl=\"1\"><w:numFmt w:val=\"lowerLetter\"/><w:lvlText w:val=\"&lt;%1.%2&gt;\"/></w:lvl></w:abstractNum><w:num w:numId=\"1\"><w:abstractNumId w:val=\"0\"/><w:lvlOverride w:ilvl=\"0\"><w:startOverride w:val=\"9\"/><w:lvl w:ilvl=\"0\"><w:lvlText w:val=\"(%1)\"/></w:lvl></w:lvlOverride></w:num></w:numbering>" },
    .{ .name = "word/document.xml", .data = "<?xml version=\"1.0\"?><!DOCTYPE w [<!ENTITY a \"b\">]><w:document><w:body><w:p><w:pPr><w:pStyle w:val=\"H\"/></w:pPr><w:r><w:t>Head &lt;b&gt;</w:t></w:r></w:p><w:p><w:pPr><w:pStyle w:val=\"L\"/></w:pPr><w:hyperlink r:id=\"r1\"><w:r><w:rPr><w:b/><w:strike/></w:rPr><w:t xml:space=\"preserve\"> link {a} </w:t></w:r></w:hyperlink><w:r><w:t>]</w:t><w:drawing><a:blip r:embed=\"r2\"/></w:drawing><w:br/><w:t>import x</w:t><w:footnoteReference w:id=\"2\"/></w:r></w:p><w:tbl><w:tr><w:trPr><w:gridBefore w:val=\"1\"/></w:trPr><w:tc><w:tcPr><w:gridSpan w:val=\"2\"/></w:tcPr><w:p><w:r><w:t>c|d</w:t><w:pict><w:txbxContent><w:p><w:r><w:t>box</w:t></w:r></w:p></w:txbxContent></w:pict></w:r></w:p><w:tbl><w:tr><w:tc><w:p/></w:tc></w:tr></w:tbl></w:tc></w:tr></w:tbl><w:p><w:del><w:r><w:delText>gone</w:delText></w:r></w:del><mc:AlternateContent><mc:Choice><w:r><w:t>\u{2022} one \u{2022} two</w:t></w:r></mc:Choice><mc:Fallback><w:r><w:t>old</w:t></w:r></mc:Fallback></mc:AlternateContent></w:p></w:body></w:document>" },
    .{ .name = "word/footnotes.xml", .data = "<w:footnotes><w:footnote w:id=\"2\"><w:p><w:r><w:t>note [a](b)</w:t></w:r></w:p></w:footnote></w:footnotes>" },
    .{ .name = "word/media/a.png", .data = "\x89PNG" },
};
const workbook = [_]Part{
    .{ .name = "xl/workbook.xml", .data = "<workbook><workbookPr date1904=\"1\"/><sheets><sheet name=\"S&amp;\" r:id=\"r1\"/><sheet name=\"T\" r:id=\"r1\"/></sheets></workbook>" },
    .{ .name = "xl/_rels/workbook.xml.rels", .data = "<Relationships><Relationship Id=\"r1\" Type=\"/worksheet\" Target=\"worksheets/s.xml\"/><Relationship Id=\"r2\" Type=\"/sharedStrings\" Target=\"/xl/./s/../s.xml\"/><Relationship Id=\"r3\" Type=\"/styles\" Target=\"t.xml\"/></Relationships>" },
    .{ .name = "xl/worksheets/s.xml", .data = "<w><sheetData><row r=\"1\"><c r=\"A1\" s=\"1\"><v>46259.7</v></c><c r=\"D1\" t=\"s\"><v>1</v></c></row><row><c t=\"inlineStr\"><is><r><t>a&#x1F600;\r\n</t></r><rPh><t>b</t></rPh></is></c><c t=\"b\"><v>true</v></c><c t=\"str\"><v><![CDATA[_xD83D__xDE00_]]></v></c><c s=\"3\"><v>-1.5</v></c><c><v>45.000000000000007</v></c></row><row r=\"1\"><c r=\"B1\" t=\"e\"><v>#N/A</v></c></row></sheetData></w>" },
    .{ .name = "xl/s.xml", .data = "<sst><si><t>x</t></si><si><r><t>_x000D_ &lt;b&gt;</t></r></si></sst>" },
    .{ .name = "xl/t.xml", .data = "<s><numFmts><numFmt numFmtId=\"170\" formatCode=\"[$-409]yyyy\\-mm;@\"/></numFmts><cellXfs><xf numFmtId=\"0\"/><xf numFmtId=\"170\"/><xf numFmtId=\"22\"/><xf numFmtId=\"46\"/></cellXfs></s>" },
};
const markdown = "---\ntitle: \"T\"\nmargin: 20mm\nheader: h\n---\n# Head **b**\n\n- a [l](http://e.x/a) `c`\n    1. ***x*** ~~y~~ ==z==\n> q {align=center}\n\n| a | b\\|c |\n|:--|--:|\n| {--d--}{++e++} | [f]{color=red bg=#fee underline} |\n{widths=30,70 borders=none}\n:::card\n![p](a.png)\n{~~u~>v~~}\n:::\n```z\ncode\n```\n<!-- pagebreak -->\n<!-- letterhead: a.png -->\n---\n";

const pieces = [_][]const u8{ "<", ">", "/>", "\"", "'", "=", "&", ";", "&#", "&#x3c;", "]]>", "<![CDATA[", "<!--", "-->", "<?", "\xff\xfe", "\x00", "\r", "\n", "&#10;", "&#13;", " w:val=\"", "65535", "4294967296", "-1", "nan", "<w:p>", "</w:p>", "<w:r>", "</w:r>", "<w:t>", "</w:t>", "<w:tbl>", "</w:tbl>", "<w:tc>", "</w:tc>", "</w:txbxContent>", "<w:txbxContent>", "<si>", "<c>", "</row>", "../", "{", "}", "[", "](", "]", ")", "![", "\\", "`", "*", "**", "~~", "==", "{--", "--}", "~>", "|", "&lt;", "&amp;lt;", "import ", "export ", "javascript:", "%1", "\u{2022}", "    ", "- ", "1. ", "\u{FFFF}", ":::card\n" };

fn damaged(a: Allocator, r: std.Random, whole: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.appendSlice(a, whole);
    for (0..r.uintAtMost(usize, 4)) |_| {
        const at = r.uintAtMost(usize, out.items.len);
        const n = @min(out.items.len - at, r.uintAtMost(usize, if (r.boolean()) 4 else 60));
        switch (r.uintLessThan(u8, 7)) {
            0 => try out.replaceRange(a, at, n, ""),
            1 => try out.replaceRange(a, at, 0, try a.dupe(u8, out.items[at..][0..n])),
            2 => if (n != 0) {
                out.items[at] = r.int(u8);
            },
            3 => {
                const from = r.uintAtMost(usize, out.items.len);
                const piece = try a.dupe(u8, out.items[from..@min(out.items.len, from + n)]);
                try out.replaceRange(a, at, 0, piece);
            },
            // Into the text of the parts, where the structure stays whole.
            4, 5 => {
                const text = std.mem.indexOfPos(u8, out.items, at, "</w:t>") orelse at;
                const piece = pieces[r.uintLessThan(usize, pieces.len)];
                for (0..r.uintAtMost(usize, 3)) |_| try out.insertSlice(a, text, if (piece[0] == '<' and r.boolean()) "&lt;" else piece);
            },
            else => try out.replaceRange(a, at, @min(n, 1), pieces[r.uintLessThan(usize, pieces.len)]),
        }
    }
    return out.items;
}

fn archiveOf(a: Allocator, r: std.Random, parts: []const Part) ![]const u8 {
    var zw = docx.zip_writer.ZipWriter.init(a);
    const one = r.uintLessThan(usize, parts.len);
    for (parts, 0..) |p, i| try zw.addFile(p.name, if (i == one or r.uintLessThan(u8, 8) == 0) try damaged(a, r, p.data) else p.data);
    const whole = try zw.finish();
    return if (r.uintLessThan(u8, 4) == 0) damaged(a, r, whole) else whole;
}

/// Every `{` comes from the document, so each has a backslash that is not
/// itself escaped, and there is no `<`. Not for the frontmatter, which is YAML.
fn checkMarkdown(text: []const u8) !void {
    if (!std.unicode.utf8ValidateSlice(text)) return error.NotUtf8;
    var i: usize = (std.mem.indexOf(u8, text, "---\n\n") orelse return error.NoFrontmatter) + 5;
    while (i < text.len) : (i += 1) switch (text[i]) {
        '\\' => i += 1,
        '<', '{' => return error.Live,
        else => {},
    };
}

fn wellFormed(a: Allocator, bytes: []const u8) !void {
    var archive = try docx.zip.ZipArchive.openFromMemory(a, bytes);
    for (archive.entries) |*entry| {
        if (std.mem.startsWith(u8, entry.filename, "word/media/")) continue;
        var parser = docx.xml.XmlParser.init(try docx.xml.toUtf8(a, try archive.extract(entry)));
        while (parser.next()) |_| {}
        try parser.finish();
    }
    _ = try docx.parseDocument(a, &archive);
}

const Kind = enum { document, workbook, markdown, compare };

/// What `kind` gives for `bytes`, in `gpa`'s memory. Caller frees.
fn convert(gpa: Allocator, kind: Kind, bytes: []const u8, other: []const u8) ![]const u8 {
    switch (kind) {
        .document, .workbook => {
            const copy = try gpa.dupe(u8, bytes);
            var archive = docx.zip.ZipArchive.openFromMemory(gpa, copy) catch |err| {
                gpa.free(copy);
                return err;
            };
            defer archive.close();
            if (kind == .workbook) {
                var book = try docx.xlsx.parseXlsx(gpa, &archive);
                defer book.deinit();
                if (book.sheets.len == 0) return error.Malformed;
                const csv = try docx.xlsx.sheetToCsv(gpa, &book.sheets[0]);
                gpa.free(csv);
                return docx.xlsx.sheetToMarkdown(gpa, &book.sheets[0]);
            }
            var doc = try docx.parseDocument(gpa, &archive);
            defer doc.deinit();
            const info = try docx.printDocumentInfo(gpa, &doc);
            gpa.free(info);
            var result = try docx.mdx.generateMdx(gpa, &doc, .{});
            defer result.deinit();
            return gpa.dupe(u8, result.mdx);
        },
        .markdown => {
            var parsed = try docx.md_parser.parseMarkdownWith(gpa, bytes, .{ .layout = other.len % 2 == 0 });
            defer parsed.deinit();
            var options: docx.docx_writer.DocxWriterOptions = .{ .title = parsed.frontmatter.title orelse "" };
            _ = parsed.frontmatter.layout.applyTo(&options);
            return docx.docx_writer.generateDocx(gpa, &parsed.document, options);
        },
        .compare => {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const sheet = try docx.redline.compareDocx(arena.allocator(), bytes, other, .{});
            return docx.redline.generate(gpa, &sheet);
        },
    }
}

fn seconds() f64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(f64, @floatFromInt(ts.sec)) + @as(f64, @floatFromInt(ts.nsec)) / 1e9;
}

fn round(r: std.Random, read: *[4]usize) !void {
    var arena: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const kind: Kind = switch (r.uintLessThan(u8, 8)) {
        0...3 => .document,
        4 => .workbook,
        5, 6 => .markdown,
        else => .compare,
    };
    const bytes = switch (kind) {
        .document, .compare => try archiveOf(a, r, &document),
        .workbook => try archiveOf(a, r, &workbook),
        .markdown => try damaged(a, r, try damaged(a, r, markdown)),
    };
    const other = if (kind == .compare) try archiveOf(a, r, &document) else bytes;

    var checked: std.heap.DebugAllocator(.{}) = .init;
    const fail = r.uintLessThan(u8, 4) == 0;
    var failing: std.testing.FailingAllocator = .init(checked.allocator(), .{ .fail_index = if (fail) r.uintLessThan(usize, 200) else std.math.maxInt(usize) });
    const start = seconds();
    if (convert(failing.allocator(), kind, bytes, other)) |out| {
        defer failing.allocator().free(out);
        read[@backingInt(kind)] += 1;
        switch (kind) {
            .document => try checkMarkdown(out),
            .workbook => try checkMarkdown(try std.mem.concat(a, u8, &.{ "---\n\n", out })),
            .markdown, .compare => try wellFormed(a, out),
        }
    } else |err| if (err == error.OutOfMemory and !failing.has_induced_failure) return err;
    if (seconds() - start > 10) return error.Slow;
    if (checked.deinit() != .ok) return error.Leak;
}

pub fn main(init: std.process.Init) !void {
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    const first = try std.fmt.parseInt(u64, args.next() orelse "1", 10);
    const limit = try std.fmt.parseFloat(f64, args.next() orelse "10");
    const start = seconds();
    var read: [4]usize = @splat(0);
    var seed = first;
    while (seconds() - start < limit) : (seed += 1) {
        var prng: std.Random.DefaultPrng = .init(seed);
        round(prng.random(), &read) catch |err| {
            std.debug.print("seed {d}: {}\n", .{ seed, err });
            return err;
        };
    }
    std.debug.print("{d} files from seed {d}, no failure; converted: {d} documents, {d} workbooks, {d} of Markdown, {d} pairs\n", .{ seed - first, first, read[0], read[1], read[2], read[3] });
}
