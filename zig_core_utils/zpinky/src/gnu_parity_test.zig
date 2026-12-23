//! Tests of zpinky. What is expected was printed by GNU pinky 9.7;
//! audit/cases/zpinky.t compares more with it on Linux.

const std = @import("std");
const exe: []const u8 = @import("build_options").zpinky_exe;
const io = std.testing.io;
const gpa = std.testing.allocator;

fn expect(args: []const []const u8, code: u8, stdout: []const u8, stderr: []const u8) !void {
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("LC_ALL", "C");
    try env.put("TZ", "UTC0");
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, exe);
    try argv.appendSlice(gpa, args);
    const r = try std.process.run(gpa, io, .{ .argv = argv.items, .environ_map = &env });
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    try std.testing.expectEqualStrings(stdout, r.stdout);
    try std.testing.expectEqualStrings(stderr, r.stderr);
    try std.testing.expectEqual(code, r.term.exited);
}

test "a user in long form" {
    try expect(&.{ "-l", "no such\x1buser" }, 0, "Login name: no such?user                In real life:  ???\n", "");
    const r = try std.process.run(gpa, io, .{ .argv = &.{ exe, "-lbhp", "root" } });
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    try std.testing.expect(std.mem.startsWith(u8, r.stdout, "Login name: root                        In real life:  "));
    try std.testing.expect(std.mem.endsWith(u8, r.stdout, "\n\n"));
}

test "headings" {
    try expect(&.{"nobody-of-this-name"}, 0, "Login    Name                 TTY      Idle   When         Where\n", "");
    try expect(&.{ "-q", "nobody-of-this-name" }, 0, "Login     TTY      When        \n", "");
}

test "mistakes" {
    try expect(&.{"-l"}, 1, "", "zpinky: no username specified; at least one must be specified when using -l\nTry 'zpinky --help' for more information.\n");
}
