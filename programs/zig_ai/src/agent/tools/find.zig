// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! find tool implementation
//! In-process file finding without spawning external processes

const std = @import("std");
const types = @import("types.zig");
const arguments = @import("arguments.zig");
const security = @import("../security/mod.zig");
const beneath = security.beneath;

pub const FindArgs = struct {
    path: []const u8 = ".",
    name: ?[]const u8 = null,
    file_type: ?FileType = null,
    max_depth: u32 = 10,
    min_size: ?usize = null,
    max_size: ?usize = null,
    max_results: u32 = 500,

    pub const FileType = enum {
        file, // f
        directory, // d
        symlink, // l
    };
};

const FindResult = struct {
    path: []const u8,
    file_type: FindArgs.FileType,
    size: usize,
};

/// Execute find tool - in-process file finding
pub fn execute(
    allocator: std.mem.Allocator,
    sandbox: *security.Sandbox,
    args: FindArgs,
) !types.ToolOutput {
    // Validate starting path is within sandbox
    const canonical_path = sandbox.validatePath(args.path) catch |err| {
        return types.ToolOutput.error_result(allocator, switch (err) {
            security.SandboxError.PathOutsideSandbox => "Path is outside the sandbox",
            else => "Invalid path",
        });
    };
    defer allocator.free(canonical_path);

    var results: std.ArrayListUnmanaged(FindResult) = .empty;
    defer {
        for (results.items) |r| allocator.free(r.path);
        results.deinit(allocator);
    }

    const names = beneath.Names.of(sandbox.files(), canonical_path) catch {
        return types.ToolOutput.error_result(allocator, "Not a directory, or it cannot be opened");
    };
    defer names.deinit();
    try findInDirectory(allocator, names, canonical_path, args, &results, 0);

    // Format output
    return formatOutput(allocator, results.items);
}

fn findInDirectory(
    allocator: std.mem.Allocator,
    names: beneath.Names,
    dir_path: []const u8,
    args: FindArgs,
    results: *std.ArrayListUnmanaged(FindResult),
    depth: u32,
) !void {
    while (names.next()) |name| {
        if (results.items.len >= args.max_results) break;

        const full_path = try std.fs.path.join(allocator, &.{ dir_path, name });
        defer allocator.free(full_path);

        const what = beneath.info(names.fd, name) orelse continue;
        const info = FileInfo{
            .size = std.math.cast(usize, what.size) orelse std.math.maxInt(usize),
            .file_type = switch (what.kind) {
                .file => .file,
                .directory => .directory,
                .link => .symlink,
                .other => continue,
            },
        };

        if (checkCriteria(name, info, args)) {
            const kept = try allocator.dupe(u8, full_path);
            errdefer allocator.free(kept);
            try results.append(allocator, .{ .path = kept, .file_type = info.file_type, .size = info.size });
        }

        if (info.file_type == .directory and depth < args.max_depth) {
            const below = beneath.Names.at(names.fd, name) catch continue;
            defer below.deinit();
            try findInDirectory(allocator, below, full_path, args, results, depth + 1);
        }
    }
}

const FileInfo = struct {
    file_type: FindArgs.FileType,
    size: usize,
};

fn checkCriteria(name: []const u8, info: FileInfo, args: FindArgs) bool {
    // Check file type
    if (args.file_type) |ft| {
        if (info.file_type != ft) return false;
    }

    // Check name pattern
    if (args.name) |pattern| {
        if (!matchGlob(name, pattern)) return false;
    }

    // Check size (only for files)
    if (info.file_type == .file) {
        if (args.min_size) |min| {
            if (info.size < min) return false;
        }
        if (args.max_size) |max| {
            if (info.size > max) return false;
        }
    }

    return true;
}

fn matchGlob(name: []const u8, pattern: []const u8) bool {
    var n_idx: usize = 0;
    var p_idx: usize = 0;
    var star_idx: ?usize = null;
    var match_idx: usize = 0;

    while (n_idx < name.len) {
        if (p_idx < pattern.len and (pattern[p_idx] == name[n_idx] or pattern[p_idx] == '?')) {
            n_idx += 1;
            p_idx += 1;
        } else if (p_idx < pattern.len and pattern[p_idx] == '*') {
            star_idx = p_idx;
            match_idx = n_idx;
            p_idx += 1;
        } else if (star_idx != null) {
            p_idx = star_idx.? + 1;
            match_idx += 1;
            n_idx = match_idx;
        } else {
            return false;
        }
    }

    while (p_idx < pattern.len and pattern[p_idx] == '*') {
        p_idx += 1;
    }

    return p_idx == pattern.len;
}

fn formatOutput(allocator: std.mem.Allocator, results: []const FindResult) !types.ToolOutput {
    if (results.len == 0) {
        return types.ToolOutput{
            .success = true,
            .content = try allocator.dupe(u8, "No matches found"),
            .allocator = allocator,
        };
    }

    var output: std.ArrayListUnmanaged(u8) = .empty;
    errdefer output.deinit(allocator);

    for (results) |r| {
        try output.appendSlice(allocator, r.path);
        try output.append(allocator, '\n');
    }

    return types.ToolOutput{
        .success = true,
        .content = try output.toOwnedSlice(allocator),
        .allocator = allocator,
    };
}

/// Parse arguments from JSON
pub fn parseArgs(allocator: std.mem.Allocator, json_str: []const u8) !FindArgs {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json_str, .{}) catch {
        return error.InvalidArguments;
    };
    defer parsed.deinit();

    const obj = try arguments.object(parsed.value);

    var args = FindArgs{
        .path = if (obj.get("path")) |p| try allocator.dupe(u8, try arguments.string(p)) else try allocator.dupe(u8, "."),
        .name = if (obj.get("name")) |n| try allocator.dupe(u8, try arguments.string(n)) else null,
        .file_type = null,
        .max_depth = if (obj.get("max_depth")) |d| try arguments.integer(u32, d) else 10,
        .min_size = null,
        .max_size = null,
        .max_results = if (obj.get("max_results")) |m| try arguments.integer(u32, m) else 500,
    };

    // Parse type
    if (obj.get("type")) |t| {
        const type_str = try arguments.string(t);
        if (std.mem.eql(u8, type_str, "f")) {
            args.file_type = .file;
        } else if (std.mem.eql(u8, type_str, "d")) {
            args.file_type = .directory;
        } else if (std.mem.eql(u8, type_str, "l")) {
            args.file_type = .symlink;
        }
    }

    // Parse sizes
    if (obj.get("min_size")) |s| {
        args.min_size = try arguments.integer(usize, s);
    }
    if (obj.get("max_size")) |s| {
        args.max_size = try arguments.integer(usize, s);
    }

    return args;
}
