//! Tests of what zpkill refuses: none of these commands reaches the point of
//! choosing a process. Even so, run them only on a disposable machine, as a fault
//! would signal processes. audit/cases/zpkill.t compares with the real pkill.

const std = @import("std");
const exe = @import("build_options").zpkill_exe;

test "a doubtful command is status 2 (or 1 for a bad pidfile) and signals nothing" {
    std.Io.Dir.accessAbsolute(std.testing.io, "/etc/zcu-test-vm", .{}) catch return error.SkipZigTest;
    const a = std.heap.page_allocator;
    const cases = [_]struct { u8, []const []const u8 }{
        .{ 2, &.{} },
        .{ 2, &.{""} },
        .{ 2, &.{ "-0", "" } },
        .{ 2, &.{ "zcu_none", "b" } },
        .{ 2, &.{ "-BOGUS", "zcu_none" } },
        .{ 2, &.{ "--signal", "BOGUS", "zcu_none" } },
        .{ 2, &.{ "--signal", "99", "zcu_none" } },
        .{ 2, &.{"["} },
        .{ 2, &.{ "-v", "zcu_none" } },
        .{ 2, &.{ "-u", "" } },
        .{ 2, &.{ "-P", "" } },
        .{ 2, &.{ "-P", "1,,2" } },
        .{ 2, &.{ "-u", "no such user" } },
        .{ 2, &.{ "-L", "zcu_none" } },
        .{ 1, &.{ "-F", "/dev/null" } },
        .{ 1, &.{ "-F", "/nonexistent/pid", "zcu_none" } },
    };
    for (cases) |c| {
        const argv = try std.mem.concat(a, []const u8, &.{ &.{exe}, c[1] });
        const r = try std.process.run(a, std.testing.io, .{ .argv = argv });
        try std.testing.expectEqual(std.process.Child.Term{ .exited = c[0] }, r.term);
        try std.testing.expectEqualStrings("", r.stdout);
        try std.testing.expect(r.stderr.len > 0);
    }
}
