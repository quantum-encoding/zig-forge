//! Tests of zfree's command line, as free(1) documents it. The figures are tested in
//! lib/core/sysinfo.zig and compared with the real free by audit/cases/zfree.t.

const std = @import("std");
const exe = @import("build_options").zfree_exe;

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

test "help and version go to standard output" {
    for ([_][]const u8{ "--help", "--version" }) |o| {
        const r = try run(&.{o});
        try std.testing.expectEqual(0, r.code.?);
        try std.testing.expect(std.mem.indexOf(u8, r.out, "zfree") != null);
        try std.testing.expectEqualStrings("", r.err);
    }
}

test "a usage error is status 1 and prints no figures" {
    for ([_][]const []const u8{ &.{"--bogus"}, &.{"-x"}, &.{"extra"}, &.{ "-b", "-k" }, &.{ "-s", "0" }, &.{ "-s", "x" }, &.{ "-c", "0" }, &.{ "-c", "x" } }) |args| {
        const r = try run(args);
        try std.testing.expectEqual(1, r.code.?);
        try std.testing.expectEqualStrings("", r.out);
        try std.testing.expect(r.err.len > 0);
    }
}

test "one header for each repetition; without /proc an error" {
    const r = try run(&.{ "-s", "0.01", "-c", "3" });
    if (@import("builtin").os.tag != .linux) return std.testing.expectEqual(1, r.code.?);
    try std.testing.expectEqual(0, r.code.?);
    try std.testing.expectEqual(3, std.mem.count(u8, r.out, "available"));
}
