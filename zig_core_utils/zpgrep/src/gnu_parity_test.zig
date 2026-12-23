//! Tests of zpgrep's documented behaviour (procps pgrep(1), EXIT STATUS and
//! OPTIONS). Comparison with the real pgrep is in audit/cases/zpgrep.t; the
//! pattern rules are tested in lib/core.

const std = @import("std");
const exe = @import("build_options").zpgrep_exe;

const Result = struct { out: []u8, err: []u8, code: u8 };

fn run(args: []const []const u8) !Result {
    const a = std.heap.page_allocator;
    const argv = try std.mem.concat(a, []const u8, &.{ &.{exe}, args });
    const r = try std.process.run(a, std.testing.io, .{ .argv = argv });
    return .{ .out = r.stdout, .err = r.stderr, .code = switch (r.term) {
        .exited => |c| c,
        else => 255,
    } };
}

fn hasProc() bool {
    std.Io.Dir.accessAbsolute(std.testing.io, "/proc/self/stat", .{}) catch return false;
    return true;
}

test "a usage error is status 2 and prints no process" {
    for ([_][]const []const u8{ &.{}, &.{ "a", "b" }, &.{"["}, &.{"--bogus"}, &.{ "-n", "-o" }, &.{ "-P", "x" }, &.{ "-u", "" }, &.{"-L"}, &.{ "-P", "1," } }) |args| {
        const r = try run(args);
        try std.testing.expectEqual(2, r.code);
        try std.testing.expectEqualStrings("", r.out);
        try std.testing.expect(r.err.len > 0);
    }
}

test "nothing found is status 1 and -c prints 0; without /proc it is an error" {
    const r = try run(&.{"zcu_none"});
    const c = try run(&.{ "-c", "zcu_none" });
    try std.testing.expectEqualStrings("", r.out);
    if (!hasProc()) {
        try std.testing.expectEqual(3, r.code);
        try std.testing.expectEqual(3, c.code);
        return;
    }
    try std.testing.expectEqual(1, r.code);
    try std.testing.expectEqual(1, c.code);
    try std.testing.expectEqualStrings("0\n", c.out);
}

test "version" {
    const r = try run(&.{"-V"});
    try std.testing.expectEqual(0, r.code);
    try std.testing.expect(std.mem.startsWith(u8, r.out, "zpgrep "));
}
