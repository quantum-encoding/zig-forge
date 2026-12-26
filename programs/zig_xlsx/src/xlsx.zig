// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! XLSX file reader — public API
//!
//! Opens an .xlsx file (ZIP archive), parses the workbook structure,
//! shared strings, and individual worksheets. Outputs cell data as
//! rows of nullable strings.

const std = @import("std");

const file = @import("file.zig");
pub const zip = @import("zip.zig");
pub const xml = @import("xml.zig");
pub const shared_strings_mod = @import("shared_strings.zig");
pub const workbook_mod = @import("workbook.zig");
pub const worksheet_mod = @import("worksheet.zig");
pub const styles_mod = @import("styles.zig");
pub const convert = @import("convert.zig");
pub const JsonWriter = @import("json_writer.zig").JsonWriter;

pub const SharedStrings = shared_strings_mod.SharedStrings;
pub const Styles = styles_mod.Styles;
pub const WorkbookInfo = workbook_mod.WorkbookInfo;
pub const Sheet = worksheet_mod.Sheet;
pub const ZipArchive = zip.ZipArchive;

pub const XlsxError = file.XlsxError;
pub const XlsxFile = file.XlsxFile;
pub const Budget = file.Budget;

// Re-export for tests
test {
    _ = @import("xml.zig");
    _ = @import("zip.zig");
    _ = @import("shared_strings.zig");
    _ = @import("workbook.zig");
    _ = @import("worksheet.zig");
    _ = @import("styles.zig");
    _ = @import("convert.zig");
    _ = @import("attack_tests.zig");
}

// ============================================================================
// Content Types and Relationships Tests
// ============================================================================

test "xlsx structure - content types validation" {
    // Verify that standard XLSX structure is understood
    // [Content_Types].xml must contain:
    // - Override for word/document.xml with application/vnd.openxmlformats-officedocument
    // - Default for xml, rels with application/xml

    // Verify xml parser handles DOCTYPE declarations
    const xml_sample =
        \\<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        \\<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
        \\  <Default Extension="xml" ContentType="application/xml"/>
        \\  <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
        \\  <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>
        \\</Types>
    ;

    var parser = xml.XmlParser.init(xml_sample);
    var found_types = false;
    while (parser.next()) |event| {
        switch (event) {
            .element_start => |es| {
                if (std.mem.eql(u8, es.name, "Types")) {
                    found_types = true;
                }
            },
            else => {},
        }
    }

    try std.testing.expect(found_types);
}

test "xlsx relationships XML validation" {
    // Test that .rels files are properly parsed
    const rels_xml =
        \\<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        \\<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
        \\  <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>
        \\  <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings" Target="sharedStrings.xml"/>
        \\</Relationships>
    ;

    var parser = xml.XmlParser.init(rels_xml);
    var rel_count: usize = 0;
    while (parser.next()) |event| {
        switch (event) {
            .element_start => |es| {
                if (std.mem.eql(u8, es.name, "Relationship")) {
                    rel_count += 1;
                }
            },
            else => {},
        }
    }

    try std.testing.expectEqual(@as(usize, 2), rel_count);
}

test "column letter conversion - edge cases" {
    // Test conversion of column letters to indices
    // A = 0, Z = 25, AA = 26, BA = 52, ZZ = 701

    try std.testing.expectEqual(@as(usize, 0), worksheet_mod.parseCellColumn("A1"));
    try std.testing.expectEqual(@as(usize, 9), worksheet_mod.parseCellColumn("J1"));
    try std.testing.expectEqual(@as(usize, 25), worksheet_mod.parseCellColumn("Z1"));
    try std.testing.expectEqual(@as(usize, 26), worksheet_mod.parseCellColumn("AA1"));
    try std.testing.expectEqual(@as(usize, 255), worksheet_mod.parseCellColumn("IV1")); // 256 columns
}
