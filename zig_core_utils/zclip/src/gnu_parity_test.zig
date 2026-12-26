//! Tests of zclip. On macOS they use Apple's own pbcopy and pbpaste as the other side,
//! and only the "ruler" pasteboard, so that whatever the user has copied stays. On Linux
//! they cover what needs no display.

const std = @import("std");
const builtin = @import("builtin");
const exe: []const u8 = @import("build_options").zclip_exe;
const io = std.testing.io;
const gpa = std.testing.allocator;
const darwin = builtin.os.tag == .macos;

const Result = struct { code: u8, stdout: []const u8, stderr: []const u8 };

/// Run a command with a file of these bytes as its standard input.
fn run(arena: std.mem.Allocator, argv: []const []const u8, bytes: []const u8) !Result {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "in", .data = bytes });
    const path = try tmp.dir.realPathFileAlloc(io, "in", arena);
    var all: std.ArrayList([]const u8) = .empty;
    // The shell belongs to the test alone: it connects the file.
    try all.appendSlice(arena, &.{ "/bin/sh", "-c", "f=$1; shift; exec \"$@\" < \"$f\"", "sh", path });
    try all.appendSlice(arena, argv);
    var env: std.process.Environ.Map = .init(arena);
    try env.put("LC_ALL", if (darwin) "en_US.UTF-8" else "C");
    const r = try std.process.run(arena, io, .{ .argv = all.items, .environ_map = &env });
    return .{ .code = r.term.exited, .stdout = r.stdout, .stderr = r.stderr };
}

const ours = [_][]const u8{ exe, "--board", "ruler" };

test "Apple's pbpaste gets what was copied, and zclip what pbcopy did" {
    if (!darwin) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const big = try a.alloc(u8, 300000);
    for (big, 0..) |*b, i| b.* = if (i % 61 == 60) '\n' else 'a' + @as(u8, @intCast(i % 23));
    for ([_][]const u8{ "x", "two\nlines\n", "\u{e9}\u{20ac}\u{1f600}\n", "$(id) `id` ; | & 'q'", big }) |text| {
        try std.testing.expectEqual(0, (try run(a, &ours, text)).code);
        try std.testing.expectEqualStrings(text, (try run(a, &.{ "/usr/bin/pbpaste", "-pboard", "ruler" }, "")).stdout);
        try std.testing.expectEqual(0, (try run(a, &.{ "/usr/bin/pbcopy", "-pboard", "ruler" }, text)).code);
        try std.testing.expectEqualStrings(text, (try run(a, &(ours ++ .{"-o"}), "")).stdout);
    }
    try std.testing.expectEqual(0, (try run(a, &(ours ++ .{"-n"}), "a\nb\n\n")).code);
    try std.testing.expectEqualStrings("a\nb", (try run(a, &(ours ++ .{"-o"}), "")).stdout);
    try std.testing.expectEqual(0, (try run(a, &(ours ++ .{"-c"}), "")).code);
    try std.testing.expectEqualStrings("", (try run(a, &(ours ++ .{"-o"}), "")).stdout);
}

test "ISO 8859-1 as UTF-8" {
    var two: [2]u8 = undefined;
    const toUtf8 = @import("latin1.zig").toUtf8;
    // As `iconv -f ISO-8859-1 -t UTF-8` has them.
    for ([_]struct { u8, []const u8 }{ .{ 'a', "a" }, .{ 0x7f, "\x7f" }, .{ 0x80, "\xc2\x80" }, .{ 0xa3, "\xc2\xa3" }, .{ 0xc0, "\xc3\x80" }, .{ 0xe9, "\xc3\xa9" }, .{ 0xff, "\xc3\xbf" } }) |c|
        try std.testing.expectEqualStrings(c[1], toUtf8(c[0], &two));
}

test "without a display" {
    if (darwin) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for ([_][]const u8{ "-i", "-o", "-c" }) |o| {
        const r = try run(arena.allocator(), &.{ exe, o }, "text");
        try std.testing.expectEqual(1, r.code);
        try std.testing.expectEqualStrings("zclip: no display: neither WAYLAND_DISPLAY nor DISPLAY leads to one\n", r.stderr);
    }
}

test "mistakes" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const hint = "Try 'zclip --help' for more information.\n";
    try std.testing.expectEqualStrings("zclip: extra operand 'file'\n" ++ hint, (try run(a, &.{ exe, "file" }, "")).stderr);
    try std.testing.expectEqualStrings("zclip: unrecognized option '--bogus'\n" ++ hint, (try run(a, &.{ exe, "--bogus" }, "")).stderr);
    const r = try run(a, &.{ exe, "--board", "other" }, "");
    try std.testing.expectEqualStrings("zclip: invalid argument 'other' for '--board'\n" ++ hint, r.stderr);
    try std.testing.expectEqual(1, r.code);
}
