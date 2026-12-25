//! `fs-fuzz fat|exfat FIRST COUNT`: hostile cases from seed FIRST on.

const std = @import("std");
const inner = @import("inner");

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4) return error.Usage;
    const first = try std.fmt.parseInt(u64, args[2], 10);
    const count = try std.fmt.parseInt(u64, args[3], 10);
    return if (std.mem.eql(u8, args[1], "exfat")) run(inner.exfat, init.gpa, first, count) else run(inner.fat, init.gpa, first, count);
}

fn run(comptime Fs: type, gpa: std.mem.Allocator, first: u64, count: u64) !u8 {
    const H = inner.hostile.Hostile(Fs);
    var failures: u64 = 0;
    var stats: H.Stats = .{};
    for (0..H.kinds.len) |k| {
        const clean = try H.image(gpa, k);
        defer gpa.free(clean);
        for (first..first + count) |seed| H.case(gpa, clean, seed, &stats) catch |e| {
            std.debug.print("{s}\n", .{@errorName(e)});
            failures += 1;
        };
    }
    std.debug.print("{d} failures; {any}\n", .{ failures, stats });
    return @intFromBool(failures != 0);
}
