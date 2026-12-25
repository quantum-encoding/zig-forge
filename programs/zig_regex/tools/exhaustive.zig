//! Runs RE2's exhaustive tests, every case with every engine, on all processors.

const std = @import("std");
const check = @import("check");
const vectors = @import("vectors");

/// Cases in the file, so that none goes missing.
const expected = 5716884;

var cases: std.atomic.Value(usize) = .init(0);
var failed: std.atomic.Value(bool) = .init(false);

fn work(text: []const u8, part: usize, of: usize) void {
    var r: check.Re2 = .{ .gpa = std.heap.smp_allocator, .lines = std.mem.splitScalar(u8, text, '\n') };
    r.run(part, of) catch |e| {
        std.debug.print("{t}\n", .{e});
        failed.store(true, .monotonic);
    };
    _ = cases.fetchAdd(r.cases, .monotonic);
}

pub fn main() !void {
    const gpa = std.heap.smp_allocator;
    var in: std.Io.Reader = .fixed(vectors.exhaustive);
    const window = 1 << 27;
    var d: std.compress.zstd.Decompress = .init(&in, &.{}, .{ .window_len = window });
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    _ = try d.reader.streamRemaining(&out.writer);
    const n = try std.Thread.getCpuCount();
    const threads = try gpa.alloc(std.Thread, n);
    defer gpa.free(threads);
    for (threads, 0..) |*t, i| t.* = try .spawn(.{}, work, .{ out.written(), i, n });
    for (threads) |t| t.join();
    if (failed.load(.monotonic) or cases.load(.monotonic) != expected) {
        std.debug.print("{d} cases ran, {d} expected\n", .{ cases.load(.monotonic), expected });
        std.process.exit(1);
    }
}
