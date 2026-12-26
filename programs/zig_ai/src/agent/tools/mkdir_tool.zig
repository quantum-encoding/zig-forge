// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! mkdir tool implementation
//! In-process directory creation without spawning external processes

const std = @import("std");
const types = @import("types.zig");
const arguments = @import("arguments.zig");
const security = @import("../security/mod.zig");
const beneath = security.beneath;

pub const MkdirArgs = struct {
    path: []const u8,
    parents: bool = false,
    reason: ?[]const u8 = null,
};

/// Execute mkdir tool - in-process directory creation
pub fn execute(
    allocator: std.mem.Allocator,
    sandbox: *security.Sandbox,
    args: MkdirArgs,
) !types.ToolOutput {
    // Validate path is writable
    const canonical_path = sandbox.validateWritablePath(args.path) catch |err| {
        return types.ToolOutput.error_result(allocator, switch (err) {
            security.SandboxError.PathOutsideSandbox => "Path is outside the sandbox",
            security.SandboxError.PathNotWritable => "Path is not in a writable area",
            else => "Invalid path",
        });
    };
    defer allocator.free(canonical_path);

    const files = sandbox.files();
    if (args.parents) {
        files.makeDirectories(canonical_path) catch {
            return types.ToolOutput.error_result(allocator, "Failed to create directory");
        };
    } else {
        const place = files.place(canonical_path) catch {
            return types.ToolOutput.error_result(allocator, "Failed to create directory (parent may not exist, use parents: true)");
        };
        defer place.deinit();
        if (std.c.mkdirat(place.dir, place.name(), 0o755) != 0) {
            const there = beneath.info(place.dir, place.name()) != null;
            return types.ToolOutput.error_result(allocator, if (there) "Path already exists" else "Failed to create directory");
        }
    }

    const result = try std.fmt.allocPrint(allocator, "Created directory: {s}", .{canonical_path});
    return types.ToolOutput{
        .success = true,
        .content = result,
        .allocator = allocator,
    };
}

/// Parse arguments from JSON
pub fn parseArgs(allocator: std.mem.Allocator, json_str: []const u8) !MkdirArgs {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json_str, .{}) catch {
        return error.InvalidArguments;
    };
    defer parsed.deinit();

    const obj = try arguments.object(parsed.value);

    const path = obj.get("path") orelse return error.InvalidArguments;

    return MkdirArgs{
        .path = try allocator.dupe(u8, try arguments.string(path)),
        .parents = if (obj.get("parents")) |p| try arguments.boolean(p) else false,
        .reason = if (obj.get("reason")) |r| try allocator.dupe(u8, try arguments.string(r)) else null,
    };
}
