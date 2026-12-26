// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! Parser for xl/workbook.xml and xl/_rels/workbook.xml.rels
//!
//! Extracts sheet names and maps them to worksheet file paths.
//! workbook.xml has: <sheet name="Sheet1" sheetId="1" r:id="rId1"/>
//! .rels has: <Relationship Id="rId1" Target="worksheets/sheet1.xml"/>

const std = @import("std");
const xml = @import("xml.zig");

pub const SheetInfo = struct {
    name: []const u8,
    path: []const u8, // e.g., "xl/worksheets/sheet1.xml"
};

pub const WorkbookInfo = struct {
    sheets: []const SheetInfo,
    /// `<workbookPr date1904="1"/>`: date serials count days from 1904-01-01
    /// instead of 1900-01-01.
    date1904: bool = false,
    /// Where the relationships say these parts are.
    shared_strings_path: ?[]const u8 = null,
    styles_path: ?[]const u8 = null,
    arena: std.heap.ArenaAllocator,

    pub fn parse(allocator: std.mem.Allocator, workbook_xml: []const u8, rels_xml: []const u8) error{ OutOfMemory, Malformed }!WorkbookInfo {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        var self: WorkbookInfo = .{ .sheets = &.{}, .arena = undefined };

        const Rel = struct { target: []const u8, is_worksheet: bool };
        var rels: std.StringHashMapUnmanaged(Rel) = .empty;
        defer rels.deinit(allocator);

        var parser = xml.XmlParser.init(rels_xml);
        while (parser.next()) |event| switch (event) {
            .element_start => |e| if (std.mem.eql(u8, e.name, "Relationship")) {
                const id = xml.getAttr(e.attrs, "Id") orelse continue;
                const target = xml.getAttr(e.attrs, "Target") orelse continue;
                const rel_type = xml.getAttr(e.attrs, "Type") orelse "";
                try rels.put(allocator, id, .{
                    .target = target,
                    .is_worksheet = std.mem.indexOf(u8, rel_type, "worksheet") != null or
                        std.mem.indexOf(u8, target, "worksheets/") != null,
                });
                if (std.mem.endsWith(u8, rel_type, "/sharedStrings")) self.shared_strings_path = try partName(a, target);
                if (std.mem.endsWith(u8, rel_type, "/styles")) self.styles_path = try partName(a, target);
            },
            else => {},
        };
        try parser.finish();

        var sheets: std.ArrayListUnmanaged(SheetInfo) = .empty;
        parser = xml.XmlParser.init(workbook_xml);
        while (parser.next()) |event| switch (event) {
            .element_start => |e| if (std.mem.eql(u8, e.name, "workbookPr")) {
                if (xml.getAttr(e.attrs, "date1904")) |v| {
                    self.date1904 = std.mem.eql(u8, v, "1") or std.mem.eql(u8, v, "true");
                }
            } else if (std.mem.eql(u8, e.name, "sheet")) {
                const name = xml.getAttr(e.attrs, "name") orelse return error.Malformed;
                const id = xml.getPrefixedAttr(e.attrs, "id") orelse return error.Malformed;
                const rel = rels.get(id) orelse return error.Malformed;
                // Chart sheets and dialogs have no cells.
                if (!rel.is_worksheet) continue;
                try sheets.append(a, .{ .name = try xml.decodeAlloc(a, name), .path = try partName(a, rel.target) });
            },
            else => {},
        };
        try parser.finish();

        self.sheets = sheets.items;
        self.arena = arena;
        return self;
    }

    pub fn deinit(self: *WorkbookInfo) void {
        self.arena.deinit();
    }
};

/// The name in the archive of a relationship's target, which is relative to
/// `xl/` unless it starts with a slash.
fn partName(a: std.mem.Allocator, raw_target: []const u8) ![]const u8 {
    const target = try xml.decodeAlloc(a, raw_target);
    var parts: std.ArrayListUnmanaged([]const u8) = .empty;
    if (!std.mem.startsWith(u8, target, "/")) try parts.append(a, "xl");
    var it = std.mem.splitScalar(u8, target, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) _ = parts.pop() else try parts.append(a, part);
    }
    return std.mem.join(a, "/", parts.items);
}

test "parse workbook" {
    const workbook_xml =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"
        \\          xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
        \\  <sheets>
        \\    <sheet name="Data" sheetId="1" r:id="rId1"/>
        \\    <sheet name="Summary" sheetId="2" r:id="rId2"/>
        \\  </sheets>
        \\</workbook>
    ;

    const rels_xml =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
        \\  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>
        \\  <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet2.xml"/>
        \\  <Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings" Target="sharedStrings.xml"/>
        \\</Relationships>
    ;

    var wb = try WorkbookInfo.parse(std.testing.allocator, workbook_xml, rels_xml);
    defer wb.deinit();

    try std.testing.expectEqual(@as(usize, 2), wb.sheets.len);
    try std.testing.expectEqualStrings("Data", wb.sheets[0].name);
    try std.testing.expectEqualStrings("xl/worksheets/sheet1.xml", wb.sheets[0].path);
    try std.testing.expectEqualStrings("Summary", wb.sheets[1].name);
    try std.testing.expectEqualStrings("xl/worksheets/sheet2.xml", wb.sheets[1].path);
}

test "workbook multi-sheet structure" {
    const workbook_xml =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"
        \\          xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
        \\  <sheets>
        \\    <sheet name="Q1" sheetId="1" r:id="rId1"/>
        \\    <sheet name="Q2" sheetId="2" r:id="rId2"/>
        \\    <sheet name="Q3" sheetId="3" r:id="rId3"/>
        \\    <sheet name="Q4" sheetId="4" r:id="rId4"/>
        \\  </sheets>
        \\</workbook>
    ;

    const rels_xml =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
        \\  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>
        \\  <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet2.xml"/>
        \\  <Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet3.xml"/>
        \\  <Relationship Id="rId4" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet4.xml"/>
        \\</Relationships>
    ;

    var wb = try WorkbookInfo.parse(std.testing.allocator, workbook_xml, rels_xml);
    defer wb.deinit();

    try std.testing.expectEqual(@as(usize, 4), wb.sheets.len);
    try std.testing.expectEqualStrings("Q1", wb.sheets[0].name);
    try std.testing.expectEqualStrings("Q4", wb.sheets[3].name);
}

test "workbook empty sheets" {
    const workbook_xml =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
        \\  <sheets>
        \\  </sheets>
        \\</workbook>
    ;

    const rels_xml =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
        \\</Relationships>
    ;

    var wb = try WorkbookInfo.parse(std.testing.allocator, workbook_xml, rels_xml);
    defer wb.deinit();

    try std.testing.expectEqual(@as(usize, 0), wb.sheets.len);
}

test "workbook: 1904 date system and entity-decoded sheet names" {
    const workbook_xml =
        \\<workbook xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
        \\<workbookPr date1904="1"/>
        \\<sheets><sheet name="R&amp;D &quot;Q1&quot;" sheetId="1" r:id="rId1"/></sheets>
        \\</workbook>
    ;
    const rels_xml =
        \\<Relationships><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/></Relationships>
    ;
    var wb = try WorkbookInfo.parse(std.testing.allocator, workbook_xml, rels_xml);
    defer wb.deinit();
    try std.testing.expect(wb.date1904);
    try std.testing.expectEqualStrings("R&D \"Q1\"", wb.sheets[0].name);

    var wb1900 = try WorkbookInfo.parse(std.testing.allocator, "<workbook><workbookPr date1904=\"0\"/></workbook>", rels_xml);
    defer wb1900.deinit();
    try std.testing.expect(!wb1900.date1904);
}
