// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! touch tool implementation
//! In-process file creation/timestamp update without spawning external processes

const std = @import("std");
const types = @import("types.zig");
const arguments = @import("arguments.zig");
const security = @import("../security/mod.zig");
const beneath = security.beneath;

pub const TouchArgs = struct {
    path: []const u8,
    reason: ?[]const u8 = null,
};

/// Execute touch tool - create file or update timestamp
pub fn execute(
    allocator: std.mem.Allocator,
    sandbox: *security.Sandbox,
    args: TouchArgs,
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

    touch(sandbox.files(), canonical_path) catch |err| {
        return types.ToolOutput.error_result(allocator, beneath.message(err));
    };

    const result = try std.fmt.allocPrint(allocator, "Touched: {s}", .{canonical_path});
    return types.ToolOutput{
        .success = true,
        .content = result,
        .allocator = allocator,
    };
}

fn touch(files: beneath.Root, path: []const u8) beneath.Error!void {
    const place = try files.place(path);
    defer place.deinit();
    const fd = try beneath.openToWrite(place.dir, place.name(), false);
    defer beneath.close(fd);
    // Null means the present time.
    if (futimens(fd, null) != 0) return error.WriteFailed;
}

extern "c" fn futimens(fd: c_int, times: ?*const [2]std.c.timespec) c_int;

/// Parse arguments from JSON
pub fn parseArgs(allocator: std.mem.Allocator, json_str: []const u8) !TouchArgs {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json_str, .{}) catch {
        return error.InvalidArguments;
    };
    defer parsed.deinit();

    const obj = try arguments.object(parsed.value);

    const path = obj.get("path") orelse return error.InvalidArguments;

    return TouchArgs{
        .path = try allocator.dupe(u8, try arguments.string(path)),
        .reason = if (obj.get("reason")) |r| try allocator.dupe(u8, try arguments.string(r)) else null,
    };
}
