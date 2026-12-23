//! Tests of zstdbuf: the variables it sets for the modes, whose values were read off
//! GNU stdbuf 9.10, and whom it warns about. That the utilities obey the variable is
//! tested in lib/core/out.zig and, with GNU for comparison, in audit/cases/zstdbuf.t.

const std = @import("std");
const exe = @import("build_options").zstdbuf_exe;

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

test "modes become numbers of bytes" {
    const cases = [_][2][]const u8{
        .{ "L", "L" },      .{ "0", "0" },            .{ "512", "512" },       .{ "1K", "1024" },
        .{ "2k", "2048" },  .{ "1M", "1048576" },     .{ "3G", "3221225472" }, .{ "1KiB", "1024" },
        .{ "1KB", "1000" }, .{ "1GB", "1000000000" }, .{ "0K", "0" },          .{ "1E", "1152921504606846976" },
    };
    for (cases) |c| {
        const r = try run(&.{ "-o", c[0], "/usr/bin/env" });
        try std.testing.expectEqual(0, r.code.?);
        const want = try std.mem.concat(std.heap.page_allocator, u8, &.{ "_STDBUF_O=", c[1], "\n" });
        try std.testing.expect(std.mem.indexOf(u8, r.out, want) != null);
    }
}

test "wrong modes and commands" {
    for ([_][]const u8{ "", "xyz", "-1", "1.5", "1t", "1e", "1Kb", "1kb", "1Gib", "1KB2", "0L", "l", "1Z", "1Y", "99999999999999999999999999", "18000000000000000000K" }) |m| {
        const r = try run(&.{ "-o", m, "/usr/bin/env" });
        try std.testing.expectEqual(125, r.code.?);
        try std.testing.expectEqualStrings("", r.out);
    }
    try std.testing.expectEqual(125, (try run(&.{"/usr/bin/env"})).code.?);
    try std.testing.expectEqual(125, (try run(&.{ "-iL", "/usr/bin/env" })).code.?);
    try std.testing.expectEqual(127, (try run(&.{ "-oL", "/nonexistent/x" })).code.?);
    try std.testing.expectEqual(126, (try run(&.{ "-oL", "/etc/passwd" })).code.?);
}

test "a foreign command gets a warning, one of these utilities none" {
    const foreign = try run(&.{ "-oL", "/usr/bin/env" });
    try std.testing.expect(std.mem.indexOf(u8, foreign.err, "may have no effect") != null);
    // zstdbuf is one itself.
    const ours = try run(&.{ "-oL", exe, "--version" });
    try std.testing.expectEqual(0, ours.code.?);
    try std.testing.expectEqualStrings("", ours.err);
}
