//! Names from strangers. A path that is not plainly a path below the target directory is
//! refused, never repaired: a repaired name can collide with another one.

const std = @import("std");
const limits = @import("limits.zig");

pub const Error = error{ UnsafePath, PathTooLong, OutOfMemory };

/// One name: valid UTF-8 without control characters, separators, "." and "..".
pub fn checkComponent(name: []const u8) error{ UnsafePath, PathTooLong }!void {
    if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.UnsafePath;
    if (name.len > limits.max_component) return error.PathTooLong;
    var it = (std.unicode.Utf8View.init(name) catch return error.UnsafePath).iterator();
    while (it.nextCodepoint()) |c| switch (c) {
        0...0x1f, 0x7f...0x9f, '/', '\\' => return error.UnsafePath,
        // Marks that reorder or hide what follows them on a terminal.
        0x061c, 0x200b...0x200f, 0x2028...0x202e, 0x2060...0x2069, 0xfeff => return error.UnsafePath,
        else => {},
    };
}

pub fn join(arena: std.mem.Allocator, names: []const []const u8) Error![]const u8 {
    var length: usize = names.len - 1;
    for (names) |n| {
        try checkComponent(n);
        length += n.len;
    }
    if (length > limits.max_path) return error.PathTooLong;
    return std.mem.join(arena, "/", names);
}

/// A joined path, component by component.
pub fn check(joined: []const u8) error{ UnsafePath, PathTooLong }!void {
    if (joined.len > limits.max_path) return error.PathTooLong;
    var it = std.mem.splitScalar(u8, joined, '/');
    var depth: usize = 0;
    while (it.next()) |name| : (depth += 1) {
        if (depth == limits.max_path_depth) return error.PathTooLong;
        try checkComponent(name);
    }
}

/// The order of a file tree: directory by directory, names by their bytes.
pub fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    const n = @min(a.len, b.len);
    for (a[0..n], b[0..n]) |x, y| {
        if (x == y) continue;
        if (x == '/') return true;
        if (y == '/') return false;
        return x < y;
    }
    return a.len < b.len;
}
