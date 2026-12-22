// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

//! CSV parser for batch processing

const std = @import("std");
const types = @import("types.zig");
const runtime = @import("../runtime.zig");
const cli = @import("../cli.zig");

pub const ParseError = error{
    InvalidHeader,
    MissingProvider,
    MissingPrompt,
    InvalidProvider,
    InvalidTemperature,
    InvalidMaxTokens,
    UnexpectedEndOfFile,
    UnterminatedQuote,
};

/// Upper bound on a batch CSV. Far above any real prompt list; refuses a
/// runaway or wrong file before it is held in memory.
pub const MAX_CSV_BYTES: usize = 64 * 1024 * 1024;

/// Parse a CSV file into BatchRequests. `file_path` may be relative to the
/// working directory or absolute.
pub fn parseFile(allocator: std.mem.Allocator, file_path: []const u8) ![]types.BatchRequest {
    const io = runtime.acquire();
    defer runtime.release();
    return parseFileIn(allocator, io, std.Io.Dir.cwd(), file_path);
}

/// `parseFile` against an explicit base directory for relative paths.
pub fn parseFileIn(allocator: std.mem.Allocator, io: std.Io, base: std.Io.Dir, file_path: []const u8) ![]types.BatchRequest {
    const content = try base.readFileAlloc(io, file_path, allocator, std.Io.Limit.limited(MAX_CSV_BYTES));
    defer allocator.free(content);

    return try parseContent(allocator, content);
}

/// Splits CSV text into records. A line break inside a quoted field belongs
/// to the field (RFC 4180 §2.6).
const RecordIterator = struct {
    rest: []const u8,

    fn next(self: *RecordIterator) ParseError!?[]const u8 {
        if (self.rest.len == 0) return null;
        var in_quotes = false;
        for (self.rest, 0..) |c, i| {
            if (c == '"') in_quotes = !in_quotes;
            if (c == '\n' and !in_quotes) {
                const record = self.rest[0..i];
                self.rest = self.rest[i + 1 ..];
                return std.mem.trimEnd(u8, record, "\r");
            }
        }
        // Everything after the stray quote would be read as one field, so
        // the rows it swallows cannot be recovered.
        if (in_quotes) return ParseError.UnterminatedQuote;
        const record = self.rest;
        self.rest = "";
        return std.mem.trimEnd(u8, record, "\r");
    }
};

/// Parse CSV content. A record that is not a valid request is reported on
/// stderr and skipped. `BatchRequest.id` is the record's position after the
/// header, counting skipped ones, so results can be matched to the input.
pub fn parseContent(allocator: std.mem.Allocator, content: []const u8) ![]types.BatchRequest {
    var requests: std.ArrayList(types.BatchRequest) = .empty;
    errdefer {
        for (requests.items) |*req| {
            req.deinit();
        }
        requests.deinit(allocator);
    }

    // A UTF-8 byte order mark, as spreadsheets write, is not part of the
    // first column's name.
    const text = if (std.mem.startsWith(u8, content, "\u{FEFF}")) content[3..] else content;
    var records: RecordIterator = .{ .rest = text };

    // Parse header
    const header_line = (try records.next()) orelse return ParseError.InvalidHeader;
    const header = try parseHeader(allocator, header_line);
    defer {
        for (header) |name| allocator.free(name);
        allocator.free(header);
    }

    // Parse data rows
    var id: u32 = 0;
    while (try records.next()) |line| {
        if (isWhitespace(line)) continue;
        id += 1;

        var request = parseRow(allocator, line, header, id) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            std.debug.print("Warning: skipping row {}: {}\n", .{ id, err });
            continue;
        };
        errdefer request.deinit();
        try requests.append(allocator, request);
    }

    if (requests.items.len == 0) {
        std.debug.print("Error: No valid requests found in CSV\n", .{});
        return error.NoValidRequests;
    }

    return requests.toOwnedSlice(allocator);
}

/// Parse CSV header row
fn parseHeader(allocator: std.mem.Allocator, header_line: []const u8) ![][]const u8 {
    var headers: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (headers.items) |name| allocator.free(name);
        headers.deinit(allocator);
    }

    const fields = try parseFields(allocator, header_line);
    defer {
        for (fields) |field| allocator.free(field);
        allocator.free(fields);
    }

    // Validate required headers
    var has_provider = false;
    var has_prompt = false;

    for (fields) |field| {
        const trimmed = std.mem.trim(u8, field, &std.ascii.whitespace);
        if (std.mem.eql(u8, trimmed, "provider")) has_provider = true;
        if (std.mem.eql(u8, trimmed, "prompt")) has_prompt = true;
    }

    if (!has_provider or !has_prompt) {
        std.debug.print("Error: CSV must have 'provider' and 'prompt' columns\n", .{});
        return ParseError.InvalidHeader;
    }

    // Store header names
    for (fields) |field| {
        const trimmed = std.mem.trim(u8, field, &std.ascii.whitespace);
        const name = try allocator.dupe(u8, trimmed);
        errdefer allocator.free(name);
        try headers.append(allocator, name);
    }

    return headers.toOwnedSlice(allocator);
}

/// Parse single CSV row into BatchRequest
fn parseRow(
    allocator: std.mem.Allocator,
    line: []const u8,
    headers: []const []const u8,
    id: u32,
) !types.BatchRequest {
    const fields = try parseFields(allocator, line);
    defer {
        for (fields) |field| allocator.free(field);
        allocator.free(fields);
    }

    if (fields.len != headers.len) {
        return error.FieldCountMismatch;
    }

    var request = types.BatchRequest{
        .id = id,
        .provider = undefined,
        .prompt = "",
        .allocator = allocator,
    };
    // `prompt` is owned only once `has_prompt` is set.
    var has_provider = false;
    var has_prompt = false;
    errdefer {
        if (has_prompt) allocator.free(request.prompt);
        if (request.system_prompt) |sys| allocator.free(sys);
    }

    for (headers, 0..) |header, i| {
        const value = std.mem.trim(u8, fields[i], &std.ascii.whitespace);

        if (std.mem.eql(u8, header, "provider")) {
            request.provider = cli.Provider.fromString(value) orelse {
                std.debug.print("Invalid provider: {s}\n", .{value});
                return ParseError.InvalidProvider;
            };
            has_provider = true;
        } else if (std.mem.eql(u8, header, "prompt")) {
            if (value.len == 0) return ParseError.MissingPrompt;
            const prompt = try allocator.dupe(u8, value);
            if (has_prompt) allocator.free(request.prompt);
            request.prompt = prompt;
            has_prompt = true;
        } else if (std.mem.eql(u8, header, "temperature")) {
            if (value.len > 0) {
                request.temperature = std.fmt.parseFloat(f32, value) catch |err| {
                    std.debug.print("Invalid temperature: {s}\n", .{value});
                    return err;
                };
                // parseFloat reads "nan" and "inf", which JSON cannot carry.
                if (!std.math.isFinite(request.temperature)) return ParseError.InvalidTemperature;
            }
        } else if (std.mem.eql(u8, header, "max_tokens")) {
            if (value.len > 0) {
                request.max_tokens = std.fmt.parseInt(u32, value, 10) catch |err| {
                    std.debug.print("Invalid max_tokens: {s}\n", .{value});
                    return err;
                };
            }
        } else if (std.mem.eql(u8, header, "system_prompt")) {
            if (value.len > 0) {
                const system_prompt = try allocator.dupe(u8, value);
                if (request.system_prompt) |old| allocator.free(old);
                request.system_prompt = system_prompt;
            }
        }
    }

    if (!has_provider) return ParseError.MissingProvider;
    if (!has_prompt) return ParseError.MissingPrompt;

    return request;
}

/// Parse CSV fields, handling quoted strings
fn parseFields(allocator: std.mem.Allocator, line: []const u8) ![][]const u8 {
    var fields: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (fields.items) |field| allocator.free(field);
        fields.deinit(allocator);
    }

    var field: std.ArrayList(u8) = .empty;
    defer field.deinit(allocator);

    var in_quotes = false;
    var i: usize = 0;

    while (i < line.len) : (i += 1) {
        const c = line[i];

        if (c == '"') {
            if (in_quotes and i + 1 < line.len and line[i + 1] == '"') {
                // Escaped quote
                try field.append(allocator, '"');
                i += 1;
            } else {
                // Toggle quote mode
                in_quotes = !in_quotes;
            }
        } else if (c == ',' and !in_quotes) {
            // End of field
            try fields.append(allocator, try field.toOwnedSlice(allocator));
            field = std.ArrayList(u8).empty;
        } else {
            try field.append(allocator, c);
        }
    }

    // Reject unclosed quotes — attacker-crafted CSV defense
    if (in_quotes) {
        return error.UnterminatedQuote;
    }

    // Last field
    try fields.append(allocator, try field.toOwnedSlice(allocator));

    return fields.toOwnedSlice(allocator);
}

/// Check if line is only whitespace
fn isWhitespace(line: []const u8) bool {
    for (line) |c| {
        if (!std.ascii.isWhitespace(c)) return false;
    }
    return true;
}

test "parse simple CSV" {
    const allocator = std.testing.allocator;

    const csv =
        \\provider,prompt
        \\deepseek,What is Zig?
        \\claude,Explain async
    ;

    const requests = try parseContent(allocator, csv);
    defer {
        for (requests) |*req| req.deinit();
        allocator.free(requests);
    }

    try std.testing.expectEqual(@as(usize, 2), requests.len);
    try std.testing.expectEqual(cli.Provider.deepseek, requests[0].provider);
    try std.testing.expectEqualStrings("What is Zig?", requests[0].prompt);
}

test "parse CSV with quotes" {
    const allocator = std.testing.allocator;

    const csv =
        \\provider,prompt
        \\deepseek,"What is ""Zig""?"
    ;

    const requests = try parseContent(allocator, csv);
    defer {
        for (requests) |*req| req.deinit();
        allocator.free(requests);
    }

    try std.testing.expectEqual(@as(usize, 1), requests.len);
    try std.testing.expectEqualStrings("What is \"Zig\"?", requests[0].prompt);
}

test "parse CSV with optional fields" {
    const allocator = std.testing.allocator;

    const csv =
        \\provider,prompt,temperature,max_tokens,system_prompt
        \\deepseek,Test,0.5,512,You are helpful
    ;

    const requests = try parseContent(allocator, csv);
    defer {
        for (requests) |*req| req.deinit();
        allocator.free(requests);
    }

    try std.testing.expectEqual(@as(usize, 1), requests.len);
    try std.testing.expectEqual(@as(f32, 0.5), requests[0].temperature);
    try std.testing.expectEqual(@as(u32, 512), requests[0].max_tokens);
    try std.testing.expectEqualStrings("You are helpful", requests[0].system_prompt.?);
}

const Scratch = @import("../engine/test_scratch.zig").Scratch;

test "parseFileIn: relative path resolves against the base directory" {
    const allocator = std.testing.allocator;
    var scratch = try Scratch.init(allocator, "csv-rel");
    defer scratch.deinit();
    const io = scratch.io;

    try scratch.dir.createDir(io, "in", .default_dir);
    try scratch.dir.writeFile(io, .{ .sub_path = "in/batch.csv", .data = "provider,prompt\ndeepseek,hi\n" });

    const requests = try parseFileIn(allocator, io, scratch.dir, "in/batch.csv");
    defer {
        for (requests) |*req| req.deinit();
        allocator.free(requests);
    }
    try std.testing.expectEqual(@as(usize, 1), requests.len);
    try std.testing.expectEqualStrings("hi", requests[0].prompt);
}

test "parseFileIn: absolute path still accepted" {
    const allocator = std.testing.allocator;
    var scratch = try Scratch.init(allocator, "csv-abs");
    defer scratch.deinit();
    const io = scratch.io;

    try scratch.dir.writeFile(io, .{ .sub_path = "batch.csv", .data = "provider,prompt\nclaude,yo\n" });
    const abs = try scratch.join("batch.csv");
    defer allocator.free(abs);

    const requests = try parseFileIn(allocator, io, std.Io.Dir.cwd(), abs);
    defer {
        for (requests) |*req| req.deinit();
        allocator.free(requests);
    }
    try std.testing.expectEqualStrings("yo", requests[0].prompt);
}

test "parseContent: a row rejected before its prompt is read is skipped, not freed blind" {
    const allocator = std.testing.allocator;
    // Provider column first, so the bad provider fails parseRow before any
    // prompt has been allocated.
    const csv =
        \\provider,prompt
        \\notaprovider,first
        \\deepseek,second
        \\claude,
    ;
    const requests = try parseContent(allocator, csv);
    defer {
        for (requests) |*req| req.deinit();
        allocator.free(requests);
    }
    try std.testing.expectEqual(@as(usize, 1), requests.len);
    try std.testing.expectEqualStrings("second", requests[0].prompt);
}

test "parseContent: a repeated prompt column keeps the last value without leaking" {
    const allocator = std.testing.allocator;
    const csv =
        \\provider,prompt,prompt,system_prompt,system_prompt
        \\deepseek,one,two,s1,s2
    ;
    const requests = try parseContent(allocator, csv);
    defer {
        for (requests) |*req| req.deinit();
        allocator.free(requests);
    }
    try std.testing.expectEqualStrings("two", requests[0].prompt);
    try std.testing.expectEqualStrings("s2", requests[0].system_prompt.?);
}

fn freeAll(allocator: std.mem.Allocator, requests: []types.BatchRequest) void {
    for (requests) |*req| req.deinit();
    allocator.free(requests);
}

test "RFC 4180 §2.6 and §2.1: quoted line breaks stay in the field, records end in CRLF" {
    const allocator = std.testing.allocator;
    // §2.6's example, `"aaa","b CRLF bb","ccc"`, in this parser's columns.
    const requests = try parseContent(allocator, "provider,prompt,system_prompt\r\n\"claude\",\"b\r\nbb\",\"ccc\"\r\ndeepseek,yyy,xxx\r\n");
    defer freeAll(allocator, requests);
    try std.testing.expectEqual(@as(usize, 2), requests.len);
    try std.testing.expectEqualStrings("b\r\nbb", requests[0].prompt);
    try std.testing.expectEqualStrings("ccc", requests[0].system_prompt.?);
    try std.testing.expectEqualStrings("yyy", requests[1].prompt);
    try std.testing.expectEqualStrings("xxx", requests[1].system_prompt.?);
}

test "parseContent: ids are record positions, so a skipped row does not shift the rest" {
    const allocator = std.testing.allocator;
    const requests = try parseContent(allocator, "\u{FEFF}provider,prompt,temperature\nclaude,a,1\nnope,b,1\nclaude,c,nan\n\nclaude,d,0.5\n");
    defer freeAll(allocator, requests);
    try std.testing.expectEqual(@as(usize, 2), requests.len);
    try std.testing.expectEqual(@as(u32, 1), requests[0].id);
    try std.testing.expectEqual(@as(u32, 4), requests[1].id);
}

test "parseContent: an unclosed quote fails the file instead of hiding the rows after it" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.UnterminatedQuote, parseContent(allocator, "provider,prompt\nclaude,a\nclaude,\"b\nclaude,c\n"));
}
