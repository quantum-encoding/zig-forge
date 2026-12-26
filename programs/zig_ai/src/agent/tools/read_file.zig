// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! read_file tool implementation

const std = @import("std");
const types = @import("types.zig");
const arguments = @import("arguments.zig");
const security = @import("../security/mod.zig");

pub const ReadFileArgs = struct {
    path: []const u8,
    offset: u32 = 1,
    limit: u32 = 500,
};

/// Execute read_file tool
pub fn execute(
    allocator: std.mem.Allocator,
    sandbox: *security.Sandbox,
    args: ReadFileArgs,
    max_file_size: u32,
) !types.ToolOutput {
    // Validate path
    const canonical_path = sandbox.validatePath(args.path) catch |err| {
        return types.ToolOutput.error_result(allocator, switch (err) {
            security.SandboxError.PathOutsideSandbox => "Path is outside the sandbox",
            else => "Invalid path",
        });
    };
    defer allocator.free(canonical_path);

    const content = sandbox.files().readFile(allocator, canonical_path, max_file_size) catch |err| {
        if (err != error.FileTooLarge) return types.ToolOutput.error_result(allocator, security.beneath.message(err));
        const msg = try std.fmt.allocPrint(allocator, "File too large (> {d} bytes)", .{max_file_size});
        defer allocator.free(msg);
        return types.ToolOutput.error_result(allocator, msg);
    };
    defer allocator.free(content);

    // Apply line offset and limit
    const filtered = applyLineFilter(allocator, content, args.offset, args.limit) catch {
        return types.ToolOutput.error_result(allocator, "Failed to process file content");
    };

    return types.ToolOutput{
        .success = true,
        .content = filtered,
        .allocator = allocator,
    };
}

/// Apply line offset and limit filter
fn applyLineFilter(allocator: std.mem.Allocator, content: []const u8, offset: u32, limit: u32) ![]const u8 {
    if (offset <= 1 and limit >= 10000) {
        // No filtering needed
        return allocator.dupe(u8, content);
    }

    var result: std.ArrayListUnmanaged(u8) = .empty;
    errdefer result.deinit(allocator);

    var line_num: u32 = 1;
    var lines_output: u32 = 0;
    var line_start: usize = 0;

    for (content, 0..) |c, i| {
        if (c == '\n' or i == content.len - 1) {
            const line_end = if (c == '\n') i else i + 1;

            if (line_num >= offset and lines_output < limit) {
                // Add line number prefix
                const prefix = try std.fmt.allocPrint(allocator, "{d: >6}\t", .{line_num});
                defer allocator.free(prefix);
                try result.appendSlice(allocator, prefix);
                try result.appendSlice(allocator, content[line_start..line_end]);
                if (c != '\n' and i == content.len - 1) {
                    try result.append(allocator, '\n');
                }
                lines_output += 1;
            }

            line_start = i + 1;
            line_num += 1;

            if (lines_output >= limit) {
                break;
            }
        }
    }

    return result.toOwnedSlice(allocator);
}

/// Parse arguments from JSON
pub fn parseArgs(allocator: std.mem.Allocator, json_str: []const u8) !ReadFileArgs {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json_str, .{}) catch {
        return error.InvalidArguments;
    };
    defer parsed.deinit();

    const obj = try arguments.object(parsed.value);

    const path = obj.get("path") orelse return error.InvalidArguments;

    return ReadFileArgs{
        .path = try allocator.dupe(u8, try arguments.string(path)),
        .offset = if (obj.get("offset")) |o| try arguments.integer(u32, o) else 1,
        .limit = if (obj.get("limit")) |l| try arguments.integer(u32, l) else 500,
    };
}
