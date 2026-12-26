// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! write_file tool implementation

const std = @import("std");
const types = @import("types.zig");
const arguments = @import("arguments.zig");
const security = @import("../security/mod.zig");
const beneath = security.beneath;

pub const WriteFileArgs = struct {
    path: []const u8,
    content: []const u8,
};

/// Execute write_file tool
pub fn execute(
    allocator: std.mem.Allocator,
    sandbox: *security.Sandbox,
    args: WriteFileArgs,
    max_file_size: u32,
) !types.ToolOutput {
    // Check content size
    if (args.content.len > max_file_size) {
        const msg = try std.fmt.allocPrint(allocator, "Content too large ({d} bytes, max {d})", .{ args.content.len, max_file_size });
        defer allocator.free(msg);
        return types.ToolOutput.error_result(allocator, msg);
    }

    // Validate path and ensure writable
    const canonical_path = sandbox.validateWritablePath(args.path) catch |err| {
        return types.ToolOutput.error_result(allocator, switch (err) {
            security.SandboxError.PathOutsideSandbox => "Path is outside the sandbox",
            security.SandboxError.PathNotWritable => "Path is not writable",
            else => "Invalid path",
        });
    };
    defer allocator.free(canonical_path);

    write(sandbox.files(), canonical_path, args.content) catch |err| {
        return types.ToolOutput.error_result(allocator, beneath.message(err));
    };

    const msg = try std.fmt.allocPrint(allocator, "Successfully wrote {d} bytes to {s}", .{ args.content.len, args.path });
    return types.ToolOutput{
        .success = true,
        .content = msg,
        .allocator = allocator,
    };
}

/// Makes the directories above the file too.
fn write(files: beneath.Root, path: []const u8, content: []const u8) beneath.Error!void {
    try files.makeDirectories(std.fs.path.dirname(path) orelse "/");
    const place = try files.place(path);
    defer place.deinit();
    const fd = try beneath.openToWrite(place.dir, place.name(), false);
    defer beneath.close(fd);
    try beneath.empty(fd);
    try beneath.writeAll(fd, content);
}

/// Parse arguments from JSON
pub fn parseArgs(allocator: std.mem.Allocator, json_str: []const u8) !WriteFileArgs {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json_str, .{}) catch {
        return error.InvalidArguments;
    };
    defer parsed.deinit();

    const obj = try arguments.object(parsed.value);

    const path = obj.get("path") orelse return error.InvalidArguments;
    const content = obj.get("content") orelse return error.InvalidArguments;

    return WriteFileArgs{
        .path = try allocator.dupe(u8, try arguments.string(path)),
        .content = try allocator.dupe(u8, try arguments.text(content)),
    };
}
