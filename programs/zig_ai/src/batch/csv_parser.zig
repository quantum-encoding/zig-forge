// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

//! CSV parser for batch processing

const std = @import("std");
const types = @import("types.zig");
const cli = @import("../cli.zig");
const csv = @import("../csv.zig");

pub const ParseError = error{
    InvalidHeader,
    MissingProvider,
    MissingPrompt,
    InvalidProvider,
    InvalidTemperature,
    InvalidMaxTokens,
    FieldCountMismatch,
};

/// Parse CSV file into BatchRequest array
pub fn parseFile(allocator: std.mem.Allocator, file_path: []const u8) ![]types.BatchRequest {
    const io = std.Io.Threaded.global_single_threaded.io();
    const max_size = 10 * 1024 * 1024; // 10MB max

    // Use readFileAlloc for simplicity
    const content = try std.Io.Dir.cwd().readFileAlloc(io, file_path, allocator, std.Io.Limit.limited(max_size));
    defer allocator.free(content);

    return try parseContent(allocator, content);
}

/// Parse CSV content string
pub fn parseContent(allocator: std.mem.Allocator, content: []const u8) ![]types.BatchRequest {
    var requests: std.ArrayList(types.BatchRequest) = .empty;
    errdefer {
        for (requests.items) |*req| req.deinit();
        requests.deinit(allocator);
    }

    var rows: csv.Reader = .init(content);
    const names = try rows.next(allocator) orelse return ParseError.InvalidHeader;
    defer csv.free(allocator, names);
    if (column(names, "provider") == null or column(names, "prompt") == null) {
        std.debug.print("Error: CSV must have 'provider' and 'prompt' columns\n", .{});
        return ParseError.InvalidHeader;
    }

    var row_num: u32 = 0;
    while (try rows.next(allocator)) |fields| {
        defer csv.free(allocator, fields);
        row_num += 1;
        const request = parseRow(allocator, fields, names, @intCast(requests.items.len + 1)) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                std.debug.print("⚠️  Warning: Skipping row {d}: {t}\n", .{ row_num, err });
                continue;
            },
        };
        try requests.append(allocator, request);
    }

    if (requests.items.len == 0) {
        std.debug.print("Error: No valid requests found in CSV\n", .{});
        return error.NoValidRequests;
    }
    return requests.toOwnedSlice(allocator);
}

fn column(names: []const []const u8, name: []const u8) ?usize {
    for (names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return i;
    return null;
}

fn parseRow(allocator: std.mem.Allocator, fields: []const []const u8, names: []const []const u8, id: u32) !types.BatchRequest {
    if (fields.len != names.len) return error.FieldCountMismatch;
    const provider = cli.Provider.fromString(fields[column(names, "provider").?]) orelse return ParseError.InvalidProvider;
    const prompt = fields[column(names, "prompt").?];
    if (prompt.len == 0) return ParseError.MissingPrompt;

    var temperature: f32 = 1.0;
    if (column(names, "temperature")) |i| if (fields[i].len > 0) {
        temperature = std.fmt.parseFloat(f32, fields[i]) catch return ParseError.InvalidTemperature;
        if (!(temperature >= 0 and temperature <= 2)) return ParseError.InvalidTemperature;
    };
    var max_tokens: u32 = 64000;
    if (column(names, "max_tokens")) |i| if (fields[i].len > 0) {
        max_tokens = std.fmt.parseInt(u32, fields[i], 10) catch return ParseError.InvalidMaxTokens;
    };

    const own_prompt = try allocator.dupe(u8, prompt);
    errdefer allocator.free(own_prompt);
    const system = if (column(names, "system_prompt")) |i| fields[i] else "";
    return .{
        .id = id,
        .provider = provider,
        .prompt = own_prompt,
        .temperature = temperature,
        .max_tokens = max_tokens,
        .system_prompt = if (system.len > 0) try allocator.dupe(u8, system) else null,
        .allocator = allocator,
    };
}

test "parse simple CSV" {
    const allocator = std.testing.allocator;

    const text =
        \\provider,prompt
        \\deepseek,What is Zig?
        \\claude,Explain async
    ;

    const requests = try parseContent(allocator, text);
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

    const text =
        \\provider,prompt
        \\deepseek,"What is ""Zig""?"
    ;

    const requests = try parseContent(allocator, text);
    defer {
        for (requests) |*req| req.deinit();
        allocator.free(requests);
    }

    try std.testing.expectEqual(@as(usize, 1), requests.len);
    try std.testing.expectEqualStrings("What is \"Zig\"?", requests[0].prompt);
}

test "parse CSV with optional fields" {
    const allocator = std.testing.allocator;

    const text =
        \\provider,prompt,temperature,max_tokens,system_prompt
        \\deepseek,Test,0.5,512,You are helpful
    ;

    const requests = try parseContent(allocator, text);
    defer {
        for (requests) |*req| req.deinit();
        allocator.free(requests);
    }

    try std.testing.expectEqual(@as(usize, 1), requests.len);
    try std.testing.expectEqual(@as(f32, 0.5), requests[0].temperature);
    try std.testing.expectEqual(@as(u32, 512), requests[0].max_tokens);
    try std.testing.expectEqualStrings("You are helpful", requests[0].system_prompt.?);
}

test "rows that are wrong are left out, and the others kept" {
    const a = std.testing.allocator;
    const requests = try parseContent(a,
        \\prompt,provider,temperature,system_prompt
        \\one,nosuch,,
        \\,claude,,
        \\two,claude,nan,s
        \\three,claude,-1,s
        \\four,claude
        \\"five
        \\lines",claude,0,s
    );
    defer {
        for (requests) |*r| r.deinit();
        a.free(requests);
    }
    try std.testing.expectEqual(1, requests.len);
    try std.testing.expectEqualStrings("five\nlines", requests[0].prompt);
}
