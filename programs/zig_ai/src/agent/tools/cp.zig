// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! cp tool implementation
//! In-process file copying without spawning external processes

const std = @import("std");
const types = @import("types.zig");
const arguments = @import("arguments.zig");
const security = @import("../security/mod.zig");
const beneath = security.beneath;

pub const CpArgs = struct {
    source: []const u8,
    destination: []const u8,
    overwrite: bool = false,
    reason: ?[]const u8 = null,
};

/// Execute cp tool - in-process file copying
pub fn execute(
    allocator: std.mem.Allocator,
    sandbox: *security.Sandbox,
    args: CpArgs,
) !types.ToolOutput {
    // Validate source path is readable within sandbox
    const src_path = sandbox.validatePath(args.source) catch |err| {
        return types.ToolOutput.error_result(allocator, switch (err) {
            security.SandboxError.PathOutsideSandbox => "Source path is outside the sandbox",
            else => "Invalid source path",
        });
    };
    defer allocator.free(src_path);

    // Validate destination path is writable
    const dst_path = sandbox.validateWritablePath(args.destination) catch |err| {
        return types.ToolOutput.error_result(allocator, switch (err) {
            security.SandboxError.PathOutsideSandbox => "Destination path is outside the sandbox",
            security.SandboxError.PathNotWritable => "Destination is not in a writable area",
            else => "Invalid destination path",
        });
    };
    defer allocator.free(dst_path);

    if (std.mem.eql(u8, src_path, dst_path)) {
        return types.ToolOutput.error_result(allocator, "Source and destination are the same file");
    }

    const total_bytes = copyFile(sandbox.files(), src_path, dst_path, args.overwrite) catch |err| {
        return types.ToolOutput.error_result(allocator, switch (err) {
            error.Exists => "Destination already exists (use overwrite: true to replace)",
            error.SameFile => "Source and destination are the same file",
            else => |e| beneath.message(e),
        });
    };

    const result = try std.fmt.allocPrint(allocator, "Copied {s} -> {s} ({d} bytes)", .{ src_path, dst_path, total_bytes });
    return types.ToolOutput{
        .success = true,
        .content = result,
        .allocator = allocator,
    };
}

fn copyFile(files: beneath.Root, src: []const u8, dst: []const u8, overwrite: bool) (beneath.Error || error{SameFile})!usize {
    const from_place = try files.place(src);
    defer from_place.deinit();
    const from = try beneath.openToRead(from_place.dir, from_place.name());
    defer beneath.close(from);

    const to_place = try files.place(dst);
    defer to_place.deinit();
    const to = try beneath.openToWrite(to_place.dir, to_place.name(), !overwrite);
    defer beneath.close(to);

    // Under two names it can be one file, and emptying the one would empty the other.
    const a = beneath.info(from, "") orelse return error.ReadFailed;
    const b = beneath.info(to, "") orelse return error.WriteFailed;
    if (a.same(b)) return error.SameFile;
    try beneath.empty(to);
    return beneath.copy(from, to);
}

/// Parse arguments from JSON
pub fn parseArgs(allocator: std.mem.Allocator, json_str: []const u8) !CpArgs {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json_str, .{}) catch {
        return error.InvalidArguments;
    };
    defer parsed.deinit();

    const obj = try arguments.object(parsed.value);

    const source = obj.get("source") orelse return error.InvalidArguments;
    const destination = obj.get("destination") orelse return error.InvalidArguments;

    return CpArgs{
        .source = try allocator.dupe(u8, try arguments.string(source)),
        .destination = try allocator.dupe(u8, try arguments.string(destination)),
        .overwrite = if (obj.get("overwrite")) |o| try arguments.boolean(o) else false,
        .reason = if (obj.get("reason")) |r| try allocator.dupe(u8, try arguments.string(r)) else null,
    };
}
