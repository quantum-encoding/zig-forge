// Copyright (c) 2025 QUANTUM ENCODING LTD
// Author: Rich <rich@quantumencoding.io>
// Website: https://quantumencoding.io
//
// Licensed under the MIT License. See LICENSE file for details.

//! Batch processing types and data structures

const std = @import("std");
const cli = @import("../cli.zig");
const csv = @import("../csv.zig");

/// Represents a single batch request from CSV
pub const BatchRequest = struct {
    id: u32,
    provider: cli.Provider,
    prompt: []const u8,
    temperature: f32 = 1.0,
    max_tokens: u32 = 64000,
    system_prompt: ?[]const u8 = null,

    allocator: std.mem.Allocator,

    pub fn deinit(self: *BatchRequest) void {
        self.allocator.free(self.prompt);
        if (self.system_prompt) |sys| {
            self.allocator.free(sys);
        }
    }
};

/// Represents the result of a batch request
pub const BatchResult = struct {
    id: u32,
    provider: cli.Provider,
    prompt: []const u8,
    response: ?[]const u8,
    input_tokens: u32,
    output_tokens: u32,
    /// USD; null when the model has no known price.
    cost: ?f64,
    execution_time_ms: u64,
    error_message: ?[]const u8,

    allocator: std.mem.Allocator,

    pub fn deinit(self: *BatchResult) void {
        self.allocator.free(self.prompt);
        if (self.response) |resp| {
            self.allocator.free(resp);
        }
        if (self.error_message) |err| {
            self.allocator.free(err);
        }
    }

    /// Write result as CSV row, with the start of the prompt and of the response
    pub fn toCsv(self: *const BatchResult, allocator: std.mem.Allocator) ![]const u8 {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.print(allocator, "{d},{t},", .{ self.id, self.provider });
        for ([_][]const u8{ self.prompt, self.response orelse "" }) |text| {
            const shown = csv.start(text, 197);
            if (shown.len < text.len) {
                const cut = try std.fmt.allocPrint(allocator, "{s}...", .{shown});
                defer allocator.free(cut);
                try csv.append(allocator, &out, cut);
            } else try csv.append(allocator, &out, text);
            try out.append(allocator, ',');
        }
        try out.print(allocator, "{d},{d},", .{ self.input_tokens, self.output_tokens });
        if (self.cost) |usd| try out.print(allocator, "{d:.6}", .{usd});
        try out.print(allocator, ",{d},", .{self.execution_time_ms});
        try csv.append(allocator, &out, self.error_message orelse "");
        try out.append(allocator, '\n');
        return out.toOwnedSlice(allocator);
    }
};

/// Batch processing configuration
pub const BatchConfig = struct {
    input_file: []const u8,
    output_file: []const u8,
    concurrency: u32 = 50,
    full_responses: bool = false,
    continue_on_error: bool = true,
    retry_count: u32 = 2,
    timeout_ms: u64 = 120000,
    show_progress: bool = true,
};

test "BatchRequest basic" {
    const allocator = std.testing.allocator;

    var req = BatchRequest{
        .id = 1,
        .provider = .deepseek,
        .prompt = try allocator.dupe(u8, "Test prompt"),
        .allocator = allocator,
    };
    defer req.deinit();

    try std.testing.expectEqual(@as(u32, 1), req.id);
    try std.testing.expectEqual(cli.Provider.deepseek, req.provider);
}

test "BatchResult CSV generation" {
    const allocator = std.testing.allocator;

    var result = BatchResult{
        .id = 1,
        .provider = .deepseek,
        .prompt = try allocator.dupe(u8, "What is Zig?"),
        .response = try allocator.dupe(u8, "Zig is a programming language"),
        .input_tokens = 10,
        .output_tokens = 20,
        .cost = 0.00001,
        .execution_time_ms = 1234,
        .error_message = null,
        .allocator = allocator,
    };
    defer result.deinit();

    const row = try result.toCsv(allocator);
    defer allocator.free(row);
    try std.testing.expectEqualStrings("1,deepseek,What is Zig?,Zig is a programming language,10,20,0.000010,1234,\n", row);
}
