//! Runs gnu_parity.sh, which compares the built program with GNU tr and with
//! literal results from the manual.

const std = @import("std");
const exe = @import("build_options").ztr_exe;

test "same bytes and exit class as GNU tr" {
    const r = try std.process.run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "bash", "-c", @embedFile("gnu_parity.sh"), "gnu_parity.sh", exe },
    });
    defer std.testing.allocator.free(r.stdout);
    defer std.testing.allocator.free(r.stderr);
    errdefer std.debug.print("{s}{s}", .{ r.stdout, r.stderr });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
}
