// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! rm tool implementation
//! In-process file/directory removal without spawning external processes

const std = @import("std");
const types = @import("types.zig");
const arguments = @import("arguments.zig");
const security = @import("../security/mod.zig");
const beneath = security.beneath;

pub const RmArgs = struct {
    path: []const u8,
    recursive: bool = false,
    force: bool = false,
    reason: ?[]const u8 = null,
};

/// Execute rm tool - in-process file/directory removal
pub fn execute(
    allocator: std.mem.Allocator,
    sandbox: *security.Sandbox,
    args: RmArgs,
) !types.ToolOutput {
    // Validate path is writable within sandbox
    const canonical_path = sandbox.validateRemovable(args.path) catch |err| {
        return types.ToolOutput.error_result(allocator, switch (err) {
            security.SandboxError.PathOutsideSandbox => "Path is outside the sandbox",
            security.SandboxError.PathNotWritable => "Path is not in a writable area, or holds a read-only path",
            else => "Invalid path",
        });
    };
    defer allocator.free(canonical_path);

    // Safety: refuse to remove sandbox root
    const sandbox_root = sandbox.validatePath(".") catch {
        return types.ToolOutput.error_result(allocator, "Cannot resolve sandbox root");
    };
    defer allocator.free(sandbox_root);

    if (std.mem.eql(u8, canonical_path, sandbox_root)) {
        return types.ToolOutput.error_result(allocator, "Refusing to remove sandbox root directory");
    }

    var removed: usize = 0;
    remove(sandbox.files(), canonical_path, args.recursive, &removed) catch |err| {
        if (err == error.NotFound and args.force and removed == 0) {
            return types.ToolOutput.success_result(allocator, "Nothing to remove");
        }
        if (removed == 0) return types.ToolOutput.error_result(allocator, switch (err) {
            error.NotFound => "File does not exist",
            error.IsDirectory => "Cannot remove directory without recursive flag",
            else => "Failed to remove",
        });
        const msg = try std.fmt.allocPrint(allocator, "Failed to remove directory (removed {d} items before the error)", .{removed});
        defer allocator.free(msg);
        return types.ToolOutput.error_result(allocator, msg);
    };

    const result = if (removed == 1)
        try std.fmt.allocPrint(allocator, "Removed: {s}", .{canonical_path})
    else
        try std.fmt.allocPrint(allocator, "Removed directory and {d} items: {s}", .{ removed - 1, canonical_path });
    return types.ToolOutput{
        .success = true,
        .content = result,
        .allocator = allocator,
    };
}

const Error = beneath.Error || error{Failed};

fn remove(files: beneath.Root, path: []const u8, recursive: bool, removed: *usize) Error!void {
    const place = try files.place(path);
    defer place.deinit();
    const what = beneath.info(place.dir, place.name()) orelse return error.NotFound;
    if (what.kind == .directory and !recursive) return error.IsDirectory;
    try removeAt(place.dir, place.name(), what.kind, removed, 0);
}

/// A link goes itself, and what it points to stays.
fn removeAt(dir: c_int, name: [:0]const u8, kind: beneath.Kind, removed: *usize, depth: u32) Error!void {
    if (depth > 20 or removed.* > 10000) return error.Failed; // Safety cap
    if (kind == .directory) {
        const names = try beneath.Names.at(dir, name);
        defer names.deinit();
        while (names.next()) |n| {
            const what = beneath.info(names.fd, n) orelse return error.Failed;
            try removeAt(names.fd, n, what.kind, removed, depth + 1);
        }
    }
    if (std.c.unlinkat(dir, name, if (kind == .directory) std.c.AT.REMOVEDIR else 0) != 0) return error.Failed;
    removed.* += 1;
}

/// Parse arguments from JSON
pub fn parseArgs(allocator: std.mem.Allocator, json_str: []const u8) !RmArgs {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json_str, .{}) catch {
        return error.InvalidArguments;
    };
    defer parsed.deinit();

    const obj = try arguments.object(parsed.value);

    const path = obj.get("path") orelse return error.InvalidArguments;

    return RmArgs{
        .path = try allocator.dupe(u8, try arguments.string(path)),
        .recursive = if (obj.get("recursive")) |r| try arguments.boolean(r) else false,
        .force = if (obj.get("force")) |f| try arguments.boolean(f) else false,
        .reason = if (obj.get("reason")) |r| try allocator.dupe(u8, try arguments.string(r)) else null,
    };
}
