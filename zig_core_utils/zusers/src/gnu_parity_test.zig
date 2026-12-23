//! Tests of zusers. What is expected was printed by GNU users 9.7 for the same records;
//! audit/cases/zusers.t compares more with it on Linux.

const std = @import("std");
const exe: []const u8 = @import("build_options").zusers_exe;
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

/// A record as glibc on x86_64 writes it, in <utmp.h>.
fn record(kind: i16, pid: i32, line: []const u8, user: []const u8, host: []const u8, time: u32) [384]u8 {
    var b: [384]u8 = @splat(0);
    std.mem.writeInt(i16, b[0..2], kind, .little);
    std.mem.writeInt(i32, b[4..8], pid, .little);
    @memcpy(b[8..][0..line.len], line);
    @memcpy(b[40..][0..@min(line.len, 4)], line[0..@min(line.len, 4)]);
    @memcpy(b[44..][0..user.len], user);
    @memcpy(b[76..][0..host.len], host);
    std.mem.writeInt(u32, b[340..344], time, .little);
    return b;
}

/// Run with a file of these bytes as the operand.
fn expectOf(bytes: []const u8, options: []const []const u8, stdout: []const u8) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "u", .data = bytes });
    const path = try tmp.dir.realPathFileAlloc(io, "u", gpa);
    defer gpa.free(path);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, options);
    try argv.append(gpa, path);
    try expect(argv.items, 0, stdout, "");
}

test "names in order, with repeats, and only of users" {
    const r = record(2, 0, "~", "reboot", "6.1", 1700000000) ++ record(7, 1, "pts/1", "charlie", "", 1700000001) ++
        record(7, 2, "pts/2", "alice", "", 1700000002) ++ record(7, 3, "pts/3", "bob", "", 1700000003) ++
        record(6, 4, "tty1", "LOGIN", "", 1700000004) ++ record(7, 5, "pts/4", "alice", "", 1700000005);
    try expectOf(&r, &.{}, "alice alice bob charlie\n");
    try expectOf(r[0 .. 2 * 384 + 1], &.{}, "charlie\n");
    try expectOf("", &.{}, "");
}

test "control characters do not reach the terminal" {
    const r = record(7, 1, "pts/1", "a\x1bb\nc", "", 1700000001);
    try expectOf(&r, &.{}, "a?b?c\n");
}

test "mistakes" {
    try expect(&.{ "a", "b" }, 1, "", "zusers: extra operand 'b'\nTry 'zusers --help' for more information.\n");
    try expect(&.{"--bogus"}, 1, "", "zusers: unrecognized option '--bogus'\nTry 'zusers --help' for more information.\n");
}
