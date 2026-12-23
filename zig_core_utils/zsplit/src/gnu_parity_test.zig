//! Runs gnu_parity.sh, which compares the files the built program makes with those
//! of GNU split, for good and bad arguments.

const std = @import("std");
const exe = @import("build_options").zsplit_exe;

test "same files and exit status as GNU split" {
    const r = try std.process.run(std.testing.allocator, std.testing.io, .{
        .argv = &.{ "bash", "-c", @embedFile("gnu_parity.sh"), "gnu_parity.sh", exe },
    });
    defer std.testing.allocator.free(r.stdout);
    defer std.testing.allocator.free(r.stderr);
    errdefer std.debug.print("{s}{s}", .{ r.stdout, r.stderr });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
}
