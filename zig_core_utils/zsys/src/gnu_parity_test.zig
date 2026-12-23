//! Tests of zsys, which has no counterpart elsewhere: it is compared with uname(1),
//! and its parsers are tested in lib/core/sysinfo.zig.

const std = @import("std");
const exe = @import("build_options").zsys_exe;

const Result = struct { out: []u8, err: []u8, code: ?u8 };

fn run(args: []const []const u8) !Result {
    const a = std.heap.page_allocator;
    const argv = try std.mem.concat(a, []const u8, &.{ &.{exe}, args });
    const r = try std.process.run(a, std.testing.io, .{ .argv = argv });
    return .{ .out = r.stdout, .err = r.stderr, .code = switch (r.term) {
        .exited => |c| c,
        else => null,
    } };
}

test "names agree with uname(1)" {
    const a = std.heap.page_allocator;
    const r = try run(&.{"uname"});
    try std.testing.expectEqual(0, r.code.?);
    for ([_]struct { []const u8, []const u8 }{ .{ "-s", "Kernel:          " }, .{ "-n", "Hostname:        " }, .{ "-r", "Release:         " }, .{ "-m", "Architecture:    " } }) |x| {
        const u = try std.process.run(a, std.testing.io, .{ .argv = &.{ "/usr/bin/uname", x[0] } });
        const want = try std.mem.concat(a, u8, &.{ x[1], u.stdout });
        try std.testing.expect(std.mem.indexOf(u8, r.out, want) != null);
    }
}

test "an unknown command is an error" {
    const r = try run(&.{"bogus"});
    try std.testing.expectEqual(1, r.code.?);
    try std.testing.expectEqualStrings("", r.out);
    try std.testing.expect(r.err.len > 0);
}

test "what cannot be read is a failure, not an empty answer" {
    const r = try run(&.{"memory"});
    if (@import("builtin").os.tag == .linux) {
        try std.testing.expectEqual(0, r.code.?);
        try std.testing.expect(std.mem.indexOf(u8, r.out, "Mem:") != null);
    } else try std.testing.expectEqual(1, r.code.?);
}
