//! What the two programs share about their command lines.

const std = @import("std");
const secure = @import("secure.zig");
const c = std.c;

pub fn fail(comptime text: []const u8, args: anytype) noreturn {
    std.debug.print(text ++ "\n", args);
    std.process.exit(2);
}

/// The key in a file that only its owner may read.
pub fn keyFile(arena: std.mem.Allocator, path: []const u8) secure.Key {
    const name = arena.dupeSentinel(u8, path, 0) catch fail("out of memory", .{});
    const fd = c.open(name, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) fail("cannot read {s}", .{path});
    defer _ = c.close(fd);
    var st: c.Stat = undefined;
    if (comptime @import("builtin").os.tag == .linux) {
        const linux = std.os.linux;
        var sx: linux.Statx = undefined;
        if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .MODE = true }, &sx)) != .SUCCESS) fail("cannot read {s}", .{path});
        if (sx.mode & 0o077 != 0) fail("{s} can be read by others: chmod 600 it", .{path});
    } else {
        if (c.fstat(fd, &st) != 0) fail("cannot read {s}", .{path});
        if (st.mode & 0o077 != 0) fail("{s} can be read by others: chmod 600 it", .{path});
    }
    var text: [4096]u8 = undefined;
    defer std.crypto.secureZero(u8, &text);
    const n = c.read(fd, &text, text.len);
    if (n <= 0 or n == text.len) fail("{s} holds no key", .{path});
    return secure.keyFrom(text[0..@intCast(n)]) catch fail("the key in {s} is too short: 32 characters at least", .{path});
}
