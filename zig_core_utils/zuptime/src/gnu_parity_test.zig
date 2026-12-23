//! Tests of zuptime. audit/cases/zuptime.t compares it with procps uptime on Linux, also
//! for running times from a minute to a decade.

const std = @import("std");
const exe: []const u8 = @import("build_options").zuptime_exe;
const io = std.testing.io;
const gpa = std.testing.allocator;

fn output(option: ?[]const u8) ![]u8 {
    const r = try std.process.run(gpa, io, .{ .argv = if (option) |o| &.{ exe, o } else &.{exe} });
    defer gpa.free(r.stderr);
    errdefer gpa.free(r.stdout);
    try std.testing.expectEqual(0, r.term.exited);
    try std.testing.expectEqualStrings("", r.stderr);
    return r.stdout;
}

test "the forms of procps" {
    const a = try output(null);
    defer gpa.free(a);
    // " 18:01:29 up  3:36,  6 users,  load average: 12.11, 11.45, 9.92"
    try std.testing.expect(a[0] == ' ' and a[3] == ':' and a[6] == ':');
    try std.testing.expectEqualStrings(" up ", a[9..13]);
    const load = std.mem.indexOf(u8, a, ",  load average: ").?;
    try std.testing.expect(std.mem.indexOf(u8, a[0..load], " user") != null);
    try std.testing.expectEqual(2, std.mem.count(u8, a[load + 17 ..], ", "));

    const p = try output("-p");
    defer gpa.free(p);
    try std.testing.expect(std.mem.startsWith(u8, p, "up ") and std.mem.indexOf(u8, p, " minute") != null);
    const s = try output("-s");
    defer gpa.free(s);
    // "2026-12-23 14:25:18"
    try std.testing.expect(s.len == 20 and s[4] == '-' and s[10] == ' ' and s[16] == ':');
}

test "mistakes" {
    const r = try std.process.run(gpa, io, .{ .argv = &.{ exe, "operand" } });
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    try std.testing.expectEqual(1, r.term.exited);
    try std.testing.expectEqualStrings("", r.stdout);
    try std.testing.expect(std.mem.indexOf(u8, r.stderr, "Usage:") != null);
}
