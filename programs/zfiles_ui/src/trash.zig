//! The trash, as the FreeDesktop.org Trash specification 1.0 has it, so that other programs find
//! what this one put there: `files/NAME`, and `info/NAME.trashinfo` that says where it was.

const std = @import("std");

pub const suffix = ".trashinfo";

/// Longest path a record is written or read for.
pub const max_path = 4096;
/// A record of the longest path, every byte of it escaped.
pub const max_record = 3 * max_path + 128;

/// The record for a file that was at `path`. `when` is local time, as `YYYY-MM-DDThh:mm:ss`.
pub fn record(buf: []u8, path: []const u8, when: []const u8) error{TooLong}![]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    write(&w, path, when) catch return error.TooLong;
    return buf[0..w.end];
}

fn write(w: *std.Io.Writer, path: []const u8, when: []const u8) !void {
    try w.writeAll("[Trash Info]\nPath=");
    // As in the path of a URL (RFC 2396, section 2): what is not unreserved is escaped.
    for (path) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.', '!', '~', '*', '\'', '(', ')', '/' => try w.writeByte(c),
        else => try w.print("%{X:0>2}", .{c}),
    };
    try w.print("\nDeletionDate={s}\n", .{when});
}

/// Where the file was, into `buf`. Null: this is no record, or not one of an absolute path. The
/// first `Path` counts, as the specification has it.
pub fn origin(buf: *[max_path]u8, text: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    if (!std.mem.eql(u8, std.mem.trimEnd(u8, lines.first(), "\r "), "[Trash Info]")) return null;
    while (lines.next()) |l| {
        if (std.mem.startsWith(u8, l, "[")) return null;
        if (!std.mem.startsWith(u8, l, "Path=")) continue;
        const s = std.mem.trimEnd(u8, l["Path=".len..], "\r");
        var n: usize = 0;
        var i: usize = 0;
        while (i < s.len) : (n += 1) {
            if (n == buf.len) return null;
            if (s[i] != '%') {
                buf[n] = s[i];
                i += 1;
                continue;
            }
            if (i + 3 > s.len) return null;
            buf[n] = std.fmt.parseInt(u8, s[i + 1 ..][0..2], 16) catch return null;
            if (buf[n] == 0) return null;
            i += 3;
        }
        const path = buf[0..n];
        // One that climbs out of where it says it was is not to be followed.
        if (n < 2 or path[0] != '/') return null;
        var parts = std.mem.splitScalar(u8, path[1..], '/');
        while (parts.next()) |p| if (p.len == 0 or std.mem.eql(u8, p, ".") or std.mem.eql(u8, p, "..")) return null;
        return path;
    }
    return null;
}
