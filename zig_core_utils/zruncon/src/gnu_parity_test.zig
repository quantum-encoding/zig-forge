//! What zruncon does before SELinux comes into it, run as a program. The expected
//! results are GNU runcon 9.7's on a kernel without SELinux.

const std = @import("std");
const testing = std.testing;
const exe = @import("build_options").zruncon_exe;

fn expect(args: []const []const u8, code: u8, stderr: []const u8) !void {
    const a = testing.allocator;
    var argv: std.ArrayListUnmanaged([]const u8) = .empty;
    defer argv.deinit(a);
    try argv.append(a, exe);
    try argv.appendSlice(a, args);
    const r = try std.process.run(a, testing.io, .{ .argv = argv.items });
    defer a.free(r.stdout);
    defer a.free(r.stderr);
    try testing.expect(r.term == .exited);
    try testing.expectEqual(code, r.term.exited);
    try testing.expect(std.mem.indexOf(u8, r.stderr, stderr) != null);
}

const refused = "zruncon may be used only on a SELinux kernel";

test "the first operand is the context, with or without a colon" {
    try expect(&.{ "system_u:system_r:unconfined_t:s0", "/bin/sh" }, 125, refused);
    try expect(&.{ "mycontext", "true" }, 125, refused);
    try expect(&.{"mycontext"}, 125, "no command specified");
}

test "with a part or -c given the first operand is the command" {
    try expect(&.{ "-t", "httpd_t", "true" }, 125, refused);
    try expect(&.{ "--type=httpd_t", "true" }, 125, refused);
    try expect(&.{ "-c", "true" }, 125, refused);
    try expect(&.{ "-t", "foo_t", "--", "-weird" }, 125, refused);
}

test "wrong options" {
    try expect(&.{ "-z", "true" }, 125, "invalid option -- 'z'");
    try expect(&.{"-u"}, 125, "option requires an argument -- 'u'");
    try expect(&.{ "-u", "a", "-u", "b", "true" }, 125, "multiple users");
}

test "help and version succeed" {
    try expect(&.{"--help"}, 0, "");
    try expect(&.{"--version"}, 0, "");
}
