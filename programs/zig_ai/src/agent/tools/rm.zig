// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! rm tool implementation
//! In-process file/directory removal without spawning external processes

const std = @import("std");
const types = @import("types.zig");
const arguments = @import("arguments.zig");
const security = @import("../security/mod.zig");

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

    // Check if target exists and its type
    const path_z = try allocator.allocSentinel(u8, canonical_path.len, 0);
    defer allocator.free(path_z);
    @memcpy(path_z, canonical_path);

    const is_dir = !security.isLink(path_z.ptr) and isDirectory(path_z.ptr);

    if (is_dir) {
        if (!args.recursive) {
            return types.ToolOutput.error_result(allocator, "Cannot remove directory without recursive flag");
        }

        var removed: usize = 0;
        removeDirectoryRecursive(allocator, canonical_path, &removed, 0) catch |err| {
            const msg = try std.fmt.allocPrint(allocator, "Failed to remove directory (removed {d} items before error: {any})", .{ removed, err });
            return types.ToolOutput{
                .success = false,
                .content = try allocator.dupe(u8, ""),
                .error_message = msg,
                .allocator = allocator,
            };
        };

        const result = try std.fmt.allocPrint(allocator, "Removed directory and {d} items: {s}", .{ removed, canonical_path });
        return types.ToolOutput{
            .success = true,
            .content = result,
            .allocator = allocator,
        };
    } else {
        if (std.c.unlink(path_z.ptr) != 0 and !args.force) {
            return types.ToolOutput.error_result(allocator, if (std.c.errno(-1) == .NOENT) "File does not exist" else "Failed to remove file");
        }

        const result = try std.fmt.allocPrint(allocator, "Removed: {s}", .{canonical_path});
        return types.ToolOutput{
            .success = true,
            .content = result,
            .allocator = allocator,
        };
    }
}

fn isDirectory(path: [*:0]const u8) bool {
    const dir = std.c.opendir(path) orelse return false;
    _ = std.c.closedir(dir);
    return true;
}

fn removeDirectoryRecursive(
    allocator: std.mem.Allocator,
    dir_path: []const u8,
    removed: *usize,
    depth: u32,
) !void {
    if (depth > 20) return error.ExecutionFailed;
    if (removed.* > 10000) return error.ExecutionFailed; // Safety cap

    const dir_z = try allocator.allocSentinel(u8, dir_path.len, 0);
    defer allocator.free(dir_z);
    @memcpy(dir_z, dir_path);

    const dir = std.c.opendir(dir_z.ptr) orelse return error.ExecutionFailed;
    defer _ = std.c.closedir(dir);

    while (std.c.readdir(dir)) |entry| {
        if (removed.* > 10000) return error.ExecutionFailed;

        const name = std.mem.span(@as([*:0]const u8, @ptrCast(&entry.name)));
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;

        const full_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_path, name });
        defer allocator.free(full_path);

        const fp_z = try allocator.allocSentinel(u8, full_path.len, 0);
        defer allocator.free(fp_z);
        @memcpy(fp_z, full_path);

        if (!security.isLink(fp_z.ptr) and isDirectory(fp_z.ptr)) {
            try removeDirectoryRecursive(allocator, full_path, removed, depth + 1);
        } else {
            if (std.c.unlink(fp_z.ptr) != 0) return error.ExecutionFailed;
            removed.* += 1;
        }
    }

    // Remove the now-empty directory
    if (std.c.rmdir(dir_z.ptr) != 0) return error.ExecutionFailed;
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
