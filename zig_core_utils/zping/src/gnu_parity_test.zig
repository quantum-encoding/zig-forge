//! Tests of zping against this host itself. audit/cases/zping.t compares it with ping of
//! iputils on Linux, also behind a peer that answers wrongly in many ways.

const std = @import("std");
const exe: []const u8 = @import("build_options").zping_exe;
const io = std.testing.io;
const gpa = std.testing.allocator;

const Result = struct { code: u8, stdout: []const u8, stderr: []const u8 };

fn run(arena: std.mem.Allocator, args: []const []const u8) !Result {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, exe);
    try argv.appendSlice(arena, args);
    const r = try std.process.run(arena, io, .{ .argv = argv.items });
    // Where the system gives no such socket to this user there is nothing to test.
    if (r.term.exited == 2 and std.mem.startsWith(u8, r.stderr, "zping: socket: ")) return error.SkipZigTest;
    return .{ .code = r.term.exited, .stdout = r.stdout, .stderr = r.stderr };
}

test "this host answers, by IPv4 and IPv6" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for ([_][2][]const u8{ .{ "127.0.0.1", "56(84) bytes of data." }, .{ "::1", "56 data bytes" } }) |x| {
        const r = try run(arena.allocator(), &.{ "-c", "2", "-i", "0.01", x[0] });
        try std.testing.expectEqualStrings("", r.stderr);
        try std.testing.expectEqual(0, r.code);
        var lines = std.mem.splitScalar(u8, r.stdout, '\n');
        var b: [128]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&b, "PING {s} ({s}) {s}", .{ x[0], x[0], x[1] }), lines.next().?);
        for (1..3) |i| {
            const start = try std.fmt.bufPrint(&b, "64 bytes from {s}: icmp_seq={d} ttl=64 time=", .{ x[0], i });
            try std.testing.expectStringStartsWith(lines.next().?, start);
        }
        try std.testing.expectEqualStrings("", lines.next().?);
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&b, "--- {s} ping statistics ---", .{x[0]}), lines.next().?);
        try std.testing.expectStringStartsWith(lines.next().?, "2 packets transmitted, 2 received, 0% packet loss, time ");
        try std.testing.expectStringStartsWith(lines.next().?, "rtt min/avg/max/mdev = ");
    }
}

test "sizes, and data without room for the random bytes" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for ([_][]const u8{ "0", "15", "16", "1400" }) |size| {
        const r = try run(arena.allocator(), &.{ "-q", "-c", "1", "-s", size, "127.0.0.1" });
        try std.testing.expectEqual(0, r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.stdout, "1 received") != null);
    }
}

test "mistakes" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    // As ping of iputils 20240905 words them.
    const cases = [_]struct { []const []const u8, u8, []const u8 }{
        .{ &.{}, 2, "zping: usage error: Destination address required\n" },
        .{ &.{ "-c", "0", "127.0.0.1" }, 1, "zping: invalid argument: '0': out of range: 1 <= value <= 9223372036854775807\n" },
        .{ &.{ "-c", "1x", "127.0.0.1" }, 1, "zping: invalid argument: '1x'\n" },
        .{ &.{ "-i", "-1", "127.0.0.1" }, 2, "zping: bad timing interval: -1\n" },
        .{ &.{ "-s", "65508", "127.0.0.1" }, 1, "zping: invalid -s value: '65508': out of range: 0 <= value <= 65507\n" },
        .{ &.{ "-p", "zz", "127.0.0.1" }, 2, "zping: patterns must be specified as hex digits: zz\n" },
        .{ &.{ "-4", "::1" }, 2, "zping: ::1: Address family for hostname not supported\n" },
    };
    for (cases) |c| {
        const r = try run(arena.allocator(), c[0]);
        try std.testing.expectEqualStrings(c[2], r.stderr);
        try std.testing.expectEqualStrings("", r.stdout);
        try std.testing.expectEqual(c[1], r.code);
    }
}
