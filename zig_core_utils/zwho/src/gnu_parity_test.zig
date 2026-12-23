//! Tests of zwho. What is expected was printed by GNU who 9.7 for the same records;
//! audit/cases/zwho.t compares many more with it on Linux.

const std = @import("std");
const exe: []const u8 = @import("build_options").zwho_exe;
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

const records = record(2, 0, "~", "reboot", "6.1", 1700000000) ++
    record(1, 78 * 256 + 51, "~", "runlevel", "6.1", 1700000100) ++
    record(6, 700, "tty1", "LOGIN", "", 1700000200) ++
    record(7, 1, "pts/950", "root", "10.0.0.1", 1700000300) ++
    record(7, 2, "pts/977", "averyveryverylonguser", "host.example.org:0.1", 1700000400) ++
    record(7, 4, "neg", "neg", "", 4294967291);

test "records of a file" {
    try expectOf(&records, &.{},
        \\root     pts/950      Nov 14 22:18 (10.0.0.1)
        \\averyveryverylonguser pts/977      Nov 14 22:20 (host.example.org:0.1)
        \\neg      neg          Feb  7 06:28
        \\
    );
    try expectOf(&records, &.{"-aH"},
        \\NAME       LINE         TIME         IDLE          PID COMMENT  EXIT
        \\           system boot  Nov 14 22:13
        \\           run-level 3  Nov 14 22:15                   last=S
        \\LOGIN      tty1         Nov 14 22:16               700 id=tty1
        \\root     ? pts/950      Nov 14 22:18   ?             1 (10.0.0.1)
        \\averyveryverylonguser ? pts/977      Nov 14 22:20   ?             2 (host.example.org:0.1)
        \\neg      ? neg          Feb  7 06:28   ?             4
        \\
    );
    try expectOf(&records, &.{"-q"}, "root averyveryverylonguser neg\n# users=3\n");
}

test "files that are damaged or something else" {
    try expectOf(records[0 .. 4 * 384 + 100], &.{}, "root     pts/950      Nov 14 22:18 (10.0.0.1)\n");
    try expectOf(records[0..100], &.{}, "");
    const junk: [5000]u8 = @splat('x');
    try expectOf(&junk, &.{"-a"}, "");
}

test "control characters do not reach the terminal" {
    const r = record(7, 1, "a\nb", "\x1b[2J", "\x07\x9b", 1700000300);
    try expectOf(&r, &.{}, "?[2J     a?b          Nov 14 22:18 (??)\n");
}

test "mistakes" {
    try expect(&.{"--bogus"}, 1, "", "zwho: unrecognized option '--bogus'\nTry 'zwho --help' for more information.\n");
    try expect(&.{ "a", "b", "c" }, 1, "", "zwho: extra operand 'c'\nTry 'zwho --help' for more information.\n");
}
