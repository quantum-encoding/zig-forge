// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! wc tool implementation
//! In-process line/word/byte counting without spawning external processes

const std = @import("std");
const types = @import("types.zig");
const arguments = @import("arguments.zig");
const security = @import("../security/mod.zig");

pub const WcArgs = struct {
    paths: []const []const u8,
    lines: bool = true,
    words: bool = true,
    bytes: bool = true,
    chars: bool = false,
};

const Counts = struct {
    lines: usize = 0,
    words: usize = 0,
    bytes: usize = 0,
    chars: usize = 0,
};

/// Execute wc tool - in-process counting
pub fn execute(
    allocator: std.mem.Allocator,
    sandbox: *security.Sandbox,
    args: WcArgs,
    max_file_size: usize,
) !types.ToolOutput {
    if (args.paths.len == 0) {
        return types.ToolOutput.error_result(allocator, "No files specified");
    }

    var output: std.ArrayListUnmanaged(u8) = .empty;
    errdefer output.deinit(allocator);

    var totals = Counts{};
    var file_count: usize = 0;

    for (args.paths) |path| {
        // Validate path is within sandbox
        const canonical_path = sandbox.validatePath(path) catch |err| {
            const msg = try std.fmt.allocPrint(allocator, "wc: {s}: {s}\n", .{
                path,
                switch (err) {
                    security.SandboxError.PathOutsideSandbox => "Path is outside the sandbox",
                    else => "Invalid path",
                },
            });
            defer allocator.free(msg);
            try output.appendSlice(allocator, msg);
            continue;
        };
        defer allocator.free(canonical_path);

        const content = sandbox.files().readFile(allocator, canonical_path, max_file_size) catch |err| {
            try output.print(allocator, "wc: {s}: {s}\n", .{ path, security.beneath.message(err) });
            continue;
        };
        defer allocator.free(content);
        const counts = count(content);

        // Accumulate totals
        totals.lines += counts.lines;
        totals.words += counts.words;
        totals.bytes += counts.bytes;
        totals.chars += counts.chars;
        file_count += 1;

        // Format line
        const line = try formatCounts(allocator, counts, args, path);
        defer allocator.free(line);
        try output.appendSlice(allocator, line);
        try output.append(allocator, '\n');
    }

    // Print totals if multiple files
    if (file_count > 1) {
        const total_line = try formatCounts(allocator, totals, args, "total");
        defer allocator.free(total_line);
        try output.appendSlice(allocator, total_line);
        try output.append(allocator, '\n');
    }

    if (output.items.len == 0) {
        return types.ToolOutput.error_result(allocator, "No files could be counted");
    }

    return types.ToolOutput{
        .success = true,
        .content = try output.toOwnedSlice(allocator),
        .allocator = allocator,
    };
}

fn count(content: []const u8) Counts {
    var counts = Counts{ .bytes = content.len };
    var in_word = false;
    for (content) |c| {
        if (c == '\n') counts.lines += 1;
        const is_space = c == ' ' or (c >= '\t' and c <= '\r');
        if (!is_space and !in_word) counts.words += 1;
        in_word = !is_space;
        // UTF-8 characters: all but continuation bytes
        if (c & 0xC0 != 0x80) counts.chars += 1;
    }
    return counts;
}

fn formatCounts(allocator: std.mem.Allocator, counts: Counts, args: WcArgs, name: []const u8) ![]u8 {
    var parts: std.ArrayListUnmanaged(u8) = .empty;
    errdefer parts.deinit(allocator);

    if (args.lines) {
        const s = try std.fmt.allocPrint(allocator, "{d:>7} ", .{counts.lines});
        defer allocator.free(s);
        try parts.appendSlice(allocator, s);
    }
    if (args.words) {
        const s = try std.fmt.allocPrint(allocator, "{d:>7} ", .{counts.words});
        defer allocator.free(s);
        try parts.appendSlice(allocator, s);
    }
    if (args.chars) {
        const s = try std.fmt.allocPrint(allocator, "{d:>7} ", .{counts.chars});
        defer allocator.free(s);
        try parts.appendSlice(allocator, s);
    }
    if (args.bytes) {
        const s = try std.fmt.allocPrint(allocator, "{d:>7} ", .{counts.bytes});
        defer allocator.free(s);
        try parts.appendSlice(allocator, s);
    }

    try parts.appendSlice(allocator, name);

    return parts.toOwnedSlice(allocator);
}

/// Parse arguments from JSON
pub fn parseArgs(allocator: std.mem.Allocator, json_str: []const u8) !WcArgs {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json_str, .{}) catch {
        return error.InvalidArguments;
    };
    defer parsed.deinit();

    const obj = try arguments.object(parsed.value);

    const paths_val = obj.get("paths") orelse return error.InvalidArguments;
    const paths = try arguments.strings(allocator, paths_val);

    // If any specific flag is set, use those; otherwise default to all
    const has_specific = obj.get("lines") != null or obj.get("words") != null or
        obj.get("bytes") != null or obj.get("chars") != null;

    return WcArgs{
        .paths = paths,
        .lines = if (obj.get("lines")) |l| try arguments.boolean(l) else !has_specific,
        .words = if (obj.get("words")) |w| try arguments.boolean(w) else !has_specific,
        .bytes = if (obj.get("bytes")) |b| try arguments.boolean(b) else !has_specific,
        .chars = if (obj.get("chars")) |c| try arguments.boolean(c) else false,
    };
}
