// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! Workbooks that are hostile, damaged or only unusual. What the unusual ones
//! hold is what openpyxl reads in them.

const std = @import("std");
const t = std.testing;
const a = t.allocator;
const convert = @import("convert.zig");
const file = @import("file.zig");
const test_zip = @import("test_zip.zig");

const type_base = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/";
const sheet_rel = "<Relationship Id=\"r1\" Type=\"" ++ type_base ++ "worksheet\" Target=\"worksheets/sheet1.xml\"/>";
const one_sheet = "<workbook><sheets><sheet name=\"S\" sheetId=\"1\" r:id=\"r1\"/></sheets></workbook>";

const Book = struct {
    workbook: []const u8 = one_sheet,
    rels: []const u8 = sheet_rel,
    /// What is in <sheetData>, or with `whole` the whole part.
    rows: []const u8 = "",
    whole: bool = false,
    strings: ?[]const u8 = null,
    styles: ?[]const u8 = null,
    extra: ?test_zip.File = null,

    fn bytes(b: Book) ![]u8 {
        var arena: std.heap.ArenaAllocator = .init(a);
        defer arena.deinit();
        const x = arena.allocator();
        var files: std.ArrayListUnmanaged(test_zip.File) = .empty;
        try files.append(x, .{ .name = "xl/workbook.xml", .data = b.workbook });
        try files.append(x, .{ .name = "xl/_rels/workbook.xml.rels", .data = try std.mem.concat(x, u8, &.{ "<Relationships>", b.rels, "</Relationships>" }) });
        const sheet = if (b.whole) b.rows else try std.mem.concat(x, u8, &.{ "<worksheet><sheetData>", b.rows, "</sheetData></worksheet>" });
        try files.append(x, .{ .name = "xl/worksheets/sheet1.xml", .data = sheet });
        if (b.strings) |s| try files.append(x, .{ .name = "xl/sharedStrings.xml", .data = s });
        if (b.styles) |s| try files.append(x, .{ .name = "xl/styles.xml", .data = s });
        if (b.extra) |f| try files.append(x, f);
        return test_zip.build(a, files.items);
    }

    fn expect(b: Book, rows: []const u8) !void {
        const data = try b.bytes();
        defer a.free(data);
        const got = try convert.xlsxToJson(a, data);
        defer a.free(got);
        const want = try std.mem.concat(a, u8, &.{ "{\"sheets\":[{\"name\":\"S\",\"rows\":", rows, "}]}" });
        defer a.free(want);
        try t.expectEqualStrings(want, got);
    }

    fn refused(b: Book, err: anyerror) !void {
        const data = try b.bytes();
        defer a.free(data);
        if (convert.xlsxToJson(a, data)) |got| {
            defer a.free(got);
            std.debug.print("read as {s}\n", .{got[0..@min(got.len, 200)]});
            return error.NotRefused;
        } else |e| try t.expectEqual(err, @as(anyerror, e));
    }
};

fn repeated(piece: []const u8, n: usize) ![]u8 {
    const out = try a.alloc(u8, piece.len * n);
    for (0..n) |i| @memcpy(out[i * piece.len ..][0..piece.len], piece);
    return out;
}

test "attack: rows that are nearly all gap do not take memory without end" {
    const rows = try repeated("<row><c r=\"XFD\"><v>1</v></c></row>", 2100);
    defer a.free(rows);
    try (Book{ .rows = rows }).refused(error.TooLarge);
    // The last cell of the largest sheet is no attack.
    const data = try (Book{ .rows = "<row r=\"1048576\"><c r=\"XFD1048576\"><v>1</v></c></row>" }).bytes();
    defer a.free(data);
    a.free(try convert.xlsxToJson(a, data));
}

test "attack: one row in many parts is not copied without end" {
    const rows = try repeated("<row r=\"1\"><c r=\"XFD1\"><v>1</v></c></row>", 2100);
    defer a.free(rows);
    try (Book{ .rows = rows }).refused(error.TooLarge);
}

test "attack: a long string is not written out for every cell that names it" {
    const long = try repeated("a", 1 << 20);
    defer a.free(long);
    const strings = try std.mem.concat(a, u8, &.{ "<sst><si><t>", long, "</t></si></sst>" });
    defer a.free(strings);
    const rows = try repeated("<row><c t=\"s\"><v>0</v></c></row>", 1025);
    defer a.free(rows);
    try (Book{ .rows = rows, .strings = strings }).refused(error.TooLarge);
}

test "attack: a part that many sheets name is not unpacked without end" {
    const data = try (Book{ .rows = &@as([4096]u8, @splat(' ')) }).bytes();
    defer a.free(data);
    var budget: file.Budget = .{ .unpacked = 5 * 4096 };
    var book = try file.XlsxFile.openFromMemory(a, data, &budget);
    defer book.close();
    for (0..4) |_| {
        var sheet = try book.readSheetAt(a, 0, &budget);
        sheet.deinit(a);
    }
    try t.expectError(error.TooLarge, book.readSheetAt(a, 0, &budget));
    // By its name it starts anew.
    for (0..4) |_| {
        var sheet = try book.readSheet(a, "S");
        sheet.deinit(a);
    }
    try t.expectError(error.SheetNotFound, book.readSheet(a, "T"));
}

fn seconds() f64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(f64, @floatFromInt(ts.sec)) + @as(f64, @floatFromInt(ts.nsec)) / 1e9;
}

test "attack: long texts and many formats take time in proportion" {
    const text = try repeated("a&amp;\r\n", 2 << 20);
    defer a.free(text);
    for ([_][2][]const u8{ .{ "", "" }, .{ "<![CDATA[", "]]>" } }) |wrap| {
        const rows = try std.mem.concat(a, u8, &.{ "<row><c t=\"str\"><v>", wrap[0], text, wrap[1], "</v></c></row>" });
        defer a.free(rows);
        const data = try (Book{ .rows = rows }).bytes();
        defer a.free(data);
        const start = seconds();
        a.free(try convert.xlsxToJson(a, data));
        try t.expect(seconds() - start < 20);
    }

    var styles: std.ArrayListUnmanaged(u8) = .empty;
    defer styles.deinit(a);
    try styles.appendSlice(a, "<styleSheet><numFmts>");
    for (0..200_000) |i| try styles.print(a, "<numFmt numFmtId=\"{d}\" formatCode=\"0\"/>", .{i + 1000});
    try styles.appendSlice(a, "</numFmts><cellXfs>");
    for (0..200_000) |_| try styles.appendSlice(a, "<xf numFmtId=\"9\"/>");
    try styles.appendSlice(a, "</cellXfs></styleSheet>");
    const data = try (Book{ .styles = styles.items }).bytes();
    defer a.free(data);
    const start = seconds();
    a.free(try convert.xlsxToJson(a, data));
    try t.expect(seconds() - start < 20);
}

test "attack: a string or cell that opens inside a text" {
    try (Book{
        .rows = "<row><c t=\"s\"><v>1</v></c><c t=\"inlineStr\"><is><t>ab</t><t><c t=\"inlineStr\"></t></c></is></c></row>",
        .strings = "<sst><si><t>ab</t><t><si></t></si></si></sst>",
    }).expect("[[\"\"]]");
}

test "CDATA is text, and its & is only itself" {
    try (Book{ .rows = "<row r=\"1\"><c r=\"A1\" t=\"inlineStr\"><is><t>1 <![CDATA[a<b> x > y &amp;\r\n]] ]]]>&lt;<![CDATA[]]></t></is></c><c r=\"B1\"><v><![CDATA[5]]></v></c></row>" })
        .expect("[[\"1 a<b> x > y &amp;\\n]] ]<\",\"5\"]]");
}

test "comments, instructions and a document type are passed over whole" {
    try (Book{ .whole = true, .rows = "<?xml version=\"1.0\"?><?x > <row> ?><!DOCTYPE w [<!ENTITY e \"]><row>\"><!-- ' ]> -->]><w><!-- > <c> --><sheetData><row r=\"1\"><c r=\"A1\"><v>1<!-- > <v>8</v> -->2</v></c></row></sheetData></w>" })
        .expect("[[\"12\"]]");
}

test "rows and cells land where their reference says, in any order" {
    try (Book{ .rows = "<row r=\"5\"><c r=\"A5\"><v>5</v></c></row><row r=\"2\"><c r=\"B2\"><v>2</v></c><c r=\"A2\"><v>1</v></c></row><row><c><v>3</v></c></row>" })
        .expect("[[],[\"1\",\"2\"],[\"3\"],[],[\"5\"]]");
    // One row in two parts.
    try (Book{ .rows = "<row r=\"1\"><c r=\"A1\"><v>3</v></c><c r=\"C1\"><v>4</v></c></row><row r=\"1\"><c r=\"B1\"><v>7</v></c><c r=\"C1\"><v>5</v></c></row>" })
        .expect("[[\"3\",\"7\",\"5\"]]");
    // A row without a number.
    try (Book{ .rows = "<row><c r=\"A3\"><v>3</v></c></row><row><c><v>4</v></c></row><row><c r=\"B6\"><v>6</v></c></row>" })
        .expect("[[],[],[\"3\"],[\"4\"],[],[null,\"6\"]]");
}

test "an attribute is found among many, over line ends, and not under a prefix" {
    var rows: std.ArrayListUnmanaged(u8) = .empty;
    defer rows.deinit(a);
    try rows.appendSlice(a, "<row r=\"1\"><c");
    for (0..40) |i| try rows.print(a, " x{d}=\"/>\"", .{i});
    try rows.appendSlice(a, " r=\"B1\"><v>9</v></c><c q:r=\"F1\" r\n = 'C1'><v>8</v></c></row>");
    try (Book{ .rows = rows.items }).expect("[[null,\"9\",\"8\"]]");
}

test "booleans, and values with spaces round them" {
    try (Book{
        .rows = "<row><c t=\"b\"><v>true</v></c><c t=\"b\"><v>0</v></c><c t=\"b\"><v> 1 </v></c><c t=\"s\"><v> 0\n</v></c><c><v> 7 </v></c><c t=\"str\"><v> x </v></c></row>",
        .strings = "<sst><si><t>zero</t></si></sst>",
    }).expect("[[\"true\",\"false\",\"true\",\"zero\",\"7\",\" x \"]]");
    try (Book{ .rows = "<row><c t=\"b\"><v>maybe</v></c></row>" }).refused(error.BadSheet);
}

test "a cell whose shared string is not there is an error, not an empty cell" {
    try (Book{ .rows = "<row><c t=\"s\"><v>0</v></c></row>" }).refused(error.BadSheet);
    try (Book{ .rows = "<row><c t=\"s\"><v>x</v></c></row>", .strings = "<sst><si><t>zero</t></si></sst>" }).refused(error.BadSheet);
}

test "UTF-16 is read, and what is neither that nor UTF-8 is refused" {
    const text = "<w><sheetData><row><c t=\"str\"><v>\u{e9}\u{1f600}</v></c></row></sheetData></w>";
    for ([_]std.builtin.Endian{ .little, .big }) |endian| {
        const units = try std.unicode.utf8ToUtf16LeAlloc(a, "\u{feff}" ++ text);
        defer a.free(units);
        for (units) |*u| u.* = std.mem.nativeTo(u16, std.mem.littleToNative(u16, u.*), endian);
        const bytes = std.mem.sliceAsBytes(units);
        try (Book{ .whole = true, .rows = bytes }).expect("[[\"\u{e9}\u{1f600}\"]]");
        const odd = try std.mem.concat(a, u8, &.{ bytes, " " });
        defer a.free(odd);
        try (Book{ .whole = true, .rows = odd }).refused(error.BadSheet);
    }
    try (Book{ .whole = true, .rows = "\u{feff}" ++ text }).expect("[[\"\u{e9}\u{1f600}\"]]");
    try (Book{ .rows = "<row><c t=\"str\"><v>\xff\xfe</v></c></row>" }).refused(error.BadSheet);
}

test "parts are found where the relationships say" {
    try (Book{
        .rels = "<Relationship Id=\"r1\" Type=\"" ++ type_base ++ "worksheet\" Target=\"../xl/./worksheets//Sheet1.xml\"/>" ++
            "<Relationship Id=\"r2\" Type=\"" ++ type_base ++ "sharedStrings\" Target=\"/other/a&amp;b.xml\"/>",
        .rows = "<row><c t=\"s\"><v>0</v></c></row>",
        .extra = .{ .name = "other/a&b.xml", .data = "<sst><si><t>here</t></si></sst>" },
    }).expect("[[\"here\"]]");
    try (Book{ .rels = sheet_rel ++ "<Relationship Id=\"r2\" Type=\"" ++ type_base ++ "sharedStrings\" Target=\"none.xml\"/>" }).refused(error.BadSharedStrings);
    try (Book{ .rels = sheet_rel ++ "<Relationship Id=\"r2\" Type=\"" ++ type_base ++ "styles\" Target=\"none.xml\"/>" }).refused(error.BadStyles);
    try (Book{ .rels = "" }).refused(error.BadWorkbook);
    try (Book{ .rels = "<Relationship Id=\"r1\" Type=\"" ++ type_base ++ "worksheet\" Target=\"worksheets/none.xml\"/>" }).refused(error.BadSheet);
}

test "a part that breaks off is an error, not less data" {
    const whole = "<w><sheetData><row><c><v>1</v></c></row><row><c a='>'><v>2</v></c></row></sheetData></w>";
    try (Book{ .whole = true, .rows = whole }).expect("[[\"1\"],[\"2\"]]");
    for (0..whole.len) |n| try (Book{ .whole = true, .rows = whole[0..n] }).refused(error.BadSheet);
    for ([_][]const u8{ "<!--", "<?x", "<![CDATA[", "<!DOCTYPE", "<", "</w", "</w>" }) |tail| {
        const rows = try std.mem.concat(a, u8, &.{ whole, tail });
        defer a.free(rows);
        try (Book{ .whole = true, .rows = rows }).refused(error.BadSheet);
    }
    try (Book{ .strings = "<sst><si><t>x</t></si>" }).refused(error.BadSharedStrings);
    try (Book{ .styles = "<s><cellXfs>" }).refused(error.BadStyles);
    try (Book{ .workbook = one_sheet[0 .. one_sheet.len - 1] }).refused(error.BadWorkbook);
    try (Book{ .rels = sheet_rel ++ "<x>" }).refused(error.BadWorkbook);
}

test "a damaged sheet is an error, not an empty sheet" {
    const data = try (Book{ .rows = "<row><c><v>731</v></c></row>" }).bytes();
    defer a.free(data);
    data[std.mem.indexOf(u8, data, "731").?] ^= 1;
    try t.expectError(error.BadSheet, convert.xlsxToJson(a, data));
}

test "a date past the year 9999 stays a number" {
    const styles = "<s><cellXfs><xf numFmtId=\"14\"/></cellXfs></s>";
    const wb = "<workbook><workbookPr date1904=\"1\"/><sheets><sheet name=\"S\" r:id=\"r1\"/></sheets></workbook>";
    const rows = "<row><c><v>2957003</v></c><c><v>2957004</v></c><c><v>2957003.9999999999</v></c></row>";
    try (Book{ .workbook = wb, .styles = styles, .rows = rows }).expect("[[\"9999-12-31\",\"2957004\",\"2957003.9999999999\"]]");
}

test "an archive that two readers can read in two ways is refused" {
    // Two entries of one name.
    try (Book{ .extra = .{ .name = "xl/Worksheets/sheet1.xml", .data = "<w/>" } }).refused(error.NotZip);

    const data = try (Book{ .rows = "<row><c><v>1</v></c></row>" }).bytes();
    defer a.free(data);
    // An entry that has another name in front of its data.
    const at = std.mem.indexOf(u8, data, "sheet1.xml").?;
    data[std.mem.indexOfPos(u8, data, at + 1, "sheet1.xml").?] = 't';
    try t.expectError(error.BadSheet, convert.xlsxToJson(a, data));
    data[std.mem.indexOfPos(u8, data, at + 1, "theet1.xml").?] = 's';
    a.free(try convert.xlsxToJson(a, data));

    // An end record of no entries in the comment of the real one.
    const end = data.len - 22;
    const fake = "PK\x05\x06" ++ @as([18]u8, @splat(0));
    for ([_]usize{ 0, 1 }) |after| {
        const both = try std.mem.concat(a, u8, &.{ data, fake, "\x00\x00"[0..after] });
        defer a.free(both);
        std.mem.writeInt(u16, both[end + 20 ..][0..2], @intCast(both.len - data.len), .little);
        // With `after`, only the real record ends with the file.
        if (after == 0) try t.expectError(error.NotZip, convert.xlsxToJson(a, both)) else a.free(try convert.xlsxToJson(a, both));
    }
}

test "attack: a directory entry whose lengths add up to more than 65,535" {
    const data = try (Book{}).bytes();
    defer a.free(data);
    const directory = std.mem.readInt(u32, data[data.len - 22 + 16 ..][0..4], .little);
    @memset(data[directory + 30 ..][0..4], 0xff); // extra field and comment
    try t.expectError(error.NotZip, convert.xlsxToJson(a, data));
}

test "attack: every byte of an archive changed, and every length of it" {
    const data = try (Book{ .rows = "<row><c><v>1</v></c></row>" }).bytes();
    defer a.free(data);
    const want = try convert.xlsxToJson(a, data);
    defer a.free(want);
    for (0..data.len) |i| {
        for ([_]u8{ 0x01, 0x80, 0xff }) |bits| {
            data[i] ^= bits;
            defer data[i] ^= bits;
            const got = convert.xlsxToJson(a, data) catch |err| {
                try t.expect(err != error.OutOfMemory);
                continue;
            };
            defer a.free(got);
            // What is not covered by a checksum is not data.
            try t.expectEqualStrings(want, got);
        }
        // A block of its own, so that reading past its end is noticed.
        const cut = try a.dupe(u8, data[0..i]);
        defer a.free(cut);
        try t.expectError(error.NotZip, convert.xlsxToJson(a, cut));
    }
    data[0] ^= 1; // the signature in front of an entry's data
    try t.expectError(error.BadWorkbook, convert.xlsxToJson(a, data));
    data[0] ^= 1;
    // An entry may not claim more than there is, nor more than is allowed.
    const directory = std.mem.readInt(u32, data[data.len - 22 + 16 ..][0..4], .little);
    for ([_]usize{ 20, 24, 42 }) |field| {
        const before = data[directory + field ..][0..4].*;
        defer data[directory + field ..][0..4].* = before;
        @memset(data[directory + field ..][0..4], 0xff);
        data[directory + 10] = 8; // deflate
        defer data[directory + 10] = 0;
        try t.expectError(if (field == 24) error.TooLarge else error.BadWorkbook, convert.xlsxToJson(a, data));
        std.mem.writeInt(u32, data[directory + field ..][0..4], 600 << 20, .little);
        try t.expectError(error.BadWorkbook, convert.xlsxToJson(a, data));
    }
}

test "attack: a wide row that many small parts follow is not copied without end" {
    const parts = try repeated("<row r=\"1\"><c r=\"A1\"><v>1</v></c></row>", 4200);
    defer a.free(parts);
    const rows = try std.mem.concat(a, u8, &.{ "<row r=\"1\"><c r=\"XFD1\"><v>1</v></c></row>", parts });
    defer a.free(rows);
    try (Book{ .rows = rows }).refused(error.TooLarge);
}

test "a row without a number follows the one before it" {
    try (Book{ .rows = "<row r=\"3\"><c><v>1</v></c></row><row><c><v>2</v></c></row>" }).expect("[[],[],[\"1\"],[\"2\"]]");
}

test "an attribute without a value, and names that end alike" {
    try (Book{
        .workbook = "<workbook><sheets><sheet name=\"S\" xid=\"r9\" r:id=\"r1\"/></sheets></workbook>",
        .rows = "<row><c bare r=\"B1\"><v>1</v></c></row>",
    }).expect("[[null,\"1\"]]");
}

test "of two number formats with one id the later counts, and styles may lie elsewhere" {
    try (Book{
        .rels = sheet_rel ++ "<Relationship Id=\"r2\" Type=\"" ++ type_base ++ "styles\" Target=\"other.xml\"/>",
        .extra = .{ .name = "xl/other.xml", .data = "<styleSheet><numFmts><numFmt numFmtId=\"200\" formatCode=\"0\"/><numFmt numFmtId=\"200\" formatCode=\"yyyy\"/></numFmts><cellXfs><xf numFmtId=\"200\"/></cellXfs></styleSheet>" },
        .rows = "<row><c s=\"0\"><v>45000</v></c></row>",
    }).expect("[[\"2023-03-15\"]]");
}

test "two sheets, and a chart sheet, which has no cells" {
    const data = try (Book{
        .workbook = "<workbook><sheets><sheet name=\"C\" r:id=\"r3\"/><sheet name=\"S\" r:id=\"r1\"/><sheet name=\"T\" r:id=\"r2\"/></sheets></workbook>",
        .rels = sheet_rel ++ "<Relationship Id=\"r2\" Type=\"" ++ type_base ++ "worksheet\" Target=\"t.xml\"/>" ++
            "<Relationship Id=\"r3\" Type=\"" ++ type_base ++ "chartsheet\" Target=\"c.xml\"/>",
        .extra = .{ .name = "xl/t.xml", .data = "<worksheet><sheetData><row><c><v>2</v></c></row></sheetData></worksheet>" },
        .rows = "<row><c><v>1</v></c></row>",
    }).bytes();
    defer a.free(data);
    try convertAll(a, data, "{\"sheets\":[{\"name\":\"S\",\"rows\":[[\"1\"]]},{\"name\":\"T\",\"rows\":[[\"2\"]]}]}");
}

test "a sheet number past the last" {
    const data = try (Book{}).bytes();
    defer a.free(data);
    var budget: file.Budget = .{};
    var book = try file.XlsxFile.openFromMemory(a, data, &budget);
    defer book.close();
    try t.expectError(error.SheetNotFound, book.readSheetAt(a, 1, &budget));
}

fn convertAll(allocator: std.mem.Allocator, data: []const u8, want: []const u8) !void {
    const got = try convert.xlsxToJson(allocator, data);
    defer allocator.free(got);
    try t.expectEqualStrings(want, got);
}

test "every allocation may fail: that is said, and nothing is left out or leaked" {
    const data = try (Book{
        .workbook = "<workbook><sheets><sheet name=\"A&amp;\" r:id=\"r1\"/><sheet name=\"B\" r:id=\"r1\"/></sheets></workbook>",
        .rels = sheet_rel ++ "<Relationship Id=\"r2\" Type=\"" ++ type_base ++ "styles\" Target=\"styles.xml\"/>",
        .rows = "<row r=\"2\"><c r=\"C2\" t=\"s\"><v>0</v></c><c r=\"D2\"><v>5</v></c></row><row r=\"2\"><c r=\"A2\" t=\"str\"><v>_x000D_</v></c></row>",
        .strings = "\xff\xfe<\x00s\x00>\x00<\x00s\x00i\x00>\x00<\x00t\x00>\x00&\x00<\x00/\x00t\x00>\x00<\x00/\x00s\x00i\x00>\x00<\x00/\x00s\x00>\x00",
        .styles = "<s><numFmts><numFmt numFmtId=\"170\" formatCode=\"yyyy\"/></numFmts><cellXfs><xf numFmtId=\"170\"/></cellXfs></s>",
    }).bytes();
    defer a.free(data);
    const want = "{\"sheets\":[{\"name\":\"A&\",\"rows\":[[],[\"\\r\",null,\"&\",\"1900-01-05\"]]},{\"name\":\"B\",\"rows\":[[],[\"\\r\",null,\"&\",\"1900-01-05\"]]}]}";
    try t.checkAllAllocationFailures(a, convertAll, .{ data, want });
}
