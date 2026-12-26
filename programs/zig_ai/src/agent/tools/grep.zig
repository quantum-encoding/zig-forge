// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! grep tool implementation
//! In-process pattern matching without spawning external processes

const std = @import("std");
const types = @import("types.zig");
const arguments = @import("arguments.zig");
const security = @import("../security/mod.zig");
const beneath = security.beneath;

pub const GrepArgs = struct {
    pattern: []const u8,
    path: []const u8 = ".",
    recursive: bool = true,
    ignore_case: bool = false,
    invert_match: bool = false,
    context_lines: u32 = 0,
    max_matches: u32 = 100,
    include_pattern: ?[]const u8 = null,
};

const Match = struct {
    file: []const u8,
    line_num: usize,
    content: []const u8,
    is_context: bool = false,
};

/// Execute grep tool - in-process pattern matching
pub fn execute(
    allocator: std.mem.Allocator,
    sandbox: *security.Sandbox,
    args: GrepArgs,
) !types.ToolOutput {
    // Validate path is within sandbox
    const canonical_path = sandbox.validatePath(args.path) catch |err| {
        return types.ToolOutput.error_result(allocator, switch (err) {
            security.SandboxError.PathOutsideSandbox => "Path is outside the sandbox",
            else => "Invalid path",
        });
    };
    defer allocator.free(canonical_path);

    var found = Found{};
    defer {
        for (found.matches.items) |m| {
            allocator.free(m.file);
            allocator.free(m.content);
        }
        found.matches.deinit(allocator);
    }

    const files = sandbox.files();
    if (beneath.Names.of(files, canonical_path)) |names| {
        defer names.deinit();
        try searchDirectory(allocator, sandbox, names, canonical_path, args, &found, 0);
    } else |_| {
        const content = files.readFile(allocator, canonical_path, types.max_searched_file) catch |err| {
            return types.ToolOutput.error_result(allocator, beneath.message(err));
        };
        defer allocator.free(content);
        try searchContent(allocator, canonical_path, content, args, &found);
    }

    return formatOutput(allocator, found);
}

const Found = struct {
    matches: std.ArrayListUnmanaged(Match) = .empty,
    bytes: usize = 0,
    /// There was no room for a line.
    cut: bool = false,

    fn full(self: *const Found, args: GrepArgs) bool {
        return self.cut or self.matches.items.len >= args.max_matches;
    }

    fn add(self: *Found, allocator: std.mem.Allocator, file: []const u8, line_num: usize, line: []const u8, is_context: bool) !void {
        if (self.cut) return;
        // With the numbers and marks around them.
        const size = file.len + @min(line.len, types.max_line) + 64;
        if (self.bytes + size > types.max_search_output) {
            self.cut = true;
            return;
        }
        const name = try allocator.dupe(u8, file);
        errdefer allocator.free(name);
        const content = try types.shortLine(allocator, line);
        errdefer allocator.free(content);
        try self.matches.append(allocator, .{ .file = name, .line_num = line_num, .content = content, .is_context = is_context });
        self.bytes += size;
    }
};

fn searchDirectory(
    allocator: std.mem.Allocator,
    sandbox: *security.Sandbox,
    names: beneath.Names,
    dir_path: []const u8,
    args: GrepArgs,
    found: *Found,
    depth: u32,
) !void {
    if (depth > 20) return;

    while (names.next()) |name| {
        if (found.full(args)) return;
        if (name[0] == '.') continue; // Skip hidden files

        const what = beneath.info(names.fd, name) orelse continue;
        const full_path = try std.fs.path.join(allocator, &.{ dir_path, name });
        defer allocator.free(full_path);

        if (what.kind == .directory) {
            if (!args.recursive) continue;
            const below = beneath.Names.at(names.fd, name) catch continue;
            defer below.deinit();
            try searchDirectory(allocator, sandbox, below, full_path, args, found, depth + 1);
            continue;
        }
        if (args.include_pattern) |pattern| {
            if (!matchGlob(name, pattern)) continue;
        }
        const content = (try types.searchable(allocator, sandbox, names.fd, name, what.kind, full_path)) orelse continue;
        defer allocator.free(content);
        try searchContent(allocator, full_path, content, args, found);
    }
}

fn searchContent(
    allocator: std.mem.Allocator,
    file_path: []const u8,
    content: []const u8,
    args: GrepArgs,
    found: *Found,
) !void {
    // Skip binary files
    if (std.mem.indexOfScalar(u8, content[0..@min(content.len, 8192)], 0) != null) return;

    // Prepare pattern for matching
    var pattern_lower: ?[]u8 = null;
    defer if (pattern_lower) |p| allocator.free(p);
    if (args.ignore_case) {
        pattern_lower = try allocator.alloc(u8, args.pattern.len);
        for (args.pattern, 0..) |c, i| {
            pattern_lower.?[i] = std.ascii.toLower(c);
        }
    }

    // Split into lines and search
    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    defer lines.deinit(allocator);

    var line_start: usize = 0;
    for (content, 0..) |c, i| {
        if (c == '\n') {
            try lines.append(allocator, content[line_start..i]);
            line_start = i + 1;
        }
    }
    if (line_start < content.len) {
        try lines.append(allocator, content[line_start..]);
    }

    // Find matches
    for (lines.items, 0..) |line, line_idx| {
        if (found.full(args)) break;

        const match_found = if (args.ignore_case)
            containsIgnoreCase(line, pattern_lower.?)
        else
            std.mem.indexOf(u8, line, args.pattern) != null;

        const should_include = if (args.invert_match) !match_found else match_found;

        if (should_include) {
            // Add context lines before
            if (args.context_lines > 0) {
                const start = if (line_idx > args.context_lines) line_idx - args.context_lines else 0;
                for (start..line_idx) |ctx_idx| {
                    if (found.full(args)) break;
                    try found.add(allocator, file_path, ctx_idx + 1, lines.items[ctx_idx], true);
                }
            }

            // Add matching line
            try found.add(allocator, file_path, line_idx + 1, line, false);

            // Add context lines after
            if (args.context_lines > 0) {
                const end = @min(line_idx + args.context_lines + 1, lines.items.len);
                for ((line_idx + 1)..end) |ctx_idx| {
                    if (found.full(args)) break;
                    try found.add(allocator, file_path, ctx_idx + 1, lines.items[ctx_idx], true);
                }
            }
        }
    }
}

fn containsIgnoreCase(haystack: []const u8, needle_lower: []const u8) bool {
    if (needle_lower.len > haystack.len) return false;
    if (needle_lower.len == 0) return true;

    var i: usize = 0;
    while (i <= haystack.len - needle_lower.len) : (i += 1) {
        var match = true;
        for (needle_lower, 0..) |nc, j| {
            if (std.ascii.toLower(haystack[i + j]) != nc) {
                match = false;
                break;
            }
        }
        if (match) return true;
    }
    return false;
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

fn formatOutput(allocator: std.mem.Allocator, found: Found) !types.ToolOutput {
    if (found.matches.items.len == 0) return types.ToolOutput.success_result(allocator, "No matches found");

    var result: std.ArrayListUnmanaged(u8) = .empty;
    errdefer result.deinit(allocator);

    for (found.matches.items) |m| {
        const mark: u8 = if (m.is_context) '-' else ':';
        try result.print(allocator, "{s}{c}{d}{c}{s}\n", .{ m.file, mark, m.line_num, mark, m.content });
    }
    if (found.cut) try result.appendSlice(allocator, types.cut_note);

    return types.ToolOutput{
        .success = true,
        .content = try result.toOwnedSlice(allocator),
        .allocator = allocator,
    };
}

/// Parse arguments from JSON
pub fn parseArgs(allocator: std.mem.Allocator, json_str: []const u8) !GrepArgs {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json_str, .{}) catch {
        return error.InvalidArguments;
    };
    defer parsed.deinit();

    const obj = try arguments.object(parsed.value);

    const pattern = obj.get("pattern") orelse return error.InvalidArguments;

    return GrepArgs{
        .pattern = try allocator.dupe(u8, try arguments.string(pattern)),
        .path = if (obj.get("path")) |p| try allocator.dupe(u8, try arguments.string(p)) else try allocator.dupe(u8, "."),
        .recursive = if (obj.get("recursive")) |r| try arguments.boolean(r) else true,
        .ignore_case = if (obj.get("ignore_case")) |i| try arguments.boolean(i) else false,
        .invert_match = if (obj.get("invert_match")) |i| try arguments.boolean(i) else false,
        .context_lines = if (obj.get("context_lines")) |c| try arguments.integer(u32, c) else 0,
        .max_matches = if (obj.get("max_matches")) |m| try arguments.integer(u32, m) else 100,
        .include_pattern = if (obj.get("include_pattern")) |p| try allocator.dupe(u8, try arguments.string(p)) else null,
    };
}
