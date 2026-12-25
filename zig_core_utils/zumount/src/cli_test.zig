//! Tests of the program that need no rights: none of them can detach anything. The comparisons
//! with util-linux are in ../../zmount/test/anchors.py.

const std = @import("std");
const exe = @import("build_options").zumount_exe;
const t = std.testing;

fn run(a: std.mem.Allocator, args: []const []const u8, code: u8) ![2][]const u8 {
    const r = try std.process.run(a, t.io, .{ .argv = try std.mem.concat(a, []const u8, &.{ &.{exe}, args }) });
    try t.expectEqual(std.process.Child.Term{ .exited = code }, r.term);
    return .{ r.stdout, r.stderr };
}

test "usage and names that are not mounted" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try run(a, &.{}, 1);
    _ = try run(a, &.{ "-a", "x" }, 1);
    _ = try run(a, &.{"--nothing"}, 1);
    try t.expectEqualStrings("zumount: nosuch: no mount point specified.\n", (try run(a, &.{"nosuch"}, 32))[1]);
    try t.expectEqualStrings("zumount: /etc: not mounted.\n", (try run(a, &.{"/etc"}, 32))[1]);
    try t.expectEqualStrings("", (try run(a, &.{ "-q", "/etc" }, 32))[1]);
    try t.expectEqualStrings("zumount: /proc (proc) unmounted\n", (try run(a, &.{ "--fake", "-v", "/proc" }, 0))[0]);
}
