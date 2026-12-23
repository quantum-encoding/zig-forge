//! zps needs /proc, so what it prints is compared with procps on Linux by
//! audit/parity.py (cases in audit/cases/zps.t). The parser of /proc/[pid]/stat
//! has its own tests in lib/core/procfs.zig. These check the parts that need no
//! processes.

const std = @import("std");
const zps = @import("build_options").zps_exe;

fn run(args: []const []const u8) !std.process.RunResult {
    const a = std.testing.allocator;
    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(a);
    try argv.append(a, zps);
    try argv.appendSlice(a, args);
    return std.process.run(a, std.testing.io, .{ .argv = argv.items });
}

test "usage errors carry procps's wording and status 1" {
    // Wording from procps-ng 4.0.4.
    for ([_][2][]const u8{
        .{ "--bogus", "error: unknown gnu long option\n" },
        .{ "-p", "error: list of process IDs must follow -p\n" },
        .{ "-px", "error: process ID list syntax error\n" },
        .{ "-obogus", "error: unknown user-defined format specifier \"bogus\"\n" },
        .{ "xx-", "error: embedded '-' among BSD options makes no sense\n" },
    }) |c| {
        const r = try run(&.{c[0]});
        defer std.testing.allocator.free(r.stdout);
        defer std.testing.allocator.free(r.stderr);
        try std.testing.expectEqual(1, r.term.exited);
        try std.testing.expect(std.mem.startsWith(u8, r.stderr, c[1]));
    }
}
