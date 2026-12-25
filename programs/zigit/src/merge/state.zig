//! A merge that waits for the user, in the files git keeps for it: either program can go on
//! with what the other began.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Oid = @import("../object/oid.zig").Oid;

const files = [_][]const u8{ "MERGE_HEAD", "MERGE_MSG", "MERGE_MODE", "AUTO_MERGE" };

pub fn begin(io: Io, git_dir: Dir, theirs: Oid, text: []const u8) !void {
    var hex: [41]u8 = undefined;
    theirs.toHex(hex[0..40]);
    hex[40] = '\n';
    try git_dir.writeFile(io, .{ .sub_path = "MERGE_MSG", .data = text });
    try git_dir.writeFile(io, .{ .sub_path = "MERGE_MODE", .data = "" });
    try git_dir.writeFile(io, .{ .sub_path = "MERGE_HEAD", .data = &hex });
}

pub fn end(io: Io, git_dir: Dir) !void {
    for (files) |f| git_dir.deleteFile(io, f) catch |e| switch (e) {
        error.FileNotFound => {},
        else => return e,
    };
}

pub fn under(io: Io, git_dir: Dir) bool {
    git_dir.access(io, "MERGE_HEAD", .{}) catch return false;
    return true;
}

/// The commits being merged in; none if there is no merge under way.
pub fn heads(gpa: std.mem.Allocator, io: Io, git_dir: Dir) ![]Oid {
    const text = git_dir.readFileAlloc(io, "MERGE_HEAD", gpa, .unlimited) catch |e| switch (e) {
        error.FileNotFound => return &.{},
        else => return e,
    };
    defer gpa.free(text);
    var out: std.ArrayList(Oid) = .empty;
    errdefer out.deinit(gpa);
    var it = std.mem.tokenizeAny(u8, text, "\r\n");
    while (it.next()) |line| {
        if (line.len != 40) return error.MalformedMergeHead;
        try out.append(gpa, try .fromHex(line));
    }
    return out.toOwnedSlice(gpa);
}

/// The message that waits, without the lines that are only for the user to read.
pub fn message(gpa: std.mem.Allocator, io: Io, git_dir: Dir) !?[]u8 {
    const text = git_dir.readFileAlloc(io, "MERGE_MSG", gpa, .unlimited) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return e,
    };
    defer gpa.free(text);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| if (!std.mem.startsWith(u8, line, "#")) {
        try out.appendSlice(gpa, std.mem.trimEnd(u8, line, " \t\r"));
        try out.append(gpa, '\n');
    };
    const body = std.mem.trim(u8, out.items, "\n");
    if (body.len == 0) return null;
    return try std.fmt.allocPrint(gpa, "{s}\n", .{body});
}
