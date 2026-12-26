// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! An .xlsx file: its archive, workbook, shared strings and cell styles, and
//! its worksheets when asked for. Free of libc unless `open` is used, so the
//! browser module reads files with the same code as the command line.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zip = @import("zip.zig");
const xml = @import("xml.zig");
const SharedStrings = @import("shared_strings.zig").SharedStrings;
const WorkbookInfo = @import("workbook.zig").WorkbookInfo;
const Styles = @import("styles.zig").Styles;
const worksheet = @import("worksheet.zig");

pub const Budget = worksheet.Budget;

pub const XlsxError = error{
    ReadFailed,
    NotAnXlsxFile,
    MissingWorkbook,
    BadWorkbook,
    MissingRels,
    BadRels,
    BadSharedStrings,
    BadStyles,
    BadSheet,
    SheetNotFound,
    /// Its parts, rows or texts expand to more than a `Budget` allows.
    TooLarge,
    OutOfMemory,
};

pub const XlsxFile = struct {
    archive: zip.ZipArchive,
    workbook: WorkbookInfo,
    shared_strings: SharedStrings,
    styles: Styles,
    allocator: Allocator,

    pub fn open(allocator: Allocator, path: []const u8) XlsxError!XlsxFile {
        var archive = zip.ZipArchive.open(allocator, path) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.ReadFailed => error.ReadFailed,
            else => error.NotAnXlsxFile,
        };
        errdefer archive.close();
        var budget: Budget = .{};
        return fromArchive(archive, &budget);
    }

    /// `data` is borrowed until `close`. What is unpacked comes out of `budget`.
    pub fn openFromMemory(allocator: Allocator, data: []const u8, budget: *Budget) XlsxError!XlsxFile {
        var archive = zip.ZipArchive.openFromMemory(allocator, data) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.NotAnXlsxFile,
        };
        errdefer archive.close();
        return fromArchive(archive, budget);
    }

    fn fromArchive(archive: zip.ZipArchive, budget: *Budget) XlsxError!XlsxFile {
        const allocator = archive.allocator;
        const wb_data = try readPart(&archive, "xl/workbook.xml", budget, error.MissingWorkbook, error.BadWorkbook);
        defer allocator.free(wb_data);
        const rels_data = try readPart(&archive, "xl/_rels/workbook.xml.rels", budget, error.MissingRels, error.BadRels);
        defer allocator.free(rels_data);
        var workbook = WorkbookInfo.parse(allocator, wb_data, rels_data) catch |err| return mapped(err, error.BadWorkbook);
        errdefer workbook.deinit();

        // Both are optional, but not if a relationship names them.
        var shared: SharedStrings = .{ .strings = .empty, .allocator = allocator };
        errdefer shared.deinit();
        const ss_path = workbook.shared_strings_path orelse "xl/sharedStrings.xml";
        if (workbook.shared_strings_path != null or archive.findEntry(ss_path) != null) {
            const data = try readPart(&archive, ss_path, budget, error.BadSharedStrings, error.BadSharedStrings);
            defer allocator.free(data);
            shared = SharedStrings.parse(allocator, data) catch |err| return mapped(err, error.BadSharedStrings);
        }
        var styles: Styles = .empty;
        const st_path = workbook.styles_path orelse "xl/styles.xml";
        if (workbook.styles_path != null or archive.findEntry(st_path) != null) {
            const data = try readPart(&archive, st_path, budget, error.BadStyles, error.BadStyles);
            defer allocator.free(data);
            styles = Styles.parse(allocator, data) catch |err| return mapped(err, error.BadStyles);
        }
        return .{
            .archive = archive,
            .workbook = workbook,
            .shared_strings = shared,
            .styles = styles,
            .allocator = allocator,
        };
    }

    /// Get sheet names — returns a slice. Caller must free with allocator.
    pub fn getSheetNamesList(self: *const XlsxFile, allocator: Allocator) ![]const []const u8 {
        const names = try allocator.alloc([]const u8, self.workbook.sheets.len);
        for (self.workbook.sheets, names) |sheet, *name| name.* = sheet.name;
        return names;
    }

    pub fn sheetCount(self: *const XlsxFile) usize {
        return self.workbook.sheets.len;
    }

    pub fn getSheetNameByIndex(self: *const XlsxFile, idx: usize) ?[]const u8 {
        if (idx >= self.workbook.sheets.len) return null;
        return self.workbook.sheets[idx].name;
    }

    /// The first sheet called `name`. It belongs to the caller, but points
    /// into this file's shared strings.
    pub fn readSheet(self: *const XlsxFile, allocator: Allocator, name: []const u8) XlsxError!worksheet.Sheet {
        var budget: Budget = .{};
        for (self.workbook.sheets, 0..) |sheet, i| {
            if (std.mem.eql(u8, sheet.name, name)) return self.readSheetAt(allocator, i, &budget);
        }
        return error.SheetNotFound;
    }

    /// The sheet number `idx`. For all sheets of a file, give one budget to all calls.
    pub fn readSheetAt(self: *const XlsxFile, allocator: Allocator, idx: usize, budget: *Budget) XlsxError!worksheet.Sheet {
        if (idx >= self.workbook.sheets.len) return error.SheetNotFound;
        const data = try readPart(&self.archive, self.workbook.sheets[idx].path, budget, error.BadSheet, error.BadSheet);
        defer self.allocator.free(data);
        return worksheet.parseWorksheetWith(allocator, data, &self.shared_strings, .{
            .styles = &self.styles,
            .date1904 = self.workbook.date1904,
            .budget = budget,
        }) catch |err| mapped(err, error.BadSheet);
    }

    pub fn close(self: *XlsxFile) void {
        self.styles.deinit();
        self.shared_strings.deinit();
        self.workbook.deinit();
        self.archive.close();
    }
};

/// The part `name` as UTF-8, allocated with the archive's allocator.
fn readPart(archive: *const zip.ZipArchive, name: []const u8, budget: *Budget, missing: XlsxError, bad: XlsxError) XlsxError![]u8 {
    const entry = archive.findEntry(name) orelse return missing;
    try Budget.take(&budget.unpacked, entry.uncompressed_size);
    const data = archive.extract(entry) catch |err| return mapped(err, bad);
    return xml.toUtf8(archive.allocator, data) catch |err| mapped(err, bad);
}

fn mapped(err: anyerror, otherwise: XlsxError) XlsxError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge => error.TooLarge,
        else => otherwise,
    };
}
