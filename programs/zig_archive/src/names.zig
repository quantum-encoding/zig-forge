//! Names from an archive, before anything is made with them.

const std = @import("std");

pub const Error = error{
    /// Starts with a slash.
    Absolute,
    /// Has a component "..".
    Climbs,
    /// Has a NUL, where the system would cut it off.
    Nul,
    /// A component of more than 255 bytes, or more than `path_max` in all.
    TooLong,
};

pub const path_max = 4095;

/// The path below the target directory that a name stands for: without "." and empty
/// components, and without a slash at the end. "" is the target directory itself. What
/// would lead elsewhere is refused, not repaired.
pub fn clean(buf: *[path_max]u8, name: []const u8) Error![]u8 {
    if (std.mem.indexOfScalar(u8, name, 0) != null) return error.Nul;
    if (name.len > 0 and name[0] == '/') return error.Absolute;
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, name, '/');
    while (it.next()) |c| {
        if (std.mem.eql(u8, c, ".")) continue;
        if (std.mem.eql(u8, c, "..")) return error.Climbs;
        const slash = @intFromBool(n > 0);
        if (c.len > 255 or c.len + slash > buf.len - n) return error.TooLong;
        if (n > 0) buf[n] = '/';
        @memcpy(buf[n + slash ..][0..c.len], c);
        n += slash + c.len;
    }
    return buf[0..n];
}

/// Whether a symbolic link at `path`, a result of `clean`, stays below the target directory
/// when followed, provided that the directories of `path` are real ones. ".." may only stand
/// at the start: after a name it would lead out of whatever that name is a link to.
pub fn linkStays(path: []const u8, target: []const u8) bool {
    if (target.len == 0 or target.len > path_max or target[0] == '/') return false;
    if (std.mem.indexOfScalar(u8, target, 0) != null) return false;
    var depth = std.mem.count(u8, path, "/");
    var named = false;
    var it = std.mem.tokenizeScalar(u8, target, '/');
    while (it.next()) |c| {
        if (std.mem.eql(u8, c, ".")) continue;
        if (!std.mem.eql(u8, c, "..")) {
            named = true;
            continue;
        }
        if (named or depth == 0) return false;
        depth -= 1;
    }
    return true;
}

test clean {
    const t = std.testing;
    var b: [path_max]u8 = undefined;
    for ([_][2][]const u8{
        .{ "a/b", "a/b" }, .{ "./a//b/./c/", "a/b/c" }, .{ ".", "" }, .{ "./", "" }, .{ "", "" }, .{ "...", "..." }, .{ "a/..b", "a/..b" }, .{ "a\\..\\b", "a\\..\\b" },
    }) |x| try t.expectEqualStrings(x[1], try clean(&b, x[0]));
    for ([_][]const u8{ "..", "../a", "a/..", "a/../b", "./..", "a/b//../../../c" }) |x| try t.expectError(error.Climbs, clean(&b, x));
    try t.expectError(error.Absolute, clean(&b, "/etc/passwd"));
    try t.expectError(error.Absolute, clean(&b, "//a"));
    try t.expectError(error.Nul, clean(&b, "a\x00b"));
    try t.expectError(error.TooLong, clean(&b, &@as([256]u8, @splat('a'))));
    var long: [path_max + 1]u8 = @splat('a');
    var i: usize = 200;
    while (i < long.len) : (i += 200) long[i] = '/';
    try t.expectEqual(path_max, (try clean(&b, long[0..path_max])).len);
    try t.expectError(error.TooLong, clean(&b, &long));
}

test linkStays {
    const t = std.testing;
    for ([_][2][]const u8{ .{ "l", "a" }, .{ "a/l", "../b" }, .{ "a/b/l", "../../c/d" }, .{ "l", "./a/./b" }, .{ "a/l", ".." } }) |x| try t.expect(linkStays(x[0], x[1]));
    for ([_][2][]const u8{ .{ "l", "" }, .{ "l", "/a" }, .{ "l", ".." }, .{ "a/l", "../.." }, .{ "a/l", "b/../../.." }, .{ "a/l", "b/.." }, .{ "l", "a\x00b" }, .{ "l", ".//../a" } }) |x| try t.expect(!linkStays(x[0], x[1]));
}
