// Copyright (c) 2025 QUANTUM ENCODING LTD
// Licensed under the MIT License.

//! trash_file tool implementation
//! Safely moves files to trash instead of permanent deletion

const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");
const arguments = @import("arguments.zig");
const security = @import("../security/mod.zig");
const beneath = security.beneath;

pub const TrashFileArgs = struct {
    path: []const u8,
};

/// Execute trash_file tool - moves file to trash/recycle bin
pub fn execute(
    allocator: std.mem.Allocator,
    sandbox: *security.Sandbox,
    args: TrashFileArgs,
    max_file_size: usize,
) !types.ToolOutput {
    _ = max_file_size;

    // Validate path is within sandbox
    const canonical_path = sandbox.validateRemovable(args.path) catch |err| {
        return types.ToolOutput.error_result(allocator, switch (err) {
            security.SandboxError.PathOutsideSandbox => "Path is outside the sandbox",
            security.SandboxError.PathNotWritable => "Path is not in a writable area",
            else => "Invalid path",
        });
    };
    defer allocator.free(canonical_path);

    const place = sandbox.files().place(canonical_path) catch |err| {
        return types.ToolOutput.error_result(allocator, beneath.message(err));
    };
    defer place.deinit();
    const what = beneath.info(place.dir, place.name()) orelse {
        return types.ToolOutput.error_result(allocator, "File does not exist - it may have already been deleted or moved to trash");
    };
    if (what.kind == .directory) return types.ToolOutput.error_result(allocator, "Path is a directory, not a file");

    // Move to trash based on platform
    const result = moveToTrash(allocator, &place);

    if (result) |trash_path| {
        defer allocator.free(trash_path);
        const msg = try std.fmt.allocPrint(allocator, "Moved to trash: {s}", .{trash_path});
        return types.ToolOutput{
            .success = true,
            .content = msg,
            .allocator = allocator,
        };
    } else |err| {
        const msg = switch (err) {
            error.TrashNotSupported => "Trash not supported on this platform",
            error.TrashFailed => "Failed to move file to trash",
            error.OutOfMemory => "Out of memory",
        };
        return types.ToolOutput.error_result(allocator, msg);
    }
}

const TrashError = error{
    TrashNotSupported,
    TrashFailed,
    OutOfMemory,
};

/// Move file to trash - platform specific
fn moveToTrash(allocator: std.mem.Allocator, place: *const beneath.Place) TrashError![]const u8 {
    return switch (builtin.os.tag) {
        .macos => moveToTrashMacOS(allocator, place),
        // The freedesktop.org place
        .linux => moveToTrashManual(allocator, place, "/.local/share/Trash/files"),
        else => error.TrashNotSupported,
    };
}

/// With the `trash` command where there is one, which gets the bare name in the open directory;
/// otherwise into ~/.Trash.
fn moveToTrashMacOS(allocator: std.mem.Allocator, place: *const beneath.Place) TrashError![]const u8 {
    // Behind ./ a name can't be an option.
    const arg = std.fmt.allocPrintSentinel(allocator, "./{s}", .{place.name()}, 0) catch return error.OutOfMemory;
    defer allocator.free(arg);
    const argv = [_:null]?[*:0]const u8{ "trash", arg.ptr };

    const pid = std.c.fork();
    if (pid == 0) {
        const none = std.c.open("/dev/null", .{ .ACCMODE = .WRONLY }, @as(std.c.mode_t, 0));
        _ = std.c.dup2(none, 1);
        _ = std.c.dup2(none, 2);
        if (std.c.fchdir(place.dir) == 0) _ = security.process.execvp("trash", &argv);
        std.c._exit(127);
    }
    if (pid > 0) {
        var status: c_int = 0;
        _ = std.c.waitpid(pid, &status, 0);
        if (status == 0) return std.fmt.allocPrint(allocator, "~/.Trash/{s}", .{place.name()}) catch error.OutOfMemory;
    }
    return moveToTrashManual(allocator, place, "/.Trash");
}

/// Moves the file into a directory of the user's home, under a name with the time that isn't
/// taken there.
fn moveToTrashManual(allocator: std.mem.Allocator, place: *const beneath.Place, suffix: []const u8) TrashError![]const u8 {
    const home = std.mem.span(std.c.getenv("HOME") orelse return error.TrashFailed);
    const dir_path = std.fmt.allocPrintSentinel(allocator, "{s}{s}", .{ home, suffix }, 0) catch return error.OutOfMemory;
    defer allocator.free(dir_path);
    for (home.len + 1..dir_path.len + 1) |i| {
        if (i < dir_path.len and dir_path[i] != '/') continue;
        const part = allocator.dupeSentinel(u8, dir_path[0..i], 0) catch return error.OutOfMemory;
        defer allocator.free(part);
        _ = std.c.mkdir(part, 0o700);
    }
    const dir = std.c.open(dir_path, .{ .DIRECTORY = true, .CLOEXEC = true });
    if (dir < 0) return error.TrashFailed;
    defer beneath.close(dir);

    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.REALTIME, &ts);
    for (0..100) |n| {
        const name = std.fmt.allocPrintSentinel(allocator, "{s}.{d}.{d}", .{ place.name(), ts.sec, n }, 0) catch return error.OutOfMemory;
        defer allocator.free(name);
        if (beneath.info(dir, name) != null) continue;
        if (std.c.renameat(place.dir, place.name(), dir, name) != 0) {
            if (std.c.errno(-1) != .XDEV) return error.TrashFailed;
            copyAndDelete(place, dir, name) catch return error.TrashFailed;
        }
        return std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_path, name }) catch error.OutOfMemory;
    }
    return error.TrashFailed;
}

/// Between filesystems. A link isn't copied: its content is that of another file.
fn copyAndDelete(place: *const beneath.Place, dir: c_int, name: [:0]const u8) beneath.Error!void {
    const from = try beneath.openToRead(place.dir, place.name());
    defer beneath.close(from);
    const to = try beneath.openToWrite(dir, name, true);
    defer beneath.close(to);
    errdefer _ = std.c.unlinkat(dir, name, 0);
    _ = try beneath.copy(from, to);
    if (std.c.unlinkat(place.dir, place.name(), 0) != 0) return error.WriteFailed;
}

/// Parse arguments from JSON
pub fn parseArgs(allocator: std.mem.Allocator, json_str: []const u8) !TrashFileArgs {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, json_str, .{}) catch {
        return error.InvalidArguments;
    };
    defer parsed.deinit();

    const obj = try arguments.object(parsed.value);

    const path = obj.get("path") orelse return error.InvalidArguments;

    return TrashFileArgs{
        .path = try allocator.dupe(u8, try arguments.string(path)),
    };
}
