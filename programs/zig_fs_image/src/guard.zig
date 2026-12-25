//! What must never be written to: anything but a regular file, and a file that is in use as
//! a disk. A mounted image is always behind a loop device (or is itself the kernel's open
//! file), so a loop device on it is refused whether or not it is mounted.

const std = @import("std");
const builtin = @import("builtin");

/// Why the file must not be modified, or null if it may be.
pub fn refusal(arena: std.mem.Allocator, io: std.Io, path: []const u8) !?[]const u8 {
    const cwd = std.Io.Dir.cwd();
    const st = cwd.statFile(io, path, .{}) catch |e| return @errorName(e);
    if (st.kind != .file) return "not a regular file; zfsimg only writes to images";
    if (builtin.os.tag != .linux) return null;
    const real = cwd.realPathFileAlloc(io, path, arena) catch |e| return @errorName(e);
    var dir = cwd.openDir(io, "/sys/block", .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch return "cannot tell whether it is in use") |e| {
        if (!std.mem.startsWith(u8, e.name, "loop")) continue;
        const name = try std.fmt.allocPrint(arena, "{s}/loop/backing_file", .{e.name});
        const text = dir.readFileAlloc(io, name, arena, .limited(8192)) catch continue;
        const backing = std.mem.trimEnd(u8, text, "\n");
        if (std.mem.eql(u8, backing, real)) return "in use by a loop device; it may be mounted";
        // The same file under another name (a hard link, a bind mount).
        const other = cwd.statFile(io, backing, .{}) catch continue;
        if (other.inode == st.inode and other.size == st.size) return "in use by a loop device; it may be mounted";
    }
    return null;
}
