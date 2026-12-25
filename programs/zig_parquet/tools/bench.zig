//! bench FILE [ROUNDS]: how long reading all columns of a file takes, by the best round. The
//! file is in memory. Prints seconds, and the values that were read.

const std = @import("std");
const parquet = @import("parquet");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const rounds = if (args.len > 2) try std.fmt.parseInt(usize, args[2], 10) else 5;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], std.heap.page_allocator, .unlimited);
    const source: parquet.Source = .memory(bytes);
    const gpa = std.heap.smp_allocator;
    var best: u64 = std.math.maxInt(u64);
    var values: u64 = 0;
    for (0..rounds) |_| {
        const start = std.Io.Clock.awake.now(init.io);
        values = 0;
        var file: parquet.File = try .open(gpa, &source, .{});
        defer file.deinit();
        for (0..file.meta.row_groups.len) |g| for (0..file.schema.leaves.len) |l| {
            var c = try file.column(g, l, .{ .checksums = false });
            defer c.deinit();
            while (try c.next()) |b| values += b.values.len();
        };
        best = @min(best, @as(u64, @intCast(start.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds())));
    }
    std.debug.print("{d:.4} s, {d} values\n", .{ @as(f64, @floatFromInt(best)) / 1e9, values });
}
