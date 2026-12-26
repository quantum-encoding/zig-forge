// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! mv tool implementation
//! In-process file/directory moving without spawning external processes

const std = @import("std");
const types = @import("types.zig");
const arguments = @import("arguments.zig");
const security = @import("../security/mod.zig");
const beneath = security.beneath;

pub const MvArgs = struct {
    source: []const u8,
    destination: []const u8,
    overwrite: bool = false,
    reason: ?[]const u8 = null,
};

/// Execute mv tool - in-process move/rename
pub fn execute(
    allocator: std.mem.Allocator,
    sandbox: *security.Sandbox,
    args: MvArgs,
) !types.ToolOutput {
    // Both paths must be writable (removing from source, creating at dest)
    const src_path = sandbox.validateRemovable(args.source) catch |err| {
        return types.ToolOutput.error_result(allocator, switch (err) {
            security.SandboxError.PathOutsideSandbox => "Source path is outside the sandbox",
            security.SandboxError.PathNotWritable => "Source path is not in a writable area, or holds a read-only path",
            else => "Invalid source path",
        });
    };
    defer allocator.free(src_path);

    const dst_path = sandbox.validateWritablePath(args.destination) catch |err| {
        return types.ToolOutput.error_result(allocator, switch (err) {
            security.SandboxError.PathOutsideSandbox => "Destination path is outside the sandbox",
            security.SandboxError.PathNotWritable => "Destination is not in a writable area",
            else => "Invalid destination path",
        });
    };
    defer allocator.free(dst_path);

    const across = move(sandbox.files(), src_path, dst_path, args.overwrite) catch |err| {
        return types.ToolOutput.error_result(allocator, switch (err) {
            error.Exists => "Destination already exists (use overwrite: true to replace)",
            error.Failed => "Cannot move (a directory only takes the place of an empty one, and only files move across filesystems)",
            else => |e| beneath.message(e),
        });
    };

    const result = try std.fmt.allocPrint(allocator, "Moved {s} -> {s}{s}", .{ src_path, dst_path, if (across) " (cross-filesystem)" else "" });
    return types.ToolOutput{
        .success = true,
        .content = result,
        .allocator = allocator,
    };
}

/// Whether the file went to another filesystem, which takes a copy.
fn move(files: beneath.Root, src: []const u8, dst: []const u8, overwrite: bool) (beneath.Error || error{Failed})!bool {
    const from = try files.place(src);
    defer from.deinit();
    const to = try files.place(dst);
    defer to.deinit();
    const moved = beneath.info(from.dir, from.name()) orelse return error.NotFound;
    if (!overwrite and beneath.info(to.dir, to.name()) != null) return error.Exists;

    if (std.c.renameat(from.dir, from.name(), to.dir, to.name()) == 0) return false;
    // A link's content is that of another file.
    if (std.c.errno(-1) != .XDEV or moved.kind != .file) return error.Failed;

    const in = try beneath.openToRead(from.dir, from.name());
    defer beneath.close(in);
    const out = try beneath.openToWrite(to.dir, to.name(), !overwrite);
    defer beneath.close(out);
    try beneath.empty(out);
    _ = try beneath.copy(in, out);
    if (std.c.unlinkat(from.dir, from.name(), 0) != 0) return error.Failed;
    return true;
}

/// Parse arguments from JSON
pub fn parseArgs(allocator: std.mem.Allocator, json_str: []const u8) !MvArgs {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json_str, .{}) catch {
        return error.InvalidArguments;
    };
    defer parsed.deinit();

    const obj = try arguments.object(parsed.value);

    const source = obj.get("source") orelse return error.InvalidArguments;
    const destination = obj.get("destination") orelse return error.InvalidArguments;

    return MvArgs{
        .source = try allocator.dupe(u8, try arguments.string(source)),
        .destination = try allocator.dupe(u8, try arguments.string(destination)),
        .overwrite = if (obj.get("overwrite")) |o| try arguments.boolean(o) else false,
        .reason = if (obj.get("reason")) |r| try allocator.dupe(u8, try arguments.string(r)) else null,
    };
}
