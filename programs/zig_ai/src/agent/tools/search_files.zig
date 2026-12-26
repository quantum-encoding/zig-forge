// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! search_files tool implementation (grep-like)

const std = @import("std");
const types = @import("types.zig");
const arguments = @import("arguments.zig");
const security = @import("../security/mod.zig");
const beneath = security.beneath;

pub const SearchFilesArgs = struct {
    pattern: []const u8,
    path: []const u8 = ".",
    file_pattern: []const u8 = "*",
    max_results: u32 = 50,
};

/// Execute search_files tool
pub fn execute(
    allocator: std.mem.Allocator,
    sandbox: *security.Sandbox,
    args: SearchFilesArgs,
) !types.ToolOutput {
    // Validate path
    const canonical_path = sandbox.validatePath(args.path) catch |err| {
        return types.ToolOutput.error_result(allocator, switch (err) {
            security.SandboxError.PathOutsideSandbox => "Path is outside the sandbox",
            else => "Invalid path",
        });
    };
    defer allocator.free(canonical_path);

    var result: std.ArrayListUnmanaged(u8) = .empty;
    errdefer result.deinit(allocator);

    var match_count: u32 = 0;
    const files = sandbox.files();
    if (beneath.Names.of(files, canonical_path)) |names| {
        defer names.deinit();
        try searchDirectory(allocator, sandbox, names, canonical_path, args, &result, &match_count, 0);
    } else |_| {
        const content = files.readFile(allocator, canonical_path, types.max_searched_file) catch |err| {
            return types.ToolOutput.error_result(allocator, beneath.message(err));
        };
        defer allocator.free(content);
        const name = std.fs.path.basename(canonical_path);
        if (matchesFilePattern(name, args.file_pattern)) try searchContent(allocator, name, content, args, &result, &match_count);
    }

    if (match_count == 0) {
        return types.ToolOutput.success_result(allocator, "No matches found");
    }

    const summary = try std.fmt.allocPrint(allocator, "\n--- {d} matches found ---", .{match_count});
    defer allocator.free(summary);
    try result.appendSlice(allocator, summary);

    return types.ToolOutput{
        .success = true,
        .content = try result.toOwnedSlice(allocator),
        .allocator = allocator,
    };
}

/// Search directory recursively
fn searchDirectory(
    allocator: std.mem.Allocator,
    sandbox: *security.Sandbox,
    names: beneath.Names,
    path: []const u8,
    args: SearchFilesArgs,
    result: *std.ArrayListUnmanaged(u8),
    match_count: *u32,
    depth: u32,
) !void {
    if (depth > 100) return;

    while (names.next()) |name| {
        if (full(args, result, match_count.*)) return;

        const what = beneath.info(names.fd, name) orelse continue;
        const subpath = try std.fs.path.join(allocator, &.{ path, name });
        defer allocator.free(subpath);

        if (what.kind == .directory) {
            const below = beneath.Names.at(names.fd, name) catch continue;
            defer below.deinit();
            try searchDirectory(allocator, sandbox, below, subpath, args, result, match_count, depth + 1);
        } else if (matchesFilePattern(name, args.file_pattern)) {
            const content = (try types.searchable(allocator, sandbox, names.fd, name, what.kind, subpath)) orelse continue;
            defer allocator.free(content);
            try searchContent(allocator, name, content, args, result, match_count);
        }
    }
}

fn full(args: SearchFilesArgs, result: *const std.ArrayListUnmanaged(u8), match_count: u32) bool {
    return match_count >= args.max_results or result.items.len >= types.max_search_output;
}

/// Search a single file's content for pattern matches
fn searchContent(
    allocator: std.mem.Allocator,
    name: []const u8,
    content: []const u8,
    args: SearchFilesArgs,
    result: *std.ArrayListUnmanaged(u8),
    match_count: *u32,
) !void {
    var line_num: u32 = 0;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        line_num += 1;
        if (line.len == 0 and lines.peek() == null) return; // What follows the last line's end
        if (std.mem.indexOf(u8, line, args.pattern) == null) continue;

        const short = try types.shortLine(allocator, std.mem.trim(u8, line, "\r"));
        defer allocator.free(short);
        try result.print(allocator, "{s}:{d}: {s}\n", .{ name, line_num, short });
        match_count.* += 1;
        if (full(args, result, match_count.*)) {
            if (match_count.* < args.max_results) try result.appendSlice(allocator, types.cut_note);
            return;
        }
    }
}

/// Simple glob pattern matching for file names
fn matchesFilePattern(name: []const u8, pattern: []const u8) bool {
    if (std.mem.eql(u8, pattern, "*")) return true;

    // Simple extension matching: *.ext
    if (pattern.len > 1 and pattern[0] == '*' and pattern[1] == '.') {
        const ext = pattern[1..];
        return std.mem.endsWith(u8, name, ext);
    }

    return std.mem.eql(u8, name, pattern);
}

/// Parse arguments from JSON
pub fn parseArgs(allocator: std.mem.Allocator, json_str: []const u8) !SearchFilesArgs {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json_str, .{}) catch {
        return error.InvalidArguments;
    };
    defer parsed.deinit();

    const obj = try arguments.object(parsed.value);

    const pattern = obj.get("pattern") orelse return error.InvalidArguments;

    // Always allocate strings so they can be uniformly freed by caller
    return SearchFilesArgs{
        .pattern = try allocator.dupe(u8, try arguments.string(pattern)),
        .path = if (obj.get("path")) |p| try allocator.dupe(u8, try arguments.string(p)) else try allocator.dupe(u8, "."),
        .file_pattern = if (obj.get("file_pattern")) |f| try allocator.dupe(u8, try arguments.string(f)) else try allocator.dupe(u8, "*"),
        .max_results = if (obj.get("max_results")) |m| try arguments.integer(u32, m) else 50,
    };
}
