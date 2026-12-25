//! Lines as of `ls -l`.

const std = @import("std");
const sftp = @import("sftp.zig");

const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

/// With numbers for user and group, and the time in UTC. Cut off if `buf` is too short.
pub fn line(buf: []u8, name: []const u8, a: sftp.Attrs, links: u64) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    write(&w, name, a, links) catch {};
    return w.buffered();
}

fn write(w: *std.Io.Writer, name: []const u8, a: sftp.Attrs, links: u64) !void {
    try w.writeAll(&mode(a.permissions orelse 0));
    if (a.owner) |o| {
        try w.print(" {d: >4} {d: <8} {d: <8}", .{ links, o.user, o.group });
    } else try w.print(" {d: >4} ?        ?       ", .{links});
    try w.print(" {d: >8} ", .{a.size orelse 0});
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = if (a.times) |t| t.modification else 0 };
    const day = epoch.getEpochDay().calculateYearDay();
    const month = day.calculateMonthDay();
    try w.print("{s} {d: >2} {d} {s}", .{ months[month.month.numeric() - 1], month.day_index + 1, day.year, name });
}

pub fn mode(m: u32) [10]u8 {
    var out: [10]u8 = "?rwxrwxrwx".*;
    out[0] = switch (m & 0o170000) {
        0o100000 => '-',
        0o040000 => 'd',
        0o120000 => 'l',
        0o020000 => 'c',
        0o060000 => 'b',
        0o010000 => 'p',
        0o140000 => 's',
        else => '?',
    };
    for (out[1..], 0..) |*c, i| if (m >> @intCast(8 - i) & 1 == 0) {
        c.* = '-';
    };
    for ([_]struct { u32, usize, u8 }{ .{ 0o4000, 3, 's' }, .{ 0o2000, 6, 's' }, .{ 0o1000, 9, 't' } }) |s| if (m & s[0] != 0) {
        out[s[1]] = if (out[s[1]] == 'x') s[2] else std.ascii.toUpper(s[2]);
    };
    return out;
}
