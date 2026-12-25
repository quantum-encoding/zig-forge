//! Tests of the program that need no other one. The comparisons with Info-ZIP and
//! CPython are in ../test/anchors.py.

const std = @import("std");
const zip = @import("zip");
const exe = @import("build_options").zzip_exe;
const t = std.testing;

/// Run zzip on input and return its output.
fn run(a: std.mem.Allocator, args: []const []const u8, code: u8) ![]const u8 {
    const argv = try std.mem.concat(a, []const u8, &.{ &.{exe}, args });
    const r = try std.process.run(a, t.io, .{ .argv = argv });
    try t.expectEqual(std.process.Child.Term{ .exited = code }, r.term);
    return r.stdout;
}

test "an archive on standard output is a stream that the reader accepts" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try run(a, &.{ "-q", "-", exe }, 0);
    const z = try zip.Archive.open(a, zip.memorySource(&bytes), .{});
    try t.expectEqual(1, z.entries.len);
    const e = &z.entries[0];
    try t.expect(e.flags & zip.flag_descriptor != 0);
    var out: std.Io.Writer.Allocating = .init(a);
    const b = try a.create(zip.Buffers);
    try z.extract(e, &out.writer, b);
    const want = try std.Io.Dir.cwd().readFileAlloc(t.io, exe, a, .limited(1 << 30));
    try t.expect(std.mem.eql(u8, want, out.written()));
}

test "usage errors" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try run(a, &.{}, 16);
    _ = try run(a, &.{"-"}, 16);
    _ = try run(a, &.{ "-d", "-", "x" }, 16);
    _ = try run(a, &.{ "-e", "-", "x" }, 16);
    _ = try run(a, &.{ "--nothing", "-", "x" }, 16);
    try t.expect(std.mem.startsWith(u8, try run(a, &.{"--help"}, 0), "Usage: zzip"));
}
