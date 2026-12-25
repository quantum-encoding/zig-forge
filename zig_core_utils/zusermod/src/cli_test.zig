//! Tests of the program that need no rights: they stop before any file is changed. The
//! comparisons with shadow-utils are in ../../zuseradd/test/anchors.py.

const std = @import("std");
const exe = @import("build_options").exe;
const t = std.testing;

fn run(a: std.mem.Allocator, args: []const []const u8, code: u8) ![]const u8 {
    const r = try std.process.run(a, t.io, .{ .argv = try std.mem.concat(a, []const u8, &.{ &.{exe}, args }) });
    try t.expectEqual(std.process.Child.Term{ .exited = code }, r.term);
    return r.stderr;
}

test "usage" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try run(a, &.{}, 2);
    _ = try run(a, &.{ "a", "b" }, 2);
    _ = try run(a, &.{ "--nothing", "a" }, 2);
    _ = try run(a, &.{ "-P", "relative", "a" }, 3);
    _ = try run(a, &.{ "-P", "/a", "-R", "/b", "a" }, 2);
    try t.expectEqualStrings("zusermod: cannot open '/nosuch/dir/etc': No such file or directory\n", try run(a, &.{ "-P", "/nosuch/dir", "a" }, 1));
    _ = try run(a, &.{ "-m", "a" }, 2);
    _ = try run(a, &.{ "-a", "a" }, 2);
    _ = try run(a, &.{ "-L", "-U", "a" }, 2);
    _ = try run(a, &.{ "-c", "a:b", "a" }, 3);
}
